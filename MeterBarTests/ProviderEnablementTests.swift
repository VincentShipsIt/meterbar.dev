import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// #693: the bundled CLI has no bundle identifier, so its `UserDefaults.standard`
/// never holds the app's provider toggle. Outside the app, enablement comes from
/// the shared visibility projection and fails closed.
final class ProviderEnablementTests: XCTestCase {
    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProviderEnablementTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "ProviderEnablementTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName: suiteName)
        if let directory { try? FileManager.default.removeItem(at: directory) }
        defaults = nil
        directory = nil
        try super.tearDownWithError()
    }

    // MARK: - App process

    func testAppProcessIsOffByDefaultAndIgnoresTheSharedFile() {
        UsageRefreshConfigurationStore.saveVisibility([], directory: directory)

        XCTAssertFalse(enabled(isAppProcess: true))
    }

    func testAppProcessFollowsItsOwnPreferenceAndIgnoresAHiddenSharedFile() {
        defaults.set(true, forKey: StorageKeys.museCodeProviderEnabled)
        UsageRefreshConfigurationStore.saveVisibility([.museCode], directory: directory)

        XCTAssertTrue(enabled(isAppProcess: true))
    }

    func testAppProcessNeverResolvesTheSharedDirectory() {
        var resolved = false
        func resolveDirectory() -> URL? {
            resolved = true
            return directory
        }
        let result = ProviderEnablement.isEnabled(
            .museCode,
            preferenceKey: StorageKeys.museCodeProviderEnabled,
            userDefaults: defaults,
            sharedDirectory: resolveDirectory(),
            isAppProcess: true
        )

        XCTAssertFalse(result)
        XCTAssertFalse(resolved)
    }

    // MARK: - CLI process

    func testCLIProcessIsEnabledWhenTheSharedFileShowsTheProviderVisible() {
        UsageRefreshConfigurationStore.saveVisibility([.openRouter], directory: directory)

        XCTAssertFalse(defaults.bool(forKey: StorageKeys.museCodeProviderEnabled))
        XCTAssertTrue(enabled(isAppProcess: false))
    }

    func testCLIProcessIsDisabledWhenTheSharedFileHidesTheProvider() {
        UsageRefreshConfigurationStore.saveVisibility([.museCode], directory: directory)
        defaults.set(true, forKey: StorageKeys.museCodeProviderEnabled)

        XCTAssertFalse(enabled(isAppProcess: false))
    }

    func testCLIProcessIsDisabledWhenTheSharedFileIsMissing() {
        XCTAssertFalse(enabled(isAppProcess: false))
    }

    func testCLIProcessIsDisabledWhenThereIsNoSharedDirectory() {
        let result = ProviderEnablement.isEnabled(
            .museCode,
            preferenceKey: StorageKeys.museCodeProviderEnabled,
            userDefaults: defaults,
            sharedDirectory: nil,
            isAppProcess: false
        )

        XCTAssertFalse(result)
    }

    func testCLIProcessIsDisabledWhenTheSharedFileIsCorrupt() throws {
        let file = directory.appendingPathComponent("refresh-provider-visibility-v1.json")
        try Data("not json".utf8).write(to: file)

        XCTAssertFalse(enabled(isAppProcess: false))
    }

    func testCLIProcessSkipsUnknownTokensFromANewerApp() throws {
        let file = directory.appendingPathComponent("refresh-provider-visibility-v1.json")
        try Data(#"["someFutureProvider","OpenRouter"]"#.utf8).write(to: file)

        XCTAssertTrue(enabled(isAppProcess: false))
    }

    func testLoadHiddenServicesRoundTripsTheAppsProjection() {
        UsageRefreshConfigurationStore.saveVisibility([.museCode, .kimiCode], directory: directory)

        XCTAssertEqual(
            UsageRefreshConfigurationStore.loadHiddenServices(directory: directory),
            [.museCode, .kimiCode]
        )
        XCTAssertNil(UsageRefreshConfigurationStore.loadHiddenServices(directory: nil))
    }

    // MARK: - Helpers

    private func enabled(isAppProcess: Bool) -> Bool {
        ProviderEnablement.isEnabled(
            .museCode,
            preferenceKey: StorageKeys.museCodeProviderEnabled,
            userDefaults: defaults,
            sharedDirectory: directory,
            isAppProcess: isAppProcess
        )
    }
}
