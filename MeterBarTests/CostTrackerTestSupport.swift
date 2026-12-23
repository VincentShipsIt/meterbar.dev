import XCTest
@testable import MeterBar
import MeterBarShared

/// Fixtures shared by the `CostTracker` test classes.
class CostTrackerTestCase: XCTestCase {
    func writeSessionFile(lines: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CostTrackerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("session.jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return url
    }

    func eventLine(
        timestamp: String,
        messageID: String? = "msg_1",
        requestID: String? = "req_1",
        model: String = "claude-sonnet-4-5",
        input: Int = 100,
        output: Int = 50
    ) -> String {
        let idPart = messageID.map { "\"id\": \"\($0)\"," } ?? ""
        let requestPart = requestID.map { "\"requestId\": \"\($0)\"," } ?? ""
        return """
        {"timestamp": "\(timestamp)", \(requestPart) "message": {\(idPart) "model": "\(model)", \
        "usage": {"input_tokens": \(input), "output_tokens": \(output), \
        "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}}}
        """
    }

    /// Writes a `.jsonl` into an `archived_sessions` directory and returns that
    /// directory (the argument `CostScanFixtureScan.codexRollouts` expects).
    func writeCodexArchive(lines: [String]) throws -> URL {
        let root = try makeCodexHome()
        let dir = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("rollout.jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return dir
    }

    /// Temp stand-in for `~/.codex`, cleaned up after the test.
    func makeCodexHome() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexHome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// Writes a rollout at an arbitrary path under a Codex home, creating the
    /// intermediate `sessions/YYYY/MM/DD` folders Codex nests live rollouts in.
    ///
    /// The trailing newline is not decoration: the budgeted scan withholds an
    /// unterminated last line, so a fixture without one loses its final event.
    @discardableResult
    func writeCodexRollout(
        in root: URL,
        path: String,
        modifiedAgo: TimeInterval? = nil,
        lines: [String]
    ) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        if let modifiedAgo {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-modifiedAgo)],
                ofItemAtPath: url.path
            )
        }
        return url
    }

    /// Real rollouts open with a `session_meta` event; the model field there is
    /// always null in practice, but the originator identifies the front end.
    func codexSessionMetaLine(timestamp: String, originator: String = "Codex Desktop") -> String {
        """
        {"timestamp": "\(timestamp)", "type": "session_meta", "payload": \
        {"id": "conv-1", "originator": "\(originator)", "cli_version": "0.0.0"}}
        """
    }

    /// The only place a real rollout records which model is answering.
    func codexTurnContextLine(timestamp: String, model: String) -> String {
        """
        {"timestamp": "\(timestamp)", "type": "turn_context", "payload": \
        {"model": "\(model)", "effort": "high", "summary": "auto"}}
        """
    }

    /// A realistic `token_count` event: no model anywhere on the event itself.
    func codexUsageLine(
        timestamp: String,
        conversationID: String = "conv-1",
        input: Int = 1_000,
        output: Int = 500,
        cached: Int = 200,
        reasoning: Int = 50
    ) -> String {
        """
        {"timestamp": "\(timestamp)", "type": "event_msg", "payload": {"type": "token_count", \
        "rate_limits": {"conversation_id": "\(conversationID)"}, \
        "info": {"last_token_usage": \
        {"input_tokens": \(input), "output_tokens": \(output), \
        "cached_input_tokens": \(cached), "reasoning_output_tokens": \(reasoning)}}}}
        """
    }

    func codexTokenLine(
        timestamp: String,
        conversationID: String = "conv-1",
        model: String = "gpt-5.5",
        input: Int = 1_000,
        output: Int = 500,
        cached: Int = 200,
        reasoning: Int = 50
    ) -> String {
        """
        {"timestamp": "\(timestamp)", "payload": {"type": "token_count", \
        "rate_limits": {"conversation_id": "\(conversationID)"}, \
        "info": {"model": "\(model)", "last_token_usage": \
        {"input_tokens": \(input), "output_tokens": \(output), \
        "cached_input_tokens": \(cached), "reasoning_output_tokens": \(reasoning)}}}}
        """
    }

    func codexUsageSelectionLine(
        timestamp: String,
        conversationID: String = "conv-1",
        model: String? = "gpt-5.5",
        lastInput: Int? = nil,
        totalInput: Int? = nil
    ) -> String {
        var info: [String] = []
        if let model {
            info.append("\"model\": \"\(model)\"")
        }
        if let lastInput {
            info.append("\"last_token_usage\": {\"input_tokens\": \(lastInput), \"output_tokens\": 0}")
        }
        if let totalInput {
            info.append("\"total_token_usage\": {\"input_tokens\": \(totalInput), \"output_tokens\": 0}")
        }
        return """
        {"timestamp": "\(timestamp)", "type": "event_msg", "payload": {"type": "token_count", \
        "rate_limits": {"conversation_id": "\(conversationID)"}, "info": {\(info.joined(separator: ", "))}}}
        """
    }

    func makeContext(cutoff: Date) -> CostScanWindowContext {
        CostScanWindowContext(earliestDate: Date(), latestDate: cutoff)
    }

    /// Names a rollout the way Codex does: the session UUID trails an ISO
    /// timestamp, and the archived copy keeps the whole name.
    func codexRolloutName(sessionID: UUID, stamp: String = "2026-06-15T09-00-00") -> String {
        "rollout-\(stamp)-\(sessionID.uuidString.lowercased()).jsonl"
    }

    /// Every provider persisted, except the ones a test names.
    func persistReport(
        claude: CostScanPersistOutcome = .persisted,
        codex: CostScanPersistOutcome = .persisted,
        grok: CostScanPersistOutcome = .persisted,
        antigravity: CostScanPersistOutcome = .persisted,
        muse: CostScanPersistOutcome = .persisted
    ) -> CostScanPersistReport {
        CostScanPersistReport(claude: claude, codex: codex, grok: grok, antigravity: antigravity, muse: muse)
    }

    func makeTranscriptRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CostScanRoot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func makeScanCacheStore() throws -> CostScanCacheStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CostScanCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return CostScanCacheStore(directory: directory)
    }

    @discardableResult
    func writeTranscript(
        in root: URL,
        name: String,
        modifiedAgo: TimeInterval,
        lines: [String]
    ) throws -> URL {
        let url = root.appendingPathComponent(name)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-modifiedAgo)],
            ofItemAtPath: url.path
        )
        return url
    }

    func fileSize(_ url: URL) throws -> Int {
        try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }
}
