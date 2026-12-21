import Combine
import Foundation
import MeterBarShared

/// Decides when the next automatic refresh runs, and owns the timer for it.
///
/// `UsageDataManager` tells it about interactions and committed snapshots and
/// supplies the refresh to run. It never fetches or publishes anything itself.
@MainActor
final class UsageRefreshScheduler {
    private(set) var scheduledInterval: TimeInterval?
    private(set) var scheduledRepeats = false
    /// Human-readable explanation for the interval currently installed.
    private(set) var effectiveReason = "Fixed interval selected."

    private let engine: AdaptiveRefreshCadenceEngine
    private let now: @Sendable () -> Date
    private let powerState: @Sendable () -> AdaptiveRefreshPowerState
    private var timer: Timer?
    private var quotaSnapshot = AdaptiveQuotaSnapshot(values: [:])
    private var lastInteractionAt: Date?
    private var lastQuotaMovementAt: Date?
    private var cancellables = Set<AnyCancellable>()

    init(
        now: @escaping @Sendable () -> Date,
        powerState: @escaping @Sendable () -> AdaptiveRefreshPowerState
    ) {
        self.now = now
        self.powerState = powerState
        engine = AdaptiveRefreshCadenceEngine(now: now)
    }

    /// Replaces the installed timer with the one `interval` calls for. Adaptive
    /// timers fire once: the refresh they start schedules the next.
    func schedule(_ interval: RefreshInterval, refresh: @escaping @MainActor @Sendable () async -> Void) {
        timer?.invalidate()
        timer = nil
        scheduledInterval = nil
        scheduledRepeats = false

        switch interval {
        case .manual:
            effectiveReason = "Automatic refresh is disabled."
        case .adaptive:
            let decision = engine.decision(signals: signals())
            installTimer(interval: decision.interval, repeats: false, refresh: refresh)
            effectiveReason = decision.reason.displayText
        default:
            installTimer(interval: interval.seconds, repeats: true, refresh: refresh)
            effectiveReason = "Fixed interval selected."
        }
    }

    func observePowerChanges(_ onChange: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        Publishers.Merge(
            center.publisher(for: .NSProcessInfoPowerStateDidChange),
            center.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
        )
        .receive(on: RunLoop.main)
        .sink { _ in onChange() }
        .store(in: &cancellables)
    }

    func recordInteraction() {
        lastInteractionAt = now()
    }

    /// Sets the snapshot later ones are compared with, without counting the
    /// cache loaded at launch as movement.
    func setQuotaBaseline(_ cache: UsageCache) {
        quotaSnapshot = AdaptiveQuotaSnapshot(cache)
    }

    /// Whether `cache` moved any quota since the last snapshot. Movement counts
    /// as activity, so it shortens the next adaptive interval.
    func recordQuotaMovement(_ cache: UsageCache) -> Bool {
        let latest = AdaptiveQuotaSnapshot(cache)
        let moved = quotaSnapshot.hasMovement(comparedTo: latest)
        if moved {
            lastQuotaMovementAt = now()
        }
        quotaSnapshot = latest
        return moved
    }

    private func installTimer(
        interval: TimeInterval,
        repeats: Bool,
        refresh: @escaping @MainActor @Sendable () async -> Void
    ) {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            Task { @MainActor in
                await refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        scheduledInterval = interval
        scheduledRepeats = repeats
    }

    private func signals() -> AdaptiveRefreshSignals {
        AdaptiveRefreshSignals(
            lastInteractionAt: lastInteractionAt,
            lastQuotaMovementAt: lastQuotaMovementAt,
            power: powerState()
        )
    }
}

private extension AdaptiveQuotaSnapshot {
    init(_ cache: UsageCache) {
        var values: [String: Double] = [:]

        func collect(_ metrics: UsageMetrics, prefix: String) {
            if let limit = metrics.sessionLimit {
                values["\(prefix).session"] = limit.used
            }
            if let limit = metrics.weeklyLimit {
                values["\(prefix).weekly"] = limit.used
            }
            if let limit = metrics.codeReviewLimit {
                values["\(prefix).model"] = limit.used
            }
        }

        for (service, metrics) in cache.providerMetrics {
            collect(metrics, prefix: service.rawValue)
        }
        let accountPrefixes: [(service: ServiceType, prefix: String)] = [
            (.claudeCode, "claude"), (.codexCli, "codex"), (.xai, "grok"), (.openRouter, "openrouter"),
        ]
        for (service, prefix) in accountPrefixes {
            for (accountID, metrics) in cache.accounts(for: service) {
                collect(metrics, prefix: "\(prefix).\(accountID.uuidString)")
            }
        }
        self.init(values: values)
    }
}
