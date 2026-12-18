import MeterBarShared
import SwiftUI

/// The Fill popover's provider area: a row of vials sized by `FillVialLayout`,
/// then a "Refilling" strip and a strip for accounts with no percentage.
/// Hovering or clicking a vial or chip opens the same detail column the tiles
/// opened, so the pace chart and the refill countdown live one gesture away.
struct FillVialStack: View {
    let snapshots: [ProviderSnapshot]
    /// The account whose detail column is open. Its tile stays lifted while
    /// the pointer is in the column.
    var selectedID: String?
    var onHoverChange: ((ProviderSnapshot, Bool) -> Void)?
    let onSelect: (ProviderSnapshot) -> Void

    @State private var hoveredID: String?

    // Explicit: the private state would lower the memberwise initializer.
    init(
        snapshots: [ProviderSnapshot],
        selectedID: String? = nil,
        onHoverChange: ((ProviderSnapshot, Bool) -> Void)? = nil,
        onSelect: @escaping (ProviderSnapshot) -> Void
    ) {
        self.snapshots = snapshots
        self.selectedID = selectedID
        self.onHoverChange = onHoverChange
        self.onSelect = onSelect
    }

    var body: some View {
        TimelineView(.periodic(from: ResetCountdownSchedule.anchor, by: ResetCountdownSchedule.interval)) { timeline in
            stack(now: timeline.date)
        }
    }

    private func stack(now: Date) -> some View {
        let items = snapshots.map { FillVialContent(snapshot: $0, now: now) }
        let plan = FillVialLayout.plan(for: items)
        let itemsByID = Dictionary(items.map { ($0.id, $0) }) { first, _ in first }
        let snapshotsByID = Dictionary(snapshots.map { ($0.id, $0) }) { first, _ in first }

        return VStack(spacing: MenuBarPopoverGeometry.cardGap) {
            if !plan.vialIDs.isEmpty {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: Self.tileGap, alignment: .top),
                        count: plan.columns
                    ),
                    spacing: Self.tileGap
                ) {
                    ForEach(plan.vialIDs, id: \.self) { id in
                        if let item = itemsByID[id], let snapshot = snapshotsByID[id] {
                            interactive(snapshot) {
                                FillVial(
                                    content: item,
                                    size: plan.size,
                                    accent: MeterBarTheme.vialAccent(for: item.service),
                                    isActive: id == selectedID || (id == hoveredID && Self.canSelect(snapshot))
                                )
                            }
                            // The tile draws its own hover and selection.
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if !plan.refillingChipIDs.isEmpty {
                strip(title: "Refilling", ids: plan.refillingChipIDs, items: itemsByID, snapshots: snapshotsByID)
            }
            if !plan.otherChipIDs.isEmpty {
                strip(title: nil, ids: plan.otherChipIDs, items: itemsByID, snapshots: snapshotsByID)
            }
        }
    }

    private func strip(
        title: String?,
        ids: [String],
        items: [String: FillVialContent],
        snapshots: [String: ProviderSnapshot]
    ) -> some View {
        DashboardTile(padding: .popover) {
            FillChipFlow(spacing: 6) {
                if let title {
                    Text(title)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 2)
                        .frame(height: 24)
                }
                ForEach(ids, id: \.self) { id in
                    if let item = items[id], let snapshot = snapshots[id] {
                        interactive(snapshot) {
                            FillChip(content: item, accent: MeterBarTheme.vialAccent(for: item.service))
                        }
                        .buttonStyle(ProviderCardButtonStyle(cornerRadius: 16))
                    }
                }
            }
        }
    }

    private static let tileGap: CGFloat = 6

    static func canSelect(_ snapshot: ProviderSnapshot) -> Bool {
        ProviderCardPresentation.allowsDetailNavigation(hasSelectionHandler: true, snapshot: snapshot)
            || (snapshot.hasExhaustedLimit && snapshot.displayedResetCreditsAvailable != nil)
    }

    /// Hover previews the detail column. Click reveals banked resets. Right-click carries the
    /// same card commands the tiles had.
    @ViewBuilder
    private func interactive<Label: View>(
        _ snapshot: ProviderSnapshot,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Group {
            if Self.canSelect(snapshot) {
                Button { onSelect(snapshot) } label: { label() }
                    .accessibilityHint("Show \(snapshot.title) details")
            } else {
                label()
            }
        }
        .onHover { isHovered in
            if isHovered {
                hoveredID = snapshot.id
            } else if hoveredID == snapshot.id {
                hoveredID = nil
            }
            onHoverChange?(snapshot, isHovered)
        }
        .providerCardContextMenu(ProviderCardCommands.standard(snapshot: snapshot))
        .reportPopoverCardFrame(id: snapshot.id)
    }
}

/// One vial tile: the share left on top, the vial, then the account and a
/// short outlook. Plan, the other window and full wording are in the tooltip
/// and VoiceOver; the detail column carries the charts.
struct FillVial: View {
    let content: FillVialContent
    let size: FillVialLayout.Size
    let accent: Color
    /// Hovered with something to open, or the account whose detail column is
    /// open. A tile that opens nothing must not look tappable.
    let isActive: Bool

    @Environment(\.meterBarThemeTokens)
    private var themeTokens

    // Explicit: the private environment storage would lower the memberwise
    // initializer to file-private, and tests host vials directly.
    init(content: FillVialContent, size: FillVialLayout.Size, accent: Color, isActive: Bool = false) {
        self.content = content
        self.size = size
        self.accent = accent
        self.isActive = isActive
    }

    private var metrics: (width: CGFloat, height: CGFloat, figure: CGFloat) {
        switch size {
        case .single: (84, 150, 40)
        case .pair: (72, 150, 32)
        case .triple: (60, 144, 28)
        case .regular: (46, 140, 22)
        case .compact: (36, 128, 17)
        }
    }

    private var ink: Color { themeTokens?.ink.color ?? .primary }

    private var outlookStyle: AnyShapeStyle {
        content.isShortfall ? AnyShapeStyle(MeterBarTheme.warning) : AnyShapeStyle(.secondary)
    }

    var body: some View {
        VStack(spacing: 5) {
            VStack(spacing: 0) {
                windowLabel(content.windowTitle ?? " ")
                figure
            }
            vial
            // Always two lines in fixed boxes, so every tile in a row is equally
            // tall even when a long one is scaled down.
            VStack(spacing: 1) {
                Text(content.vialName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ink)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.8)
                    .frame(height: 14)
                Text(content.shortOutlook ?? " ")
                    .font(.caption2)
                    .foregroundStyle(outlookStyle)
                    .minimumScaleFactor(0.8)
                    .frame(height: 13)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
        }
        .opacity(content.opacity)
        .padding(.vertical, MeterBarTheme.Spacing.sm)
        .padding(.horizontal, MeterBarTheme.Spacing.xs)
        .frame(maxWidth: .infinity)
        .modifier(FillVialTileSurface(isActive: isActive, recedes: content.opacity < 1, accent: accent))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.vialLabel)
        .accessibilityValue(content.accessibilityValue)
        .help(content.hoverText)
    }

    private func windowLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: 13)
    }

    private var figure: some View {
        let number = Text(verbatim: content.percentLeft.map { "\($0)" } ?? "–")
            .font(.system(size: metrics.figure, weight: .heavy, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(ink)
        let unit = Text("% left")
            .font(.system(size: max(9, metrics.figure * 0.32), weight: .semibold))
            .foregroundStyle(.secondary)
        // One text run, so "100% left" scales as a whole in a compact tile
        // instead of truncating the number.
        return Text("\(number)\(unit)")
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        // A fixed line box: a figure scaled down to fit "100" keeps the same
        // height, so its vial lines up with its neighbours.
        .frame(height: ceil(metrics.figure * 1.2), alignment: .bottom)
    }

    private var vial: some View {
        let shape = Capsule(style: .continuous)
        return ZStack(alignment: .bottom) {
            shape.fill(ink.opacity(0.06))
            switch content.state {
            case let .measured(fractionLeft, evenPaceLeft):
                VialLiquidView(fraction: fractionLeft, accent: accent, id: content.id)
                if let evenPaceLeft {
                    ZStack {
                        FillEvenPaceMarker()
                            .stroke(.black.opacity(0.35), style: StrokeStyle(lineWidth: 2.5, dash: [3, 3]))
                        FillEvenPaceMarker()
                            .stroke(ink.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                    }
                    .frame(height: 1.5)
                    .offset(y: -metrics.height * evenPaceLeft)
                    .accessibilityHidden(true)
                }
            case .refilling:
                VStack(spacing: 2) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: max(11, metrics.width * 0.3), weight: .semibold))
                    if let countdown = content.countdown {
                        Text(countdown)
                            .font(.system(size: 9.5, weight: .medium))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                    }
                }
                .foregroundStyle(ink)
                .padding(.horizontal, 3)
                .frame(maxHeight: .infinity)
            case .unmeasured:
                EmptyView()
            }
        }
        .frame(width: metrics.width, height: metrics.height)
        .clipShape(shape)
        .overlay(alignment: .bottom) {
            let diameter = min(30, metrics.width * 0.52)
            ProviderLogoView(
                kind: .forService(content.service),
                size: diameter * 0.7,
                foregroundColor: accent
            )
            // The bundled xAI wordmark is wide. ProviderLogoView uses a square frame.
            .scaleEffect(y: content.service == .xai ? 831.0 / 2176 : 1)
            .frame(width: diameter, height: diameter)
            .background(themeTokens?.ground.color ?? Color(nsColor: .windowBackgroundColor), in: Circle())
            .padding(.bottom, 7)
            .allowsHitTesting(false)
        }
        .overlay(shape.strokeBorder(ink.opacity(0.22), lineWidth: 1.5))
    }
}

/// The soft tile behind a vial. Empty accounts recede into the popover; the
/// active one lifts onto the raised fill with a quiet provider-coloured edge.
private struct FillVialTileSurface: ViewModifier {
    let isActive: Bool
    let recedes: Bool
    let accent: Color

    @Environment(\.meterBarThemeTokens)
    private var themeTokens
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MeterBarTheme.Radius.card, style: .continuous)
        content
            .background { shape.fill(fill) }
            .overlay { shape.strokeBorder(isActive ? accent.opacity(0.55) : .primary.opacity(0.06), lineWidth: 1) }
            .contentShape(shape)
            .animation(
                MeterBarTheme.Motion.resolve(MeterBarTheme.Motion.standard, reduceMotion: reduceMotion),
                value: isActive
            )
    }

    private var fill: Color {
        if isActive { return themeTokens?.raised.color ?? .primary.opacity(0.1) }
        let rest = themeTokens?.surface.color ?? .primary.opacity(0.05)
        return recedes ? rest.opacity(0.5) : rest
    }
}

/// The even-pace level: a horizontal line across the vial.
struct FillEvenPaceMarker: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// A refilling (or unmeasured) account as one capsule: provider colour, the
/// account, the countdown, and the refill clock.
struct FillChip: View {
    let content: FillVialContent
    let accent: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(accent).frame(width: 7, height: 7)
            // The title gives way first: a long account name truncates so the
            // countdown and the refill clock always stay readable.
            Text(content.displayTitle)
                .font(.caption)
                .lineLimit(1)
            if let countdown = content.countdown {
                Text(countdown)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .lineLimit(1)
                    .layoutPriority(1)
                if let clock = content.refillClock {
                    Text(clock)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            } else {
                Text(content.headline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .opacity(content.opacity)
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: 24)
        .overlay(Capsule(style: .continuous).strokeBorder(accent.opacity(0.65), lineWidth: 1.5))
        .contentShape(Capsule(style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.displayTitle)
        .accessibilityValue(
            [
                content.countdown.map { "Back in \($0)" } ?? content.caption ?? content.headline,
                content.refillClock,
            ].compactMap { $0 }.joined(separator: ", ")
        )
        .help(content.detail ?? "")
    }
}

/// Left-to-right chips that wrap onto new lines.
struct FillChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = Self.size(of: subviews[index], rowWidth: bounds.width)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    /// A chip's own (ideal) size, so chips sit side by side. Only a chip wider
    /// than the row is offered the row instead, so its title truncates rather
    /// than the chip overflowing the strip.
    private static func size(of subview: LayoutSubview, rowWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard rowWidth.isFinite, ideal.width > rowWidth else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: rowWidth, height: nil))
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = Self.size(of: subviews[index], rowWidth: width)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
