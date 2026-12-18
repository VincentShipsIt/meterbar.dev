import Foundation
import MeterBarShared

/// One Muse Code log file's tally.
nonisolated struct MuseFileTotals: CostScanEventPayload {
    var period: CostScanWindowContext
    var lifetime: CostScanWindowContext
    /// The model an approval-review file names in a status event. Its calls
    /// carry no model of their own, so it has to outlive a resumed read.
    var reviewModel: String?
    /// Microseconds from an approval-review file's placeholder clock to real
    /// time. Read from the opening record, so it has to outlive it too.
    var reviewClockOffset: Int?

    init(cutoff: Date) {
        period = CostScanWindowContext(earliestDate: Date(), latestDate: cutoff)
        lifetime = CostScanWindowContext(earliestDate: Date(), latestDate: .distantPast)
    }
}

/// Reads Muse Code session logs into cost totals.
///
/// A session directory, `sessions/YYYY/MM/DD/<session>/`, holds three kinds of
/// file: `session.jsonl`, `subagent/<id>/session.jsonl` and
/// `approval-review/<id>.jsonl`. Every model call is one `model_completed`
/// event in exactly one of them, so that is the only event counted.
///
/// `goal_usage_attribution`, `runtime_observed`, `workflow_child_lifecycle` and
/// `automated_review_completed` add up calls logged elsewhere; counting them
/// would double the spend. One known gap: when an automated review is retried,
/// its file can hold only one attempt, and the other exists only in the
/// roll-up. That small undercount is accepted over the risk of counting twice.
///
/// Approval-review files do not log real times: each one starts `recorded_at`
/// at the same placeholder instant and adds a microsecond per record. Their real
/// start is the UUIDv7 `causation_id` of the opening record.
///
/// The logs also hold prompts, tool calls and paths. `Row` lists the only keys
/// that are decoded, and usage is filed under the unknown project.
enum MuseCostScanner {
    nonisolated private static let completedMarker = Data("\"model_completed\"".utf8)
    nonisolated private static let causationMarker = Data("\"causation_id\"".utf8)
    nonisolated private static let facetsMarker = Data("\"facets\"".utf8)
    nonisolated private static let reviewDirectoryName = "approval-review"
    nonisolated private static let subagentDirectoryName = "subagent"

    nonisolated static func sessionRoots(home: URL) -> [URL] {
        [home.appendingPathComponent(".local/share/muse/sessions", isDirectory: true)]
    }

    nonisolated static func scanRoots(
        _ roots: [URL],
        session: CostScanSession
    ) -> ScanWindows<CostScanWindowContext> {
        let listings = roots.compactMap { root -> CostScanCorpusListing? in
            if CostScanFileSystem.isLocalDirectory(root) {
                return CostScanCorpus.listing(in: root, modifiedSince: session.listingCutoff)
            }
            guard CostScanFileSystem.isUncheckable(root) else { return nil }
            return CostScanCorpusListing(files: [], unreadableKeys: [], isComplete: false)
        }
        return CostScanEventReader<MuseFileTotals>(
            cache: .muse,
            originName: "Muse Code",
            parse: { line, file, payload in usageEvent(from: line, file: file, payload: &payload) }
        ).scan(listings, session: session)
    }

    nonisolated static func makeCost(
        from context: CostScanWindowContext
    ) -> (TokenCost, [DailyTokenUsage], [HourlyTokenUsage])? {
        context.pricedPerEventCost(provider: .museCode)
    }

    /// The top-level session a file belongs to, so subagents and reviews count
    /// as part of it, not as sessions of their own.
    nonisolated private static func sessionID(of file: URL) -> String {
        let directory = file.deletingLastPathComponent()
        if directory.lastPathComponent == reviewDirectoryName {
            return directory.deletingLastPathComponent().lastPathComponent
        }
        let parent = directory.deletingLastPathComponent()
        if parent.lastPathComponent == subagentDirectoryName {
            return parent.deletingLastPathComponent().lastPathComponent
        }
        return directory.lastPathComponent
    }

    /// The time part of a review record that names what caused it.
    nonisolated private struct CausedRow: Decodable {
        let recordedAt: Int
        let causationID: String

        enum CodingKeys: String, CodingKey {
            case recordedAt = "recorded_at"
            case causationID = "causation_id"
        }

        /// `nil` unless the cause is a UUIDv7, the version that starts with a
        /// 48-bit millisecond timestamp.
        var clockOffset: Int? {
            guard let id = UUID(uuidString: causationID)?.uuid, id.6 >> 4 == 7 else { return nil }
            let milliseconds = [id.0, id.1, id.2, id.3, id.4, id.5].reduce(0) { $0 << 8 | Int($1) }
            return SafeAccumulate.add(milliseconds * 1_000, 0 &- recordedAt)
        }
    }

    nonisolated private struct Row: Decodable {
        struct Payload: Decodable { let event: Event }
        struct Event: Decodable {
            let kind: String
            let model: String?
            let usage: Usage?
            let details: Details?
        }
        struct Usage: Decodable {
            let input: Int?
            let output: Int?
            let cacheRead: Int?
            let cacheWrite: Int?

            enum CodingKeys: String, CodingKey {
                case input = "input_tokens"
                case output = "output_tokens"
                case cacheRead = "cache_read_tokens"
                case cacheWrite = "cache_write_tokens"
            }
        }
        struct Details: Decodable { let facets: [Facet]? }
        /// Facets vary in shape. Only a detail that names a model is kept.
        struct Facet: Decodable {
            struct Detail: Decodable { let model: String? }
            enum CodingKeys: String, CodingKey { case detail }
            let model: String?

            init(from decoder: Decoder) throws {
                let container = try? decoder.container(keyedBy: CodingKeys.self)
                model = (try? container?.decode(Detail.self, forKey: .detail))?.model
            }
        }

        /// Microseconds since 1970.
        let recordedAt: Int
        let payload: Payload

        enum CodingKeys: String, CodingKey {
            case payload
            case recordedAt = "recorded_at"
        }
    }

    nonisolated private static func usageEvent(
        from line: Data,
        file: CostScanFile,
        payload: inout MuseFileTotals
    ) -> CostScanUsageEvent? {
        let isReview = file.url.deletingLastPathComponent().lastPathComponent == reviewDirectoryName
        // swiftlint:disable contains_over_range_nil_comparison
        if isReview, payload.reviewClockOffset == nil, line.range(of: causationMarker) != nil {
            payload.reviewClockOffset = (try? JSONDecoder().decode(CausedRow.self, from: line))?.clockOffset
        }
        let namesReviewModel = isReview && line.range(of: facetsMarker) != nil
        guard namesReviewModel || line.range(of: completedMarker) != nil,
              let row = try? JSONDecoder().decode(Row.self, from: line) else { return nil }
        // swiftlint:enable contains_over_range_nil_comparison
        let event = row.payload.event

        if namesReviewModel, event.kind == "status",
           let model = event.details?.facets?.lazy.compactMap(\.model).first {
            payload.reviewModel = model
        }
        guard event.kind == "model_completed", let usage = event.usage,
              let counts = CostScanUsageEvent.validated([
                  usage.input, usage.output, usage.cacheRead, usage.cacheWrite
              ]) else { return nil }

        var recordedAt = row.recordedAt
        if isReview {
            let offset = payload.reviewClockOffset
                ?? SafeAccumulate.add(CostScanValues.int(file.stamp.modified * 1_000_000), 0 &- recordedAt)
            payload.reviewClockOffset = offset
            recordedAt = SafeAccumulate.add(recordedAt, offset)
        }
        let timestamp = Date(timeIntervalSince1970: Double(recordedAt) / 1_000_000)
        let model = event.model ?? payload.reviewModel
        let cached = SafeAccumulate.add(counts[2], counts[3])
        return CostScanUsageEvent(
            timestamp: timestamp,
            sessionID: sessionID(of: file.url),
            model: model,
            // `input_tokens` includes the cached part.
            input: SafeAccumulate.clampedNonNegativeDifference(counts[0], cached),
            // Reasoning is already inside `output_tokens`.
            output: counts[1],
            cacheCreation: counts[3],
            cacheRead: counts[2],
            pricing: ModelPricing.resolveMuse(for: model, at: timestamp),
            // The whole microsecond, so two calls in one instant stay apart.
            identity: [recordedAt] + counts
        )
    }
}
