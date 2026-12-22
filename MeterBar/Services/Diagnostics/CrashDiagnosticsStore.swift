import CryptoKit
import Foundation
import os

// MARK: - StoredDiagnosticPayload

nonisolated struct StoredDiagnosticPayload: Equatable, Sendable {
    let receivedAt: Date
    let data: Data
}

// MARK: - CrashDiagnosticsStore

/// Keeps the latest MetricKit diagnostic payloads on this Mac, and only here.
///
/// One owner-only file per payload under `Application Support/MeterBar/Diagnostics`.
/// The count and the size of each payload are bounded, so a crash loop cannot
/// fill the disk: the oldest payloads are pruned after every delivery, and a
/// payload past the size cap first loses its call stacks (the bulk of any
/// payload) before being skipped. A payload carries its SHA-256 in its name, so
/// the OS delivering the same one twice (it does, across launches) stores it
/// once. Order comes from a sequence number in the name, never the clock: if the
/// system time moves backwards, a new payload still counts as the newest.
nonisolated final class CrashDiagnosticsStore: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        directory: URL,
        limits: Limits = .default,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.limits = limits
        self.now = now
    }

    // MARK: Internal

    struct Limits: Equatable, Sendable {
        /// Ten payloads is weeks of history for a menu bar app, and about what
        /// fits in one GitHub issue after scrubbing.
        static let `default` = Limits(maxPayloads: 10, maxPayloadBytes: 256 * 1024)

        var maxPayloads: Int
        var maxPayloadBytes: Int
    }

    struct IngestResult: Equatable, Sendable {
        var stored = 0
        var duplicates = 0
        var rejected = 0
        var oversized = 0
        var failed = 0
        /// Stored, but only after dropping its call stacks. Counted in `stored` too.
        var trimmed = 0
        /// One path-free reason per failed write, for the log and for tests.
        var failureReasons: [String] = []
    }

    /// `~/Library/Application Support/MeterBar/Diagnostics`, next to the cost caches.
    static var applicationSupport: CrashDiagnosticsStore? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return CrashDiagnosticsStore(
            directory: support
                .appendingPathComponent("MeterBar", isDirectory: true)
                .appendingPathComponent("Diagnostics", isDirectory: true)
        )
    }

    let directory: URL
    let limits: Limits

    var count: Int { storedFiles().count }

    @discardableResult
    func ingest(_ payloads: [Data]) -> IngestResult {
        lock.lock()
        defer { lock.unlock() }

        var result = IngestResult()
        var directoryReady = false
        for payload in payloads {
            guard Self.isJSONObject(payload) else {
                result.rejected += 1
                continue
            }
            var bounded = payload
            var wasTrimmed = false
            if bounded.count > limits.maxPayloadBytes {
                guard let smaller = Self.droppingCallStacks(from: payload),
                      smaller.count <= limits.maxPayloadBytes
                else {
                    result.oversized += 1
                    continue
                }
                bounded = smaller
                wasTrimmed = true
            }

            let digest = Self.digest(of: payload)
            if storedFiles().contains(where: { $0.digest == digest }) {
                result.duplicates += 1
                continue
            }
            do {
                if !directoryReady {
                    try SecureFileWriter.ensurePrivateDirectory(directory)
                    directoryReady = true
                }
                try SecureFileWriter.write(bounded, to: fileURL(digest: digest, after: nextSequence))
                result.stored += 1
                if wasTrimmed {
                    result.trimmed += 1
                }
            } catch {
                // `String(describing:)` on a writer error would carry the full path.
                let reason = SecureFileWriterError.logDescription(for: error)
                AppLog.storage.error("Could not store a diagnostic payload: \(reason, privacy: .public)")
                result.failed += 1
                result.failureReasons.append(reason)
            }
        }
        prune()
        return result
    }

    /// Newest first. Files this store did not write, or that grew past the size
    /// cap since, are skipped rather than trusted.
    func load() -> [StoredDiagnosticPayload] {
        lock.lock()
        defer { lock.unlock() }
        return storedFiles().compactMap { file in
            guard let data = try? Data(contentsOf: file.url),
                  data.count <= limits.maxPayloadBytes
            else {
                return nil
            }
            return StoredDiagnosticPayload(receivedAt: file.receivedAt, data: data)
        }
    }

    /// Removes the payloads this store wrote and leaves any other file alone.
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        for file in storedFiles() {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    // MARK: Private

    private struct StoredFile {
        let url: URL
        let receivedAt: Date
        let digest: String
        let sequence: Int64
    }

    private static let prefix = "payload-"
    private static let suffix = ".json"

    private let now: @Sendable () -> Date
    private let lock = NSLock()

    private static func isJSONObject(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return false
        }
        return object is [String: Any]
    }

    private static func digest(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Replaces every `callStackTree` with a stub. The call stacks are the bulk
    /// of a payload; the metadata that says what happened is a few hundred bytes.
    private static func droppingCallStacks(from data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let stub: [String: Any] = ["omitted": "call stacks exceeded the local size limit"]
        func strip(_ value: Any) -> Any {
            switch value {
            case let array as [Any]:
                array.map(strip)
            case let dictionary as [String: Any]:
                dictionary.reduce(into: [String: Any]()) { partial, entry in
                    partial[entry.key] = entry.key == "callStackTree" ? stub : strip(entry.value)
                }
            default:
                value
            }
        }
        let stripped = strip(object)
        guard JSONSerialization.isValidJSONObject(stripped) else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys])
    }

    /// One past the highest sequence on disk. Pruning removes the lowest first,
    /// so the highest survives and the sequence only ever grows.
    private var nextSequence: Int64 {
        (storedFiles().first?.sequence ?? 0) + 1
    }

    /// `payload-<sequence>-<received ms>-<digest>.json`, both numbers zero-padded.
    /// The sequence decides order and pruning; the timestamp is only for display.
    private func fileURL(digest: String, after sequence: Int64) -> URL {
        let millis = Int64((now().timeIntervalSince1970 * 1000).rounded())
        let order = String(format: "%013lld-%013lld", sequence, millis)
        let name = "\(Self.prefix)\(order)-\(digest)\(Self.suffix)"
        return directory.appendingPathComponent(name)
    }

    /// Newest first.
    private func storedFiles() -> [StoredFile] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return names.compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(Self.suffix) else {
                return nil
            }
            let body = name.dropFirst(Self.prefix.count).dropLast(Self.suffix.count)
            let parts = body.split(separator: "-", maxSplits: 2)
            guard parts.count == 3, let sequence = Int64(parts[0]), let millis = Int64(parts[1]) else {
                return nil
            }
            return StoredFile(
                url: directory.appendingPathComponent(name),
                receivedAt: Date(timeIntervalSince1970: TimeInterval(millis) / 1000),
                digest: String(parts[2]),
                sequence: sequence
            )
        }
        .sorted { $0.sequence > $1.sequence }
    }

    private func prune() {
        let files = storedFiles()
        guard files.count > limits.maxPayloads else {
            return
        }
        for file in files.dropFirst(limits.maxPayloads) {
            try? FileManager.default.removeItem(at: file.url)
        }
    }
}
