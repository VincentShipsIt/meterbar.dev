import AppKit
import MeterBarShared
import SwiftUI

private final class CardFrameBox {
  var frames: [String: CGRect] = [:]
}

/// The hover column that is open beside the popover. `make` builds the content
/// for the current `isPresented`, so closing can play the cards' exit before the
/// column is removed.
private struct DetailPresentation {
  let id: String
  /// Distance from the window top to the card that opened it, so the column
  /// top-aligns with that card.
  let topInset: CGFloat
  let make: (_ isPresented: Bool) -> AnyView
}

struct MenuBarView: View {
  let onContentSizeChange: (NSSize) -> Void

  @StateObject private var dataManager = UsageDataManager.shared
  @StateObject private var claudeCodeService = ClaudeCodeLocalService.shared
  @StateObject private var codexCliService = CodexCliLocalService.shared
  @StateObject private var codexAccountStore = CodexAccountStore.shared
  @StateObject private var grokAccountStore = GrokAccountStore.shared
  @StateObject private var openRouterAccountStore = OpenRouterAccountStore.shared
  @StateObject private var cursorService = CursorLocalService.shared
  @StateObject private var openRouterService = OpenRouterService.shared
  @StateObject private var grokService = GrokCLIUsageService.shared
  @StateObject private var claudeAccountStore = ClaudeCodeAccountStore.shared
  @StateObject private var providerVisibility = ProviderVisibilityStore.shared
  @StateObject private var sessionWakeStore = SessionWakeSettingsStore.shared
  @StateObject private var menuBarDisplayPreferences = MenuBarDisplayPreferencesStore.shared
  // Only read for the hover panel's seven-day strip. Safe to hold here: the
  // tracker's initializer just rehydrates the cached summary and ledger from
  // disk — observing it never starts a scan.
  @StateObject private var costTracker = CostTracker.shared
  @StateObject private var parseHealthStore = ProviderParseHealthStore.shared

  @State private var setupReports: [ProviderReadiness] = []
  @State private var contentHeight: CGFloat = 320
  @State private var detail: DetailPresentation?
  /// False while the open hover plays its exit, before `detail` is cleared.
  @State private var detailPresented = false
  /// The open hover column's natural height.
  @State private var detailHeight: CGFloat = 0
  @State private var hoverOwnership = PopoverHoverOwnership()
  @State private var dismissTask: Task<Void, Never>?
  @State private var removeTask: Task<Void, Never>?
  /// Popover card frames, in window coordinates. A plain box, not state: the
  /// frames change on every scroll frame and only matter when a hover opens.
  @State private var cardFrameBox = CardFrameBox()
  @State private var menuWindow: NSWindow?
  @State private var scrollModel = PopoverScrollModel()

  init(onContentSizeChange: @escaping (NSSize) -> Void = { _ in }) {
    self.onContentSizeChange = onContentSizeChange
  }

  var body: some View {
    // Hover cards keep their geometry and the popover stays pinned trailing.
    ZStack(alignment: .topTrailing) {
      mainColumn
        .frame(width: MenuBarPopoverGeometry.width, height: popoverHeight)
        .background { PopoverShellBackground() }
        .environment(\.meterBarTileSurface, .glass)

      if let detail {
        hoverLayer(detail)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
    .meterBarThemed()
    .background(
      MeterBarMenuWindowAccessor { window in
        menuWindow = window
        configureMenuWindow(window)
      }
    )
    .onAppear {
      notifyContentSize()
    }
    .task {
      // The hover strip reads the cached scan. A Claude/Codex-only cache
      // looks complete, so Costs-page backfill never runs and Grok stays
      // empty until the user hits Scan. Kick that backfill when the menu
      // opens instead of making them find the Costs page.
      await costTracker.refreshMissingDaysInBackground()
    }
    .onDisappear {
      resetDetail()
    }
    .onPreferenceChange(MenuContentHeightPreferenceKey.self) { height in
      guard height > 0, abs(height - contentHeight) > 1 else { return }
      contentHeight = height
      notifyContentSize(height: height)
    }
    .onPreferenceChange(PopoverCardFramesPreferenceKey.self) { frames in
      cardFrameBox.frames = frames
    }
    .onPreferenceChange(DetailHeightPreferenceKey.self) { height in
      guard abs(height - detailHeight) > 1 else { return }
      detailHeight = height
    }
  }

  /// The hover column, laid out from the window's leading edge. The layer is
  /// exactly as wide as the window with a hover open and pinned trailing, so
  /// before the window grows the column sits off screen, not over the popover.
  private func hoverLayer(_ detail: DetailPresentation) -> some View {
    detailColumn(detail)
      .frame(
        width: MenuBarPopoverGeometry.detailExtension + MenuBarPopoverGeometry.width,
        alignment: .topLeading
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
  }

  /// The column grows to its measured content height, bounded by the screen.
  /// It aligns with the source card and moves up only when needed to fit.
  private func detailColumn(_ detail: DetailPresentation) -> some View {
    HoverColumnViewport(maximumHeight: maximumDetailHeight) {
      detail.make(detailPresented)
    }
      .id(detail.id)
      .frame(width: MenuBarPopoverGeometry.detailWidth)
      .background(
        GeometryReader { proxy in
          Color.clear.preference(key: DetailHeightPreferenceKey.self, value: proxy.size.height)
        }
      )
      .padding(.top, detailTop(for: detail))
      .onHover { setDetailHovered($0, id: detail.id) }
  }

  private func detailTop(for detail: DetailPresentation) -> CGFloat {
    MenuBarPopoverGeometry.detailTop(
      sourceTop: detail.topInset,
      detailHeight: detailHeight,
      maximumHeight: maximumDetailHeight
    )
  }

  /// The provider cards the popover draws.
  ///
  /// Lifted out of `mainColumn` so the hover handler can read the same list the
  /// body drew: a Claude/Codex/Grok user with several accounts gets one card per
  /// account, and the detail panel has to know that to caption its chart
  /// honestly — the cost cache has no account dimension, so its figures cover
  /// every account at once.
  private var snapshots: [ProviderSnapshot] {
    // Reads the shared stores this view observes through its @StateObjects.
    ProviderSnapshotBuilder.liveSnapshots()
  }

  private var mainColumn: some View {
    // Build once per body pass so both the card grid and footer share one snapshot.
    let currentSnapshots = snapshots
    // The footer reserves its own space beneath the scrolling cards.
    return ScrollView {
      VStack(spacing: MenuBarPopoverGeometry.cardGap) {
        ResetCreditNotices(snapshots: currentSnapshots)
        PopoverOverviewPanel(
          snapshots: currentSnapshots,
          setupReports: $setupReports,
          openDashboard: openDashboard,
          openStatusDetail: openStatusDetail,
          openProviderOverview: { openProviderDetail($0, isSelected: true) },
          selectedProviderID: detailPresented ? detail?.id : nil,
          hoverProviderOverview: hoverProviderDetailChanged,
          openProviderErrors: openProviderErrors,
          hoverProviderErrors: hoverProviderErrorsChanged,
          claudeDefaultAccountEnabled: claudeAccountStore.defaultAccountIsEnabled,
          claudeEnabledCustomAccountIDs: claudeAccountStore.enabledAccounts
            .filter { !$0.isDefault }
            .map(\.id),
          claudeEnabledAccountMetrics: claudeAccountStore.enabledAccounts.compactMap {
            dataManager.claudeCodeAccountMetrics[$0.id]
          },
          claudeAccounts: claudeAccountStore.accounts,
          claudeAccountMetrics: dataManager.claudeCodeAccountMetrics,
          codexAccounts: codexAccountStore.accounts,
          grokAccounts: grokAccountStore.accounts,
          refreshGeneration: dataManager.refreshGeneration,
          showsRecommendationHint: menuBarDisplayPreferences.showsRecommendationHint,
          showsRoutingLine: true
        )

        if SessionWakeMenuControl.shouldShow(
          featureEnabled: sessionWakeStore.featureEnabled,
          isOn: sessionWakeStore.isOn,
          canTurnOn: sessionWakeStore.canTurnOn
        ) {
          DashboardTile(padding: .popover) {
            SessionWakeMenuControl()
          }
          .onHover { hoverControlChanged(id: PopoverCardID.sessionWake, isHovered: $0) }
        }
      }
      .padding([.horizontal, .top], MenuBarPopoverGeometry.cardInset)
      .padding(.bottom, MenuBarPopoverGeometry.cardGap)
      .background(
        GeometryReader { proxy in
          Color.clear.preference(
            key: MenuContentHeightPreferenceKey.self,
            value: proxy.size.height
          )
        }
      )
    }
    .scrollIndicators(.never)
    .onScrollGeometryChange(for: PopoverScrollMetrics.self) { geometry in
      PopoverScrollMetrics(
        offset: geometry.contentOffset.y + geometry.contentInsets.top,
        content: geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom,
        viewport: geometry.containerSize.height
      )
    } action: { _, newValue in
      scrollModel.update(newValue)
    }
    .onScrollPhaseChange { _, phase in
      scrollModel.setScrolling(phase.isScrolling)
    }
    .overlay(alignment: .topTrailing) {
      PopoverScrollThumb(model: scrollModel)
        .padding(.top, MeterBarTheme.Spacing.xs)
        .padding(.bottom, MenuBarPopoverGeometry.chromeHeight + MeterBarTheme.Spacing.xs)
        .padding(.trailing, MeterBarTheme.Spacing.xs)
    }
    .scrollContentBackground(.hidden)
    .safeAreaInset(edge: .bottom, spacing: 0) {
      popoverFooter(snapshots: currentSnapshots)
        .frame(height: MenuBarPopoverGeometry.chromeHeight)
    }
    .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    .frame(height: scrollHeight + MenuBarPopoverGeometry.chromeHeight)
    .onHover {
      hoverOwnership.isOverPopover = $0
      reconcileDetailDismissal()
    }
  }

  private var scrollHeight: CGFloat {
    MenuBarPopoverGeometry.scrollHeight(
      contentHeight: contentHeight,
      maximumHeight: maximumPopoverHeight
    )
  }

  private var popoverHeight: CGFloat {
    MenuBarPopoverGeometry.popoverHeight(
      scrollHeight: scrollHeight,
      maximumHeight: maximumPopoverHeight
    )
  }

  private var visibleScreenHeight: CGFloat {
    menuWindow?.screen?.visibleFrame.height
      ?? NSScreen.main?.visibleFrame.height
      ?? MenuBarPopoverGeometry.fallbackVisibleScreenHeight
  }

  private var maximumPopoverHeight: CGFloat {
    MenuBarPopoverGeometry.maximumHeight(visibleScreenHeight: visibleScreenHeight)
  }

  private var maximumDetailHeight: CGFloat {
    MenuBarPopoverGeometry.maximumDetailHeight(visibleScreenHeight: visibleScreenHeight)
  }

  /// Reports the popover size to the menu-bar window controller through the same
  /// clamp functions `body` renders with, so the window can never disagree with
  /// its own content.
  private func notifyContentSize(height: CGFloat? = nil) {
    onContentSizeChange(
      MenuBarPopoverGeometry.windowSize(
        popover: MenuBarPopoverGeometry.contentSize(
          contentHeight: height ?? contentHeight,
          maximumHeight: maximumPopoverHeight
        ),
        hasDetail: detail != nil,
        maximumHeight: maximumDetailHeight
      )
    )
  }

  /// Stay awake, status, refresh and the dashboard as one set of pills,
  /// pinned under the scrolling providers so they never scroll away.
  private func popoverFooter(snapshots: [ProviderSnapshot]) -> some View {
    PopoverActionPills(
      updatedAt: snapshots.compactMap(\.updatedAt).max(),
      isRefreshing: dataManager.isLoading,
      refresh: { Task { await dataManager.refreshForExplicitAction(.manualRefresh) } },
      openDashboard: openDashboard,
      openStatusDetail: openStatusDetail,
      hoverStatusDetail: hoverStatusDetailChanged,
      hoverControl: { hoverControlChanged(id: $0, isHovered: $1) }
    )
    .padding(.horizontal, MenuBarPopoverGeometry.cardInset)
    .padding(.bottom, MenuBarPopoverGeometry.cardInset)
  }

  private func openDashboard() {
    resetDetail()
    UsageDashboardWindowController.shared.show()
  }

  private func openStatusDetail() {
    presentDetail(id: PopoverCardID.providerStatus) { isPresented in
      AnyView(MenuBarStatusDetailContent(isPresented: isPresented))
    }
  }

  static func selectedSnapshot(
    id: String, snapshots: [ProviderSnapshot], reports: [ProviderReadiness]
  ) -> ProviderSnapshot? {
    guard let current = snapshots.first(where: { $0.id == id }) else { return nil }
    return PopoverOverviewPanel.attachingIssues(to: [current], from: reports).first
  }

  private func openProviderDetail(_ snapshot: ProviderSnapshot, isSelected: Bool = false) {
    // Bucketed here, at hover time, rather than inside the panel: the panel's
    // `body` re-runs on every hover tick, and it is hosted in tests that must
    // not stand up the cost scanner.
    let series = ProviderDailyUsageSeries.make(
      service: snapshot.service,
      dailyUsage: costTracker.costSummary?.dailyUsage ?? [],
      ledger: costTracker.usageLedger,
      accountCount: accountCardCount(for: snapshot.service)
    )
    let isRefreshing = costTracker.isRefreshingMissingDays || costTracker.isScanning
    let scanDate = costTracker.lastScanDate
    presentDetail(id: snapshot.id) { isPresented in
      // A selected account may spend a credit. Follow its refreshed metrics
      // so the panel cannot offer the same credit again after redemption.
      let current = isSelected
        ? Self.selectedSnapshot(id: snapshot.id, snapshots: snapshots, reports: setupReports)
        : snapshot
      guard let current else { return AnyView(EmptyView()) }
      return AnyView(
        MenuBarProviderDetailContent(
          snapshot: current,
          isSelected: isSelected,
          dailyUsage: series,
          isRefreshingUsage: isRefreshing,
          costScanDate: scanDate,
          isPresented: isPresented
        )
      )
    }
  }

  /// How many cards the popover is currently drawing for one provider. Anything
  /// above one means the panel's figures are the provider's total, not this
  /// card's account, which the chart says out loud rather than implying.
  /// Delegates to `accountCardCount(for:)` so a shared-branding sub-pool card
  /// (Cursor's Grok Bot) never inflates this into a false multi-account claim.
  private func accountCardCount(for service: ServiceType) -> Int {
    snapshots.accountCardCount(for: service)
  }

  /// Provider-card hover owns the hover column together with the column's own
  /// hover region. Leaving both closes it; crossing the small gap between them
  /// is covered by a short deferred dismiss.
  private func hoverProviderDetailChanged(_ snapshot: ProviderSnapshot, isHovered: Bool) {
    hoverOwnership.updateSource(id: snapshot.id, isHovered: isHovered)
    if isHovered,
       ProviderCardPresentation.allowsDetailNavigation(hasSelectionHandler: true, snapshot: snapshot),
       !(detail?.id == snapshot.id && detailPresented) {
      openProviderDetail(snapshot)
    }
    reconcileDetailDismissal()
  }

  private func openProviderErrors(_ snapshots: [ProviderSnapshot]) {
    presentDetail(id: PopoverCardID.providerErrors) { isPresented in
      AnyView(MenuBarErrorDetailContent(snapshots: snapshots, isPresented: isPresented))
    }
  }

  private func hoverProviderErrorsChanged(_ snapshots: [ProviderSnapshot], isHovered: Bool) {
    hoverOwnership.updateSource(id: PopoverCardID.providerErrors, isHovered: isHovered)
    if isHovered { openProviderErrors(snapshots) }
    reconcileDetailDismissal()
  }

  /// Stay Awake, Session Wake, Refresh and Dashboard own no detail panel, so pointing at
  /// one closes whichever panel is open (after the usual short grace period).
  private func hoverControlChanged(id: String, isHovered: Bool) {
    hoverOwnership.updateSource(id: id, isHovered: isHovered)
    reconcileDetailDismissal()
  }

  private func hoverStatusDetailChanged(_ isHovered: Bool) {
    hoverOwnership.updateSource(id: PopoverCardID.providerStatus, isHovered: isHovered)
    if isHovered { openStatusDetail() }
    reconcileDetailDismissal()
  }

  private func setDetailHovered(_ isHovered: Bool, id: String) {
    guard detail?.id == id else { return }
    hoverOwnership.updateDetail(id: id, isHovered: isHovered)
    reconcileDetailDismissal()
  }

  private func reconcileDetailDismissal() {
    dismissTask?.cancel()
    dismissTask = nil
    guard detailPresented, let id = detail?.id, hoverOwnership.shouldDismiss(detailID: id) else { return }
    dismissTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 140_000_000)
      guard !Task.isCancelled, detail?.id == id, hoverOwnership.shouldDismiss(detailID: id) else { return }
      closeDetail()
    }
  }

  /// Opens the hover column idempotently, top-aligned with the popover
  /// card that opened it.
  private func presentDetail(id: String, make: @escaping (Bool) -> AnyView) {
    dismissTask?.cancel()
    dismissTask = nil
    if let current = detail, current.id == id, detailPresented {
      detail = DetailPresentation(id: id, topInset: current.topInset, make: make)
      return
    }

    removeTask?.cancel()
    removeTask = nil
    let source = cardFrameBox.frames[id]
    detail = DetailPresentation(
      id: id,
      topInset: max(0, source?.minY ?? 0),
      make: make
    )
    detailPresented = true
    notifyContentSize()
  }

  /// Plays the cards' exit, then drops the column and gives the width back.
  private func closeDetail() {
    detailPresented = false
    removeTask?.cancel()
    removeTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 160_000_000)
      guard !Task.isCancelled else { return }
      detail = nil
      detailHeight = 0
      notifyContentSize()
    }
  }

  private func resetDetail() {
    dismissTask?.cancel()
    removeTask?.cancel()
    detail = nil
    detailPresented = false
    detailHeight = 0
    hoverOwnership = PopoverHoverOwnership()
    notifyContentSize()
  }

  private func configureMenuWindow(_ window: NSWindow?) {
    guard let window else { return }
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
  }
}

private struct DetailHeightPreferenceKey: PreferenceKey {
  static var defaultValue: CGFloat = 0

  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

private struct MenuContentHeightPreferenceKey: PreferenceKey {
  static var defaultValue: CGFloat = 0

  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

/// The popover's own surface: the palette ground with a hairline edge. No
/// glass, so the vials read the same over any wallpaper.
private struct PopoverShellBackground: View {
  @Environment(\.meterBarThemeTokens)
  private var themeTokens

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: MeterBarTheme.Radius.shell, style: .continuous)
    if let themeTokens {
      shape
        .fill(themeTokens.ground.color)
        .overlay(shape.strokeBorder(themeTokens.ink.color.opacity(0.12), lineWidth: 1))
    }
  }
}
