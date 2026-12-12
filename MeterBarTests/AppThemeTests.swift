import AppKit
@testable import MeterBar
import XCTest

/// Appearance modes, palettes, their contrast floors, and the persisted choice.
final class AppThemeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "AppThemeTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Appearance

    func testAppearanceModesMapToAppKitAppearances() {
        XCTAssertNil(AppearanceMode.system.appearanceName, "system follows macOS")
        XCTAssertEqual(AppearanceMode.light.appearanceName, .aqua)
        XCTAssertEqual(AppearanceMode.dark.appearanceName, .darkAqua)
    }

    func testUnknownStoredValuesFallBackToDefaults() {
        XCTAssertEqual(AppearanceMode(storedValue: nil), .system)
        XCTAssertEqual(AppearanceMode(storedValue: "sepia"), .system)
        XCTAssertEqual(AppearanceMode(storedValue: "dark"), .dark)
        XCTAssertEqual(ThemePalette(storedValue: nil), .indigo)
        XCTAssertEqual(ThemePalette(storedValue: "neon"), .indigo)
        XCTAssertEqual(ThemePalette(storedValue: "forest"), .forest)
    }

    func testEveryChoiceHasATitle() {
        for mode in AppearanceMode.allCases { XCTAssertFalse(mode.title.isEmpty) }
        for palette in ThemePalette.allCases { XCTAssertFalse(palette.title.isEmpty) }
    }

    // MARK: - Palettes

    func testPalettesMeetTheirContrastFloors() {
        for palette in ThemePalette.allCases {
            for isDark in [false, true] {
                let tokens = palette.tokens(isDark: isDark)
                let name = "\(palette.title) \(isDark ? "dark" : "light")"
                XCTAssertGreaterThanOrEqual(tokens.ink.contrastRatio(with: tokens.ground), 7, "\(name) ink on ground")
                XCTAssertGreaterThanOrEqual(tokens.ink.contrastRatio(with: tokens.surface), 7, "\(name) ink on surface")
                XCTAssertGreaterThanOrEqual(tokens.mute.contrastRatio(with: tokens.surface), 4.5, "\(name) mute on surface")
                XCTAssertGreaterThanOrEqual(tokens.mute.contrastRatio(with: tokens.raised), 4.5, "\(name) mute on raised")
                // The accent tints text (borderless buttons such as "Show all"),
                // so it holds body-text contrast, not just the 3:1 graphics floor.
                XCTAssertGreaterThanOrEqual(tokens.accent.contrastRatio(with: tokens.ground), 4.5, "\(name) accent on ground")
                XCTAssertGreaterThanOrEqual(tokens.accent.contrastRatio(with: tokens.surface), 4.5, "\(name) accent on surface")
            }
        }
    }

    func testDarkSetsAreDarkAndLightSetsAreLight() {
        for palette in ThemePalette.allCases {
            let dark = palette.tokens(isDark: true)
            let light = palette.tokens(isDark: false)
            XCTAssertLessThan(dark.ground.relativeLuminance, 0.05, "\(palette.title) dark ground")
            XCTAssertGreaterThan(light.ground.relativeLuminance, 0.8, "\(palette.title) light ground")
        }
    }

    func testPalettesAreDistinct() {
        let darkGrounds = ThemePalette.allCases.map { $0.tokens(isDark: true).ground }
        let lightAccents = ThemePalette.allCases.map { $0.tokens(isDark: false).accent }
        XCTAssertEqual(Set(darkGrounds.map { "\($0)" }).count, ThemePalette.allCases.count)
        XCTAssertEqual(Set(lightAccents.map { "\($0)" }).count, ThemePalette.allCases.count)
    }

    func testContrastRatioMatchesTheWCAGExtremes() {
        let black = ThemeRGB(hex: 0x000000)
        let white = ThemeRGB(hex: 0xFFFFFF)
        XCTAssertEqual(black.contrastRatio(with: white), 21, accuracy: 0.01)
        XCTAssertEqual(white.contrastRatio(with: white), 1, accuracy: 0.0001)
    }

    // MARK: - Store

    func testStoreStartsAtDefaults() {
        let store = AppThemeStore(userDefaults: defaults, appliesToApplication: false)
        XCTAssertEqual(store.appearance, .system)
        XCTAssertEqual(store.palette, .indigo)
    }

    func testStorePersistsChoices() {
        let store = AppThemeStore(userDefaults: defaults, appliesToApplication: false)
        store.setAppearance(.dark)
        store.setPalette(.ocean)

        XCTAssertEqual(defaults.string(forKey: StorageKeys.appAppearance), "dark")
        XCTAssertEqual(defaults.string(forKey: StorageKeys.themePalette), "ocean")

        let reloaded = AppThemeStore(userDefaults: defaults, appliesToApplication: false)
        XCTAssertEqual(reloaded.appearance, .dark)
        XCTAssertEqual(reloaded.palette, .ocean)
    }

    func testStoreReadsLegacyGarbageAsDefaults() {
        defaults.set("sepia", forKey: StorageKeys.appAppearance)
        defaults.set(42, forKey: StorageKeys.themePalette)
        let store = AppThemeStore(userDefaults: defaults, appliesToApplication: false)
        XCTAssertEqual(store.appearance, .system)
        XCTAssertEqual(store.palette, .indigo)
    }

    // MARK: - Status colours

    func testLightStatusColoursAreReadableOnEveryLightGround() {
        for status in [StatusTextLight.success, StatusTextLight.warning, StatusTextLight.danger] {
            for palette in ThemePalette.allCases {
                let tokens = palette.tokens(isDark: false)
                XCTAssertGreaterThanOrEqual(status.contrastRatio(with: tokens.ground), 4.5, "\(status) on \(palette.title) ground")
                XCTAssertGreaterThanOrEqual(status.contrastRatio(with: tokens.surface), 4.5, "\(status) on \(palette.title) surface")
            }
        }
    }
}
