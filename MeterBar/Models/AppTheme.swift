import AppKit
import SwiftUI

/// Light, dark, or follow macOS. Applied app-wide through `NSApp.appearance`,
/// so the popover, the hover column, and the dashboard always agree.
nonisolated enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    static let `default`: AppearanceMode = .system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// `nil` means "follow the system", which is how AppKit spells it.
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    /// Unknown or missing stored values fall back to the default instead of
    /// stranding the user on a theme a newer build added and an older one lacks.
    init(storedValue: String?) {
        self = storedValue.flatMap(AppearanceMode.init(rawValue:)) ?? .default
    }
}

/// The colour family behind the popover and dashboard. Every palette has a
/// light and a dark set, so it works under any `AppearanceMode`.
nonisolated enum ThemePalette: String, CaseIterable, Identifiable, Sendable {
    case indigo
    case graphite
    case ocean
    case forest
    case rose

    static let `default`: ThemePalette = .indigo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .indigo: "Indigo"
        case .graphite: "Graphite"
        case .ocean: "Ocean"
        case .forest: "Forest"
        case .rose: "Rose"
        }
    }

    init(storedValue: String?) {
        self = storedValue.flatMap(ThemePalette.init(rawValue:)) ?? .default
    }

    func tokens(isDark: Bool) -> ThemeTokens {
        isDark ? darkTokens : lightTokens
    }

    // Columns: ground, surface, raised, ink, mute, accent.
    // Contrast floors are asserted in `AppThemeTests`: ink on ground ≥ 7:1,
    // mute on surface and raised ≥ 4.5:1, accent on ground ≥ 3:1.
    private var darkTokens: ThemeTokens {
        switch self {
        case .indigo:
            ThemeTokens(0x16133A, 0x1F1B52, 0x28236A, 0xF4F2FF, 0xA29DD6, 0x5FE3C2)
        case .graphite:
            ThemeTokens(0x141517, 0x1F2124, 0x2A2D31, 0xF2F3F5, 0xA0A5AD, 0xFFB21E)
        case .ocean:
            ThemeTokens(0x0E1E2B, 0x15293A, 0x1E3549, 0xEEF6FC, 0x93AFC4, 0x4CC9F0)
        case .forest:
            ThemeTokens(0x102019, 0x172C23, 0x20392E, 0xEEF7F1, 0x9BBBA8, 0x7EE08A)
        case .rose:
            ThemeTokens(0x24131C, 0x321A27, 0x402233, 0xFCF0F5, 0xC9A1B4, 0xFF8FB1)
        }
    }

    private var lightTokens: ThemeTokens {
        switch self {
        case .indigo:
            ThemeTokens(0xF1F0FA, 0xFFFFFF, 0xE6E4F6, 0x1A1640, 0x5B5784, 0x4B3FD6)
        case .graphite:
            ThemeTokens(0xF1F1F2, 0xFFFFFF, 0xE5E6E8, 0x17181A, 0x5C6068, 0x1A5FD6)
        case .ocean:
            ThemeTokens(0xEDF4F9, 0xFFFFFF, 0xDCE9F2, 0x0E2233, 0x4A6679, 0x0A6E9C)
        case .forest:
            ThemeTokens(0xEFF5F0, 0xFFFFFF, 0xDEEAE1, 0x10241A, 0x4C6555, 0x23734A)
        case .rose:
            ThemeTokens(0xFAF0F3, 0xFFFFFF, 0xF2DFE6, 0x2B1420, 0x765262, 0xC2185B)
        }
    }
}

/// One resolved palette: the ground the popover and dashboard sit on, the card
/// surface above it, a raised fill for controls and empty vials, text, and the
/// accent used for switches and selection.
nonisolated struct ThemeTokens: Equatable, Sendable {
    let ground: ThemeRGB
    let surface: ThemeRGB
    let raised: ThemeRGB
    let ink: ThemeRGB
    let mute: ThemeRGB
    let accent: ThemeRGB

    init(
        _ ground: UInt32,
        _ surface: UInt32,
        _ raised: UInt32,
        _ ink: UInt32,
        _ mute: UInt32,
        _ accent: UInt32
    ) {
        self.ground = ThemeRGB(hex: ground)
        self.surface = ThemeRGB(hex: surface)
        self.raised = ThemeRGB(hex: raised)
        self.ink = ThemeRGB(hex: ink)
        self.mute = ThemeRGB(hex: mute)
        self.accent = ThemeRGB(hex: accent)
    }
}

/// An sRGB colour that can also report its WCAG contrast, so palettes are
/// checked by tests rather than by eye.
nonisolated struct ThemeRGB: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    init(hex: UInt32) {
        red = Double((hex >> 16) & 0xFF) / 255
        green = Double((hex >> 8) & 0xFF) / 255
        blue = Double(hex & 0xFF) / 255
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }

    /// WCAG 2.x relative luminance.
    var relativeLuminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.039_28 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.212_6 * linear(red) + 0.715_2 * linear(green) + 0.072_2 * linear(blue)
    }

    func contrastRatio(with other: ThemeRGB) -> Double {
        let lighter = max(relativeLuminance, other.relativeLuminance)
        let darker = min(relativeLuminance, other.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

/// Quota status colours for light appearances. The system green and orange
/// measure about 2.2:1 on white, too faint for the caption text that carries
/// them, so light mode uses these darker shades: each holds 4.5:1 on white and
/// on every palette's light ground. Dark mode keeps the system colours.
nonisolated enum StatusTextLight {
    static let success = ThemeRGB(hex: 0x1E7B34)
    static let warning = ThemeRGB(hex: 0xA85200)
    static let danger = ThemeRGB(hex: 0xC4221A)
}
