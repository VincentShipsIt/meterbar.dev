import Foundation
import MeterBarShared

/// Which parser and which prices a cost was computed with.
nonisolated struct CostPricingStamp: Equatable, Sendable {
    /// `CostScanValues.costCacheParserVersion` of the scan. `nil` in files
    /// written before it was recorded.
    let parserVersion: Int?
    /// `ModelPriceTable.revision` of the prices in use. `nil` in files written
    /// before prices could change without an app update (issue #735).
    let priceRevision: String?

    static var current: CostPricingStamp {
        CostPricingStamp(
            parserVersion: CostScanValues.costCacheParserVersion,
            priceRevision: ModelPricing.activeTable.revision
        )
    }
}

/// On-disk envelope for the cached cost summary. Written by the app's
/// CostTracker after each scan; read back by the app on launch and by
/// `meterbar cost` (which reports the app's scan instead of re-implementing
/// a divergent one).
nonisolated public struct CostSummaryCache: Codable, Sendable {
    public static let currentSchemaVersion = 4

    public let schemaVersion: Int
    public let summary: CostSummary
    public let lastScanDate: Date
    /// The parser and prices of the scan that computed `summary`.
    let pricedBy: CostPricingStamp

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case summary
        case lastScanDate
        case parserVersion
        case priceRevision
    }

    /// `false` when an older price table or parser computed the costs. They
    /// stay readable, but need a new scan (issue #723).
    var pricingIsCurrent: Bool {
        pricedBy == .current
    }

    /// Wraps the result of a scan this build just ran at the prices in use now.
    public init(summary: CostSummary, lastScanDate: Date) {
        self.init(summary: summary, lastScanDate: lastScanDate, pricedBy: .current)
    }

    init(summary: CostSummary, lastScanDate: Date, pricedBy: CostPricingStamp) {
        schemaVersion = Self.currentSchemaVersion
        self.summary = summary
        self.lastScanDate = lastScanDate
        self.pricedBy = pricedBy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Version 1 had no envelope version field. Its DailyTokenUsage rows
        // decode missing attribution arrays as nil and missing daily
        // cache-creation data as explicitly non-authoritative.
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        summary = try container.decode(CostSummary.self, forKey: .summary)
        lastScanDate = try container.decode(Date.self, forKey: .lastScanDate)
        pricedBy = CostPricingStamp(
            parserVersion: try container.decodeIfPresent(Int.self, forKey: .parserVersion),
            priceRevision: try container.decodeIfPresent(String.self, forKey: .priceRevision)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(summary, forKey: .summary)
        try container.encode(lastScanDate, forKey: .lastScanDate)
        try container.encodeIfPresent(pricedBy.parserVersion, forKey: .parserVersion)
        try container.encodeIfPresent(pricedBy.priceRevision, forKey: .priceRevision)
    }

    fileprivate var migratedToCurrentVersion: CostSummaryCache {
        // Migration does not price anything again, so it keeps the stamp.
        CostSummaryCache(summary: summary, lastScanDate: lastScanDate, pricedBy: pricedBy)
    }
}

/// Single owner of the cost-summary cache location and encoding
/// (`~/Library/Application Support/MeterBar/cost-summary-v2.json`).
nonisolated public enum CostSummaryStore {
    static let cacheFileName = "cost-summary-v2.json"
    static let legacyCacheFileName = "cost-summary-v1.json"

    public static var cacheURL: URL? {
        guard let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }

        return supportDirectory
            .appendingPathComponent("MeterBar", isDirectory: true)
            .appendingPathComponent(cacheFileName)
    }

    static var legacyCacheURL: URL? {
        cacheURL?
            .deletingLastPathComponent()
            .appendingPathComponent(legacyCacheFileName)
    }

    public static func load() -> CostSummaryCache? {
        guard let cacheURL, let legacyCacheURL else { return nil }
        return load(currentURL: cacheURL, legacyURL: legacyCacheURL)
    }

    /// Testable migration seam. The v1 file is copied forward only after it
    /// decodes successfully; it remains in place as a recoverable fallback.
    static func load(currentURL: URL, legacyURL: URL) -> CostSummaryCache? {
        if FileManager.default.fileExists(atPath: currentURL.path) {
            guard let cache = decode(from: currentURL),
                  cache.schemaVersion <= CostSummaryCache.currentSchemaVersion else {
                return nil
            }
            if cache.schemaVersion == CostSummaryCache.currentSchemaVersion {
                return cache
            }

            let migrated = cache.migratedToCurrentVersion
            try? save(migrated, to: currentURL)
            return migrated
        }

        guard let legacy = decode(from: legacyURL),
              legacy.schemaVersion < CostSummaryCache.currentSchemaVersion else {
            return nil
        }
        let migrated = legacy.migratedToCurrentVersion
        try? save(migrated, to: currentURL)
        return migrated
    }

    private static func decode(from url: URL) -> CostSummaryCache? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CostSummaryCache.self, from: data)
    }

    static func save(_ cache: CostSummaryCache) throws {
        guard let cacheURL else { return }
        try save(cache, to: cacheURL)
    }

    static func save(_ cache: CostSummaryCache, to cacheURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let directory = cacheURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encoder.encode(cache)
        try SecureFileWriter.write(data, to: cacheURL)
    }
}
