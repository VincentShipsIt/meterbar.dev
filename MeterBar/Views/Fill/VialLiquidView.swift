import MeterBarShared
import SwiftUI

extension MeterBarTheme {
    /// Separate the three blue provider marks when they sit side by side.
    static func vialAccent(for service: ServiceType) -> Color {
        switch service {
        case .xai:
            Color.adaptive(
                light: NSColor(srgbRed: 0.42, green: 0.24, blue: 0.75, alpha: 1),
                dark: NSColor(srgbRed: 0.75, green: 0.63, blue: 1, alpha: 1)
            )
        case .antigravity:
            Color.adaptive(
                light: NSColor(srgbRed: 0, green: 0.43, blue: 0.32, alpha: 1),
                dark: NSColor(srgbRed: 0.32, green: 0.87, blue: 0.70, alpha: 1)
            )
        case .claudeCode:
            Color.adaptive(
                light: NSColor(srgbRed: 0.68, green: 0.31, blue: 0.18, alpha: 1),
                dark: NSColor(srgbRed: 0.93, green: 0.57, blue: 0.41, alpha: 1)
            )
        default: accent(for: service)
        }
    }
}

// MARK: - VialLiquid

struct VialLiquid {
    let fraction: Double
    let phase: Double

    /// Whole wavelengths preserve the mean level. Taper at both ends so a
    /// full vial has no air gap and an empty vial has no liquid.
    func surfaceY(at x: Double, height: Double, stir: Double = 0) -> Double {
        let level = height * (1 - fraction)
        let amplitude = min(2 + stir, 0.45 * min(level, height - level))
        let angle = x * 2 * .pi
        return level + amplitude * (0.72 * sin(angle + phase) + 0.28 * sin(2 * angle - 1.3 * phase))
    }

    func draw(in context: inout GraphicsContext, size: CGSize, accent: Color, stir: Double) {
        let level = size.height * (1 - fraction)
        var surface = Path()
        for index in 0 ... 24 {
            let x = Double(index) / 24
            let point = CGPoint(x: x * size.width, y: surfaceY(at: x, height: size.height, stir: stir))
            if index == 0 {
                surface.move(to: point)
            } else {
                surface.addLine(to: point)
            }
        }
        var liquid = surface
        liquid.addLine(to: CGPoint(x: size.width, y: size.height))
        liquid.addLine(to: CGPoint(x: 0, y: size.height))
        liquid.closeSubpath()
        context.clip(to: liquid)
        context.fill(liquid, with: .color(accent))
        let center = CGPoint(
            x: size.width * (0.5 + 0.28 * sin(phase * 0.6)),
            y: level + (size.height - level) * (0.5 + 0.43 * sin(phase * 0.47))
        )
        context.fill(liquid, with: .radialGradient(
            Gradient(colors: [.white.opacity(0.23), .clear]),
            center: center,
            startRadius: 0,
            endRadius: size.width * 0.6
        ))
        context.stroke(surface, with: .color(.white.opacity(0.65)), lineWidth: 2)
        for index in 0 ..< (fraction < 0.4 ? 3 : 5) {
            let seed = Double(index)
            let cycle = phase / (6 + seed * 0.65) + seed * 0.618
            let progress = cycle - floor(cycle)
            let radius = 1 + Double(index % 3) * 0.55
            let x = size.width * (0.2 + 0.15 * seed) + (3 + stir) * sin(5 * progress + seed)
            let y = size.height - progress * (size.height - level)
            let bubble = Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            let opacity = sin(.pi * progress)
            context.fill(bubble, with: .color(.white.opacity(0.26 * opacity)))
            context.stroke(bubble, with: .color(.white.opacity(0.6 * opacity)), lineWidth: 0.65)
        }
    }
}

// MARK: - VialLiquidView

struct VialLiquidView: View {
    // MARK: Internal

    let fraction: Double
    let accent: Color
    let id: String

    var body: some View {
        if reduceMotion || fraction <= 0 || presentation?.isPresented == false {
            Rectangle().fill(accent).scaleEffect(y: fraction, anchor: .bottom)
        } else {
            let offset = Double(id.hashValue % 1000) / 100
            TimelineView(.animation(minimumInterval: 1.0 / 24)) { timeline in
                let phase = timeline.date.timeIntervalSinceReferenceDate * 1.55 + offset
                let age = hoveredAt.map { max(0, timeline.date.timeIntervalSince($0)) }
                let stir = age.map { 3 * exp(-3.2 * $0) } ?? 0
                Canvas { context, size in
                    VialLiquid(fraction: fraction, phase: phase)
                        .draw(in: &context, size: size, accent: accent, stir: stir)
                }
            }
            .onHover {
                if $0 {
                    hoveredAt = Date()
                }
            }
        }
    }

    // MARK: Private

    @Environment(MenuPanelPresentation.self)
    private var presentation: MenuPanelPresentation?
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    @State private var hoveredAt: Date?
}
