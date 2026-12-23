import AppKit
import Combine
import Foundation
import os

// MARK: - DiagnosticPayloadSource

/// Where diagnostic payloads come from. The app wires MetricKit in; tests wire
/// a fake that emits recorded payloads, because MetricKit only delivers when
/// the OS decides to.
protocol DiagnosticPayloadSource: AnyObject {
    /// `deliver` may be called from any thread, with each payload's JSON.
    func start(deliver: @escaping @Sendable ([Data]) -> Void)
    func stop()
}

// MARK: - DiagnosticsPasteboard

protocol DiagnosticsPasteboard {
    /// Returns false when the system did not take the text.
    func replaceContents(with string: String) -> Bool
}

// MARK: - SystemDiagnosticsPasteboard

struct SystemDiagnosticsPasteboard: DiagnosticsPasteboard {
    func replaceContents(with string: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(string, forType: .string)
    }
}

// MARK: - CrashDiagnosticsController

/// Owns the local-only diagnostics pipeline: subscribe, store, report, clear.
/// Nothing here touches the network.
final class CrashDiagnosticsController: ObservableObject {
    // MARK: Lifecycle

    init(
        source: DiagnosticPayloadSource,
        store: CrashDiagnosticsStore?,
        pasteboard: DiagnosticsPasteboard = SystemDiagnosticsPasteboard(),
        scrubber: DiagnosticsScrubber = DiagnosticsScrubber(),
        environment: CrashDiagnosticsReport.Environment = .current
    ) {
        self.source = source
        self.store = store
        self.pasteboard = pasteboard
        self.scrubber = scrubber
        self.environment = environment
        refresh()
    }

    // MARK: Internal

    enum CopyOutcome: Equatable {
        case copied(payloads: Int)
        case nothingToCopy
        case pasteboardRefused
    }

    static let shared = CrashDiagnosticsController(
        source: MetricKitDiagnosticSource(),
        store: .applicationSupport
    )

    @Published private(set) var payloadCount = 0
    /// Can exceed `payloadCount`: a file too large or unreadable to report can still be cleared.
    @Published private(set) var storedFileCount = 0
    @Published private(set) var lastReceivedAt: Date?

    /// Subscribes to the OS. Idempotent: the launch path and a settings pane
    /// can both ask without double-subscribing.
    func start() {
        guard !isStarted else {
            return
        }
        isStarted = true
        source.start { [weak self] payloads in
            Task { @MainActor [weak self] in self?.receive(payloads) }
        }
    }

    func stop() {
        guard isStarted else {
            return
        }
        isStarted = false
        source.stop()
    }

    func receive(_ payloads: [Data]) {
        guard let store, !payloads.isEmpty else {
            return
        }
        let result = store.ingest(payloads)
        if result.stored + result.duplicates > 0 || result.oversized + result.rejected + result.failed > 0 {
            AppLog.app.info("""
            Diagnostics received: \(result.stored) stored, \(result.duplicates) duplicate, \
            \(result.trimmed) trimmed, \(result.oversized) too large, \(result.rejected) rejected, \
            \(result.failed) failed
            """)
        }
        refresh()
    }

    @discardableResult
    func copyReport() -> CopyOutcome {
        guard let store,
              let report = CrashDiagnosticsReport.make(
                  payloads: store.load(),
                  scrubber: scrubber,
                  environment: environment
              )
        else {
            return .nothingToCopy
        }
        guard pasteboard.replaceContents(with: report) else {
            AppLog.app.error("Diagnostics copy failed: the pasteboard did not accept the report")
            return .pasteboardRefused
        }
        return .copied(payloads: store.count)
    }

    func clear() {
        store?.clear()
        refresh()
    }

    // MARK: Private

    private let source: DiagnosticPayloadSource
    private let store: CrashDiagnosticsStore?
    private let pasteboard: DiagnosticsPasteboard
    private let scrubber: DiagnosticsScrubber
    private let environment: CrashDiagnosticsReport.Environment
    private var isStarted = false

    private func refresh() {
        let stored = store?.load() ?? []
        payloadCount = stored.count
        storedFileCount = store?.count ?? 0
        lastReceivedAt = stored.first?.receivedAt
    }
}

extension CrashDiagnosticsReport.Environment {
    static var current: CrashDiagnosticsReport.Environment {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return CrashDiagnosticsReport.Environment(
            appVersion: "\(version) (\(build))",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            now: { Date() }
        )
    }
}
