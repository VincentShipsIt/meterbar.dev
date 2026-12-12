import MeterBarShared
import SwiftUI

/// The popover's actions as one set of identical pills, pinned under the
/// providers: Stay awake, Status, Refresh, and Dashboard. Every pill is the
/// same height and shape, with its title and one detail line on the left and
/// its control on the right, so no action looks like a different kind of
/// thing from its neighbour.
struct PopoverActionPills: View {
    /// Two rows of `PopoverPillMetrics.height` with one gap, plus the bottom inset.
    static let height: CGFloat = PopoverPillMetrics.height * 2 + spacing + MenuBarPopoverGeometry.cardInset
    static let spacing: CGFloat = 8

    let updatedAt: Date?
    let isRefreshing: Bool
    let refresh: () -> Void
    let openDashboard: () -> Void
    let openStatusDetail: () -> Void
    var hoverStatusDetail: ((Bool) -> Void)?
    /// Hover on a pill that owns no detail panel, keyed by its `PopoverCardID`
    /// so a late exit from one pill cannot clear the next one's ownership.
    var hoverControl: ((String, Bool) -> Void)?

    var body: some View {
        Grid(horizontalSpacing: Self.spacing, verticalSpacing: Self.spacing) {
            GridRow {
                StayAwakePill()
                    .onHover { hoverControl?(PopoverCardID.stayAwake, $0) }
                ProviderStatusPill(openDetail: openStatusDetail, hoverChanged: hoverStatusDetail)
                    .reportPopoverCardFrame(id: PopoverCardID.providerStatus)
            }
            GridRow {
                refreshPill
                    .onHover { hoverControl?(PopoverCardID.refresh, $0) }
                dashboardPill
                    .onHover { hoverControl?(PopoverCardID.dashboard, $0) }
            }
        }
    }

    private var refreshPill: some View {
        Button(action: refresh) {
            TimelineView(
                .periodic(from: ResetCountdownSchedule.anchor, by: ResetCountdownSchedule.interval)
            ) { timeline in
                PopoverPill(
                    title: "Refresh",
                    detail: Self.freshnessText(updatedAt: updatedAt, isRefreshing: isRefreshing, now: timeline.date)
                ) {
                    RefreshingIcon(isRefreshing: isRefreshing)
                        .frame(width: 30, height: 30)
                        .pillBadge()
                }
            }
        }
        .buttonStyle(ProviderCardButtonStyle(cornerRadius: PopoverPillMetrics.height / 2))
        .help(isRefreshing ? "Refreshing usage" : "Refresh usage (⌘R)")
        .accessibilityLabel("Refresh")
        .accessibilityValue(isRefreshing ? "Refreshing" : "")
        .meterBarRefreshShortcut()
        .disabled(isRefreshing)
    }

    private var dashboardPill: some View {
        Button(action: openDashboard) {
            PopoverPill(title: "Dashboard", detail: "Limits, usage, settings") {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 30, height: 30)
                    .pillBadge()
            }
        }
        .buttonStyle(ProviderCardButtonStyle(cornerRadius: PopoverPillMetrics.height / 2))
        .help("Open Usage Dashboard")
        .accessibilityLabel("Open dashboard")
    }

    static func freshnessText(updatedAt: Date?, isRefreshing: Bool, now: Date) -> String {
        if isRefreshing { return "Refreshing…" }
        guard let updatedAt else { return "Not updated yet" }
        // The timeline ticks on a schedule, so a fetch that just landed can be
        // stamped after `now`: that is "just now", never "in 45 sec".
        guard now.timeIntervalSince(updatedAt) >= 60 else { return "Updated just now" }
        return "Updated \(UsageFormat.relative(updatedAt, to: now))"
    }
}

enum PopoverPillMetrics {
    static let height: CGFloat = 44
}

/// One action pill: title and detail on the left, a trailing control.
struct PopoverPill<Trailing: View>: View {
    let title: String
    let detail: String?
    let detailStyle: AnyShapeStyle
    let trailing: Trailing

    @Environment(\.meterBarThemeTokens)
    private var themeTokens

    // Explicit: the private environment storage would lower the memberwise
    // initializer to file-private.
    init(
        title: String,
        detail: String?,
        detailStyle: AnyShapeStyle = AnyShapeStyle(.secondary),
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.detail = detail
        self.detailStyle = detailStyle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption)
                    .fontWeight(.semibold)
                if let detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(detailStyle)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.leading, 14)
        .padding(.trailing, 7)
        .frame(maxWidth: .infinity, minHeight: PopoverPillMetrics.height, maxHeight: PopoverPillMetrics.height)
        .background(fill, in: Capsule(style: .continuous))
        .contentShape(Capsule(style: .continuous))
    }

    private var fill: Color {
        themeTokens?.surface.color ?? MeterBarTheme.Surface.content
    }
}

private struct PillBadge: ViewModifier {
    @Environment(\.meterBarThemeTokens)
    private var themeTokens

    func body(content: Content) -> some View {
        content.background(Circle().fill(themeTokens?.raised.color ?? Color.primary.opacity(0.08)))
    }
}

private extension View {
    /// The round well behind a pill's trailing icon.
    func pillBadge() -> some View {
        modifier(PillBadge())
    }
}

/// Stay Awake as a pill with a real switch. The detail line says whether a
/// session is actually being held.
struct StayAwakePill: View {
    @ObservedObject private var store: StayAwakeSettingsStore
    @ObservedObject private var manager: PowerAssertionManager

    @MainActor
    init(
        store: StayAwakeSettingsStore? = nil,
        manager: PowerAssertionManager? = nil
    ) {
        self.store = store ?? .shared
        self.manager = manager ?? .shared
    }

    private var detail: String {
        StayAwakeTileCopy.detail(
            isEnabled: store.isEnabled,
            isHeld: manager.isAssertionHeld,
            provider: manager.activeProvider?.shortName
        )
    }

    var body: some View {
        PopoverPill(
            title: "Stay awake",
            detail: detail,
            detailStyle: manager.isAssertionHeld ? AnyShapeStyle(MeterBarTheme.warning) : AnyShapeStyle(.secondary)
        ) {
            Toggle("Stay awake", isOn: Binding(get: { store.isEnabled }, set: { store.setEnabled($0) }))
                .labelsHidden()
                .meterBarSwitch()
                .padding(.trailing, 4)
        }
        .help("Keep the Mac awake while a session has quota")
        .accessibilityElement(children: .combine)
        .accessibilityValue(detail)
    }
}

enum StayAwakeTileCopy {
    static func detail(isEnabled: Bool, isHeld: Bool, provider: String?) -> String {
        if isHeld, let provider { return "Awake · \(provider)" }
        return isEnabled ? "On · waiting for quota" : "Off"
    }
}

/// Provider status pages reduced to one pill. Hover or click opens the full
/// per-provider list beside the popover.
struct ProviderStatusPill: View {
    @StateObject private var statusMonitor = ProviderStatusMonitor.shared

    let openDetail: () -> Void
    var hoverChanged: ((Bool) -> Void)?

    private var summary: ProviderStatusTileSummary {
        ProviderStatusTileSummary(
            reports: ServiceType.statusPageServices.compactMap { statusMonitor.reports[$0] },
            expectedCount: ServiceType.statusPageServices.count
        )
    }

    var body: some View {
        Button(action: openDetail) {
            PopoverPill(title: "Status", detail: summary.text) {
                Circle()
                    .fill(summary.issueCount > 0 ? MeterBarTheme.warning : MeterBarTheme.success)
                    .frame(width: 9, height: 9)
                    .frame(width: 30, height: 30)
                    .pillBadge()
            }
        }
        .buttonStyle(ProviderCardButtonStyle(cornerRadius: PopoverPillMetrics.height / 2))
        .help("Provider status")
        .accessibilityLabel("Provider status")
        .accessibilityValue(summary.text)
        .accessibilityHint("Show provider status details")
        .onHover { hoverChanged?($0) }
        .task { await statusMonitor.refreshAllIfNeeded() }
    }
}

/// "All operational", "Grok degraded", "2 issues", or "3 of 4 checked" while a
/// status page has not answered (a missing page is not a healthy one).
struct ProviderStatusTileSummary: Equatable {
    let text: String
    let issueCount: Int

    init(reports: [ProviderStatusReport], expectedCount: Int? = nil) {
        let issues = reports.filter(\.hasIssue)
        issueCount = issues.count
        if reports.isEmpty {
            text = "Checking…"
        } else if let only = issues.first, issues.count == 1 {
            text = "\(only.displayName) \(only.headline.lowercased())"
        } else if issues.count > 1 {
            text = "\(issues.count) issues"
        } else if let expectedCount, reports.count < expectedCount {
            text = "\(reports.count) of \(expectedCount) checked"
        } else {
            text = "All operational"
        }
    }
}
