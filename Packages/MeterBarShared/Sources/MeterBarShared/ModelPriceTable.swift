import Foundation
import os

/// The model prices, read from `Resources/model-pricing.json`.
///
/// The bundled file is the offline fallback. The app may replace it at runtime
/// with a newer copy of the same file from the repository, but only after
/// `validateUpdate(over:now:)` accepts it.
///
/// The file is compiled into the binary (`.embedInCode`), so the app, the
/// widget extension, the CLI and the tests read the same bytes without looking
/// for a resource bundle.
///
/// `sources`, `unit` and `note` in the file are for the people who review a
/// price change. This type ignores them.
public struct ModelPriceTable: Equatable, Sendable {
    /// A second rate for requests whose prompt is longer than `aboveTokens`.
    public struct LongPromptTier: Equatable, Sendable {
        public let aboveTokens: Int
        public let schedule: PricingSchedule
    }

    public enum ValidationError: Error, Equatable {
        case tooLarge
        case unsupportedSchemaVersion(Int)
        case invalidDate(String)
        case invalidModel(String)
        /// Not finite, negative, or zero for input or output.
        case invalidRate(model: String)
        case olderThanBundled
        case datedInTheFuture
        case missingModel(String)
        case implausibleRate(model: String)
    }

    /// Adding an optional field keeps this version: older apps ignore it. A
    /// change an older app would misread needs a new version, which that app
    /// refuses while it keeps its last valid prices.
    public static let supportedSchemaVersion = 1
    /// How far a downloaded rate may be from the bundled one, up or down.
    /// `scripts/compare-model-pricing.py` proposes nothing beyond it.
    public static let maximumRateMultiple = 10.0
    /// The ceiling for a model the bundled file does not know, in USD per
    /// million tokens. The highest bundled rate is 75.
    public static let maximumNewModelRate = 1_000.0
    public static let maximumByteCount = 1_000_000

    /// The day the whole file was last checked, `yyyy-MM-dd`.
    public let asOf: String
    public let asOfDate: Date
    public let schedules: [String: PricingSchedule]
    public let longPromptTiers: [String: LongPromptTier]
    /// Identifies the prices, not the file: editing a note or `asOf` keeps it.
    /// Costs calculated under another revision have to be calculated again.
    public let revision: String

    /// Claude family to the row of its newest version, for `ModelPricing`.
    let newestClaudeKeys: [String: String]

    /// Decodes and checks what can be checked without another table.
    public init(data: Data) throws {
        guard data.count <= Self.maximumByteCount else { throw ValidationError.tooLarge }
        let decoder = JSONDecoder()
        // Read alone first: the rest of an unknown version may not decode.
        let version = try decoder.decode(SchemaHeader.self, from: data).schemaVersion
        guard version == Self.supportedSchemaVersion else {
            throw ValidationError.unsupportedSchemaVersion(version)
        }

        let document = try decoder.decode(Document.self, from: data)
        var schedules: [String: PricingSchedule] = [:]
        var tiers: [String: LongPromptTier] = [:]
        for (key, model) in document.models {
            guard !key.isEmpty, key == key.lowercased() else { throw ValidationError.invalidModel(key) }
            schedules[key] = try Self.schedule(model.entries, model: key)
            if let tier = model.longPrompt {
                guard tier.aboveTokens > 0 else { throw ValidationError.invalidModel(key) }
                tiers[key] = LongPromptTier(
                    aboveTokens: tier.aboveTokens,
                    schedule: try Self.schedule(tier.entries, model: key)
                )
            }
        }

        self.asOf = document.asOf
        self.asOfDate = try Self.day(document.asOf)
        self.schedules = schedules
        self.longPromptTiers = tiers
        self.newestClaudeKeys = ModelPricing.newestClaudeKeys(among: schedules.keys)
        self.revision = Self.revision(schedules: schedules, tiers: tiers)
    }

    private init() {
        asOf = ""
        asOfDate = .distantPast
        schedules = [:]
        longPromptTiers = [:]
        newestClaudeKeys = [:]
        revision = ""
    }

    /// The prices this build shipped with. `ModelPriceTableTests` proves the
    /// file decodes, so the empty table is never used in a released build; with
    /// it, every lookup would answer with its documented fallback.
    public static let bundled = (try? ModelPriceTable(data: bundledData)) ?? ModelPriceTable()

    public static var bundledData: Data { Data(PackageResources.model_pricing_json) }

    // MARK: - Accepting an update

    /// Refuses a downloaded table that cannot be a normal price change.
    ///
    /// Every rate is compared with the bundled table, never with the last
    /// download, so a series of small steps cannot walk past the limit.
    public func validateUpdate(over bundled: ModelPriceTable, now: Date) throws {
        guard asOfDate >= bundled.asOfDate else { throw ValidationError.olderThanBundled }
        // One day of slack for a clock or time zone behind the reviewer's.
        guard asOfDate <= now.addingTimeInterval(86_400) else { throw ValidationError.datedInTheFuture }

        for key in bundled.schedules.keys where schedules[key] == nil {
            throw ValidationError.missingModel(key)
        }
        for (key, tier) in bundled.longPromptTiers {
            guard let update = longPromptTiers[key] else { throw ValidationError.missingModel(key) }
            guard Self.isPlausible(Double(update.aboveTokens), given: [Double(tier.aboveTokens)]) else {
                throw ValidationError.implausibleRate(model: key)
            }
        }

        for (key, schedule) in schedules {
            try Self.check(schedule, against: bundled.schedules[key], model: key)
        }
        for (key, tier) in longPromptTiers {
            let reference = bundled.longPromptTiers[key]?.schedule ?? bundled.schedules[key]
            try Self.check(tier.schedule, against: reference, model: key)
        }
    }

    private static func check(
        _ schedule: PricingSchedule,
        against bundled: PricingSchedule?,
        model: String
    ) throws {
        let rates = schedule.entries.map(\.pricing)
        guard let bundled else {
            let charged = rates.flatMap { rate -> [Double] in
                [rate.input, rate.output, rate.cacheCreation, rate.cacheRead, rate.cacheCreationOneHour ?? 0]
            }
            let highest = charged.max() ?? 0
            guard highest <= maximumNewModelRate else { throw ValidationError.implausibleRate(model: model) }
            return
        }

        let known = bundled.entries.map(\.pricing)
        let highestInput = known.map(\.input).max() ?? 0
        for field in [\TokenPricing.input, \.output, \.cacheCreation, \.cacheRead] {
            let reference = known.map { $0[keyPath: field] }
            for rate in rates where !isPlausible(rate[keyPath: field], given: reference, orUpTo: highestInput) {
                throw ValidationError.implausibleRate(model: model)
            }
        }

        // `nil` means "billed as a five-minute write". A rate that disappears
        // would underprice one-hour writes, so it is refused like a zero.
        let knownOneHour = known.map { $0.cacheCreationOneHour ?? 0 }
        for rate in rates
        where !isPlausible(rate.cacheCreationOneHour ?? 0, given: knownOneHour, orUpTo: highestInput) {
            throw ValidationError.implausibleRate(model: model)
        }
    }

    /// `ceiling` applies when the bundled table never charged for this field,
    /// as when Google announced a price for cache writes.
    private static func isPlausible(_ value: Double, given bundled: [Double], orUpTo ceiling: Double = 0) -> Bool {
        if value == 0 { return bundled.contains(0) }
        let charged = bundled.filter { $0 > 0 }
        guard let lowest = charged.min(), let highest = charged.max() else {
            return value <= ceiling * maximumRateMultiple
        }
        return value >= lowest / maximumRateMultiple && value <= highest * maximumRateMultiple
    }

    // MARK: - Decoding

    private struct SchemaHeader: Decodable {
        let schemaVersion: Int
    }

    private struct Document: Decodable {
        let asOf: String
        let models: [String: Model]
    }

    private struct Model: Decodable {
        let entries: [Entry]
        let longPrompt: LongPrompt?
    }

    private struct LongPrompt: Decodable {
        let aboveTokens: Int
        let entries: [Entry]
    }

    private struct Entry: Decodable {
        /// Absent on a first entry whose start date was never verified.
        let from: String?
        let verifiedOn: String
        let input: Double
        let output: Double
        let cacheCreation: Double
        let cacheRead: Double
        let cacheCreationOneHour: Double?
    }

    private static func schedule(_ entries: [Entry], model: String) throws -> PricingSchedule {
        let dated = try entries.map { entry in
            let rates = [
                entry.input, entry.output, entry.cacheCreation, entry.cacheRead, entry.cacheCreationOneHour ?? 0
            ]
            guard rates.allSatisfy({ $0.isFinite && $0 >= 0 }), entry.input > 0, entry.output > 0 else {
                throw ValidationError.invalidRate(model: model)
            }
            _ = try day(entry.verifiedOn)
            return DatedTokenPricing(
                effectiveFrom: try entry.from.map(day) ?? .distantPast,
                verifiedOn: entry.verifiedOn,
                pricing: TokenPricing(
                    input: entry.input,
                    output: entry.output,
                    cacheCreation: entry.cacheCreation,
                    cacheRead: entry.cacheRead,
                    cacheCreationOneHour: entry.cacheCreationOneHour
                )
            )
        }
        // In order and without duplicates, so the file reads the way it applies.
        guard !dated.isEmpty,
              zip(dated, dated.dropFirst()).allSatisfy({ $0.effectiveFrom < $1.effectiveFrom }) else {
            throw ValidationError.invalidModel(model)
        }
        return PricingSchedule(dated)
    }

    /// UTC midnight of a `yyyy-MM-dd` date that exists.
    private static func day(_ text: String) throws -> Date {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [4, 2, 2],
              text.allSatisfy({ $0 == "-" || ("0"..."9").contains($0) }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else {
            throw ValidationError.invalidDate(text)
        }
        let date = DatedTokenPricing.utcDay(year, month, day)
        // `Calendar` rolls February 31 over to March instead of failing.
        guard dayText(date) == text else { throw ValidationError.invalidDate(text) }
        return date
    }

    private static func dayText(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
    }

    private static func revision(schedules: [String: PricingSchedule], tiers: [String: LongPromptTier]) -> String {
        func lines(_ key: String, _ schedule: PricingSchedule) -> [String] {
            schedule.entries.map { entry in
                let rate = entry.pricing
                let rates = [
                    rate.input, rate.output, rate.cacheCreation, rate.cacheRead, rate.cacheCreationOneHour ?? -1
                ]
                return "\(key) \(entry.effectiveFrom.timeIntervalSince1970) \(entry.verifiedOn) \(rates)"
            }
        }
        var text = schedules.keys.sorted().flatMap { key in schedules[key].map { lines(key, $0) } ?? [] }
        text += tiers.keys.sorted().flatMap { key in
            tiers[key].map { lines("\(key)>\($0.aboveTokens)", $0.schedule) } ?? []
        }
        // FNV-1a. This only has to differ when a price does, not resist anyone.
        let hash = text.joined(separator: "\n").utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) {
            ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

/// The table every lookup in this process uses.
enum ActiveModelPrices {
    private static let table = OSAllocatedUnfairLock(initialState: ModelPriceTable.bundled)

    static var current: ModelPriceTable { table.withLock { $0 } }

    static func replace(with update: ModelPriceTable) {
        table.withLock { $0 = update }
    }
}
