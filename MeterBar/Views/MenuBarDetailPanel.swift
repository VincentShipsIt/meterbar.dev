import AppKit
import MeterBarShared
import SwiftUI

struct MeterBarMenuWindowAccessor: NSViewRepresentable {
  let onResolve: (NSWindow?) -> Void

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async { onResolve(view.window) }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    DispatchQueue.main.async { onResolve(nsView.window) }
  }
}

@MainActor
final class MeterBarMenuDetailPanel {
  static let shared = MeterBarMenuDetailPanel()

  private var panel: NSPanel?

  /// Bumped on every `present()`/`dismiss()`. A deferred fade-out completion
  /// only orders the panel out if the token still matches, so re-presenting the
  /// card (e.g. hovering to another row) cancels the pending hide.
  private var presentationToken = 0

  /// Whether present/dismiss animate. Honors Reduce Motion; overridable in tests.
  var motionEnabled = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

  /// Hover ownership spans two separate windows with a 12pt gap between them.
  /// A short deferred close lets the pointer cross that gap without flashing
  /// the detail panel closed, while still dismissing as soon as it owns neither
  /// the source card nor the detail surface.
  private var sourceIsHovered = false
  private var detailIsHovered = false
  private var hoverDismissTask: Task<Void, Never>?
  private var hoverDismissAction: (() -> Void)?

  /// Presents the detail card next to `anchor`. `preferredTopY` (screen
  /// coordinates) top-aligns the card with the row that opened it; without it
  /// the card aligns with the anchor's top edge.
  func present(anchor: NSWindow, content: AnyView, preferredTopY: CGFloat? = nil) {
    let width = MeterBarMenuDetailPanelLayout.detailWidth
    let panel = ensurePanel()
    panel.level = anchor.level
    let measuringView = NSHostingView(
      rootView: content
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    )

    let anchorFrame = anchor.frame
    let visibleFrame = anchor.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? anchorFrame
    let frame = MeterBarMenuDetailPanelLayout.panelFrame(
      anchorFrame: anchorFrame,
      visibleFrame: visibleFrame,
      measuredHeight: measuringView.fittingSize.height,
      preferredTopY: preferredTopY
    )

    panel.contentView = NSHostingView(
      rootView: HoverColumnViewport(maximumHeight: frame.height) { content }
        .frame(width: frame.width, height: frame.height)
        .onHover { [weak self] isHovered in
          self?.setDetailHovered(isHovered)
        }
    )
    // No shell clipping: the hover is a stack of free-standing glass cards, and a
    // 24pt mask on the window would shave the outer cards' corners.

    let wasVisible = panel.isVisible
    // Cancel any pending fade-out so re-presenting doesn't get ordered out.
    presentationToken &+= 1

    guard motionEnabled else {
      panel.alphaValue = 1
      panel.setFrame(frame, display: true)
      panel.orderFront(nil)
      return
    }

    if wasVisible {
      // Already on screen (moving between rows): glide the frame and make sure
      // the alpha is restored in case a fade-out was mid-flight.
      NSAnimationContext.runAnimationGroup { context in
        context.duration = MeterBarTheme.Motion.panelResize
        panel.animator().setFrame(frame, display: true)
        panel.animator().alphaValue = 1
      }
    } else {
      panel.alphaValue = 0
      panel.setFrame(frame, display: true)
      panel.orderFront(nil)
      NSAnimationContext.runAnimationGroup { context in
        context.duration = MeterBarTheme.Motion.panelFadeIn
        panel.animator().alphaValue = 1
      }
    }
  }

  func dismiss() {
    guard let panel, panel.isVisible else { return }
    resetHoverOwnership()
    presentationToken &+= 1
    let token = presentationToken

    guard motionEnabled else {
      panel.orderOut(nil)
      panel.alphaValue = 1
      return
    }

    NSAnimationContext.runAnimationGroup({ context in
      context.duration = MeterBarTheme.Motion.panelFadeOut
      panel.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        // Skip if a newer present/dismiss superseded this fade-out.
        guard let self, self.presentationToken == token else { return }
        panel.orderOut(nil)
        panel.alphaValue = 1
      }
    })
  }

  func owns(window: NSWindow?) -> Bool {
    guard let window, let panel else { return false }
    return window === panel
  }

  private func setDetailHovered(_ isHovered: Bool) {
    detailIsHovered = isHovered
    reconcileHoverDismissal()
  }

  private func reconcileHoverDismissal() {
    hoverDismissTask?.cancel()
    hoverDismissTask = nil

    guard MeterBarMenuDetailHoverPolicy.shouldDismiss(
      sourceIsHovered: sourceIsHovered,
      detailIsHovered: detailIsHovered
    ), panel?.isVisible == true else { return }

    hoverDismissTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 140_000_000)
      guard let self, !Task.isCancelled, !self.sourceIsHovered, !self.detailIsHovered else { return }
      let onDismiss = self.hoverDismissAction
      self.dismiss()
      onDismiss?()
    }
  }

  private func resetHoverOwnership() {
    hoverDismissTask?.cancel()
    hoverDismissTask = nil
    sourceIsHovered = false
    detailIsHovered = false
    hoverDismissAction = nil
  }

  private func ensurePanel() -> NSPanel {
    if let panel { return panel }
    let panel = KeyableMenuPanel(
      contentRect: NSRect(x: 0, y: 0, width: 340, height: 360),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isFloatingPanel = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    self.panel = panel
    return panel
  }
}

enum MeterBarMenuDetailHoverPolicy {
  static func shouldDismiss(sourceIsHovered: Bool, detailIsHovered: Bool) -> Bool {
    !sourceIsHovered && !detailIsHovered
  }
}

enum MeterBarMenuDetailPanelLayout {
  static let detailWidth: CGFloat = 340
  static let cornerRadius = MeterBarTheme.companionShellRadius
  static let minDetailHeight: CGFloat = 120
  /// Gap of the standalone panel frame; the live hover now shares the popover
  /// window and uses `MenuBarPopoverGeometry.detailGap`.
  static let panelGap: CGFloat = 8
  static let screenPadding: CGFloat = 8

  /// Screen frame for the detail card: left of the anchor with a gap,
  /// top-aligned with `preferredTopY` (or the anchor's top), clamped to the
  /// visible frame. All rects use AppKit screen coordinates.
  static func panelFrame(
    anchorFrame: CGRect,
    visibleFrame: CGRect,
    measuredHeight: CGFloat,
    preferredTopY: CGFloat? = nil
  ) -> CGRect {
    let maxHeight = max(minDetailHeight, visibleFrame.height - (screenPadding * 2))
    let height = min(max(measuredHeight, minDetailHeight), maxHeight)
    let desiredTop = preferredTopY ?? anchorFrame.maxY
    let topY = min(desiredTop, visibleFrame.maxY - screenPadding)
    let y = max(visibleFrame.minY + screenPadding, topY - height)
    return CGRect(
      x: anchorFrame.minX - detailWidth - panelGap,
      y: y,
      width: detailWidth,
      height: height
    )
  }
}

struct MenuBarProviderDetailContent: View {
  let snapshot: ProviderSnapshot
  let isSelected: Bool

  /// The hovered provider's trailing week, passed in already bucketed.
  ///
  /// A plain value rather than a `CostTracker` lookup, matching
  /// ``TokenActivityCard``: this panel is hosted directly in
  /// `MenuBarDetailPanelLayoutTests`, and reaching for the scanner singleton
  /// would drag it into every one of those tests. `nil` means the caller has no
  /// series to offer, and the panel simply omits the strip — which is what the
  /// layout tests exercise.
  let dailyUsage: ProviderDailyUsageSeries?
  let isRefreshingUsage: Bool
  /// `CostTracker.lastScanDate` — the cost-scan pipeline's own freshness,
  /// independent of the quota poll `snapshot.updatedAt` reflects. `nil` means
  /// no cost scan has ever run. See `CostScanFreshnessNote` (#530).
  let costScanDate: Date?
  /// False plays the cards' exit. The hosting column clears the content once it
  /// has finished.
  let isPresented: Bool

  @ObservedObject private var menuBarDisplayPreferences = MenuBarDisplayPreferencesStore.shared

  init(
    snapshot: ProviderSnapshot,
    isSelected: Bool = false,
    dailyUsage: ProviderDailyUsageSeries? = nil,
    isRefreshingUsage: Bool = false,
    costScanDate: Date? = nil,
    isPresented: Bool = true
  ) {
    self.snapshot = snapshot
    self.isSelected = isSelected
    self.dailyUsage = dailyUsage
    self.isRefreshingUsage = isRefreshingUsage
    self.costScanDate = costScanDate
    self.isPresented = isPresented
  }

  /// Distinguishes the sparkline's cost-scan freshness from the header's
  /// quota-poll freshness. Exposed (not private) so it can be asserted
  /// directly against the cost-scan wiring.
  var costScanFreshnessNote: CostScanFreshnessNote {
    CostScanFreshnessNote(quotaPollUpdatedAt: snapshot.updatedAt, costScanDate: costScanDate)
  }

  private var detailLimits: [SnapshotLimit] {
    snapshot.detailLimits
  }

  /// One line of the hover panel: a Session or Weekly window drawn as its bar
  /// with the annotated runway chart under it, or any other limit as the plain
  /// detail bar.
  enum DetailRow {
    case runway(SnapshotLimit)
    case bar(SnapshotLimit)

    var limit: SnapshotLimit {
      switch self {
      case .runway(let limit), .bar(let limit): limit
      }
    }

    var isRunway: Bool {
      if case .runway = self { true } else { false }
    }
  }

  /// The popover keeps bars; the hover is where the charts live. Every limit
  /// that can be projected becomes a runway, in the card's own order, and the
  /// rest (estimated, no window, credits, model and review windows) stay bars.
  static func rows(for limits: [SnapshotLimit], now: Date = Date()) -> [DetailRow] {
    limits.map { RunwayContent.isEligible($0, now: now) ? .runway($0) : .bar($0) }
  }

  /// The three-line key is shown once, and only when a chart is on screen.
  static func showsRunwayLegend(for rows: [DetailRow]) -> Bool {
    rows.contains { $0.isRunway }
  }

  /// One free-standing card of the hover, in reading order.
  ///
  /// The hover used to be a single glass shell with the header, every window and
  /// the weekly strip drawn flat inside it. Each block is now its own card so
  /// the sections separate cleanly and no card nests inside another surface.
  enum DetailCard: Hashable {
    /// Every window as a small tile ("Session · 81% left"), side by side, so
    /// the hover opens with the same reading the popover tile gave.
    case windowTiles
    /// The provider's failing and warning readiness checks, in full, with the
    /// way to fix each. The popover card only says "Action needed".
    case issues
    /// A limit window. `showsLegend` is true on exactly one runway card, the
    /// last, so the three-line key appears once under the final chart.
    case limit(id: String, isRunway: Bool, showsLegend: Bool)
    case blockingReset
    case empty
    case badges
    case dailyUsage
    case footer
  }

  /// The ordered cards for a snapshot. Pure so the layout rules are asserted
  /// without hosting a view.
  static func cards(
    limits: [SnapshotLimit],
    hasExhaustedLimit: Bool,
    hasBadges: Bool,
    showsDailyUsage: Bool,
    hasIssues: Bool = false,
    hasProviderStatus: Bool = false,
    hasExtraUsage: Bool = false,
    showsQuotaReset: Bool = true,
    showsWindowTiles: Bool = false,
    now: Date = Date()
  ) -> [DetailCard] {
    var cards: [DetailCard] = []
    if hasIssues { cards.append(.issues) }
    if showsWindowTiles, !limits.isEmpty, !(hasExhaustedLimit && showsQuotaReset) {
      cards.append(.windowTiles)
    }
    if limits.isEmpty {
      // With issues listed, they already say why there is no data.
      if !hasIssues { cards.append(.empty) }
    } else if hasExhaustedLimit && showsQuotaReset {
      cards.append(.blockingReset)
    } else {
      let rows = Self.rows(for: limits, now: now)
      let lastRunwayID = showsQuotaReset ? rows.last(where: { $0.isRunway })?.limit.id : nil
      cards += rows.map { row in
        .limit(id: row.limit.id, isRunway: showsQuotaReset && row.isRunway, showsLegend: row.limit.id == lastRunwayID)
      }
    }
    if showsDailyUsage { cards.append(.dailyUsage) }
    if hasBadges { cards.append(.badges) }
    if hasExtraUsage || hasProviderStatus { cards.append(.footer) }
    return cards
  }

  @Environment(\.accessibilityReduceMotion)
  private var reduceMotion

  var showsResetCard: Bool {
    isSelected && snapshot.hasExhaustedLimit && snapshot.displayedResetCreditsAvailable != nil
  }

  private var badges: ProviderStatusBadges {
    ProviderStatusBadges(
      snapshot: snapshot,
      includesExtraUsage: false,
      includesResetCredits: isSelected && !showsResetCard
    )
  }

  private var showsDailyUsage: Bool {
    dailyUsage?.showsInOverview ?? false
  }

  private var orderedCards: [DetailCard] {
    Self.cards(
      limits: detailLimits,
      hasExhaustedLimit: snapshot.hasExhaustedLimit,
      hasBadges: badges.hasContent,
      showsDailyUsage: showsDailyUsage,
      hasIssues: !snapshot.issues.isEmpty,
      hasProviderStatus: snapshot.service.hasStatusPage,
      hasExtraUsage: snapshot.displayedExtraUsage != nil,
      showsQuotaReset: snapshot.showsQuotaReset,
      showsWindowTiles: true
    )
  }

  var body: some View {
    cardStack.frame(maxWidth: .infinity, alignment: .topLeading)
  }

  private var cardStack: some View {
    let cards = orderedCards
    return VStack(alignment: .leading, spacing: MenuBarPopoverGeometry.cardGap) {
      ForEach(cards, id: \.self) { card in
        if card == .blockingReset && showsResetCard {
          ProviderStatusCard(snapshot: snapshot)
        } else if card == .windowTiles {
          // Each window is its own tile; wrapping them in a card would nest
          // surfaces.
          HoverWindowTiles(
            limits: detailLimits,
            accentColor: snapshot.accentColor,
            revealed: isPresented,
            reduceMotion: reduceMotion
          )
        } else {
          HoverCardSurface(
            revealed: isPresented,
            reduceMotion: reduceMotion,
            compact: card == .badges || card == .footer
          ) {
            content(for: card)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }

  @ViewBuilder
  private func content(for card: DetailCard) -> some View {
    switch card {
    case .issues:
      VStack(alignment: .leading, spacing: 9) {
        // Two reports can share a check id, so rows are keyed by position.
        ForEach(Array(snapshot.issues.enumerated()), id: \.offset) { _, check in
          ReadinessCheckRow(
            check: check,
            compact: true,
            recoveryAction: { UsageDashboardWindowController.shared.showRecoverySettings(for: snapshot.service) }
          )
        }
      }
    case .windowTiles:
      EmptyView()
    case .limit(let id, let isRunway, let showsLegend):
      if let limit = detailLimits.first(where: { $0.id == id }) {
        VStack(alignment: .leading, spacing: 10) {
          if isRunway {
            // The window tiles above already state the figure; the chart
            // card only needs to name its window.
            HStack {
              Text(limit.localizedTitle)
                .font(.caption)
                .fontWeight(.semibold)
              Spacer(minLength: 6)
              Text(LocalizedUsageFormat.percentLeft(limit.usageLimit))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
          } else {
            LimitRow(
              limit: limit,
              accentColor: snapshot.accentColor,
              density: .detail,
              resetTimeFormat: menuBarDisplayPreferences.resetTimeFormat,
              showsReset: snapshot.showsQuotaReset
            )
          }
          if isRunway {
            RunwayView(limit: limit, accentColor: snapshot.accentColor, showsFooter: false)
          }
          if showsLegend {
            RunwayLegend(accentColor: snapshot.accentColor)
          }
        }
      }
    case .blockingReset:
      BlockingLimitResetCounter(
        windows: snapshot.resetWindows,
        accentColor: snapshot.accentColor,
        format: menuBarDisplayPreferences.resetTimeFormat
      )
    case .empty:
      Text(snapshot.emptyDetail)
        .font(.caption)
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    case .badges:
      badges
    case .footer:
      MenuBarProviderDetailFooter(service: snapshot.service, extraUsage: snapshot.displayedExtraUsage)
    case .dailyUsage:
      if let dailyUsage {
        // The week behind the windows above: reading top to bottom is now, then
        // the recent past.
        ProviderDailyUsageSparkline(
          series: dailyUsage,
          accentColor: snapshot.accentColor,
          isRefreshing: isRefreshingUsage,
          scanFreshness: costScanFreshnessNote
        )
      }
    }
  }
}

/// The hover's opening row: every window as a small tile with its figure
/// spelled out ("81% left") and when it resets or runs out.
struct HoverWindowTiles: View {
  let limits: [SnapshotLimit]
  let accentColor: Color
  let revealed: Bool
  let reduceMotion: Bool

  /// Three across fit the hover's width; more wrap onto another row.
  static let columns = 3

  static func rows(_ limits: [SnapshotLimit]) -> [[SnapshotLimit]] {
    stride(from: 0, to: limits.count, by: columns).map { start in
      Array(limits[start..<min(start + columns, limits.count)])
    }
  }

  var body: some View {
    let rows = Self.rows(limits)
    VStack(spacing: MenuBarPopoverGeometry.cardGap) {
      ForEach(0..<rows.count, id: \.self) { index in
        HStack(alignment: .top, spacing: MenuBarPopoverGeometry.cardGap) {
          ForEach(rows[index]) { limit in
            HoverCardSurface(revealed: revealed, reduceMotion: reduceMotion) {
              TimelineView(
                .periodic(from: ResetCountdownSchedule.anchor, by: ResetCountdownSchedule.interval)
              ) { timeline in
                tile(limit, now: timeline.date)
              }
            }
          }
        }
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func tile(_ limit: SnapshotLimit, now: Date) -> some View {
    let tone = PopoverTileContent.tone(for: limit.usageLimit)
    let line = Self.detailLine(for: limit, now: now)
    return VStack(alignment: .leading, spacing: 3) {
      Text(limit.localizedTitle)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      Text(Self.figureText(for: limit))
        .font(.system(size: 17, weight: .bold, design: .rounded))
        .foregroundStyle(tone == .critical ? MeterBarTheme.danger : Color.primary)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.6)
      if let line {
        Text(line.text)
          .font(.caption2)
          .foregroundStyle(line.isShortfall ? MeterBarTheme.danger : Color.secondary)
          .lineLimit(2)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(limit.localizedAccessibilityLabel)
    .accessibilityValue([Self.figureText(for: limit), line?.text].compactMap { $0 }.joined(separator: ". "))
  }

  /// "81% left" for a measured window; the amount left for credits.
  static func figureText(for limit: SnapshotLimit) -> String {
    switch limit.usageLimit.reading {
    case .measured:
      LocalizedUsageFormat.percentLeft(limit.usageLimit)
    case .remainder, .allowance:
      LocalizedUsageFormat.amountLeft(limit.usageLimit.formattedCreditRemainder)
    case .unlimited:
      "Unlimited"
    }
  }

  /// "Out by Tue 9 AM", "Lasts until reset", or "Resets in 3h 10m".
  static func detailLine(for limit: SnapshotLimit, now: Date) -> (text: String, isShortfall: Bool)? {
    if let runway = RunwayContent(limit: limit.usageLimit, now: now) {
      return (runway.headline, runway.outlook == .shortfall)
    }
    if let reset = limit.usageLimit.resetTime, reset > now {
      return ("Resets in \(UsageDurationText.short(seconds: reset.timeIntervalSince(now)))", false)
    }
    return nil
  }
}

/// Stable glass cards with a brief fade and no geometry animation.
struct HoverCardSurface<Content: View>: View {
  let revealed: Bool
  let reduceMotion: Bool
  let compact: Bool
  let content: Content
  @Environment(\.meterBarThemeTokens)
  private var themeTokens

  // Explicit: the private environment storage would lower the memberwise
  // initializer to file-private, and status hovers build these elsewhere.
  init(
    revealed: Bool,
    reduceMotion: Bool,
    compact: Bool = false,
    @ViewBuilder content: () -> Content
  ) {
    self.revealed = revealed
    self.reduceMotion = reduceMotion
    self.compact = compact
    self.content = content()
  }

  var body: some View {
    surfaced(
      content
        .padding(.horizontal, MeterBarTheme.CardPadding.popover.value)
        .padding(.vertical, compact ? 6 : MeterBarTheme.CardPadding.popover.value)
        .frame(maxWidth: .infinity, minHeight: compact ? 30 : nil, alignment: .topLeading)
    )
      .opacity(revealed ? 1 : 0)
      .allowsHitTesting(revealed)
      .accessibilityHidden(!revealed)
      .animation(MeterBarTheme.Motion.resolve(.easeOut(duration: 0.12), reduceMotion: reduceMotion), value: revealed)
  }

  /// Palette surface when themed, glass otherwise.
  @ViewBuilder
  private func surfaced(_ view: some View) -> some View {
    if let themeTokens {
      view.background(
        themeTokens.surface.color,
        in: RoundedRectangle(cornerRadius: MeterBarTheme.Radius.card, style: .continuous)
      )
    } else {
      view.meterBarGlassCard()
    }
  }
}

/// One scrolling boundary for every hover surface. Content is measured inside
/// the scroll view so a screen-sized viewport never clips an oversized footer.
struct HoverColumnViewport<Content: View>: View {
  let maximumHeight: CGFloat
  @ViewBuilder let content: Content
  @State private var contentHeight: CGFloat?

  static func height(contentHeight: CGFloat, maximumHeight: CGFloat) -> CGFloat {
    max(1, min(contentHeight, maximumHeight))
  }

  var body: some View {
    ScrollView {
      content
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
          Color.clear.preference(key: HoverContentHeightPreferenceKey.self, value: proxy.size.height)
        })
    }
    .scrollContentBackground(.hidden)
    .scrollDisabled((contentHeight ?? 0) <= maximumHeight)
    .frame(height: Self.height(contentHeight: contentHeight ?? maximumHeight, maximumHeight: maximumHeight))
    .onPreferenceChange(HoverContentHeightPreferenceKey.self) { height in
      guard height > 0, contentHeight == nil || abs(height - (contentHeight ?? 0)) > 1 else { return }
      contentHeight = height
    }
  }
}

private struct HoverContentHeightPreferenceKey: PreferenceKey {
  static var defaultValue: CGFloat = 0

  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

struct MenuBarErrorDetailContent: View {
  let snapshots: [ProviderSnapshot]
  let isPresented: Bool
  @Environment(\.accessibilityReduceMotion)
  private var reduceMotion

  var body: some View {
    cards
  }

  private var cards: some View {
    VStack(spacing: MenuBarPopoverGeometry.cardGap) {
      ForEach(snapshots) { snapshot in
        HoverCardSurface(revealed: isPresented, reduceMotion: reduceMotion) {
          VStack(alignment: .leading, spacing: 10) {
            ProviderCardHeader(snapshot: snapshot)
            if snapshot.hasExhaustedLimit, snapshot.showsQuotaReset {
              BlockingLimitResetCounter(
                windows: snapshot.resetWindows,
                accentColor: snapshot.accentColor,
                format: MenuBarDisplayPreferencesStore.shared.resetTimeFormat
              )
            }
            if snapshot.issues.isEmpty {
              Text(snapshot.emptyDetail).font(.caption).foregroundStyle(.secondary)
              Button("Open provider settings") {
                UsageDashboardWindowController.shared.showRecoverySettings(for: snapshot.service)
              }
                .font(.caption)
            } else {
              ForEach(Array(snapshot.issues.enumerated()), id: \.offset) { _, check in
                ReadinessCheckRow(check: check, compact: true) {
                  UsageDashboardWindowController.shared.showRecoverySettings(for: snapshot.service)
                }
              }
            }
          }
        }
      }
    }
  }
}

// The detail-panel limit row is now `LimitRow(density: .detail)` — see
// MeterBar/Views/Components/LimitRow.swift, which selects the fuller footer
// without changing the row's chrome.
