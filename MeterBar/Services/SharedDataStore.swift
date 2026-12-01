import Foundation
import MeterBarShared
import os
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Shared data store using App Groups for Widget extension access.
/// Public so the meterbar CLI reads the same file through the same code path
/// instead of maintaining its own copy of the location and decode logic.
/// `@unchecked Sendable`: the stored properties are immutable except
/// `writeFailure`, which is only touched on `ioQueue`, where disk writes are
/// serialized too, so instances are safe to use from any actor.
nonisolated public final class SharedDataStore: @unchecked Sendable {
    public static let shared = SharedDataStore()

    /// Serial queue for off-main disk writes so callers on the MainActor don't
    /// block on file I/O, while still serializing writes to the shared file.
    private let ioQueue = DispatchQueue(label: "dev.meterbar.app.SharedDataStore.io", qos: .utility)

    /// Overrides the App Group container location. `nil` in production (the
    /// container is resolved via `SharedMetricsStore`); tests inject a temp
    /// directory so the encode → atomic-write → decode round-trip can run
    /// without the App Group entitlement (unavailable to `swift test`).
    private let directoryOverride: URL?

    /// Invoked after a successful write. Defaults to reloading the widget
    /// timelines; tests inject a spy to assert the write completed.
    private let didWrite: () -> Void

    /// Description of a save that failed since `consumeWriteFailure()` last ran.
    /// Only read or written on `ioQueue`.
    private var writeFailure: String?

    /// Location (app-group id + file name) is single-sourced in MeterBarShared
    /// so the widget and CLI readers can't drift from this writer.
    private var metricsFileURL: URL? {
        if let directoryOverride {
            return directoryOverride.appendingPathComponent("\(SharedMetricsStore.metricsKey).json")
        }
        return SharedMetricsStore.metricsFileURL
    }

    private var accountMetricsFileURL: URL? {
        if let directoryOverride {
            return directoryOverride.appendingPathComponent("\(SharedMetricsStore.accountMetricsKey).json")
        }
        return SharedMetricsStore.accountMetricsFileURL
    }

    /// Defaults reproduce the production singleton exactly; tests inject a
    /// directory + write spy.
    init(directoryOverride: URL? = nil, didWrite: (() -> Void)? = nil) {
        self.directoryOverride = directoryOverride
        self.didWrite = didWrite ?? SharedDataStore.reloadWidgetTimelines
    }

    func saveMetrics(_ metrics: [ServiceType: UsageMetrics]) {
        guard let fileURL = metricsFileURL else {
            AppLog.storage.error("App Group container unavailable; enable App Groups for the app and widget targets.")
            recordWriteFailure("App Group container unavailable")
            return
        }

        guard let data = MetricsCodec.encode(metrics) else {
            AppLog.storage.error("Failed to encode shared metrics")
            recordWriteFailure("metrics could not be encoded")
            return
        }

        // Write off the main thread (callers run on the MainActor). Atomic write
        // avoids a torn file if two saves race.
        ioQueue.async { [weak self] in
            do {
                try SecureFileWriter.write(data, to: fileURL)
                self?.didWrite()
            } catch {
                let reason = SecureFileWriterError.logDescription(for: error)
                self?.writeFailure = reason
                AppLog.storage.error("Failed to save shared metrics: \(reason, privacy: .public)")
            }
        }
    }

    func saveAccountMetrics(_ snapshots: [AccountUsageSnapshot]) {
        guard let fileURL = accountMetricsFileURL,
              let data = MetricsCodec.encodeAccounts(snapshots) else {
            AppLog.storage.error("Failed to prepare shared account metrics")
            recordWriteFailure("account metrics could not be prepared")
            return
        }

        ioQueue.async { [weak self] in
            do {
                try SecureFileWriter.write(data, to: fileURL)
                self?.didWrite()
            } catch {
                let reason = SecureFileWriterError.logDescription(for: error)
                self?.writeFailure = reason
                AppLog.storage.error("Failed to save shared account metrics: \(reason, privacy: .public)")
            }
        }
    }

    /// Why a metrics save made since the previous call did not reach disk, or
    /// nil when every one did. Waits for pending writes, and carries no
    /// paths. The app only logs these failures; the one-shot CLI reports them.
    func consumeWriteFailure() -> String? {
        ioQueue.sync {
            defer { writeFailure = nil }
            return writeFailure
        }
    }

    /// Reads through the shared reader so the app, widget, and CLI decode the
    /// same file the same way. The test override reads the same file name from
    /// the injected directory.
    public func loadMetrics() -> [ServiceType: UsageMetrics] {
        guard directoryOverride == nil else {
            guard let fileURL = metricsFileURL,
                  let data = try? Data(contentsOf: fileURL) else { return [:] }
            return MetricsCodec.decode(data)
        }
        return SharedMetricsStore.loadMetrics()
    }

    public func loadAccountMetrics() -> [AccountUsageSnapshot] {
        guard directoryOverride == nil else {
            guard let fileURL = accountMetricsFileURL,
                  let data = try? Data(contentsOf: fileURL) else { return [] }
            return MetricsCodec.decodeAccounts(data)
        }
        return SharedMetricsStore.loadAccountMetrics()
    }

    /// Blocks until any in-flight async write has completed. Test-only: lets a
    /// test observe the on-disk result of `saveMetrics` deterministically.
    func flushPendingWrites() {
        ioQueue.sync {}
    }

    private func recordWriteFailure(_ reason: String) {
        ioQueue.async { [weak self] in self?.writeFailure = reason }
    }

    private static func reloadWidgetTimelines() {
        #if canImport(WidgetKit)
        if #available(macOS 11.0, *) {
            for kind in MeterBarWidgetKind.all {
                WidgetCenter.shared.reloadTimelines(ofKind: kind)
            }
        }
        #endif
    }
}
