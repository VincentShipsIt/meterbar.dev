import SwiftUI

private struct MeterBarThemeTokensKey: EnvironmentKey {
    static let defaultValue: ThemeTokens? = nil
}

extension EnvironmentValues {
    /// The resolved palette for the current appearance, or `nil` outside a
    /// themed surface. `DashboardTile` and the hover cards switch from the
    /// system card fill to the palette's surface when this is set.
    var meterBarThemeTokens: ThemeTokens? {
        get { self[MeterBarThemeTokensKey.self] }
        set { self[MeterBarThemeTokensKey.self] = newValue }
    }
}

/// Resolves the chosen palette against the current colour scheme and hands it
/// to everything below, with the palette accent as the tint.
private struct MeterBarThemedModifier: ViewModifier {
    @ObservedObject var store: AppThemeStore
    @Environment(\.colorScheme)
    private var colorScheme

    func body(content: Content) -> some View {
        let tokens = store.palette.tokens(isDark: colorScheme == .dark)
        content
            .environment(\.meterBarThemeTokens, tokens)
            .tint(tokens.accent.color)
            // `.secondary` text resolves to the palette's mute, which holds
            // 4.5:1 on its surfaces; the system grey is fainter on tinted grounds.
            .foregroundStyle(tokens.ink.color, tokens.mute.color)
    }
}

extension View {
    func meterBarThemed(store: AppThemeStore = .shared) -> some View {
        modifier(MeterBarThemedModifier(store: store))
    }
}
