import Foundation
import MeterBarShared
import os

/// Reads Claude Code transcripts off disk and turns them into cost totals.
/// Split out of `CostTracker` (audit C1d) so the transcript parsing, project
/// discovery, and per-event tally are testable without publishing a summary.
enum ClaudeCostScanner {
    /// `windowStart` is the floor the old code seeded `latestDate` with — the
    /// cutoff for the period window, `.distantPast` for lifetime.
    nonisolated static func makeCost(
        from totals: ClaudeSessionTotals,
        windowStart: Date
    ) -> (TokenCost, [DailyTokenUsage], [HourlyTokenUsage])? {
        guard totals.hasUsage else { return nil }

        // Only for totals without a per-request cost; see `TokenUsageAggregator`.
        let pricing = ModelPricing.claude(for: nil)
        let fallbackCost = TokenCostMath.calculateCost(
            input: totals.input,
            output: totals.output,
            cacheCreation: totals.cacheCreation,
            cacheRead: totals.cacheRead,
            pricing: pricing
        )
        let cost = totals.estimatedCost > 0 ? totals.estimatedCost : fallbackCost
        let now = Date()

        return (TokenCost(
            provider: .claudeCode,
            inputTokens: totals.input,
            outputTokens: totals.output,
            cacheCreationTokens: totals.cacheCreation,
            cacheReadTokens: totals.cacheRead,
            estimatedCostUSD: cost,
            sessionCount: totals.sessions,
            periodStart: min(now, totals.earliest ?? now),
            periodEnd: max(windowStart, totals.latest ?? windowStart),
            modelBreakdowns: TokenUsageAggregator.makeBreakdowns(
                from: totals.models,
                provider: .claudeCode,
                pricing: pricing
            ),
            originBreakdowns: TokenUsageAggregator.makeBreakdowns(
                from: totals.origins,
                provider: .claudeCode,
                pricing: pricing
            ),
            projectBreakdowns: TokenUsageAggregator.makeProjectBreakdowns(
                from: totals.projects,
                modelsByProject: totals.projectModels,
                sessionsByProject: totals.projectSessions,
                sessionModelsByProject: totals.projectSessionModels,
                provider: .claudeCode,
                pricing: pricing
            ),
            sessionBreakdowns: TokenUsageAggregator.makeSessionBreakdowns(
                from: TokenUsageAggregator.flattenSessions(totals.projectSessions),
                modelsBySession: TokenUsageAggregator.flattenSessionModels(totals.projectSessionModels),
                provider: .claudeCode,
                pricing: pricing
            )
        ), TokenUsageAggregator.makeDailyUsage(
            from: totals.daily,
            provider: .claudeCode,
            pricing: pricing,
            modelsByDay: totals.dailyModels,
            projectsByDay: totals.dailyProjects,
            projectModelsByDay: totals.dailyProjectModels,
            projectSessionsByDay: totals.dailyProjectSessions,
            projectSessionModelsByDay: totals.dailyProjectSessionModels
        ), TokenUsageAggregator.makeHourlyUsage(
            from: totals.hourly,
            provider: .claudeCode,
            pricing: pricing
        ))
    }

    /// Internal (not private) so the budgeted scan can enumerate the same roots
    /// the whole-corpus scan walks.
    nonisolated static func projectRoots(accounts: [ClaudeCodeAccount]) -> [URL] {
        let fileManager = FileManager.default
        // realHomeDirectory, not homeDirectoryForCurrentUser: in sandboxed
        // builds the latter is the app container, and the scan would silently
        // find zero logs while quota fetching kept working.
        let home = URL(fileURLWithPath: ServiceSupport.realHomeDirectory(), isDirectory: true)
        var roots: [URL] = []

        if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            roots.append(contentsOf: env.split(separator: ",").map { part in
                Self.projectsURL(forConfigPath: String(part))
            })
        }

        roots.append(home.appendingPathComponent(".config/claude/projects", isDirectory: true))
        roots.append(home.appendingPathComponent(".claude/projects", isDirectory: true))

        for account in accounts {
            guard let configDirectory = account.configDirectory else { continue }
            roots.append(Self.projectsURL(forConfigPath: configDirectory))
        }

        if let homeEntries = try? fileManager.contentsOfDirectory(
            at: home,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for entry in homeEntries where entry.lastPathComponent.hasPrefix(".claude-") {
                roots.append(entry.appendingPathComponent("projects", isDirectory: true))
            }
        }

        var seen = Set<String>()
        return roots.compactMap { url in
            let standardized = url.standardizedFileURL
            guard CostScanFileSystem.isLocalDirectory(standardized),
                  seen.insert(standardized.path).inserted else {
                return nil
            }
            return standardized
        }
    }

    /// Internal (not private) so the config-path normalization can be unit-tested.
    nonisolated static func projectsURL(forConfigPath rawPath: String) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(fileURLWithPath: (trimmed as NSString).standardizingPath)
        if url.lastPathComponent == "projects" {
            return url
        }
        return url.appendingPathComponent("projects", isDirectory: true)
    }

    /// Convenience wrapper for the reporting window alone. `projectID` defaults
    /// to the explicit "unknown" bucket so every pre-#270 call site (including
    /// the bulk of this file's own test suite) keeps working unchanged instead
    /// of being forced to name a project it doesn't care about.
    nonisolated static func parseSessionFile(
        at url: URL,
        since cutoffDate: Date,
        projectID: String = CostProjectAttribution.unknownProjectID
    ) -> ClaudeSessionTotals {
        Self.parseSessionWindows(at: url, since: cutoffDate, projectID: projectID).period
    }

    /// Parses one transcript into both windows in a single streaming pass.
    ///
    /// Dedup state is deliberately kept per window. Two events can share a
    /// `messageID:requestID` key while straddling the cutoff; one shared map
    /// would let the older copy overwrite the in-window one and change the
    /// period total.
    ///
    /// `projectID` is a single value for the whole file (issue #270): unlike
    /// per-event fields such as model or origin, project identity comes from
    /// where the transcript lives on disk, not from anything inside it.
    nonisolated static func parseSessionWindows(
        at url: URL,
        since cutoffDate: Date,
        hourlyCutoff: Date = .distantPast,
        projectID: String = CostProjectAttribution.unknownProjectID
    ) -> ScanWindows<ClaudeSessionTotals> {
        var periodKeyed: [String: ClaudeUsageEvent] = [:]
        var lifetimeKeyed: [String: ClaudeUsageEvent] = [:]

        var truncation = CostScanTruncationTally()

        FileLineReader.forEachLine(in: url) { line in
            let event = Self.usageEvent(from: line, url: url)
            truncation.note(line, recovered: event != nil)
            guard let event else { return }

            let inPeriod = event.timestamp >= cutoffDate
            let key = event.deduplicationKey(projectID: projectID)
            lifetimeKeyed[key] = event
            if inPeriod { periodKeyed[key] = event }
        }
        truncation.log(url: url)

        return ScanWindows(
            period: Self.tally(
                keyed: periodKeyed,
                projectID: projectID,
                hourlyCutoff: hourlyCutoff,
                sessionID: CostSessionAttribution.stableID(from: url)
            ),
            lifetime: Self.tally(
                keyed: lifetimeKeyed,
                projectID: projectID,
                hourlyCutoff: hourlyCutoff,
                sessionID: CostSessionAttribution.stableID(from: url)
            ),
            cutoff: cutoffDate,
            hourlyCutoff: hourlyCutoff
        )
    }

    /// Byte-level prefilter, matching `CodexCostScanner.tokenCountMarker` and
    /// `GrokCostScanner.turnCompletedMarker`. Claude transcripts are mostly
    /// user turns, `tool_result` bodies (often hundreds of KB), progress, and
    /// snapshots that carry no `message.usage` object — skipping
    /// `JSONSerialization` on those lines avoids allocating huge ObjC object
    /// graphs only to discard them immediately.
    nonisolated private static let usageKeyMarker = Data("\"usage\"".utf8)
    nonisolated private static let unicodeEscapeMarker = Data("\\u".utf8)

    /// Decodes one transcript line into a usage event, or `nil` when the line is
    /// not one (blank, malformed, or a non-usage record).
    ///
    /// A line the reader had to truncate gets a second attempt through the
    /// salvage path. `content` precedes `usage` inside a Claude record and the
    /// top-level `timestamp` trails the whole message object, so a line made
    /// oversized by its content leaves nothing decodable in the retained prefix
    /// — every token in it used to be lost silently.
    nonisolated private static func usageEvent(from line: FileLineReader.Line, url: URL) -> ClaudeUsageEvent? {
        // swiftlint:disable contains_over_range_nil_comparison
        let hasPrefixUsage = !line.bytes.isEmpty
            && (line.bytes.range(of: Self.usageKeyMarker) != nil
                || line.bytes.range(of: Self.unicodeEscapeMarker) != nil)
        // swiftlint:enable contains_over_range_nil_comparison
        if hasPrefixUsage,
           let json = try? JSONSerialization.jsonObject(with: line.bytes) as? [String: Any],
           let event = Self.usageEvent(json: json, url: url) {
            return event
        }
        guard line.wasTruncated else { return nil }
        // swiftlint:disable:next contains_over_range_nil_comparison
        guard line.truncatedTail.range(of: Self.usageKeyMarker) != nil else { return nil }
        return Self.usageEvent(json: Self.salvagedJSON(from: line), url: url)
    }

    /// Reassembles the fields a usage event needs from the two windows a
    /// truncated line carries.
    ///
    /// Which occurrence to trust follows from the record's field order: `model`
    /// and `id` sit ahead of `content`, so the head prefix's first match is the
    /// record's own, while `usage`, `timestamp` and `requestId` all trail it and
    /// the tail's last match is. Anything a matching key finds earlier came from
    /// inside `content` and is not the record speaking.
    ///
    /// `origin` cannot be salvaged: it is derived from the `tool_use` blocks in
    /// `content`, which is exactly the part that was cut. A salvaged event lands
    /// in "Main chat" unless the record declared itself a sidechain.
    nonisolated private static func salvagedJSON(from line: FileLineReader.Line) -> [String: Any] {
        var message: [String: Any] = [:]
        if let usage = Self.salvagedUsage(in: line.truncatedTail) {
            message["usage"] = usage
        }
        if let model = TruncatedJSONLineSalvage.firstValue(forKey: "model", in: line.bytes) as? String {
            message["model"] = model
        }
        if let messageID = TruncatedJSONLineSalvage.firstValue(forKey: "id", in: line.bytes) as? String {
            message["id"] = messageID
        }

        var json: [String: Any] = ["message": message]
        if let timestamp = TruncatedJSONLineSalvage.lastValue(forKey: "timestamp", in: line.truncatedTail) as? String {
            json["timestamp"] = timestamp
        }
        if let requestID = TruncatedJSONLineSalvage.lastValue(forKey: "requestId", in: line.truncatedTail) as? String {
            json["requestId"] = requestID
        }
        if let isSidechain = TruncatedJSONLineSalvage.firstValue(forKey: "isSidechain", in: line.bytes) as? Bool {
            json["isSidechain"] = isSidechain
        }
        return json
    }

    /// The last `usage` object in the tail that actually carries token fields.
    ///
    /// The filter is what separates the record's own accounting from a `"usage"`
    /// that happens to appear inside a transcript's prose.
    nonisolated private static func salvagedUsage(in tail: Data) -> [String: Any]? {
        let tokenKeys = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
        return TruncatedJSONLineSalvage.values(forKey: "usage", in: tail)
            .reversed()
            .lazy
            .compactMap { $0 as? [String: Any] }
            .first { candidate in tokenKeys.contains(where: { candidate[$0] != nil }) }
    }

    nonisolated private static func usageEvent(json: [String: Any], url: URL) -> ClaudeUsageEvent? {
        guard let timestampStr = json["timestamp"] as? String,
              let timestamp = FlexibleISO8601.date(from: timestampStr),
              let message = json["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any] else {
            return nil
        }

        let event = ClaudeUsageEvent(
            timestamp: timestamp,
            model: message["model"] as? String,
            messageID: message["id"] as? String,
            requestID: json["requestId"] as? String,
            input: CostScanValues.int(usage["input_tokens"]),
            output: CostScanValues.int(usage["output_tokens"]),
            cacheCreation: CostScanValues.int(usage["cache_creation_input_tokens"]),
            cacheCreationOneHour: Self.oneHourCacheCreationTokens(in: usage),
            cacheRead: CostScanValues.int(usage["cache_read_input_tokens"]),
            origin: Self.usageOrigin(json: json, message: message, url: url)
        )
        // A saturated token count (issue #541) is corrupt input, not a real
        // figure — CostScanValues.int(_:) only reaches Int.max/Int.min when the
        // source JSON number was out of Int's range. Drop the whole record
        // rather than fold a sentinel into a total the user reads as real; a
        // hostile line costs only its own event, the same as an unparseable
        // timestamp already does.
        return event.hasUsage && !event.isCorrupt ? event : nil
    }

    // MARK: - Budgeted, resumable scan

    /// Walks `roots` newest transcript first, reading only bytes appended since
    /// the last refresh and stopping when `session`'s budget runs out.
    ///
    /// Every file's tally lives on its own cache entry, so a refresh that only
    /// gets through the newest handful still returns the *whole* corpus total —
    /// freshly-read files plus every previously-cached one. The number on screen
    /// improves monotonically as the slices land instead of appearing all at
    /// once after a 70-second freeze.
    ///
    /// Cache-key dedup only catches the *same* file reached twice. A *copy* —
    /// a sync client's conflict file, a restored backup, a project directory
    /// duplicated by hand — is a different path holding the same events, and
    /// `deduplicationKey` returns the same `messageID:requestID` for it in
    /// either directory. So each file's totals are folded in the way Codex
    /// folds a rollout: merged whole when its keys are new, dropped when they
    /// are all already counted, and re-read event by event when they only
    /// partly overlap.
    nonisolated static func scanRoots(
        _ roots: [URL],
        session: CostScanSession
    ) -> ScanWindows<ClaudeSessionTotals> {
        var windows = ScanWindows(
            period: ClaudeSessionTotals(),
            lifetime: ClaudeSessionTotals(),
            cutoff: session.cutoff
        )
        var coverage = CostScanCorpusCoverage()

        for root in roots {
            guard CostScanFileSystem.isLocalDirectory(root) else { continue }

            let listing = CostScanCorpus.listing(in: root, modifiedSince: session.listingCutoff)
            coverage.add(listing)
            session.noteListing(listing)

            for file in listing.files {
                // `projectRoots` can name the same directory twice (an account's
                // configured path is often just `~/.claude`), and the cache is
                // keyed by standardized path — counting a file once per root
                // would double its spend.
                guard coverage.keep(file.cacheKey) else { continue }

                let projectID = CostProjectAttribution.claudeProjectID(
                    forTranscriptURL: file.url,
                    root: root
                )
                guard let totals = Self.totals(for: file, projectID: projectID, session: session) else {
                    continue
                }
                guard windows.fold(period: totals.period, lifetime: totals.lifetime) else {
                    // This file shares only *some* of its events with one
                    // already folded in — a stale copy holding a prefix of the
                    // live transcript. Aggregates cannot be de-overlapped after
                    // the fact, so it goes back through the event-level path.
                    Self.foldByEvent(file, projectID: projectID, session: session, windows: &windows)
                    continue
                }
            }
        }

        // Enumeration always runs to completion even when the read budget is
        // spent, so a partial refresh is still safe to prune against — the
        // budget limits reads, not the walk. Without pruning, deleted
        // transcripts would keep contributing their totals forever. `coverage`
        // withholds the prune when the walk itself came up short.
        session.retain(coverage: coverage, provider: .claude)
        return windows
    }

    /// Re-reads a partly-overlapping transcript from byte zero and folds in only
    /// the events no other file has contributed yet.
    ///
    /// The cache is deliberately left alone. Its record describes this file on
    /// its own, which stays correct; what is not cacheable is the overlap, since
    /// which copy got read first can change between refreshes.
    nonisolated private static func foldByEvent(
        _ file: CostScanFile,
        projectID: String,
        session: CostScanSession,
        windows: inout ScanWindows<ClaudeSessionTotals>
    ) {
        let allowance = session.budget.allowance
        guard allowance > 0 else {
            session.noteDeferred(.claude)
            return
        }

        var request = FileLineReadRequest()
        request.maxBytes = allowance

        var periodKeyed: [String: ClaudeUsageEvent] = [:]
        var lifetimeKeyed: [String: ClaudeUsageEvent] = [:]
        var truncation = CostScanTruncationTally()

        let read = FileLineReader.readLines(in: file.url, request: request) { line, _ in
            let event = Self.usageEvent(from: line, url: file.url)
            truncation.note(line, recovered: event != nil)
            guard let event else { return }

            let key = event.deduplicationKey(projectID: projectID)
            guard !windows.lifetime.eventKeys.contains(key) else { return }
            lifetimeKeyed[key] = event
            if event.timestamp >= session.cutoff, !windows.period.eventKeys.contains(key) {
                periodKeyed[key] = event
            }
        }

        truncation.log(url: file.url)

        guard let read else { return }
        session.budget.consume(read.bytesRead)
        if !read.reachedEndOfFile { session.noteDeferred(.claude) }

        windows.period.merge(Self.tally(
            keyed: periodKeyed,
            projectID: projectID,
            hourlyCutoff: session.hourlyCutoff,
            sessionID: CostSessionAttribution.stableID(from: file.url)
        ))
        windows.lifetime.merge(Self.tally(
            keyed: lifetimeKeyed,
            projectID: projectID,
            hourlyCutoff: session.hourlyCutoff,
            sessionID: CostSessionAttribution.stableID(from: file.url)
        ))
    }

    /// One transcript's contribution: cached, resumed, or skipped.
    ///
    /// - Returns: `nil` when the file has never been read and there was no
    ///   budget left to start it, so it contributes nothing this refresh.
    nonisolated private static func totals(
        for file: CostScanFile,
        projectID: String,
        session: CostScanSession
    ) -> ScanWindows<ClaudeSessionTotals>? {
        let record = CostScanResumption.resumableRecord(
            existing: session.record(for: file.cacheKey, provider: .claude),
            file: file,
            cutoff: session.cutoff,
            hourlyCutoff: session.hourlyCutoff
        )

        // Nothing appended since the last pass. This is the steady state once
        // the corpus is warm, and it is why a refresh costs almost no I/O.
        if let record, record.isComplete, record.stamp.matches(file.stamp) {
            session.noteProcessedFile()
            return Self.windows(
                record.payload,
                cutoff: session.cutoff,
                hourlyCutoff: session.hourlyCutoff
            )
        }

        let allowance = session.budget.allowance
        guard allowance > 0 else {
            session.noteDeferred(.claude)
            return record.map {
                Self.windows($0.payload, cutoff: session.cutoff, hourlyCutoff: session.hourlyCutoff)
            }
        }

        var payload = record?.payload ?? ClaudeFileTotals()
        var request = FileLineReadRequest()
        request.startOffset = record?.offset ?? 0
        request.maxBytes = allowance

        var periodKeyed: [String: ClaudeUsageEvent] = [:]
        var lifetimeKeyed: [String: ClaudeUsageEvent] = [:]

        var truncation = CostScanTruncationTally()

        let read = FileLineReader.readLines(in: file.url, request: request) { line, _ in
            let event = Self.usageEvent(from: line, url: file.url)
            truncation.note(line, recovered: event != nil)
            guard let event else { return }

            let key = event.deduplicationKey(projectID: projectID)
            // First-wins across a resume boundary: an event with this key is
            // already folded into `payload`, and its bytes are behind the
            // committed offset. Within a single pass the last copy still
            // wins, exactly as a cold scan does.
            if !payload.lifetime.eventKeys.contains(key) {
                lifetimeKeyed[key] = event
            }
            if event.timestamp >= session.cutoff, !payload.period.eventKeys.contains(key) {
                periodKeyed[key] = event
            }
        }

        truncation.log(url: file.url)

        guard let read else {
            // Unreadable (permissions, deleted mid-scan). Keep whatever the
            // cache already had rather than dropping the file's history.
            return record.map { Self.windows($0.payload, cutoff: session.cutoff) }
        }
        session.budget.consume(read.bytesRead)

        payload.period.merge(Self.tally(
            keyed: periodKeyed,
            projectID: projectID,
            hourlyCutoff: session.hourlyCutoff,
            sessionID: CostSessionAttribution.stableID(from: file.url)
        ))
        payload.lifetime.merge(Self.tally(
            keyed: lifetimeKeyed,
            projectID: projectID,
            hourlyCutoff: session.hourlyCutoff,
            sessionID: CostSessionAttribution.stableID(from: file.url)
        ))
        // `merge` sums `sessions`, but one transcript is one session however
        // many slices it took to read.
        payload.period.sessions = payload.period.hasUsage ? 1 : 0
        payload.lifetime.sessions = payload.lifetime.hasUsage ? 1 : 0

        // The keys ride inside the two windows, so they persist past EOF rather
        // than being cleared at it. That costs roughly a megabyte on a nine-
        // megabyte artifact for a thousand-transcript corpus, and it buys the
        // cross-file check in `fold` — which needs the keys of files the cache
        // returns without reading, not just of files read this pass.
        if !read.reachedEndOfFile { session.noteDeferred(.claude) }

        session.setRecord(
            CostScanFileRecord(
                offset: read.committedOffset,
                stamp: file.stamp,
                cutoff: session.cutoff,
                hourlyCutoff: session.hourlyCutoff,
                isComplete: read.reachedEndOfFile,
                payload: payload
            ),
            for: file.cacheKey,
            provider: .claude
        )
        session.noteProcessedFile(
            consumed: read.reachedEndOfFile,
            committedOffset: read.committedOffset,
            fileSize: file.size
        )
        return Self.windows(payload, cutoff: session.cutoff, hourlyCutoff: session.hourlyCutoff)
    }

    nonisolated private static func windows(
        _ payload: ClaudeFileTotals,
        cutoff: Date,
        hourlyCutoff: Date = .distantPast
    ) -> ScanWindows<ClaudeSessionTotals> {
        ScanWindows(
            period: payload.period,
            lifetime: payload.lifetime,
            cutoff: cutoff,
            hourlyCutoff: hourlyCutoff
        )
    }

    nonisolated private static func tally(
        keyed: [String: ClaudeUsageEvent],
        projectID: String,
        hourlyCutoff: Date = .distantPast,
        sessionID: String
    ) -> ClaudeSessionTotals {
        var totals = ClaudeSessionTotals()
        totals.eventKeys = Set(keyed.keys)
        let events = keyed.keys.sorted().compactMap { keyed[$0] }
        // Resolving the current calendar is not free, and it cannot change
        // mid-fold.
        let calendar = Calendar.current

        for event in events {
            // Price at the rate in effect when the event was recorded, not
            // today's (issue #339).
            let resolved = Self.resolvePricing(
                for: event.model,
                at: event.timestamp,
                // This one request's prompt. `cacheCreation` includes the 1h writes.
                promptTokens: SafeAccumulate.add(
                    SafeAccumulate.add(event.input, event.cacheRead),
                    event.cacheCreation
                )
            )
            let pricing = resolved.pricing
            totals.pricing.record(resolved)
            let eventCost = TokenCostMath.calculateClaudeCost(
                input: event.input,
                output: event.output,
                cacheCreation: event.cacheCreation,
                cacheCreationOneHour: event.cacheCreationOneHour,
                cacheRead: event.cacheRead,
                pricing: pricing
            )

            // Saturating (issue #541): `event.input` etc. can already sit at
            // `Int.max`/`Int.min` when a hostile record slipped past parsing
            // (belt-and-suspenders alongside the `isCorrupt` guard in
            // `usageEvent`), and a plain `+=` here traps on the very next
            // normal record folded in after it.
            SafeAccumulate.accumulate(&totals.input, event.input)
            SafeAccumulate.accumulate(&totals.output, event.output)
            SafeAccumulate.accumulate(&totals.cacheCreation, event.cacheCreation)
            SafeAccumulate.accumulate(&totals.cacheRead, event.cacheRead)
            SafeAccumulate.accumulate(&totals.estimatedCost, eventCost)
            totals.note(event.timestamp)
            totals.record(
                CostScanEventTotals(
                    input: event.input,
                    output: event.output,
                    cacheCreation: event.cacheCreation,
                    cacheRead: event.cacheRead,
                    estimatedCostUSD: eventCost
                ),
                at: CostScanEventKeys(
                    day: calendar.startOfDay(for: event.timestamp),
                    hour: event.timestamp >= hourlyCutoff
                        ? CostScanHourBucket.start(for: event.timestamp, calendar: calendar)
                        : nil,
                    model: CostScanValues.displayModelName(event.model),
                    origin: event.origin,
                    project: projectID,
                    session: sessionID
                )
            )
        }

        // One transcript with usage counts as one session, matching the old
        // per-file `sessionCount += 1`.
        totals.sessions = totals.hasUsage ? 1 : 0
        return totals
    }

    /// Internal (not private) so the one-hour cache clamp can be unit-tested.
    nonisolated static func oneHourCacheCreationTokens(in usage: [String: Any]) -> Int {
        guard let cacheCreation = usage["cache_creation"] as? [String: Any] else { return 0 }
        let total = CostScanValues.int(usage["cache_creation_input_tokens"])
        let oneHour = CostScanValues.int(cacheCreation["ephemeral_1h_input_tokens"])
        return min(total, max(0, oneHour))
    }

    nonisolated static func pricing(for model: String?, at timestamp: Date = Date()) -> TokenPricing {
        ModelPricing.claude(for: model, at: timestamp)
    }

    nonisolated static func resolvePricing(
        for model: String?,
        at timestamp: Date,
        promptTokens: Int
    ) -> ResolvedPricing {
        ModelPricing.resolveClaude(for: model, at: timestamp, promptTokens: promptTokens)
    }

    nonisolated static func normalizeModel(_ raw: String) -> String {
        ModelPricing.normalizeClaudeModel(raw)
    }

    /// Internal (not private) so the origin classifier can be unit-tested.
    nonisolated static func usageOrigin(
        json: [String: Any],
        message: [String: Any],
        url: URL
    ) -> String {
        if url.path.contains("/subagents/") || (json["isSidechain"] as? Bool == true) {
            return "Agents"
        }

        let toolNames = Self.toolUseNames(in: message)
        if toolNames.contains(where: { $0.localizedCaseInsensitiveContains("skill") }) {
            return "Skills"
        }
        if toolNames.contains(where: { name in
            let lowercased = name.lowercased()
            return lowercased.contains("agent") || lowercased.contains("task")
        }) {
            return "Agents"
        }
        if !toolNames.isEmpty {
            return "Tool use"
        }

        return "Main chat"
    }

    nonisolated private static func toolUseNames(in message: [String: Any]) -> [String] {
        guard let content = message["content"] as? [[String: Any]] else { return [] }
        return content.compactMap { item in
            guard item["type"] as? String == "tool_use" else { return nil }
            return item["name"] as? String
        }
    }
}

nonisolated private struct ClaudeUsageEvent: Sendable {
    let timestamp: Date
    let model: String?
    let messageID: String?
    let requestID: String?
    let input: Int
    let output: Int
    let cacheCreation: Int
    let cacheCreationOneHour: Int
    let cacheRead: Int
    let origin: String

    var hasUsage: Bool {
        input > 0 || output > 0 || cacheCreation > 0 || cacheRead > 0
    }

    /// Any token count sitting exactly on the `Int.max`/`Int.min` saturation
    /// bound came from an out-of-range JSON number (issue #541), not a real
    /// figure — see `SafeAccumulate.isSaturated`.
    var isCorrupt: Bool {
        SafeAccumulate.isSaturated(input)
            || SafeAccumulate.isSaturated(output)
            || SafeAccumulate.isSaturated(cacheCreation)
            || SafeAccumulate.isSaturated(cacheCreationOneHour)
            || SafeAccumulate.isSaturated(cacheRead)
    }

    func deduplicationKey(projectID: String) -> String {
        if let messageID, let requestID {
            return "\(messageID):\(requestID)"
        }

        let modelKey = model.map { Self.keyComponent($0) } ?? "nil"
        return [
            "synthetic",
            String(timestamp.timeIntervalSinceReferenceDate.bitPattern),
            modelKey,
            String(input),
            String(output),
            String(cacheCreation),
            String(cacheCreationOneHour),
            String(cacheRead),
            Self.keyComponent(origin),
            Self.keyComponent(projectID)
        ].joined(separator: ":")
    }

    private static func keyComponent(_ value: String) -> String {
        "\(value.utf8.count):\(value)"
    }
}
