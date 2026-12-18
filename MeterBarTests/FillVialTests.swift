import AppKit
import Foundation
import SwiftUI
@testable import MeterBar
import MeterBarShared
import XCTest

/// The Fill popover: what a vial says, and how vials are dealt out as the
/// account count grows from one to ten.
final class FillVialTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let week: TimeInterval = 7 * 86_400

    private func snapshot(
        _ title: String,
        service: ServiceType = .claudeCode,
        used: Double,
        resetIn: TimeInterval? = nil,
        window: TimeInterval? = nil,
        resetCreditsAvailable: Int? = nil,
        accountID: UUID? = nil
    ) -> ProviderSnapshot {
        ProviderSnapshotBuilder.snapshot(
            title: title,
            service: service,
            metrics: UsageMetrics(
                service: service,
                weeklyLimit: UsageLimit(
                    used: used,
                    total: 100,
                    resetTime: resetIn.map { now.addingTimeInterval($0) },
                    windowSeconds: window
                ),
                resetCreditsAvailable: resetCreditsAvailable,
                lastUpdated: now
            ),
            emptyDetail: "No data",
            accountID: accountID
        )
    }

    private func balance(_ title: String) -> ProviderSnapshot {
        ProviderSnapshotBuilder.snapshot(
            title: title,
            service: .openRouter,
            metrics: UsageMetrics(
                service: .openRouter,
                weeklyLimit: UsageLimit(used: 5.9, total: 10, resetTime: nil),
                lastUpdated: now
            ),
            emptyDetail: "No data"
        )
    }

    private func contents(_ snapshots: [ProviderSnapshot]) -> [FillVialContent] {
        snapshots.map { FillVialContent(snapshot: $0, now: now, locale: Locale(identifier: "en_US")) }
    }

    // MARK: - Content

    private func codex(session: Double, weekly: Double) -> ProviderSnapshot {
        ProviderSnapshotBuilder.snapshot(
            title: "Codex",
            service: .codexCli,
            metrics: UsageMetrics(
                service: .codexCli,
                sessionLimit: UsageLimit(used: session, total: 100, resetTime: now.addingTimeInterval(3600)),
                weeklyLimit: UsageLimit(used: weekly, total: 100, resetTime: now.addingTimeInterval(86400)),
                codeReviewLimit: UsageLimit(used: 99, total: 100, resetTime: nil),
                lastUpdated: now
            ),
            emptyDetail: "No data"
        )
    }

    func testWeeklyVialAlsoNamesSessionAndIgnoresCodeReview() {
        let content = FillVialContent(snapshot: codex(session: 61, weekly: 82), now: now)
        XCTAssertEqual(content.windowTitle, "Weekly")
        XCTAssertEqual(content.percentLeft, 18)
        XCTAssertEqual(content.companion?.title, "Session")
        XCTAssertEqual(content.companion?.valueText, "39% left")
        XCTAssertTrue(content.accessibilityValue.contains("Weekly, 18% left"))
        XCTAssertTrue(content.accessibilityValue.contains("Session, 39% left"))
    }

    func testSessionLeadsWhenTighterAndStaleDataHidesBothNumbers() {
        var card = codex(session: 82, weekly: 61)
        let content = FillVialContent(snapshot: card, now: now)
        XCTAssertEqual(content.windowTitle, "Session")
        XCTAssertEqual(content.percentLeft, 18)
        XCTAssertEqual(content.companion?.title, "Weekly")
        XCTAssertEqual(content.companion?.valueText, "39% left")

        card.authNotice = .stale(since: now)
        let stale = FillVialContent(snapshot: card, now: now)
        XCTAssertNil(stale.percentLeft)
        XCTAssertNil(stale.companion)
    }

    func testBothExhaustedWaitForTheLastBlockingReset() {
        let content = FillVialContent(snapshot: codex(session: 100, weekly: 100), now: now)
        XCTAssertEqual(content.windowTitle, "Weekly")
        XCTAssertEqual(content.state, .refilling(resetAt: now.addingTimeInterval(86400)))
        XCTAssertEqual(content.companion?.valueText, "0% left")
    }

    func testMeasuredVialFillsToTheShareLeft() {
        let content = FillVialContent(snapshot: snapshot("Ultra", used: 12), now: now)

        XCTAssertNil(content.companion)
        XCTAssertEqual(content.percentLeft, 88)
        XCTAssertEqual(content.headline, "88% left")
        guard case let .measured(fraction, evenPace) = content.state else {
            return XCTFail("expected a measured vial, got \(content.state)")
        }
        XCTAssertEqual(fraction, 0.88, accuracy: 0.0001)
        XCTAssertNil(evenPace, "no window length, no even-pace marker")
        XCTAssertFalse(content.isRefilling)
    }

    func testEvenPaceMarkerSitsAtTheShareOfTheWindowStillToRun() {
        // One day into a seven-day window: even pace leaves 6/7.
        let content = FillVialContent(
            snapshot: snapshot("Pro Lite", service: .codexCli, used: 63, resetIn: 6 * 86_400, window: week),
            now: now
        )
        guard case let .measured(_, evenPace) = content.state else {
            return XCTFail("expected a measured vial")
        }
        XCTAssertEqual(evenPace ?? -1, 6.0 / 7.0, accuracy: 0.0001)
        XCTAssertTrue(content.isShortfall, "63% used after one day runs out before the reset")
        XCTAssertNotNil(content.caption)
    }

    func testEvenPaceIsClampedToTheWindow() {
        let limit = UsageLimit(used: 10, total: 100, resetTime: now.addingTimeInterval(2 * week), windowSeconds: week)
        XCTAssertEqual(FillVialContent.evenPaceLeft(for: limit, now: now), 1)
        let zeroWindow = UsageLimit(used: 10, total: 100, resetTime: now.addingTimeInterval(60), windowSeconds: 0)
        XCTAssertNil(FillVialContent.evenPaceLeft(for: zeroWindow, now: now))
    }

    func testExhaustedAccountRefillsWithACountdownAndAClock() {
        let content = FillVialContent(
            snapshot: snapshot("Premium", service: .xai, used: 100, resetIn: 3 * 3_600 + 7 * 60),
            now: now,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertTrue(content.isRefilling)
        XCTAssertEqual(content.percentLeft, 0)
        XCTAssertEqual(content.countdown, "3h 7m")
        XCTAssertNil(content.caption)
        XCTAssertTrue(content.accessibilityValue.contains("3h 7m"))
        XCTAssertLessThan(content.opacity, 1)
        XCTAssertEqual(
            content.refillClock,
            now.addingTimeInterval(3 * 3_600 + 7 * 60)
                .formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(Locale(identifier: "en_US")))
        )
    }

    func testBalanceIsNotDrawnAsAVial() {
        let content = FillVialContent(snapshot: balance("OpenRouter"), now: now)
        XCTAssertEqual(content.state, .unmeasured)
        XCTAssertNil(content.percentLeft)
        XCTAssertEqual(content.headline, LocalizedUsageFormat.amountLeft(UsageFormat.cost(4.1)))
    }

    // MARK: - Layout

    func testOneToThreeAccountsGetLargeVials() {
        let one = FillVialLayout.plan(for: contents([snapshot("A", used: 10)]))
        XCTAssertEqual(one.size, .single)
        XCTAssertEqual(one.columns, 1)

        let two = FillVialLayout.plan(for: contents([snapshot("A", used: 10), snapshot("B", used: 20)]))
        XCTAssertEqual(two.size, .pair)

        let three = FillVialLayout.plan(for: contents([
            snapshot("A", used: 10), snapshot("B", used: 20), snapshot("C", used: 100, resetIn: 600),
        ]))
        XCTAssertEqual(three.size, .triple)
        XCTAssertEqual(three.vialIDs.count, 3, "a refilling account stays a hollow vial while there is room")
        XCTAssertTrue(three.refillingChipIDs.isEmpty)
    }

    func testFiveAccountsShareOneRow() {
        let plan = FillVialLayout.plan(for: contents((0..<5).map { snapshot("P\($0)", used: Double($0 * 10)) }))
        XCTAssertEqual(plan.size, .regular)
        XCTAssertEqual(plan.columns, 5)
        XCTAssertEqual(plan.vialIDs.count, 5)
    }

    func testGroupsByLowestRemainingProviderKeepingEachAccountSeparate() {
        let items = [
            snapshot("Work", used: 3),
            snapshot("Work", service: .codexCli, used: 13),
            snapshot("Home", used: 72),
            snapshot("Work", service: .xai, used: 75),
        ]
        let plan = FillVialLayout.plan(for: contents(items))
        XCTAssertEqual(plan.vialIDs, [items[3].id, items[2].id, items[0].id, items[1].id])
    }

    func testRefillingVialStaysWithItsProvider() {
        let items = [
            snapshot("Ultra", used: 12),
            snapshot("Later", used: 100, resetIn: 48 * 3_600),
            snapshot("Pro Lite", service: .codexCli, used: 63),
            snapshot("Sooner", service: .xai, used: 100, resetIn: 3 * 3_600),
        ]
        let plan = FillVialLayout.plan(for: contents(items))
        XCTAssertEqual(plan.vialIDs, [items[2].id, items[0].id, items[1].id, items[3].id])
    }

    func testTenAccountsMoveRefillingIntoTheStrip() {
        let measured = (0..<6).map { snapshot("M\($0)", used: Double(10 + $0 * 10)) }
        let refilling = [
            snapshot("R2", used: 100, resetIn: 38 * 3_600),
            snapshot("R0", used: 100, resetIn: 3 * 3_600),
            snapshot("R3", used: 100, resetIn: 48 * 3_600),
            snapshot("R1", used: 100, resetIn: 12 * 3_600),
        ]
        let plan = FillVialLayout.plan(for: contents(measured + refilling))

        XCTAssertEqual(plan.vialIDs, Array(measured.map(\.id).reversed()), "lowest share left first")
        XCTAssertEqual(plan.refillingChipIDs, [refilling[1].id, refilling[3].id, refilling[0].id, refilling[2].id])
        XCTAssertEqual(plan.size, .compact)
        XCTAssertEqual(plan.columns, 6)
    }

    func testMoreThanSixMeasuredVialsWrapIntoRowsOfSix() {
        let plan = FillVialLayout.plan(for: contents((0..<9).map { snapshot("M\($0)", used: 10) }))
        XCTAssertEqual(plan.vialIDs.count, 9)
        XCTAssertEqual(plan.columns, FillVialLayout.maxVialsPerRow)
    }

    func testAllRefillingStaysAsVialsInsteadOfAnEmptyRow() {
        let plan = FillVialLayout.plan(for: contents((0..<8).map { snapshot("R\($0)", used: 100, resetIn: 600) }))
        XCTAssertEqual(plan.vialIDs.count, 8, "with nothing measured there is no row to keep, so nothing collapses")
        XCTAssertTrue(plan.refillingChipIDs.isEmpty)
    }

    func testBalancesBecomeChips() {
        let items = [snapshot("Ultra", used: 12), balance("OpenRouter")]
        let plan = FillVialLayout.plan(for: contents(items))
        XCTAssertEqual(plan.vialIDs, [items[0].id])
        XCTAssertEqual(plan.otherChipIDs, [items[1].id])
    }

    func testEmptyPlanHasOneColumn() {
        let plan = FillVialLayout.plan(for: [])
        XCTAssertTrue(plan.vialIDs.isEmpty)
        XCTAssertEqual(plan.columns, 1)
    }

    func testDisplayTitleNamesThePlanWhenThereIsOne() {
        var withPlan = snapshot("Work", used: 40)
        withPlan.planLabel = "Max"
        let items = contents([withPlan, snapshot("Personal", used: 40)])
        XCTAssertEqual(items[0].displayTitle, "Work · Max")
        XCTAssertEqual(items[1].displayTitle, "Personal")
    }

    // MARK: - Rendering

    func testRipplePreservesMeanLevelAndStaysInsideVial() {
        for fraction in [0.0, 0.01, 0.25, 0.87, 0.99, 1.0] {
            for phase in [0.0, 1.2, 3.5] {
                let wave = VialLiquid(fraction: fraction, phase: phase)
                let heights = (0..<24).map { wave.surfaceY(at: Double($0) / 24, height: 140) }
                XCTAssertTrue(heights.allSatisfy { (0...140).contains($0) })
                XCTAssertEqual(heights.reduce(0, +) / 24, 140 * (1 - fraction), accuracy: 0.001)
            }
        }
        let start = VialLiquid(fraction: 0.5, phase: 0)
        let later = VialLiquid(fraction: 0.5, phase: .pi / 2)
        XCTAssertNotEqual(start.surfaceY(at: 0, height: 140), later.surfaceY(at: 0, height: 140))
    }

    func testVialLabelsIdentifyGrokWithoutRelabelingCursorOrRepeatingTheProvider() {
        let items = contents([
            snapshot("Studio", service: .xai, used: 40, accountID: UUID()),
            snapshot("xAI", service: .xai, used: 40),
            snapshot("Antigravity", service: .antigravity, used: 0),
        ])
        XCTAssertEqual(items.map(\.vialLabel), ["Grok · Studio", "xAI", "Antigravity"])
    }

    func testVialNamesTheAccountAndFallsBackToTheProvider() {
        var planned = snapshot("Work", used: 40)
        planned.planLabel = "Max"
        let items = contents([planned, snapshot("Antigravity", service: .antigravity, used: 40)])
        XCTAssertEqual(items.map(\.vialName), ["Work", "Antigravity"])
    }

    func testBlankStoredNameFallsBackToTheProviderEverywhere() {
        let content = contents([snapshot("  ", service: .codexCli, used: 40)])[0]
        XCTAssertEqual(content.vialName, content.providerName)
        XCTAssertEqual(content.vialLabel, content.providerName)
    }

    func testShortOutlookIsOneShortPhrasePerState() throws {
        let items = contents([
            snapshot("Short", used: 63, resetIn: 6 * 86_400, window: week),
            snapshot("Lasts", used: 10, resetIn: 86_400, window: week),
            snapshot("Empty", used: 100, resetIn: 3_600),
            snapshot("No window", used: 10, resetIn: 2 * 86_400 + 3 * 3_600),
            snapshot("No reset", used: 10),
        ])
        let short = try XCTUnwrap(items[0].shortOutlook)
        XCTAssertNotNil(short.range(of: #"^Out [A-Z][a-z]{2} \d{1,2}[ap]$"#, options: .regularExpression), short)
        XCTAssertTrue(items[0].isShortfall)
        XCTAssertEqual(items.dropFirst().map(\.shortOutlook), ["On pace", "Refilling", "Resets 2d", nil])
        XCTAssertFalse(items[1].isShortfall)
    }

    func testPlanCompanionAndFullOutlookMoveToTheTooltip() {
        var card = codex(session: 61, weekly: 82)
        card.planLabel = "Pro Lite"
        let content = FillVialContent(snapshot: card, now: now)
        let lines = content.hoverText.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, content.vialLabel)
        XCTAssertTrue(content.vialLabel.contains("Pro Lite"))
        XCTAssertTrue(lines.contains("Session: 39% left"))
        XCTAssertTrue(lines.contains { $0 == content.caption })
    }

    func testEveryVialTileIsTheSameHeight() {
        var planned = snapshot("A very long account name", used: 63, resetIn: 6 * 86_400, window: week)
        planned.planLabel = "Max"
        let items = contents([
            planned,
            snapshot("No reset", used: 10),
            snapshot("Premium", service: .xai, used: 100, resetIn: 3_600),
        ]) + [FillVialContent(snapshot: codex(session: 61, weekly: 82), now: now)]
        for size in [FillVialLayout.Size.single, .pair, .triple, .regular, .compact] {
            let heights = items.map { item in
                let host = NSHostingView(rootView: FillVial(content: item, size: size, accent: .orange).frame(width: 56))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
            XCTAssertEqual(Set(heights).count, 1, "\(size): \(heights)")
        }
    }

    func testBankedCreditsDoNotChangeVialsOrChips() {
        for used in [48.0, 100.0] {
            let plain = snapshot("Pro", service: .codexCli, used: used, resetIn: 3600)
            let banked = snapshot("Pro", service: .codexCli, used: used, resetIn: 3600, resetCreditsAvailable: 1)
            let content = FillVialContent(snapshot: banked, now: now)
            XCTAssertEqual(content, FillVialContent(snapshot: plain, now: now))
            XCTAssertFalse(content.accessibilityValue.contains("reset available"))
            if used < 100 { XCTAssertEqual(content.opacity, 1) }
        }
    }

    func testEmptyVialWithoutARefillTimeStillDims() {
        let empty = FillVialContent(snapshot: snapshot("Empty", used: 100), now: now)
        let low = FillVialContent(snapshot: snapshot("Low", used: 99.9), now: now)
        XCTAssertLessThan(empty.opacity, 1)
        XCTAssertEqual(low.opacity, 1)
    }

    func testVialsAndChipsLayOutAtEverySize() {
        let items = contents([
            snapshot("Ultra", used: 12, resetIn: 6 * 86_400, window: week, resetCreditsAvailable: 1),
            snapshot("Premium", service: .xai, used: 100, resetIn: 3_600, resetCreditsAvailable: 2),
            balance("OpenRouter"),
        ])
        for size in [FillVialLayout.Size.single, .pair, .triple, .regular, .compact] {
            for item in items {
                let host = NSHostingView(rootView: FillVial(content: item, size: size, accent: .orange).frame(width: 80))
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.fittingSize.height, 0, "\(size) \(item.title)")
            }
        }
        for item in items {
            let host = NSHostingView(rootView: FillChip(content: item, accent: .blue))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
        }
    }

    func testStackLaysOutTenAccountsThemed() {
        let snapshots = (0..<6).map { snapshot("M\($0)", used: Double($0 * 10)) }
            + (0..<4).map { snapshot("R\($0)", used: 100, resetIn: Double($0 + 1) * 3_600) }
        let stack = FillVialStack(snapshots: snapshots, onSelect: { _ in })
            .environment(\.meterBarThemeTokens, ThemePalette.indigo.tokens(isDark: true))
            .frame(width: 366)
        let host = NSHostingView(rootView: stack)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    func testChipFlowWrapsWhenNarrow() {
        let flow = FillChipFlow(spacing: 6) {
            ForEach(0..<6) { index in
                Color.red.frame(width: 60, height: 20).id(index)
            }
        }
        let wide = NSHostingView(rootView: flow.frame(width: 500))
        wide.layoutSubtreeIfNeeded()
        let narrow = NSHostingView(rootView: flow.frame(width: 140))
        narrow.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(narrow.fittingSize.height, wide.fittingSize.height)
    }

    func testChipFlowKeepsChipsAtTheirOwnWidthSideBySide() {
        let flow = FillChipFlow(spacing: 6) {
            ForEach(0..<3) { index in
                Color.red
                    .frame(minWidth: 0, idealWidth: 60, maxWidth: .infinity)
                    .frame(height: 20)
                    .id(index)
            }
        }
        let host = NSHostingView(rootView: flow.frame(width: 300))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.height, 20, accuracy: 0.5, "three 60pt chips share one 300pt row")
    }

    func testChipFlowShrinksAChipWiderThanTheRow() {
        let probe = WidthProbe()
        let flow = FillChipFlow(spacing: 6) {
            Color.red
                .frame(minWidth: 0, idealWidth: 400, maxWidth: .infinity)
                .frame(height: 20)
                .background {
                    GeometryReader { proxy in
                        let _ = probe.record(proxy.size.width)
                        Color.clear
                    }
                }
        }
        let host = NSHostingView(rootView: flow.frame(width: 140))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(probe.widths.isEmpty)
        XCTAssertLessThanOrEqual(probe.widths.last ?? .infinity, 140.5, "the chip is offered the row, not its ideal width")
    }
}

private final class WidthProbe {
    private(set) var widths: [CGFloat] = []

    func record(_ width: CGFloat) {
        widths.append(width)
    }
}
