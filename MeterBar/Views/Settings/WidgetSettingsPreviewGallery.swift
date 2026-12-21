import MeterBarShared
import SwiftUI

// MARK: - Preview gallery

enum WidgetSettingsPreviewAppearance: String, CaseIterable, Equatable, Identifiable {
    case light
    case dark
    case accented
    case grayscale

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        case .accented: return "Accented"
        case .grayscale: return "Grayscale"
        }
    }

    var colorScheme: ColorScheme {
        self == .dark ? .dark : .light
    }

    var background: Color {
        switch self {
        case .light:
            return Color(white: 0.96)
        case .dark:
            return Color(white: 0.10)
        case .accented:
            return MeterBarTheme.appAccent.opacity(0.18)
        case .grayscale:
            return Color(white: 0.88)
        }
    }
}

struct WidgetSettingsPreviewGallery: View {
    let data: WidgetSettingsPreviewData
    let preferences: WidgetPreferences
    let appearance: WidgetSettingsPreviewAppearance

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Usage")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                preview(for: .small)
                preview(for: .medium)
            }
            preview(for: .large)

            Text("Burn Down")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                burnDownPreview(for: .small)
                burnDownPreview(for: .medium)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func preview(for family: WidgetPresentationFamily) -> some View {
        let presentation = WidgetPresentationPlanner.makePresentation(
            metrics: data.metrics,
            accountMetrics: data.accountMetrics,
            preferences: preferences,
            family: family,
            now: Date()
        )
        return VStack(alignment: .leading, spacing: 5) {
            Text(family.settingsTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            WidgetSettingsPreviewSurface(
                family: family,
                presentation: presentation,
                appearance: appearance
            )
        }
    }

    private func burnDownPreview(for family: WidgetPresentationFamily) -> some View {
        let presentation = WidgetBurnDownPlanner.makePresentation(
            metrics: data.metrics,
            accountMetrics: data.accountMetrics,
            preferences: preferences,
            family: family,
            now: Date()
        )
        return VStack(alignment: .leading, spacing: 5) {
            Text(family.settingsTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            WidgetSettingsBurnDownPreviewSurface(
                family: family,
                presentation: presentation,
                appearance: appearance
            )
        }
    }
}

struct WidgetSettingsBurnDownPreviewSurface: View {
    let family: WidgetPresentationFamily
    let presentation: WidgetBurnDownPresentation
    let appearance: WidgetSettingsPreviewAppearance

    private var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    /// The placeholder copy the widget shows for this state, in the reader's
    /// language — not the shared model's English `title`/`detail`, which would
    /// leave this preview speaking English beside a translated widget.
    var emptyStateText: WidgetSettingsPreviewEmptyStateText? {
        presentation.emptyState.map(WidgetSettingsPreviewEmptyStateText.init)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.stackSpacing) {
            if let emptyState = presentation.emptyState, let emptyStateText {
                WidgetSettingsPreviewParts.emptyState(emptyState, text: emptyStateText)
            } else if family == .small {
                if let row = presentation.rows.first {
                    WidgetSettingsBurnDownPreviewRow(row: row, family: family)
                }
                overflow
            } else {
                HStack(alignment: .top, spacing: metrics.stackSpacing) {
                    ForEach(presentation.rows) { row in
                        WidgetSettingsBurnDownPreviewRow(row: row, family: family)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if row.id != presentation.rows.last?.id {
                            Divider()
                        }
                    }
                }
                overflow
            }
        }
        .widgetSettingsPreviewChrome(family: family, metrics: metrics, appearance: appearance)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(family.settingsTitle) burn down widget preview")
    }

    private var overflow: some View {
        WidgetSettingsPreviewParts.overflow(hiddenRowCount: presentation.hiddenRowCount, metrics: metrics)
    }
}

struct WidgetSettingsBurnDownPreviewRow: View {
    let row: WidgetBurnDownRow
    let family: WidgetPresentationFamily

    private var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowSpacing + 2) {
            HStack(spacing: metrics.rowSpacing * 2) {
                ProviderLogoView(
                    kind: .forService(row.service),
                    size: metrics.iconSize,
                    foregroundColor: .primary
                )
                Text(row.accountName)
                    .font(.system(size: metrics.titleSize, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: metrics.rowSpacing)
            }
            Text(LocalizedUsageFormat.burnDownCountdownTitle(row.countdownKind))
                .font(.system(size: metrics.captionSize, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(countdownText)
                .font(.system(size: metrics.headlineSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Label(
                LocalizedUsageFormat.burnDownStageText(
                    stage: row.stage,
                    health: row.health,
                    fallback: row.stageText
                ),
                systemImage: row.stage.previewSymbolName
            )
                .font(.system(size: metrics.captionSize, weight: .semibold))
                .foregroundStyle(stageColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text("\(quotaTitleText) · \(quotaLeftText)")
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accountName)
        .accessibilityValue(row.accessibilityValueText)
    }

    /// The same localized quota title the widget draws — not the shared
    /// model's English `quotaTitle`, which would leave this preview speaking
    /// English beside a translated widget.
    var quotaTitleText: String {
        LocalizedUsageFormat.quotaTitle(for: row.row.quotaTitleKey)
    }

    /// The same countdown value the widget draws, fallback and all — the
    /// `"Unavailable"` sentinel check lives in `LocalizedUsageFormat` rather
    /// than being spelled out again here.
    var countdownText: String {
        LocalizedUsageFormat.burnDownCountdownText(
            kind: row.countdownKind,
            fallback: row.countdownText
        )
    }

    private var quotaLeftText: String {
        row.row.limit.map { LocalizedUsageFormat.percentLeft($0) }
            ?? LocalizedUsageFormat.unavailable()
    }

    private var stageColor: Color {
        row.isExhausted ? MeterBarTheme.danger : row.stage.previewColor
    }
}

/// The localized placeholder copy both Settings preview surfaces draw.
///
/// The widget extension renders its empty state through
/// `WidgetLocalizedContent`, which resolves against the widget bundle; the app
/// cannot link that type, so both targets read the same keys through the shared
/// `LocalizedUsageFormat` helpers instead.
struct WidgetSettingsPreviewEmptyStateText: Equatable {
    let title: String
    let detail: String

    init(_ state: WidgetPresentationEmptyState) {
        title = LocalizedUsageFormat.widgetEmptyTitle(state)
        detail = LocalizedUsageFormat.widgetEmptyDetail(state)
    }
}

/// The pieces both widget previews draw identically, so the usage and burn-down
/// previews cannot drift apart.
enum WidgetSettingsPreviewParts {
    /// The placeholder the widget shows for `state`, in the reader's language.
    @ViewBuilder
    static func emptyState(
        _ state: WidgetPresentationEmptyState,
        text: WidgetSettingsPreviewEmptyStateText
    ) -> some View {
        Spacer()
        Image(systemName: state == .noSelection ? "slider.horizontal.3" : "exclamationmark.triangle")
        Text(text.title)
            .font(.caption)
            .fontWeight(.semibold)
        Text(text.detail)
            .font(.caption2)
            .foregroundStyle(.secondary)
        Spacer()
    }

    /// "+N more" when the family hides rows.
    @ViewBuilder
    static func overflow(hiddenRowCount: Int, metrics: WidgetGlanceMetrics) -> some View {
        if hiddenRowCount > 0 {
            Label(
                "+\(hiddenRowCount) more",
                systemImage: "ellipsis.circle"
            )
            .font(.system(size: metrics.captionSize))
            .foregroundStyle(.secondary)
        }
    }
}

extension View {
    /// The widget-shaped frame, plate and appearance both previews sit in.
    func widgetSettingsPreviewChrome(
        family: WidgetPresentationFamily,
        metrics: WidgetGlanceMetrics,
        appearance: WidgetSettingsPreviewAppearance
    ) -> some View {
        padding(metrics.contentPadding)
            .frame(
                width: family.previewSize.width,
                height: family.previewSize.height,
                alignment: .topLeading
            )
            .background(appearance.background)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.primary.opacity(0.10), lineWidth: 1)
            }
            .environment(\.colorScheme, appearance.colorScheme)
            .saturation(appearance == .grayscale ? 0 : 1)
    }
}

/// A scale drawing of the widget, not a second design of it.
///
/// This preview used to be a third hand-rolled copy of the widget row, drawn at
/// its own 7/9pt sizes with an SF Symbol where the widget ships a logo — so it
/// showed the user a layout the widget did not draw. Every number and every
/// arrangement decision now comes from `WidgetGlance`, the same vocabulary the
/// extension reads.
struct WidgetSettingsPreviewSurface: View {
    let family: WidgetPresentationFamily
    let presentation: WidgetPresentation
    let appearance: WidgetSettingsPreviewAppearance

    /// The sizes the widget draws this family at.
    var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    /// The arrangement the widget picks for this family — hero on small, stacked
    /// rows everywhere else.
    var layout: WidgetGlanceLayout { WidgetGlance.layout(for: presentation, family: family) }

    /// See `WidgetSettingsBurnDownPreviewSurface.emptyStateText`.
    var emptyStateText: WidgetSettingsPreviewEmptyStateText? {
        presentation.emptyState.map(WidgetSettingsPreviewEmptyStateText.init)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.stackSpacing) {
            if let emptyState = presentation.emptyState, let emptyStateText {
                WidgetSettingsPreviewParts.emptyState(emptyState, text: emptyStateText)
            } else {
                switch layout {
                case let .hero(headline, supporting):
                    WidgetSettingsPreviewRow(row: headline, family: family)
                    ForEach(supporting) { row in
                        WidgetSettingsPreviewRailRow(row: row, metrics: metrics)
                    }
                case let .rows(rows):
                    ForEach(rows) { row in
                        WidgetSettingsPreviewRow(row: row, family: family)
                    }
                }
                WidgetSettingsPreviewParts.overflow(hiddenRowCount: presentation.hiddenRowCount, metrics: metrics)
                Spacer(minLength: 0)
            }
        }
        .widgetSettingsPreviewChrome(family: family, metrics: metrics, appearance: appearance)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(family.settingsTitle) widget preview")
    }
}

/// One provider row. Small stacks the number under the identity line so it can
/// take the tile; the wider families keep it on the same line as the name.
struct WidgetSettingsPreviewRow: View {
    let row: WidgetPresentationRow
    let family: WidgetPresentationFamily

    var metrics: WidgetGlanceMetrics { WidgetGlance.metrics(for: family) }

    /// The same localized quota title the widget draws — not the shared
    /// model's English `quotaTitle`, which would leave this preview speaking
    /// English beside a translated widget.
    var quotaTitleText: String {
        LocalizedUsageFormat.quotaTitle(for: row.quotaTitleKey)
    }

    private var isHero: Bool { family == .small }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowSpacing) {
            HStack(spacing: metrics.rowSpacing * 2) {
                ProviderLogoView(
                    kind: .forService(row.service),
                    size: metrics.iconSize,
                    foregroundColor: .primary
                )
                Text(row.accountName)
                    .font(.system(size: metrics.titleSize, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: metrics.rowSpacing)
                healthIndicator
                if !isHero {
                    summary
                }
            }

            if isHero {
                summary
            }

            if row.drawsDepletingBar {
                usageBar
            }
            caption
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.accountName)
        .accessibilityValue("\(quotaTitleText), \(accessibilitySummaryText)")
    }

    private var summary: some View {
        Text(summaryText)
            .font(.system(size: metrics.headlineSize, weight: .semibold, design: .rounded))
            .foregroundStyle(row.isBlocked ? MeterBarTheme.danger : Color.primary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(isHero ? 0.6 : 0.7)
    }

    private var summaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedBadge() : row.summaryText
    }

    private var accessibilitySummaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedAccessibility() : row.summaryText
    }

    /// Only what the bar's tint cannot say. A healthy row draws nothing here.
    @ViewBuilder private var healthIndicator: some View {
        switch row.health {
        case .healthy:
            EmptyView()
        case .stale:
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(MeterBarTheme.warning)
        case .unavailable:
            Image(systemName: "xmark.circle")
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(.secondary)
        }
    }

    /// A capsule with weight, tinted by status — the widget's bar, not the
    /// card's hairline `ProgressView`.
    private var usageBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(.quaternary)
                let filled = proxy.size.width * fraction
                if filled > 0 {
                    Capsule(style: .continuous)
                        .fill(row.usageStatus?.color ?? Color.secondary)
                        .frame(width: max(metrics.barHeight, filled))
                }
            }
        }
        .frame(height: metrics.barHeight)
        .accessibilityHidden(true)
    }

    private var fraction: Double {
        guard let value = row.progressValue, let total = row.progressTotal, total > 0 else { return 0 }
        return min(max(value / total, 0), 1)
    }

    private var caption: some View {
        HStack(spacing: metrics.captionSize / 2) {
            Text(quotaTitleText)
            if let resetTime = row.resetTime {
                Label {
                    Text(resetTime, style: .relative)
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            if let freshnessDate = row.freshnessDate {
                Label {
                    Text(freshnessDate, style: .relative)
                } icon: {
                    Image(systemName: "clock")
                }
            }
        }
        .font(.system(size: metrics.captionSize))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// What the hero displaced on the small family: one line per account, enough to
/// know they are fine without competing with the number above.
struct WidgetSettingsPreviewRailRow: View {
    let row: WidgetPresentationRow
    let metrics: WidgetGlanceMetrics

    /// Shared with the widget extension: compact rows have room for one
    /// identity, so an independently blocked sub-pool names the quota rather
    /// than making its healthy parent account sound exhausted.
    var compactIdentityText: String {
        LocalizedUsageFormat.widgetCompactIdentity(for: row)
    }

    var body: some View {
        HStack(spacing: metrics.rowSpacing) {
            ProviderLogoView(
                kind: .forService(row.service),
                size: metrics.captionSize,
                foregroundColor: .secondary
            )
            Text(compactIdentityText)
                .font(.system(size: metrics.captionSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: metrics.rowSpacing)
            Text(summaryText)
                .font(.system(size: metrics.captionSize, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(row.usageStatus?.color ?? .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(compactIdentityText)
        .accessibilityValue(accessibilitySummaryText)
    }

    private var summaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedBadge() : row.compactSummaryText
    }

    private var accessibilitySummaryText: String {
        row.isBlocked ? LocalizedUsageFormat.widgetBlockedAccessibility() : row.compactSummaryText
    }
}

extension WidgetPresentationFamily {
    var settingsTitle: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        }
    }

    var previewSize: CGSize {
        switch self {
        case .small: return CGSize(width: 150, height: 150)
        case .medium: return CGSize(width: 310, height: 150)
        case .large: return CGSize(width: 310, height: 300)
        }
    }
}

extension WidgetBurnDownStage {
    var previewColor: Color {
        switch self {
        case .onPace, .unavailable:
            return .secondary
        case .reserve:
            return MeterBarTheme.success
        case .deficit:
            return MeterBarTheme.warning
        }
    }

    var previewSymbolName: String {
        switch self {
        case .onPace:
            return "equal.circle.fill"
        case .reserve:
            return "arrow.down.right.circle.fill"
        case .deficit:
            return "arrow.up.right.circle.fill"
        case .unavailable:
            return "questionmark.circle"
        }
    }
}
