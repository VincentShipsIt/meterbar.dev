import Foundation

/// Filesystem guards the cost scan applies before walking a directory tree.
/// Split out of `CostTracker` (audit C1d).
enum CostScanFileSystem {
    nonisolated static func isLocalDirectory(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        var isDirectory: ObjCBool = false

        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }

        let values = try? standardized.resourceValues(forKeys: [.volumeIsLocalKey])
        // Intentionally skip network and mounted volumes; cost scans should stay
        // fast and avoid surprising remote I/O when users point accounts there.
        return values?.volumeIsLocal != false
    }

    /// Whether the system refused to say if `url` exists, for example because a
    /// parent folder is locked. `isLocalDirectory` is `false` then too, but the
    /// folder may still hold logs, so its cached totals must not be dropped.
    nonisolated static func isUncheckable(_ url: URL) -> Bool {
        var info = stat()
        guard stat(url.standardizedFileURL.path, &info) != 0 else { return false }
        return errno != ENOENT && errno != ENOTDIR
    }

    /// Whether a scan has to account for `url`: a local folder to walk, or one
    /// the system would not say anything about. Dropping the second kind when
    /// roots are collected would make a locked folder look like one that was
    /// never there.
    nonisolated static func mayHoldLogs(_ url: URL) -> Bool {
        isLocalDirectory(url) || isUncheckable(url)
    }
}
