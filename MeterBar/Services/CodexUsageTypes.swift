import Foundation
import MeterBarShared
import os

/// Attribution carried forward while streaming a single rollout file. Codex
/// `token_count` events name neither the model nor the front end: the model is
/// declared once per turn in `turn_context`, the front end once per session in
/// `session_meta`. Reset per file so one rollout never labels another's spend.
/// `Codable` because `CodexFileTotals` persists it: a slice that resumes past a
/// rollout's opening `session_meta`/`turn_context` would attribute every
/// remaining event to "unknown" without the labels the previous slice read.
nonisolated struct CodexRolloutContext: Sendable, Codable {
    var turnModel: String?
    var sessionModel: String?
    var originator: String?
    /// Real, unencoded working directory from `session_meta.payload.cwd`
    /// (issue #270) — the non-prompt-content field project attribution is
    /// derived from. `nil` until (or unless) a `session_meta` event supplies it.
    var cwd: String?
    /// Session counters observed before the current byte offset. Kept per
    /// conversation because one rollout can interleave telemetry streams, and
    /// persisted because resuming with an empty baseline would bill the full
    /// session total again as if it were newly appended usage.
    var cumulativeUsageBySession: [String: CodexTokenCounters] = [:]
}

/// The four cumulative counters Codex reports in `total_token_usage`.
nonisolated struct CodexTokenCounters: Sendable, Codable {
    var input = 0
    var cached = 0
    var output = 0
    var reasoning = 0

    init() {}

    init(_ usage: [String: Any]) {
        input = max(0, CostScanValues.int(usage["input_tokens"]))
        cached = max(0, CostScanValues.int(usage["cached_input_tokens"]))
        output = max(0, CostScanValues.int(usage["output_tokens"]))
        reasoning = max(0, CostScanValues.int(usage["reasoning_output_tokens"]))
    }

    func delta(since previous: CodexTokenCounters) -> [String: Any] {
        [
            "input_tokens": Self.nonnegativeDifference(input, previous.input),
            "cached_input_tokens": Self.nonnegativeDifference(cached, previous.cached),
            "output_tokens": Self.nonnegativeDifference(output, previous.output),
            "reasoning_output_tokens": Self.nonnegativeDifference(reasoning, previous.reasoning)
        ]
    }

    func adding(_ other: CodexTokenCounters) -> CodexTokenCounters {
        // Saturating (issue #541): these counters are clamped to be
        // non-negative at construction but not capped at `Int.max`, and the
        // result is persisted in `cumulativeUsageBySession` — a plain `+`
        // would trap here once, then trap again on every later refresh that
        // reads the poisoned cache back.
        CodexTokenCounters(
            input: SafeAccumulate.add(input, other.input),
            cached: SafeAccumulate.add(cached, other.cached),
            output: SafeAccumulate.add(output, other.output),
            reasoning: SafeAccumulate.add(reasoning, other.reasoning)
        )
    }

    private init(input: Int, cached: Int, output: Int, reasoning: Int) {
        self.input = input
        self.cached = cached
        self.output = output
        self.reasoning = reasoning
    }

    private static func nonnegativeDifference(_ current: Int, _ previous: Int) -> Int {
        SafeAccumulate.clampedNonNegativeDifference(current, previous)
    }
}

/// A `token_count` event parked because its rollout has not named a model yet.
///
/// Its usage is normalized to a per-event delta before parking; delaying
/// cumulative subtraction until model attribution is known would reorder the
/// counter stream. Deliberately not `Sendable`: it carries a raw `[String: Any]`
/// payload and never outlives the single-threaded parse of the file that made it.
nonisolated struct CodexDeferredUsage {
    let usage: [String: Any]
    let timestamp: Date
    let sessionID: String
    let originName: String
    let projectID: String
}

/// Bundles the three "who/what/where" labels a single usage event needs so
/// `makeUsageEvent` can stay under SwiftLint's `function_parameter_count` limit
/// (issue #270 added `projectID` as the third label alongside the pre-existing
/// model/origin pair).
nonisolated struct CodexUsageAttribution: Sendable {
    let modelName: String?
    let originName: String?
    let projectID: String
}

/// One usage event, extracted from a rollout line or a SQLite log row and ready
/// to fold into a `CostScanWindowContext`.
///
/// This is the boundary between the parallel half of the scan and the serial
/// half: rollouts are parsed into these on worker threads, then applied to the
/// shared windows one at a time, in file order. It holds only value types so it
/// can cross that boundary — the raw `[String: Any]` payload it came from stays
/// behind on the worker.
nonisolated struct CodexUsageEvent: Sendable {
    let timestamp: Date
    let sessionID: String
    let input: Int
    let cached: Int
    let output: Int
    let reasoning: Int
    let attribution: CodexUsageAttribution
}

/// How many `.zst` rollouts Codex's compression job left inside the visible
/// window with no readable copy anywhere in the corpus (issue #570), and the
/// most recent one — enough to say something concrete in a log line without
/// naming a path.
nonisolated struct CodexCompressedRolloutGap: Sendable, Equatable {
    static let empty = CodexCompressedRolloutGap(count: 0, latestModified: nil)

    let count: Int
    let latestModified: Date?

    // Equivalent to `count == 0` given how every path below constructs this
    // type — `latestModified` is set exactly when `count` is incremented —
    // and phrased this way instead of comparing `count` to zero directly to
    // stay clear of SwiftLint's `empty_count` rule.
    var isEmpty: Bool { latestModified == nil }

    /// Combines gaps found across the several rollout directories, or
    /// several slices of the same budgeted refresh.
    func merged(with other: CodexCompressedRolloutGap) -> CodexCompressedRolloutGap {
        CodexCompressedRolloutGap(
            count: count + other.count,
            latestModified: [latestModified, other.latestModified].compactMap { $0 }.max()
        )
    }

    /// Emits at most one line, only when the gap is non-empty — the same
    /// silent-unless-affected shape as `CostScanTruncationTally.log(url:)`.
    /// Never logs a path: the count and the most recent date are enough to
    /// diagnose this from the log alone.
    func log() {
        guard !isEmpty else { return }
        AppLog.cost.warning(
            """
            Codex compression left \(count, privacy: .public) \".zst\" rollout(s) inside the cost \
            window with no readable copy; MeterBar reads \".jsonl\" only, so totals for those days \
            are short. Most recent: \(latestModified?.description ?? "unknown", privacy: .public)
            """
        )
    }
}
