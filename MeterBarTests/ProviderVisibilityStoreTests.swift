import MeterBarShared
import XCTest
@testable import MeterBar

final class ProviderVisibilityStoreTests: XCTestCase {
    func testOptInProvidersRequireExplicitEnablementAndPersistIt() {
        withIsolatedDefaults { defaults in
            let initial = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(initial.isEnabled(.openRouter))
            XCTAssertTrue(initial.isEnabled(.claudeCode))

            initial.set(.openRouter, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)

            XCTAssertTrue(reloaded.isEnabled(.openRouter))
        }
    }

    func testKimiCodeIsOffByDefaultAndItsOptInPersists() {
        withIsolatedDefaults { defaults in
            let initial = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(initial.isEnabled(.kimiCode))
            XCTAssertTrue(ServiceType.kimiCode.isOptInByDefault)

            initial.set(.kimiCode, isEnabled: true)
            XCTAssertTrue(ProviderVisibilityStore(userDefaults: defaults).isEnabled(.kimiCode))

            // Turning it off again sticks, and never touches OpenRouter's opt-in.
            initial.set(.kimiCode, isEnabled: false)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(reloaded.isEnabled(.kimiCode))
            XCTAssertFalse(reloaded.isEnabled(.openRouter))
        }
    }

    func testZaiCodingPlanIsOffByDefaultAndItsOptInPersistsIndependently() {
        withIsolatedDefaults { defaults in
            let initial = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(initial.isEnabled(.zaiCodingPlan))

            initial.set(.zaiCodingPlan, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(reloaded.isEnabled(.zaiCodingPlan))
            XCTAssertFalse(reloaded.isEnabled(.kimiCode), "another opt-in provider must stay off")
            XCTAssertFalse(reloaded.isEnabled(.openRouter))
        }
    }

    func testMuseCodeStaysOffWhenTheHiddenSetPredatesIt() {
        withIsolatedDefaults { defaults in
            defaults.set(
                ["Claude Code", "Codex CLI"],
                forKey: StorageKeys.hiddenProviderServices
            )
            let loaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(loaded.isEnabled(.museCode))
            XCTAssertFalse(defaults.bool(forKey: StorageKeys.museCodeProviderEnabled))
            XCTAssertFalse(loaded.isEnabled(.kimiCode))

            loaded.set(.museCode, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(reloaded.isEnabled(.museCode))
            XCTAssertTrue(defaults.bool(forKey: StorageKeys.museCodeProviderEnabled))
            XCTAssertFalse(reloaded.isEnabled(.githubCopilot))
        }
    }

    func testClaudePlatformStaysOffWhenTheHiddenSetPredatesIt() {
        withIsolatedDefaults { defaults in
            defaults.set(["Claude Code", "Codex CLI"], forKey: StorageKeys.hiddenProviderServices)
            let loaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(loaded.isEnabled(.claudePlatform))
            XCTAssertFalse(defaults.bool(forKey: StorageKeys.claudePlatformProviderEnabled))

            loaded.set(.claudePlatform, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(reloaded.isEnabled(.claudePlatform))
            XCTAssertTrue(defaults.bool(forKey: StorageKeys.claudePlatformProviderEnabled))
            XCTAssertFalse(reloaded.isEnabled(.museCode), "another opt-in provider must stay off")
        }
    }

    func testMuseStaysOffWhenTheHiddenSetPredatesItAndIsApartFromMuseCode() {
        withIsolatedDefaults { defaults in
            defaults.set(["Claude Code", "Codex CLI"], forKey: StorageKeys.hiddenProviderServices)
            let loaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(loaded.isEnabled(.museApp))
            XCTAssertFalse(defaults.bool(forKey: StorageKeys.museAppProviderEnabled))

            loaded.set(.museApp, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(reloaded.isEnabled(.museApp))
            XCTAssertTrue(defaults.bool(forKey: StorageKeys.museAppProviderEnabled))
            XCTAssertFalse(reloaded.isEnabled(.museCode), "Muse and Muse Code are separate choices")
        }
    }

    func testAntigravityStaysOffWhenTheHiddenSetPredatesIt() {
        withIsolatedDefaults { defaults in
            defaults.set(["Claude Code", "Codex CLI"], forKey: StorageKeys.hiddenProviderServices)
            let loaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(loaded.isEnabled(.antigravity))
            XCTAssertFalse(defaults.bool(forKey: StorageKeys.antigravityProviderEnabled))

            loaded.set(.antigravity, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(reloaded.isEnabled(.antigravity))
            XCTAssertTrue(defaults.bool(forKey: StorageKeys.antigravityProviderEnabled))
            XCTAssertFalse(reloaded.isEnabled(.museCode), "another opt-in provider must stay off")
        }
    }

    func testGitHubCopilotIsOffByDefaultAndItsOptInPersistsIndependently() {
        withIsolatedDefaults { defaults in
            let initial = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(initial.isEnabled(.githubCopilot))

            initial.set(.githubCopilot, isEnabled: true)
            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(reloaded.isEnabled(.githubCopilot))
            XCTAssertFalse(reloaded.isEnabled(.zaiCodingPlan))
            XCTAssertFalse(reloaded.isEnabled(.kimiCode))
        }
    }

    /// Claude Code, Codex CLI, and Cursor have no dedicated opt-in/opt-out key
    /// (`set` deliberately does nothing extra for them — see the `switch` in
    /// `ProviderVisibilityStore.set`); they persist solely through the generic
    /// `hiddenProviderServices` list. Unlike OpenRouter and Grok, that path had
    /// no relaunch coverage of its own.
    func testCoreProviderVisibilityTogglesPersistAcrossRelaunch() {
        withIsolatedDefaults { defaults in
            let store = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(store.isEnabled(.claudeCode))
            XCTAssertTrue(store.isEnabled(.codexCli))
            XCTAssertTrue(store.isEnabled(.xai))

            store.set(.claudeCode, isEnabled: false)
            store.set(.xai, isEnabled: false)

            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(reloaded.isEnabled(.claudeCode))
            XCTAssertTrue(reloaded.isEnabled(.codexCli))
            XCTAssertFalse(reloaded.isEnabled(.xai))

            reloaded.set(.claudeCode, isEnabled: true)
            let relaunchedAgain = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertTrue(relaunchedAgain.isEnabled(.claudeCode))
            // Re-showing Claude Code must not resurrect the still-hidden Cursor.
            XCTAssertFalse(relaunchedAgain.isEnabled(.xai))
        }
    }

    func testGrokIsAFirstClassProviderAndIsOnByDefault() {
        withIsolatedDefaults { defaults in
            let store = ProviderVisibilityStore(userDefaults: defaults)

            XCTAssertTrue(store.isEnabled(.xai))
        }
    }

    func testGrokCanStillBeTurnedOffAndStaysOff() {
        withIsolatedDefaults { defaults in
            let store = ProviderVisibilityStore(userDefaults: defaults)
            store.set(.xai, isEnabled: false)

            let reloaded = ProviderVisibilityStore(userDefaults: defaults)
            XCTAssertFalse(reloaded.isEnabled(.xai))

            reloaded.set(.xai, isEnabled: true)
            XCTAssertTrue(ProviderVisibilityStore(userDefaults: defaults).isEnabled(.xai))
        }
    }

    func testGrokIsUnhiddenForUsersWhoNeverChoseDuringTheOptInEra() {
        // While Grok was opt-in, `load()` inserted it into `hiddenServices` and
        // any later `save()` persisted "Grok" into the hidden list — even for
        // users who never opened the setting. Promotion has to clear that
        // implicit entry, or the whole install base would silently stay opted
        // out of a provider that is now on by default.
        withIsolatedDefaults { defaults in
            defaults.set(["Grok"], forKey: StorageKeys.hiddenProviderServices)

            let store = ProviderVisibilityStore(userDefaults: defaults)

            XCTAssertTrue(store.isEnabled(.xai))
        }
    }

    func testAnExplicitGrokOptOutSurvivesPromotion() {
        // A user who deliberately turned Grok off wrote the preference key too;
        // that decision must outlive the promotion.
        withIsolatedDefaults { defaults in
            defaults.set(["Grok"], forKey: StorageKeys.hiddenProviderServices)
            defaults.set(false, forKey: StorageKeys.xaiProviderEnabled)

            let store = ProviderVisibilityStore(userDefaults: defaults)

            XCTAssertFalse(store.isEnabled(.xai))
        }
    }

    private func withIsolatedDefaults(_ body: (UserDefaults) -> Void) {
        let suiteName = "ProviderVisibilityStoreTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        body(defaults)
    }
}
