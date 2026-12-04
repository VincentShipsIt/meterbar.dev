import Foundation

/// Remembers a provider's synchronous "is it installed" answer for a few
/// seconds.
///
/// Some `hasAccess` checks walk `PATH` and the install fallbacks with
/// `stat`, and the snapshot builder and the Settings facts ask for them on the
/// main actor for every rebuild. A short lifetime keeps that off the hot path
/// while an install or uninstall still shows up within a few seconds.
@MainActor
final class BriefAccessCache {
    nonisolated static let defaultLifetime: TimeInterval = 5

    private let lifetime: TimeInterval
    private let now: () -> Date
    private var entry: (value: Bool, at: Date)?

    init(lifetime: TimeInterval = BriefAccessCache.defaultLifetime, now: @escaping () -> Date = Date.init) {
        self.lifetime = lifetime
        self.now = now
    }

    /// The remembered answer while it is fresh, otherwise `probe()`'s.
    func value(_ probe: () -> Bool) -> Bool {
        let current = now()
        if let entry, current.timeIntervalSince(entry.at) < lifetime, current >= entry.at {
            return entry.value
        }
        let fresh = probe()
        entry = (fresh, current)
        return fresh
    }

    func invalidate() {
        entry = nil
    }
}

extension AntigravityService {
    private static let accessCache = BriefAccessCache()

    /// `hasAccess` for the main-actor callers that ask on every rebuild. The
    /// uncached property stays authoritative for the refresh path. A disabled
    /// provider answers `false` and drops what was remembered, so switching
    /// Antigravity back on always starts with a fresh lookup.
    var cachedHasAccess: Bool {
        guard Self.isEnabled() else {
            Self.accessCache.invalidate()
            return false
        }
        return Self.accessCache.value { hasAccess }
    }
}
