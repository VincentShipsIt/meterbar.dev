import XCTest
@testable import MeterBar
@testable import MeterBarShared

/// The README's Provider × Feature matrix is a contract, not prose. Every cell
/// is compared with what the code declares or renders, so a provider or a
/// capability cannot change without the documentation changing with it.
///
/// The README part between the two markers holds one or more tables whose first
/// column is the provider, then the numbered reasons the cells refer to. A cell
/// reads `Value` or `Value (n)`; an unsupported one must carry a reason.
@MainActor
final class ProviderFeatureMatrixTests: XCTestCase {
    private static let startMarker = "<!-- provider-feature-matrix:start -->"
    private static let endMarker = "<!-- provider-feature-matrix:end -->"

    private let now = MetricsFixtures.referenceDate

    // MARK: - Contract

    func testREADMEMatrixMatchesTheCode() throws {
        let matrix = try Matrix.parse(readmeSection())
        let problems = try matrix.problems(expected: expectedCells())
        XCTAssertTrue(problems.isEmpty, "README feature matrix:\n" + problems.joined(separator: "\n"))
    }

    /// A provider with no cost source has no history, and the reverse. A polled
    /// counter is the provider's own figure, never a local estimate.
    func testCostSourceAgreesWithUsageHistorySource() {
        for service in ServiceType.allCases {
            XCTAssertEqual(
                service.usageCostSource == .unavailable,
                service.usageHistorySource == .unavailable,
                "\(service)"
            )
            if service.usageHistorySource == .polledLedger {
                XCTAssertEqual(service.usageCostSource, .providerReported, "\(service)")
            }
        }
    }

    // MARK: - The check itself

    func testAWrongValueIsReported() {
        XCTAssertEqual(
            sampleProblems("| A | Yes |\n| B | Yes (1) |"),
            ["B / Wake: README says Yes, code says No"]
        )
    }

    func testAMissingProviderIsReported() {
        XCTAssertEqual(sampleProblems("| A | Yes |"), ["B / Wake: missing", "note 1 is not used"])
    }

    func testAnUnknownOrRepeatedProviderIsReported() {
        XCTAssertEqual(
            sampleProblems("| A | Yes |\n| B | No (1) |\n| B | No (1) |\n| C | Yes |"),
            ["B / Wake: listed twice", "C / Wake: not in the code"]
        )
    }

    func testAnUnsupportedCellNeedsAnExistingReason() {
        XCTAssertEqual(
            sampleProblems("| A | Yes (1) |\n| B | No |"),
            ["B / Wake: No without a reason"]
        )
        XCTAssertEqual(
            sampleProblems("| A | Yes (1) |\n| B | No (2) |"),
            ["B / Wake: note 2 does not exist"]
        )
    }

    func testABlankCellIsReported() {
        XCTAssertEqual(
            sampleProblems("| A | Yes (1) |\n| B | |"),
            ["B / Wake: README says , code says No"]
        )
    }

    private func sampleProblems(_ rows: String) -> [String] {
        let markdown = "| Provider | Wake |\n|---|---|\n\(rows)\n\n1. Reason."
        return Matrix.parse(markdown).problems(expected: [
            CellKey(provider: "A", feature: "Wake"): "Yes",
            CellKey(provider: "B", feature: "Wake"): "No",
        ])
    }

    // MARK: - Expectations

    private func expectedCells() throws -> [CellKey: String] {
        var cells: [CellKey: String] = [:]
        for service in ServiceType.allCases {
            for (feature, value) in try features(of: service) {
                cells[CellKey(provider: service.displayName, feature: feature)] = value
            }
        }
        return cells
    }

    private func features(of service: ServiceType) throws -> [(String, String)] {
        let metrics = try XCTUnwrap(MetricsFixtures.allProviders()[service], "\(service) has no fixture")
        return try [
            // Tracking
            ("Quota gauge", service.usesCurrencyValueStyle ? "Dollars" : "Windows"),
            ("Extra usage", yesNo(service.supportsExtraUsage)),
            ("Usage history", historyLabel(service)),
            ("Cost figure", costLabel(service)),
            ("Status page", yesNo(service.hasStatusPage)),
            // Accounts and automation
            ("Multi-account", yesNo(service.isMultiAccount)),
            ("Account fallback", yesNo(AccountFailoverProvider(service: service) != nil)),
            ("Routing", yesNo(service.supportsWorkloadRouting)),
            ("Reset redemption", yesNo(service.supportsResetRedemption)),
            ("Session Wake", yesNo(service.supportsSessionWake)),
            ("Guard profile", yesNo(service.supportsGuardConfigDirectory)),
            ("Alerts", scopeLabel(service.hasAccountScopedNotifications)),
            ("Event integrations", scopeLabel(service.hasAccountScopedQuotaEvents)),
            // Surfaces and sharing
            ("App and menu bar", yesNo(!snapshots(for: service, metrics: metrics).isEmpty)),
            ("Widget", yesNo(rendersInEveryWidgetFamily(service, metrics: metrics))),
            ("`usage`, `doctor`, `serve /usage`", yesNo(isEmittedByTheCLI(service, metrics: metrics))),
            ("`cost`, `serve /cost`", yesNo(service.usageHistorySource != .unavailable)),
            ("Token receipt", yesNo(service.hasLocalHistorySource)),
            ("Limits card", yesNo(hasLimitsCard(service, metrics: metrics))),
            ("Public profile", publicProfileLabel(service, metrics: metrics)),
            ("iCloud sync", iCloudLabel(service)),
        ]
    }

    private func yesNo(_ isSupported: Bool) -> String { isSupported ? "Yes" : "No" }

    private func scopeLabel(_ isAccountScoped: Bool) -> String {
        isAccountScoped ? "Per account" : "Provider-wide"
    }

    private func historyLabel(_ service: ServiceType) -> String {
        switch service.usageHistorySource {
        case .localLogs: "Local logs"
        case .polledLedger: "Spend ledger"
        case .unavailable: "No"
        }
    }

    private func costLabel(_ service: ServiceType) -> String {
        switch service.usageCostSource {
        case .priceTable: "Price table"
        case .providerReported: "Provider-reported"
        case .unavailable: "No"
        }
    }

    /// Daily rollups exist for every provider with cost rows; quota snapshots
    /// need an account identity two Macs can match.
    private func iCloudLabel(_ service: ServiceType) -> String {
        switch (service.usageHistorySource != .unavailable, service.syncsQuotaToICloud) {
        case (true, true): "Usage and quota"
        case (true, false): "Usage"
        case (false, true): "Quota"
        case (false, false): "No"
        }
    }

    /// Windows are read from a document built the way the app builds it, so the
    /// contract list and the dollar-value filter both take part.
    private func publicProfileLabel(_ service: ServiceType, metrics: UsageMetrics) -> String {
        let document = PublicProfileDocument.make(
            snapshots: snapshots(for: service, metrics: metrics),
            plans: [:],
            costSummary: nil,
            now: now
        )
        switch (!document.providers.isEmpty, service.writesLocalTokenLogs) {
        case (true, true): return "Windows and tokens"
        case (true, false): return "Windows"
        case (false, true): return "Tokens"
        case (false, false): return "No"
        }
    }

    private func snapshots(for service: ServiceType, metrics: UsageMetrics) -> [ProviderSnapshot] {
        ProviderSnapshotBuilder.snapshots(
            ProviderSnapshotBuilder.Input(
                metrics: [service: metrics],
                claudeAccounts: [.defaultAccount],
                claudeAccountMetrics: [:],
                enabledServices: [service],
                openRouterAccounts: [.defaultAccount]
            )
        )
        .filter { $0.service == service && $0.hasMetrics && !$0.limits.isEmpty }
    }

    /// The Share gallery adds one limits card per snapshot, separate from the
    /// token receipt, so a provider without logs can still have one.
    private func hasLimitsCard(_ service: ServiceType, metrics: UsageMetrics) -> Bool {
        ShareGalleryEntry.entries(for: snapshots(for: service, metrics: metrics)).contains { entry in
            guard case let .limits(snapshot) = entry else { return false }
            return !SocialLimitsCardContent.rows(for: snapshot, now: now).isEmpty
        }
    }

    private func rendersInEveryWidgetFamily(_ service: ServiceType, metrics: UsageMetrics) -> Bool {
        WidgetPresentationFamily.allCases.allSatisfy { family in
            let presentation = WidgetPresentationPlanner.makePresentation(
                metrics: [service: metrics],
                accountMetrics: [],
                preferences: .defaults,
                family: family,
                now: now
            )
            return presentation.rows.contains { $0.service == service }
        }
    }

    private func isEmittedByTheCLI(_ service: ServiceType, metrics: UsageMetrics) throws -> Bool {
        let selected = CLIProviderFilter.apply(service.cliIdentifier, to: [service: metrics])
        return try UsageCLIJSONResponse(metrics: selected).jsonString()
            .contains("\"provider\" : \"\(service.cliIdentifier)\"")
    }

    // MARK: - README

    /// Located from this source file, so it resolves in any checkout.
    private func readmeSection() throws -> String {
        let readme = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("README.md")
        let text = try String(contentsOf: readme, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: Self.startMarker), "README lost \(Self.startMarker)")
        let end = try XCTUnwrap(
            text.range(of: Self.endMarker, range: start.upperBound ..< text.endIndex),
            "README lost \(Self.endMarker)"
        )
        return String(text[start.upperBound ..< end.lowerBound])
    }
}

// MARK: - Parsing

private struct CellKey: Hashable, Comparable {
    let provider: String
    let feature: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.provider, lhs.feature) < (rhs.provider, rhs.feature)
    }
}

private struct Matrix {
    struct Cell {
        let key: CellKey
        let value: String
        let notes: [Int]
    }

    var cells: [Cell] = []
    var notes: Set<Int> = []

    static func parse(_ markdown: String) -> Self {
        var matrix = Self()
        var header: [String] = []
        for line in markdown.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("|") else {
                header = []
                if let number = text.firstMatch(of: #/^(\d+)\. \S/#), let note = Int(number.1) {
                    matrix.notes.insert(note)
                }
                continue
            }
            let columns = text.dropFirst().dropLast(text.hasSuffix("|") ? 1 : 0)
                .split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if header.isEmpty {
                header = columns
            } else if !columns.allSatisfy({ $0.wholeMatch(of: #/:?-+:?/#) != nil }) {
                for (index, feature) in header.enumerated().dropFirst() {
                    matrix.cells.append(
                        cell(columns.indices.contains(index) ? columns[index] : "", columns[0], feature)
                    )
                }
            }
        }
        return matrix
    }

    /// Splits `Value (1, 2)` into its value and the notes it refers to.
    private static func cell(_ text: String, _ provider: String, _ feature: String) -> Cell {
        let key = CellKey(provider: provider.replacingOccurrences(of: "**", with: ""), feature: feature)
        guard let match = text.wholeMatch(of: #/(.*?)\s*\(([\d, ]+)\)/#) else {
            return Cell(key: key, value: text, notes: [])
        }
        let notes = match.2.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return Cell(key: key, value: String(match.1), notes: notes)
    }

    func problems(expected: [CellKey: String]) -> [String] {
        var found: [String] = []
        let byKey = Dictionary(grouping: cells, by: \.key)
        for key in Set(byKey.keys).union(expected.keys).sorted() {
            let label = "\(key.provider) / \(key.feature)"
            guard let expectedValue = expected[key] else {
                found.append("\(label): not in the code")
                continue
            }
            guard let cells = byKey[key], let cell = cells.first else {
                found.append("\(label): missing")
                continue
            }
            if cells.count > 1 {
                found.append("\(label): listed twice")
            }
            if cell.value != expectedValue {
                found.append("\(label): README says \(cell.value), code says \(expectedValue)")
            } else if cell.value == "No", cell.notes.isEmpty {
                found.append("\(label): No without a reason")
            }
            for note in cell.notes where !notes.contains(note) {
                found.append("\(label): note \(note) does not exist")
            }
        }
        let used = Set(cells.flatMap(\.notes))
        return found + notes.subtracting(used).sorted().map { "note \($0) is not used" }
    }
}
