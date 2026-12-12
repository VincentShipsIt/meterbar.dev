import AppKit
import Combine
import SwiftUI

/// The user's appearance and palette choice. Appearance is applied app-wide
/// through `NSApp.appearance`; the palette is read by `meterBarThemed()`.
final class AppThemeStore: ObservableObject {
    static let shared = AppThemeStore()

    @Published private(set) var appearance: AppearanceMode
    @Published private(set) var palette: ThemePalette

    private let userDefaults: UserDefaults
    private let appliesToApplication: Bool

    /// `appliesToApplication` is off in tests, which have no app to restyle.
    init(userDefaults: UserDefaults = .standard, appliesToApplication: Bool = true) {
        self.userDefaults = userDefaults
        self.appliesToApplication = appliesToApplication
        appearance = AppearanceMode(storedValue: userDefaults.string(forKey: StorageKeys.appAppearance))
        palette = ThemePalette(storedValue: userDefaults.string(forKey: StorageKeys.themePalette))
    }

    func setAppearance(_ mode: AppearanceMode) {
        guard mode != appearance else { return }
        appearance = mode
        userDefaults.set(mode.rawValue, forKey: StorageKeys.appAppearance)
        applyAppearance()
    }

    func setPalette(_ newPalette: ThemePalette) {
        guard newPalette != palette else { return }
        palette = newPalette
        userDefaults.set(newPalette.rawValue, forKey: StorageKeys.themePalette)
    }

    /// Called once at launch and after every appearance change.
    func applyAppearance() {
        guard appliesToApplication else { return }
        NSApplication.shared.appearance = appearance.appearanceName.flatMap(NSAppearance.init(named:))
    }
}
