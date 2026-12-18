import Foundation
import MeterBarShared

/// One Antigravity transcript's tally.
nonisolated struct AntigravityFileTotals: CostScanEventPayload {
    var period: CostScanWindowContext
    var lifetime: CostScanWindowContext

    init(cutoff: Date) {
        period = CostScanWindowContext(earliestDate: Date(), latestDate: cutoff)
        lifetime = CostScanWindowContext(earliestDate: Date(), latestDate: .distantPast)
    }
}

/// Reads Antigravity conversation logs into cost totals.
///
/// Each conversation writes
/// `<root>/brain/<conversation id>/.system_generated/logs/transcript.jsonl`.
/// `transcript_full.jsonl` beside it repeats the same token series, so it is
/// never opened. The logs name no project, so usage lands in the unknown one.
///
/// Transcripts also hold prompts, thinking and tool calls. `Row` lists the only
/// keys that are decoded.
enum AntigravityCostScanner {
    nonisolated static let transcriptFileName = "transcript.jsonl"

    nonisolated private static let tokenMarker = Data("\"input_tokens\"".utf8)

    /// The per-conversation log directories, and whether every place they could
    /// be was readable. An unreadable one must not prune its cached totals.
    nonisolated struct LogRoots {
        var directories: [URL] = []
        var isComplete = true
    }

    /// Finds log directories under the desktop app, the CLI, and Antigravity
    /// hosted by T3 Code, which keeps one home per provider instance.
    ///
    /// Resolved here, not by a recursive walk: the logs sit in a hidden
    /// directory, which the shared corpus walk skips by design, next to
    /// conversation artifacts that can be large.
    nonisolated static func logRoots(home: URL) -> LogRoots {
        var roots = LogRoots()
        let gemini = home.appendingPathComponent(".gemini", isDirectory: true)
        var homes = ["antigravity", "antigravity-cli"].map {
            gemini.appendingPathComponent($0, isDirectory: true)
        }
        let hosted = home.appendingPathComponent(".t3/userdata/providers/antigravity", isDirectory: true)
        homes += subdirectories(of: hosted, roots: &roots).map {
            $0.appendingPathComponent("antigravity-acp", isDirectory: true)
        }
        for home in homes {
            let brain = home.appendingPathComponent("brain", isDirectory: true)
            for conversation in subdirectories(of: brain, roots: &roots) {
                let logs = conversation.appendingPathComponent(".system_generated/logs", isDirectory: true)
                if CostScanFileSystem.isLocalDirectory(logs) {
                    roots.directories.append(logs)
                } else if CostScanFileSystem.isUncheckable(logs) {
                    roots.isComplete = false
                }
            }
        }
        return roots
    }

    /// A missing directory is simply not installed. One that cannot be checked
    /// or listed marks the result incomplete.
    nonisolated private static func subdirectories(of directory: URL, roots: inout LogRoots) -> [URL] {
        guard CostScanFileSystem.isLocalDirectory(directory) else {
            if CostScanFileSystem.isUncheckable(directory) { roots.isComplete = false }
            return []
        }
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            roots.isComplete = false
            return []
        }
        return children.sorted { $0.path < $1.path }
    }

    nonisolated static func scan(
        _ roots: LogRoots,
        session: CostScanSession
    ) -> ScanWindows<CostScanWindowContext> {
        let listings = roots.directories.map {
            CostScanCorpus.listing(in: $0, modifiedSince: session.listingCutoff, fileNames: [transcriptFileName])
        }
        // One corpus, newest first across every conversation, so a budgeted
        // refresh spends its reads on the most recent days.
        let combined = CostScanCorpusListing(
            files: listings.flatMap(\.files).sorted {
                $0.modified == $1.modified ? $0.cacheKey < $1.cacheKey : $0.modified > $1.modified
            },
            unreadableKeys: listings.reduce(into: []) { $0.formUnion($1.unreadableKeys) },
            isComplete: roots.isComplete && listings.allSatisfy(\.isComplete)
        )
        return CostScanEventReader<AntigravityFileTotals>(
            cache: .antigravity,
            originName: "Antigravity",
            parse: { line, file, _ in usageEvent(from: line, conversationID: conversationID(of: file.url)) }
        ).scan([combined], session: session)
    }

    nonisolated static func makeCost(
        from context: CostScanWindowContext
    ) -> (TokenCost, [DailyTokenUsage], [HourlyTokenUsage])? {
        context.pricedPerEventCost(provider: .antigravity)
    }

    nonisolated private static func conversationID(of transcript: URL) -> String {
        transcript
            .deletingLastPathComponent() // logs
            .deletingLastPathComponent() // .system_generated
            .deletingLastPathComponent() // conversation
            .lastPathComponent
    }

    nonisolated private struct Row: Decodable {
        let type: String
        let status: String
        let stepIndex: Int?
        let createdAt: String
        let model: String?
        let inputTokens: Int?
        let cacheReadTokens: Int?
        let outputTokens: Int?

        enum CodingKeys: String, CodingKey {
            case type, status, model
            case stepIndex = "step_index"
            case createdAt = "created_at"
            case inputTokens = "input_tokens"
            case cacheReadTokens = "cache_read_tokens"
            case outputTokens = "output_tokens"
        }
    }

    /// `PLANNER_RESPONSE` is a model turn. `CHECKPOINT` is the separate call
    /// that compacts a long conversation; it names no model, so its tokens stay
    /// unpriced. Counts are per step, not running totals.
    nonisolated private static let modelCallTypes: Set<String> = ["PLANNER_RESPONSE", "CHECKPOINT"]

    /// Finished states. A cancelled or failed step still reports the tokens it
    /// used; a step still running would be counted again when it finishes.
    nonisolated private static let finishedStatuses: Set<String> = ["DONE", "CANCELED", "ERROR"]

    nonisolated private static func usageEvent(from line: Data, conversationID: String) -> CostScanUsageEvent? {
        // swiftlint:disable:next contains_over_range_nil_comparison
        guard line.range(of: tokenMarker) != nil,
              let row = try? JSONDecoder().decode(Row.self, from: line),
              modelCallTypes.contains(row.type),
              finishedStatuses.contains(row.status),
              let timestamp = FlexibleISO8601.date(from: row.createdAt),
              let counts = CostScanUsageEvent.validated([row.inputTokens, row.cacheReadTokens, row.outputTokens])
        else { return nil }
        return CostScanUsageEvent(
            timestamp: timestamp,
            sessionID: conversationID,
            model: row.model,
            // `input_tokens` already excludes `cache_read_tokens`.
            input: counts[0],
            // Whether this includes thinking is not documented. Thinking has no
            // count of its own in the log, so nothing is added for it.
            output: counts[2],
            // The log has no cache-write count.
            cacheCreation: 0,
            cacheRead: counts[1],
            pricing: ModelPricing.resolveAntigravity(
                for: row.model,
                at: timestamp,
                promptTokens: SafeAccumulate.add(counts[0], counts[1])
            ),
            identity: [row.stepIndex ?? -1] + counts
        )
    }
}
