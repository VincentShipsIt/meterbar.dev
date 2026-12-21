import Foundation
import XCTest

final class CrashDiagnosticsLocalizationTests: XCTestCase {
    // MARK: Internal

    /// Every key the Diagnostics pane renders has an English value and a
    /// translator comment, as `docs/localization.md` requires of new opaque keys.
    func testDiagnosticsKeysLiveInTheAppCatalogWithCommentsAndEnglishValues() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("MeterBar/Resources/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])

        for key in Self.keys {
            let entry = try XCTUnwrap(strings[key], "missing \(key)")
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(key) needs a translator comment")
            let english = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any]
            XCTAssertNotNil(english, "\(key) needs an English value")
        }
    }

    // MARK: Private

    private static let keys = [
        "settings.diagnostics.title",
        "settings.diagnostics.summary",
        "settings.diagnostics.count",
        "settings.diagnostics.copy",
        "settings.diagnostics.clear",
        "settings.diagnostics.copied",
        "settings.diagnostics.copyFailed",
        "settings.diagnostics.nothing",
        "settings.diagnostics.empty",
    ]
}
