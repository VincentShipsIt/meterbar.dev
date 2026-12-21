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
/// payload) before being skipped. A payload is named by its SHA-256, so the OS
/// delivering the same one twice (it does, across launches) stores it once.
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
                try SecureFileWriter.write(bounded, to: fileURL(digest: digest))
                result.stored += 1
                if wasTrimmed {
                    result.trimmed += 1
                }
            } catch {
                let reason = String(describing: error)
                AppLog.storage.error("Could not store a diagnostic payload: \(reason, privacy: .public)")
                result.failed += 1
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
        let sortKey: String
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

    private func fileURL(digest: String) -> URL {
        // Milliseconds since 1970, zero-padded, so the names sort by arrival.
        let millis = Int64((now().timeIntervalSince1970 * 1000).rounded())
        let stamp = String(format: "%013lld", millis)
        return directory.appendingPathComponent("\(Self.prefix)\(stamp)-\(digest)\(Self.suffix)")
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
            let parts = body.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, let millis = Int64(parts[0]) else {
                return nil
            }
            return StoredFile(
                url: directory.appendingPathComponent(name),
                receivedAt: Date(timeIntervalSince1970: TimeInterval(millis) / 1000),
                digest: String(parts[1]),
                sortKey: name
            )
        }
        .sorted { $0.sortKey > $1.sortKey }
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
