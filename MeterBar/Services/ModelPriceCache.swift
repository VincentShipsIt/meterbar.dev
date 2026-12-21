import Foundation
import MeterBarShared

/// The last price file that passed every check, as downloaded.
///
/// Reading it applies the same checks again, because the app may have been
/// updated since and now bundle newer prices.
nonisolated public struct ModelPriceCache: Sendable {
    struct Copy: Equatable {
        let table: ModelPriceTable
        let etag: String?
    }

    private struct Envelope: Codable {
        let etag: String?
        let body: Data

        enum CodingKeys: String, CodingKey {
            case etag
            case body
        }
    }

    static let fileName = "model-pricing-v\(ModelPriceTable.supportedSchemaVersion).json"

    let fileURL: URL

    /// `~/Library/Application Support/MeterBar`, alongside the cost caches.
    public static var applicationSupport: ModelPriceCache? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map { support in
            ModelPriceCache(
                fileURL: support
                    .appendingPathComponent("MeterBar", isDirectory: true)
                    .appendingPathComponent(fileName)
            )
        }
    }

    /// Prices everything in this process with the saved copy when it is
    /// usable, and leaves the bundled prices in place when it is not.
    @discardableResult
    public func activate(now: Date = Date()) -> Bool {
        guard let copy = load(now: now) else { return false }
        ModelPricing.activate(copy.table)
        return true
    }

    func load(now: Date) -> Copy? {
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              let table = try? Self.validated(envelope.body, now: now) else {
            return nil
        }
        return Copy(table: table, etag: envelope.etag)
    }

    func save(_ body: Data, etag: String?) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try SecureFileWriter.write(JSONEncoder().encode(Envelope(etag: etag, body: body)), to: fileURL)
    }

    static func validated(_ body: Data, now: Date) throws -> ModelPriceTable {
        let table = try ModelPriceTable(data: body)
        try table.validateUpdate(over: .bundled, now: now)
        return table
    }
}
