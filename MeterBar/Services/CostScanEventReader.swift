import Foundation
import MeterBarShared

/// One model call, already in MeterBar's terms: `input` excludes cached tokens.
nonisolated struct CostScanUsageEvent {
    let timestamp: Date
    let sessionID: String
    /// `nil` when the log names no model. The tokens still count, unpriced.
    let model: String?
    let input: Int
    let output: Int
    let cacheCreation: Int
    let cacheRead: Int
    /// `nil` when no verified price exists for the model. Never a guess.
    let pricing: ResolvedPricing?
    /// What makes this call distinct inside its session and instant. Two copies
    /// of one record must produce equal values.
    let identity: [Int]

    var estimatedCostUSD: Double {
        guard let pricing else { return 0 }
        return TokenCostMath.calculateCost(
            input: input,
            output: output,
            cacheCreation: cacheCreation,
            cacheRead: cacheRead,
            pricing: pricing.pricing
        )
    }

    /// Token counts from the log, or `nil` when any is negative or too large to
    /// be real. A damaged record is dropped whole, never half counted.
    static func validated(_ counts: [Int?]) -> [Int]? {
        let values = counts.map { $0 ?? 0 }
        guard values.contains(where: { $0 > 0 }),
              values.allSatisfy({ $0 >= 0 && !SafeAccumulate.isSaturated($0) }) else { return nil }
        return values
    }
}

/// A per-file tally an event reader can create empty and resume.
nonisolated protocol CostScanEventPayload: CostScanWindowPeriodRebasable {
    init(cutoff: Date)
}

/// The budgeted, resumable file loop for logs where each line is at most one
/// independent model call. The provider supplies only the line parser.
nonisolated struct CostScanEventReader<Payload: CostScanEventPayload> {
    let cache: CostScanCacheKey<Payload>
    /// The origin row these calls are filed under.
    let originName: String
    /// Returns the call a line records, or `nil` for every other line. The
    /// payload is `inout` for logs that state the model on an earlier line; it
    /// is cached with the file, so that state survives a resumed read.
    let parse: (_ line: Data, _ file: CostScanFile, _ payload: inout Payload) -> CostScanUsageEvent?

    /// Reads every listed file into one pair of windows.
    ///
    /// Cache records are pruned only when every listing is complete.
    func scan(
        _ listings: [CostScanCorpusListing],
        session: CostScanSession
    ) -> ScanWindows<CostScanWindowContext> {
        var windows = CostScanWindowContext.scanWindows(cutoff: session.cutoff, hourlyCutoff: session.hourlyCutoff)
        var coverage = CostScanCorpusCoverage()
        for listing in listings {
            coverage.add(listing)
            session.noteListing(listing)
            for file in listing.files {
                guard coverage.keep(file.cacheKey) else { continue }
                guard let totals = totals(for: file, session: session) else { continue }
                // A copied log shares event keys with the original, so the two
                // tallies cannot be added. Re-read it and let the keys decide.
                guard windows.fold(period: totals.period, lifetime: totals.lifetime) else {
                    foldByEvent(file, session: session, windows: &windows)
                    continue
                }
            }
        }
        session.retain(coverage: coverage, provider: cache)
        return windows
    }

    private func foldByEvent(
        _ file: CostScanFile,
        session: CostScanSession,
        windows: inout ScanWindows<CostScanWindowContext>
    ) {
        let allowance = session.budget.allowance
        guard allowance > 0 else {
            session.noteDeferred(cache.provider)
            return
        }
        var payload = Payload(cutoff: session.cutoff)
        guard let read = read(file, from: 0, allowance: allowance, payload: &payload, windows: &windows) else { return }
        session.budget.consume(read.bytesRead)
        if !read.reachedEndOfFile { session.noteDeferred(cache.provider) }
    }

    /// One file's own tally: cached, resumed, or `nil` when it has never been
    /// read and no budget is left to start it.
    private func totals(for file: CostScanFile, session: CostScanSession) -> Payload? {
        let record = CostScanResumption.resumableRecord(
            existing: session.record(for: file.cacheKey, provider: cache),
            file: file,
            cutoff: session.cutoff,
            hourlyCutoff: session.hourlyCutoff
        )
        if let record, record.isComplete, record.stamp.matches(file.stamp) {
            session.noteProcessedFile()
            return record.payload
        }

        let allowance = session.budget.allowance
        guard allowance > 0 else {
            session.noteDeferred(cache.provider)
            return record?.payload
        }

        var payload = record?.payload ?? Payload(cutoff: session.cutoff)
        var windows = ScanWindows(
            period: payload.period,
            lifetime: payload.lifetime,
            cutoff: session.cutoff,
            hourlyCutoff: session.hourlyCutoff
        )
        guard let read = read(
            file,
            from: record?.offset ?? 0,
            allowance: allowance,
            payload: &payload,
            windows: &windows
        ) else { return record?.payload }
        session.budget.consume(read.bytesRead)
        if !read.reachedEndOfFile { session.noteDeferred(cache.provider) }

        payload.period = windows.period
        payload.lifetime = windows.lifetime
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
            provider: cache
        )
        session.noteProcessedFile(
            consumed: read.reachedEndOfFile,
            committedOffset: read.committedOffset,
            fileSize: file.size
        )
        return payload
    }

    private func read(
        _ file: CostScanFile,
        from offset: UInt64,
        allowance: Int,
        payload: inout Payload,
        windows: inout ScanWindows<CostScanWindowContext>
    ) -> FileLineReadResult? {
        let calendar = Calendar.current
        var truncation = CostScanTruncationTally()
        var request = FileLineReadRequest()
        request.startOffset = offset
        request.maxBytes = allowance
        let result = FileLineReader.readLines(in: file.url, request: request) { line, _ in
            let event = parse(line.bytes, file, &payload)
            truncation.note(line, recovered: event != nil)
            guard let event else { return }
            apply(event, windows: &windows, calendar: calendar)
        }
        truncation.log(url: file.url)
        return result
    }

    private func apply(
        _ event: CostScanUsageEvent,
        windows: inout ScanWindows<CostScanWindowContext>,
        calendar: Calendar
    ) {
        guard let key = CostScanValues.deduplicationKey(
            timestamp: event.timestamp,
            sessionID: event.sessionID,
            counts: event.identity
        ) else { return }
        let keys = CostScanEventKeys(
            day: calendar.startOfDay(for: event.timestamp),
            hour: event.timestamp >= windows.hourlyCutoff
                ? CostScanHourBucket.start(for: event.timestamp, calendar: calendar)
                : nil,
            model: CostScanValues.displayModelName(event.model),
            origin: CostScanValues.displayOriginName(originName),
            project: CostProjectAttribution.unknownProjectID,
            session: CostSessionAttribution.sanitize(event.sessionID)
        )
        let totals = CostScanEventTotals(
            input: event.input,
            output: event.output,
            cacheCreation: event.cacheCreation,
            cacheRead: event.cacheRead,
            estimatedCostUSD: event.estimatedCostUSD
        )
        windows.update(at: event.timestamp) { context in
            guard context.eventKeys.insert(key).inserted else { return }
            context.sessionIDs.insert(event.sessionID)
            if let pricing = event.pricing { context.pricing.record(pricing) }
            context.totals.add(totals)
            context.record(totals, at: keys)
            context.earliestDate = min(context.earliestDate, event.timestamp)
            context.latestDate = max(context.latestDate, event.timestamp)
        }
    }
}

nonisolated extension CostScanWindowContext {
    /// The published cost row with its daily and hourly rows, for a provider
    /// whose events were already priced one by one.
    ///
    /// The aggregator gets a zero rate card on purpose. It only prices rows that
    /// total $0, and here those are rows with no verified price: they must stay
    /// at $0, not pick up another model's rate.
    func pricedPerEventCost(provider: ServiceType) -> (TokenCost, [DailyTokenUsage], [HourlyTokenUsage])? {
        guard totals.input > 0 || totals.output > 0 || totals.cacheRead > 0 || totals.cacheCreation > 0 else {
            return nil
        }
        let pricing = TokenPricing(input: 0, output: 0, cacheCreation: 0, cacheRead: 0)
        return (TokenCost(
            provider: provider,
            inputTokens: totals.input,
            outputTokens: totals.output,
            cacheCreationTokens: totals.cacheCreation,
            cacheReadTokens: totals.cacheRead,
            estimatedCostUSD: totals.estimatedCostUSD,
            sessionCount: sessionIDs.count,
            periodStart: earliestDate,
            periodEnd: latestDate,
            modelBreakdowns: TokenUsageAggregator.makeBreakdowns(
                from: modelTotals,
                provider: provider,
                pricing: pricing
            ),
            originBreakdowns: TokenUsageAggregator.makeBreakdowns(
                from: originTotals,
                provider: provider,
                pricing: pricing
            ),
            projectBreakdowns: TokenUsageAggregator.makeProjectBreakdowns(
                from: projectTotals,
                modelsByProject: projectModelTotals,
                sessionsByProject: projectSessions,
                sessionModelsByProject: projectSessionModels,
                provider: provider,
                pricing: pricing
            ),
            sessionBreakdowns: TokenUsageAggregator.makeSessionBreakdowns(
                from: TokenUsageAggregator.flattenSessions(projectSessions),
                modelsBySession: TokenUsageAggregator.flattenSessionModels(projectSessionModels),
                provider: provider,
                pricing: pricing
            )
        ), TokenUsageAggregator.makeDailyUsage(
            from: dailyTotals,
            provider: provider,
            pricing: pricing,
            modelsByDay: dailyModelTotals,
            projectsByDay: dailyProjectTotals,
            projectModelsByDay: dailyProjectModelTotals,
            projectSessionsByDay: dailyProjectSessions,
            projectSessionModelsByDay: dailyProjectSessionModels
        ), TokenUsageAggregator.makeHourlyUsage(
            from: hourlyTotals,
            provider: provider,
            pricing: pricing
        ))
    }
}
