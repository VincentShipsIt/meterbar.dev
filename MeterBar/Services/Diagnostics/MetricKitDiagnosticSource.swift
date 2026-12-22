import Foundation
import MetricKit

/// The one place MetricKit is touched. The OS delivers `MXDiagnosticPayload`s
/// (crashes, hangs, CPU and disk-write exceptions) to a subscriber, typically
/// once a day and at the next launch after the event, never on demand. This
/// type only forwards each payload's `jsonRepresentation()`; storage, scrubbing
/// and the pasteboard live elsewhere, behind `DiagnosticPayloadSource`.
nonisolated final class MetricKitDiagnosticSource: NSObject, DiagnosticPayloadSource, MXMetricManagerSubscriber,
    @unchecked Sendable {
    // MARK: Internal

    func start(deliver: @escaping @Sendable ([Data]) -> Void) {
        handler = deliver
        MXMetricManager.shared.add(self)
        // Payloads delivered while the app was not running. Re-delivery is safe:
        // the store names a payload by its hash.
        deliver(MXMetricManager.shared.pastDiagnosticPayloads.map { $0.jsonRepresentation() })
    }

    func stop() {
        MXMetricManager.shared.remove(self)
        handler = nil
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        handler?(payloads.map { $0.jsonRepresentation() })
    }

    /// Required by the protocol's metric half; MeterBar collects diagnostics only.
    func didReceive(_ payloads: [MXMetricPayload]) {}

    // MARK: Private

    private var handler: (@Sendable ([Data]) -> Void)?
}
