import SwiftUI

/// Light, dark or system, and the colour palette behind the popover and the
/// dashboard. Both apply immediately.
struct AppearanceSettingsSection: View {
    @ObservedObject private var store: AppThemeStore

    init(store: AppThemeStore? = nil) {
        self.store = store ?? .shared
    }

    var body: some View {
        SettingsPanelSection(title: "Appearance", systemImage: "paintpalette", color: MeterBarTheme.appAccent) {
            SettingsRowView(
                title: "Mode",
                detail: "Follow macOS, or keep MeterBar light or dark."
            ) {
                Picker("Mode", selection: Binding(get: { store.appearance }, set: { store.setAppearance($0) })) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }

            SettingsDivider()

            SettingsRowView(
                title: "Theme",
                detail: "\(store.palette.title). Colours the popover, the hover details and the dashboard."
            ) {
                HStack(spacing: 8) {
                    ForEach(ThemePalette.allCases) { palette in
                        ThemePaletteSwatch(palette: palette, isSelected: palette == store.palette) {
                            store.setPalette(palette)
                        }
                    }
                }
            }
        }
    }
}

/// One palette as a round swatch: its ground with the accent as a dot, in the
/// current light or dark set. A ring marks the selected palette.
struct ThemePaletteSwatch: View {
    let palette: ThemePalette
    let isSelected: Bool
    let select: () -> Void

    @Environment(\.colorScheme)
    private var colorScheme

    init(palette: ThemePalette, isSelected: Bool, select: @escaping () -> Void) {
        self.palette = palette
        self.isSelected = isSelected
        self.select = select
    }

    var body: some View {
        let tokens = palette.tokens(isDark: colorScheme == .dark)
        Button(action: select) {
            ZStack {
                Circle().fill(tokens.ground.color)
                Circle().fill(tokens.surface.color).padding(5)
                Circle().fill(tokens.accent.color).frame(width: 9, height: 9)
            }
            .frame(width: 26, height: 26)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
            .padding(3)
            .overlay(Circle().strokeBorder(isSelected ? tokens.accent.color : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .help(palette.title)
        .accessibilityLabel(palette.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
