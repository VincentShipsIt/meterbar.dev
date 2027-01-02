import SweetCookieKit
import XCTest
@testable import MeterBar

final class MuseAppBrowserReaderTests: XCTestCase {
    private func record(_ name: String, _ value: String, path: String = "/") -> BrowserCookieRecord {
        BrowserCookieRecord(
            domain: "muse.ai",
            name: name,
            path: path,
            value: value,
            expires: nil,
            isSecure: true,
            isHTTPOnly: true,
            scope: .domain,
            sameSitePolicy: nil
        )
    }

    func testTheHeaderHoldsWhatTheBrowserWouldSendToTheSite() {
        XCTAssertEqual(
            MuseAppBrowserLiveReader.header(from: [
                record("hatch_sess", "abc=="),
                record("elsewhere", "1", path: "/api"),
                record("theme", "dark"),
            ]),
            "hatch_sess=abc==; theme=dark"
        )
        XCTAssertNil(MuseAppBrowserLiveReader.header(from: []))
    }

    func testAnUnsafeCookieIsDroppedOnItsOwn() {
        XCTAssertEqual(
            MuseAppBrowserLiveReader.header(from: [
                record("bad", "x\r\nHost: evil.example"),
                record("pair", "a; injected=1"),
                record("hatch_sess", "abc"),
            ]),
            "hatch_sess=abc"
        )
    }

    /// A folder macOS refuses to list must not look like a missing browser.
    func testOnlyAnUnlistableFolderIsBlocked() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("muse-browser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        XCTAssertFalse(MuseAppBrowserLiveReader.isBlocked(folder))
        XCTAssertFalse(MuseAppBrowserLiveReader.isBlocked(folder.appendingPathComponent("missing")))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        XCTAssertTrue(MuseAppBrowserLiveReader.isBlocked(folder))
    }
}
