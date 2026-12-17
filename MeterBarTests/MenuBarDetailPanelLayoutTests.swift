import AppKit
import MeterBarShared
import SwiftUI
import XCTest
@testable import MeterBar

final class MenuBarDetailPanelLayoutTests: XCTestCase {
    // A 1512x950 visible frame with the popover anchored near the top right,
    // mirroring the real menu-bar panel placement (AppKit bottom-left origin).
    private let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 950)
    private let anchorFrame = CGRect(x: 1100, y: 300, width: 390, height: 600)

    func testHoverPolicyDismissesOnlyAfterLeavingBothPanels() {
        XCTAssertFalse(MeterBarMenuDetailHoverPolicy.shouldDismiss(
            sourceIsHovered: true,
            detailIsHovered: false
        ))
        XCTAssertFalse(MeterBarMenuDetailHoverPolicy.shouldDismiss(
            sourceIsHovered: false,
            detailIsHovered: true
        ))
        XCTAssertTrue(MeterBarMenuDetailHoverPolicy.shouldDismiss(
            sourceIsHovered: false,
            detailIsHovered: false
        ))
    }

    func testDefaultAlignsPanelTopToAnchorTop() {
        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 400
        )

        XCTAssertEqual(frame.maxY, anchorFrame.maxY)
        XCTAssertEqual(frame.height, 400)
    }

    func testPanelIsPlacedLeftOfAnchorWithGap() {
        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 400
        )

        XCTAssertEqual(frame.width, MeterBarMenuDetailPanelLayout.detailWidth)
        XCTAssertEqual(
            frame.maxX,
            anchorFrame.minX - MeterBarMenuDetailPanelLayout.panelGap
        )
    }

    func testPreferredTopAlignsPanelTopToClickedCard() {
        // A provider card whose top sits 280pt below the popover top.
        let cardTopY = anchorFrame.maxY - 280

        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 400,
            preferredTopY: cardTopY
        )

        XCTAssertEqual(frame.maxY, cardTopY)
    }

    func testShortContentIsClampedToMinimumHeight() {
        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 40
        )

        XCTAssertEqual(frame.height, MeterBarMenuDetailPanelLayout.minDetailHeight)
    }

    func testTallContentIsClampedToVisibleFrame() {
        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 5000
        )

        let padding = MeterBarMenuDetailPanelLayout.screenPadding
        XCTAssertEqual(frame.height, visibleFrame.height - padding * 2)
        XCTAssertGreaterThanOrEqual(frame.minY, visibleFrame.minY + padding)
        XCTAssertLessThanOrEqual(frame.maxY, visibleFrame.maxY - padding)
    }

    func testLowCardShiftsPanelUpToStayOnScreen() {
        // Card near the bottom of the screen: aligning tops would push the
        // panel below the visible frame, so it shifts up instead.
        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 400,
            preferredTopY: visibleFrame.minY + 200
        )

        XCTAssertEqual(frame.minY, visibleFrame.minY + MeterBarMenuDetailPanelLayout.screenPadding)
    }

    func testPreferredTopAboveScreenIsClampedToPadding() {
        let frame = MeterBarMenuDetailPanelLayout.panelFrame(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            measuredHeight: 400,
            preferredTopY: visibleFrame.maxY + 100
        )

        XCTAssertEqual(frame.maxY, visibleFrame.maxY - MeterBarMenuDetailPanelLayout.screenPadding)
    }
}

/// Guards the hover detail panel against drifting from the popover card it opens
/// from. The two surfaces hand-rolled separate headers and the panel grew a
/// divider, a section heading and per-row card surfaces the card never had, so
/// hovering a card swapped in something that read like a different provider.
@MainActor
final class MenuBarProviderDetailParityTests: XCTestCase {
    private func snapshot(hoursSinceRefresh: Double = 0) -> ProviderSnapshot {
        let weekly = UsageLimit(
            used: 40,
            total: 100,
            resetTime: Date().addingTimeInterval(3600),
            windowSeconds: 604_800
        )
        return ProviderSnapshot(
            id: "codex",
            title: "Codex",
            service: .codexCli,
            updatedAt: Date().addingTimeInterval(-hoursSinceRefresh * 3600),
            limits: [
                SnapshotLimit(id: "weekly", kind: .weekly, title: "Weekly", usageLimit: weekly)
            ],
            emptyDetail: "Waiting for refresh",
            extraUsage: nil,
            resetCreditsAvailable: nil,
            accountID: nil
        )
    }

    private func cursorSnapshot() -> ProviderSnapshot {
        let weekly = UsageLimit(
            used: 40,
            total: 100,
            resetTime: Date().addingTimeInterval(3600),
            windowSeconds: 604_800
        )
        return ProviderSnapshot(
            id: "cursor",
            title: "Cursor",
            service: .xai,
            updatedAt: Date(),
            limits: [
                SnapshotLimit(id: "weekly", kind: .weekly, title: "Weekly", usageLimit: weekly)
            ],
            emptyDetail: "Waiting for refresh",
            extraUsage: nil,
            resetCreditsAvailable: nil,
            accountID: nil
        )
    }

    /// The panel used to label itself with the service name, which the card
    /// already shows as its title. The refresh time is the field that adds
    /// something.
    func testHeaderShowsRefreshTimeRatherThanServiceName() {
        let snapshot = snapshot(hoursSinceRefresh: 2)
        let content = ProviderCardHeader.Content(snapshot: snapshot)

        XCTAssertEqual(content.title, snapshot.title)
        XCTAssertEqual(content.subtitle, snapshot.updatedText)
        XCTAssertNotEqual(content.subtitle, snapshot.service.displayName)
    }

    private func quotaSnapshot(used: Double, notice: ProviderAuthNotice?) -> ProviderSnapshot {
        ProviderSnapshotBuilder.snapshot(
            title: "Work",
            service: .claudeCode,
            metrics: UsageMetrics(
                service: .claudeCode,
                sessionLimit: UsageLimit(used: used, total: 100, resetTime: nil)
            ),
            emptyDetail: "Run claude login",
            accountID: UUID(),
            authNotice: notice
        )
    }

    /// A working provider needs no badge. Quota health is already in the bars and charts, so
    /// "Healthy", "Tight" and "Critical" are noise on the header.
    func testHeaderStaysQuietWhileTheConnectionIsHealthy() {
        XCTAssertNil(ProviderCardHeader.Content(snapshot: snapshot()).statusText)
        XCTAssertNil(ProviderCardHeader.Content(snapshot: quotaSnapshot(used: 12, notice: nil)).statusText)
        XCTAssertNil(ProviderCardHeader.Content(snapshot: quotaSnapshot(used: 80, notice: nil)).statusText)
        XCTAssertNil(ProviderCardHeader.Content(snapshot: quotaSnapshot(used: 95, notice: nil)).statusText)
    }

    /// The panel once dropped the status word entirely, so a logged-out provider looked healthy the
    /// moment the pointer landed on it. The header speaks up for exactly these states, on both surfaces.
    func testHeaderNamesABrokenOrStaleConnection() {
        let notices: [ProviderAuthNotice] = [
            .loginRequired,
            .stale(since: Date(timeIntervalSince1970: 1_720_000_000)),
            .attention("boom"),
            .notConnected
        ]
        for notice in notices {
            let broken = quotaSnapshot(used: 12, notice: notice)
            XCTAssertEqual(ProviderCardHeader.Content(snapshot: broken).statusText, notice.shortLabel)
            XCTAssertEqual(
                ProviderCardHeader.Content(snapshot: broken).statusText,
                ProviderCardPresentation.statusText(for: broken)
            )
        }
    }

    /// The panel's own freshness note (#530) must reflect the cost scan it was
    /// given, not the quota poll the header already speaks for — asserted
    /// directly on the computed property rather than a rendered strip.
    func testCostScanFreshnessNoteComparesTheInjectedScanDateToTheSnapshotsPoll() {
        let providerSnapshot = snapshot()
        guard let pollTime = providerSnapshot.updatedAt else {
            return XCTFail("snapshot() should always report a quota-poll time")
        }
        let staleScan = pollTime.addingTimeInterval(-(CostScanFreshnessNote.materiallyOlderThreshold + 60))
        let content = MenuBarProviderDetailContent(snapshot: providerSnapshot, costScanDate: staleScan)

        XCTAssertEqual(
            content.costScanFreshnessNote,
            CostScanFreshnessNote(quotaPollUpdatedAt: pollTime, costScanDate: staleScan)
        )
        XCTAssertNotNil(content.costScanFreshnessNote.text)
    }

    /// No cost scan was ever wired in (the default): the note says so rather
    /// than silently agreeing with a fresh header.
    func testCostScanFreshnessNoteDefaultsToNeverScannedWhenNoScanDateIsProvided() {
        let content = MenuBarProviderDetailContent(snapshot: snapshot())
        XCTAssertEqual(content.costScanFreshnessNote.text, "Not scanned yet")
    }

    func testDetailPanelRendersAtPanelWidth() {
        let content = MenuBarProviderDetailContent(snapshot: snapshot())
        let host = NSHostingView(
            rootView: content.frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    /// The panel's height is measured from its hosted content, so anything added
    /// to it grows the window. Seven bars is the reason the size was chosen over
    /// ``DailyUsageChart``'s thirty, and this pins that it stays a strip: 600pt
    /// is comfortably inside the visible frame of the smallest display MeterBar
    /// runs on (1280×800), so the panel never has to fall back to its scrolling
    /// variant just because the chart is present.
    func testTheSevenDayStripKeepsThePanelWithinASmallScreen() {
        let content = MenuBarProviderDetailContent(
            snapshot: snapshot(),
            dailyUsage: ProviderDailyUsageSeries(
                service: .codexCli,
                dailyUsage: (0..<7).map { offset in
                    DailyTokenUsage(
                        date: Date().addingTimeInterval(Double(-offset) * 86_400),
                        provider: .codexCli,
                        inputTokens: 900_000,
                        outputTokens: 0,
                        cacheReadTokens: 0,
                        estimatedCostUSD: 12
                    )
                }
            )
        )
        let host = NSHostingView(
            rootView: content.frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        host.layoutSubtreeIfNeeded()

        XCTAssertLessThan(host.fittingSize.height, 600)
    }

    /// The whole point of the change: hovering has to return something the card
    /// could not already show. If the strip ever stops rendering, the panel
    /// silently goes back to being a wider copy of the card.
    func testTheStripAddsHeightTheCardCopyDidNotHave() {
        let plain = NSHostingView(
            rootView: MenuBarProviderDetailContent(snapshot: snapshot())
                .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        let charted = NSHostingView(
            rootView: MenuBarProviderDetailContent(
                snapshot: snapshot(),
                dailyUsage: ProviderDailyUsageSeries(service: .codexCli, dailyUsage: [])
            )
            .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        plain.layoutSubtreeIfNeeded()
        charted.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(charted.fittingSize.height, plain.fittingSize.height)
    }

    func testCursorWithoutLedgerHistoryOmitsTheStripEntirely() {
        let plain = NSHostingView(
            rootView: MenuBarProviderDetailContent(snapshot: cursorSnapshot())
                .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        let withEmptySeries = NSHostingView(
            rootView: MenuBarProviderDetailContent(
                snapshot: cursorSnapshot(),
                dailyUsage: ProviderDailyUsageSeries.make(
                    service: .kimiCode,
                    dailyUsage: [],
                    ledger: ProviderUsageLedger(),
                    accountCount: 1
                )
            )
            .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        plain.layoutSubtreeIfNeeded()
        withEmptySeries.layoutSubtreeIfNeeded()

        XCTAssertEqual(plain.fittingSize.height, withEmptySeries.fittingSize.height)
    }

    func testHeaderRendersABrokenConnectionInline() {
        let currentSnapshot = quotaSnapshot(used: 12, notice: .loginRequired)
        let expectedStatus = ProviderCardPresentation.statusText(for: currentSnapshot)
        let headerHost = NSHostingView(rootView: ProviderCardHeader(snapshot: currentSnapshot))
        let identityHost = NSHostingView(
            rootView: HStack(spacing: 7) {
                ProviderLogoView(
                    kind: currentSnapshot.logoKind,
                    size: 17,
                    foregroundColor: currentSnapshot.accentColor
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(currentSnapshot.title)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(currentSnapshot.updatedText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        )
        let statusHost = NSHostingView(rootView: ProviderCardStatusLabel(snapshot: currentSnapshot))

        XCTAssertEqual(ProviderCardHeader.Content(snapshot: currentSnapshot).statusText, expectedStatus)
        XCTAssertGreaterThanOrEqual(
            headerHost.fittingSize.width,
            max(identityHost.fittingSize.width, statusHost.fittingSize.width),
            "Provider header should fit identity and status"
        )
        XCTAssertGreaterThanOrEqual(
            headerHost.fittingSize.height,
            max(identityHost.fittingSize.height, statusHost.fittingSize.height),
            "Header rows must fit the identity, subtitle, and status"
        )
        XCTAssertGreaterThan(headerHost.fittingSize.height, 0)
    }

    // MARK: - Runway rows

    private let rowsNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func rowLimit(
        _ id: String,
        kind: SnapshotLimit.Kind,
        window: TimeInterval? = 5 * 3_600,
        isEstimated: Bool = false
    ) -> SnapshotLimit {
        SnapshotLimit(
            id: id,
            kind: kind,
            title: id,
            usageLimit: UsageLimit(
                used: 30,
                total: 100,
                resetTime: rowsNow.addingTimeInterval(3_600),
                windowSeconds: window,
                isEstimated: isEstimated
            )
        )
    }

    /// The hover shows charts, one per window. The popover card keeps the bars.
    func testSessionAndWeeklyRenderAsRunwaysInTheirOwnOrder() {
        let rows = MenuBarProviderDetailContent.rows(
            for: [rowLimit("session", kind: .session), rowLimit("weekly", kind: .weekly, window: 604_800)],
            now: rowsNow
        )

        XCTAssertEqual(rows.map(\.limit.id), ["session", "weekly"])
        XCTAssertEqual(rows.map(\.isRunway), [true, true])
    }

    func testWindowsThatCannotBeChartedFallBackToTheirBar() {
        let rows = MenuBarProviderDetailContent.rows(
            for: [
                rowLimit("session", kind: .session),
                rowLimit("model", kind: .additional),
                rowLimit("estimated", kind: .weekly, window: 604_800, isEstimated: true),
                rowLimit("no-window", kind: .weekly, window: nil)
            ],
            now: rowsNow
        )

        XCTAssertEqual(rows.map(\.isRunway), [true, false, false, false])
    }

    func testLegendAppearsOnlyWhenARunwayIsShown() {
        let charted = MenuBarProviderDetailContent.rows(for: [rowLimit("session", kind: .session)], now: rowsNow)
        let barsOnly = MenuBarProviderDetailContent.rows(for: [rowLimit("model", kind: .additional)], now: rowsNow)

        XCTAssertTrue(MenuBarProviderDetailContent.showsRunwayLegend(for: charted))
        XCTAssertFalse(MenuBarProviderDetailContent.showsRunwayLegend(for: barsOnly))
        XCTAssertFalse(MenuBarProviderDetailContent.showsRunwayLegend(for: []))
    }

    // MARK: - Card stack

    private func cards(
        _ limits: [SnapshotLimit],
        exhausted: Bool = false,
        badges: Bool = false,
        dailyUsage: Bool = false,
        issues: Bool = false,
        providerStatus: Bool = false,
        extraUsage: Bool = false
    ) -> [MenuBarProviderDetailContent.DetailCard] {
        MenuBarProviderDetailContent.cards(
            limits: limits,
            hasExhaustedLimit: exhausted,
            hasBadges: badges,
            showsDailyUsage: dailyUsage,
            hasIssues: issues,
            hasProviderStatus: providerStatus,
            hasExtraUsage: extraUsage,
            now: rowsNow
        )
    }

    /// Errors read first, before any numbers.
    func testIssuesAreTheFirstHoverCard() {
        let result = cards([rowLimit("session", kind: .session)], issues: true)
        XCTAssertEqual(result.first, .issues)
    }

    /// A provider with no data and issues shows the issues, not a vague
    /// "Waiting for refresh" card under them.
    func testIssuesReplaceTheEmptyCard() {
        XCTAssertEqual(cards([], issues: true), [.issues])
        XCTAssertEqual(cards([]), [.empty])
    }

    /// Each detail block has its own card, with no repeated provider header.
    func testHoverIsOneCardPerBlockInReadingOrder() {
        let result = cards(
            [rowLimit("session", kind: .session), rowLimit("weekly", kind: .weekly, window: 604_800)],
            badges: true,
            dailyUsage: true,
            providerStatus: true,
            extraUsage: true
        )

        XCTAssertEqual(result, [
            .limit(id: "session", isRunway: true, showsLegend: false),
            .limit(id: "weekly", isRunway: true, showsLegend: true),
            .dailyUsage,
            .badges,
            .footer
        ])
    }

    func testFooterIsSingleAndOmittedOnlyWhenBothStatesAreAbsent() {
        XCTAssertEqual(cards([], providerStatus: true, extraUsage: true), [.empty, .footer])
        XCTAssertEqual(cards([], providerStatus: true), [.empty, .footer])
        XCTAssertEqual(cards([], extraUsage: true), [.empty, .footer])
        XCTAssertEqual(cards([]), [.empty])
    }

    /// The key is printed once, under the last chart, even when bars follow it.
    func testLegendSitsOnTheLastRunwayCardOnly() {
        let result = cards([
            rowLimit("session", kind: .session),
            rowLimit("weekly", kind: .weekly, window: 604_800),
            rowLimit("model", kind: .additional)
        ])

        let legends = result.compactMap { card -> String? in
            if case .limit(let id, _, true) = card { id } else { nil }
        }
        XCTAssertEqual(legends, ["weekly"])
    }

    func testBarsOnlyHoverCarriesNoLegendCard() {
        let result = cards([rowLimit("model", kind: .additional)])

        XCTAssertEqual(result, [.limit(id: "model", isRunway: false, showsLegend: false)])
    }

    func testEmptyProviderShowsOnlyTheEmptyNote() {
        XCTAssertEqual(cards([]), [.empty])
    }

    /// An exhausted provider shows the reset counter instead of the charts.
    func testExhaustedProviderReplacesTheWindowsWithTheResetCounter() {
        let result = cards([rowLimit("session", kind: .session)], exhausted: true, dailyUsage: true)

        XCTAssertEqual(result, [.blockingReset, .dailyUsage])
    }

    func testCredentialFailureKeepsQuotaRowsInsteadOfAnEmptyResetCounter() {
        let result = MenuBarProviderDetailContent.cards(
            limits: [rowLimit("session", kind: .session)],
            hasExhaustedLimit: true,
            hasBadges: false,
            showsDailyUsage: false,
            hasIssues: true,
            showsQuotaReset: false,
            now: rowsNow
        )
        XCTAssertEqual(result, [.issues, .limit(id: "session", isRunway: false, showsLegend: false)])
    }

    /// The hover sits against the popover, so the gap stays small.
    func testPanelSitsCloseToThePopover() {
        XCTAssertLessThanOrEqual(MeterBarMenuDetailPanelLayout.panelGap, 8)
    }

    func testResetCreditsBadgeAppearsOnlyAfterSelection() {
        let plainSnapshot = snapshot()
        let resetSnapshot = ProviderSnapshot(
            id: plainSnapshot.id,
            title: plainSnapshot.title,
            service: plainSnapshot.service,
            updatedAt: plainSnapshot.updatedAt,
            limits: plainSnapshot.limits,
            emptyDetail: plainSnapshot.emptyDetail,
            extraUsage: nil,
            resetCreditsAvailable: 1,
            accountID: nil
        )
        let plain = NSHostingView(
            rootView: MenuBarProviderDetailContent(snapshot: plainSnapshot)
                .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        let hover = NSHostingView(
            rootView: MenuBarProviderDetailContent(snapshot: resetSnapshot)
                .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        XCTAssertEqual(hover.fittingSize.height, plain.fittingSize.height)
        let withReset = NSHostingView(
            rootView: MenuBarProviderDetailContent(snapshot: resetSnapshot, isSelected: true)
                .frame(width: MeterBarMenuDetailPanelLayout.detailWidth)
        )
        plain.layoutSubtreeIfNeeded()
        withReset.layoutSubtreeIfNeeded()

        XCTAssertTrue(ProviderStatusBadges(snapshot: resetSnapshot, style: .compact, includesExtraUsage: false).hasContent)
        XCTAssertGreaterThan(withReset.fittingSize.height, plain.fittingSize.height)

        var staleSnapshot = resetSnapshot
        staleSnapshot.authNotice = .stale(since: Date(timeIntervalSince1970: 1_720_000_000))
        XCTAssertFalse(
            ProviderStatusBadges(snapshot: staleSnapshot, style: .compact, includesExtraUsage: false).hasContent
        )

        var loggedOutSnapshot = resetSnapshot
        loggedOutSnapshot.authNotice = .loginRequired
        XCTAssertFalse(
            ProviderStatusBadges(snapshot: loggedOutSnapshot, style: .compact, includesExtraUsage: false).hasContent
        )
    }
}
