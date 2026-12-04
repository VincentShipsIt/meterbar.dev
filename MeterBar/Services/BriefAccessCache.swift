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

/// Keyed variant of `BriefAccessCache` for account-scoped access probes
/// (OpenRouter Keychain keys, Grok CLI + profile auth files) that the snapshot
/// builder and Settings facts otherwise re-query on the main actor on every
/// SwiftUI rebuild.
@MainActor
final class KeyedBriefAccessCache<Key: Hashable> {
    private let lifetime: TimeInterval
    private let now: () -> Date
    private var entries: [Key: (value: Bool, at: Date)] = [:]

    init(lifetime: TimeInterval = BriefAccessCache.defaultLifetime, now: @escaping () -> Date = Date.init) {
        self.lifetime = lifetime
        self.now = now
    }

    func value(for key: Key, _ probe: () -> Bool) -> Bool {
        let current = now()
        if let entry = entries[key], current.timeIntervalSince(entry.at) < lifetime, current >= entry.at {
            return entry.value
        }
        let fresh = probe()
        entries[key] = (fresh, current)
        return fresh
    }

    func invalidate(for key: Key) {
        entries.removeValue(forKey: key)
    }

    func invalidateAll() {
        entries.removeAll()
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
