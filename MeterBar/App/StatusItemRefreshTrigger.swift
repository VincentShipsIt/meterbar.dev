import Combine
import Foundation

/// Fan-in of everything that can change the menu-bar title, extracted from
/// `observeUsageMetrics()` in `MeterBarApp.swift` (C1 split).
///
/// The original was eight separate `.sink`s whose bodies were byte-identical
/// apart from the first: every one hopped through `Task { @MainActor in ... }`
/// and then re-read `UsageDataManager.shared.metrics`. `@Published` fires on
/// `willSet`, so a sink that reads the singleton back on the next main-actor
/// hop observes the committed value — which makes "publish the value" and
/// "publish `Void`, then re-read" equivalent. Collapsing them to a single
/// `Void` stream is therefore behaviour-preserving, and the subscriber count
/// stays the same because `MergeMany` subscribes to each upstream.
enum StatusItemRefreshTrigger {
    /// Keep upstream bookkeeping private; tests drive real cache changes
    /// through the same stream the status-item controller subscribes to.
    /// Every leaf `@Published` drops its initial replay so subscribe emits one
    /// consolidated leading `Void` instead of 27 back-to-back probes.
    private static func sources(dataManager: UsageDataManager) -> [AnyPublisher<Void, Never>] {
        func changes<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
            publisher.dropFirst().map { _ in () }.eraseToAnyPublisher()
        }

        let displayPreferences = MenuBarDisplayPreferencesStore.shared
        return [
            changes(dataManager.$usageCache),
            changes(ClaudeCodeAccountStore.shared.$customAccounts),
            changes(ClaudeCodeAccountStore.shared.$defaultAccountConfigDirectory),
            changes(ClaudeCodeAccountStore.shared.$defaultAccountIsEnabled),
            // Codex account identity fields can change without `customAccounts`
            // republishing; fan in every published default/custom field that
            // affects menu-bar layout or labels.
            changes(CodexAccountStore.shared.$customAccounts),
            changes(CodexAccountStore.shared.$defaultAccountName),
            changes(CodexAccountStore.shared.$defaultAccountHomeDirectory),
            changes(CodexAccountStore.shared.$defaultAccountIsEnabled),
            // Grok mirrors Claude/Codex: label, enablement, and custom profile set
            // all reshape account-scoped menu-bar items.
            changes(GrokAccountStore.shared.$customAccounts),
            changes(GrokAccountStore.shared.$defaultAccountName),
            changes(GrokAccountStore.shared.$defaultAccountIsEnabled),
            // Which accounts own items, and which one the switcher shows.
            changes(MenuBarAccountSelectionStore.shared.$selectedAccountKeys),
            changes(MenuBarAccountSelectionStore.shared.$mergedAccountKey),
            changes(ProviderVisibilityStore.shared.$hiddenServices),
            changes(ProviderParseHealthStore.shared.$records),
            changes(displayPreferences.$pinnedCandidateKey),
            changes(displayPreferences.$presentationMode),
            changes(displayPreferences.$labelMetric),
            changes(displayPreferences.$labelSize),
            changes(displayPreferences.$windowMode),
            changes(displayPreferences.$fontSize),
            changes(displayPreferences.$highContrast),
            changes(displayPreferences.$showsExhaustedResetCountdown),
            changes(displayPreferences.$followsFocusedApp),
            changes(displayPreferences.$focusAppMapping),
            // Rotation reshapes the merged item the moment it is toggled, and a
            // new interval has to reschedule the timer rather than wait out the
            // old cadence.
            changes(displayPreferences.$rotatesProviders),
            changes(displayPreferences.$rotationInterval),
            // Which app the user is working in, when focus following is on.
            changes(FrontmostAppMonitor.shared.$bundleIdentifier),
        ]
    }

    /// One stream to subscribe to. Each `@Published` upstream drops its initial
    /// replay and one leading `Void` fires on subscribe, so launch triggers a
    /// single status-item probe instead of 27 back-to-back detached scans —
    /// while every subsequent mutation still emits synchronously.
    static func publisher(dataManager: UsageDataManager = .shared) -> AnyPublisher<Void, Never> {
        Publishers.MergeMany(sources(dataManager: dataManager))
            .prepend(())
            .eraseToAnyPublisher()
    }
}
