import Foundation
@testable import MeterBarShared
import XCTest
@testable import MeterBar

final class ModelPriceClientTests: XCTestCase {
    private final class StubURLProtocol: URLProtocol {
        static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
        static var requests: [URLRequest] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requests.append(request)
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.unknown))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.requests = []
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private func client() -> ModelPriceClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return ModelPriceClient(configuration: configuration)
    }

    private func stub(status: Int, headers: [String: String] = [:], body: String = "") {
        StubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ))
            return (response, Data(body.utf8))
        }
    }

    private func assertFetchFails(
        etag: String? = nil,
        _ expected: ModelPriceClientError,
        line: UInt = #line
    ) async {
        do {
            _ = try await client().fetch(etag: etag)
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? ModelPriceClientError, expected, line: line)
        }
    }

    /// Released apps keep asking for this path, so the file has to stay there.
    func testTheDownloadAddressIsTheBundledFileOnMaster() throws {
        let prefix = "https://raw.githubusercontent.com/VincentShipsIt/meterbar.dev/master/"
        let address = ModelPriceClient.url.absoluteString
        XCTAssertTrue(address.hasPrefix(prefix))

        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(String(address.dropFirst(prefix.count)))
        XCTAssertEqual(try Data(contentsOf: file), ModelPriceTable.bundledData)
    }

    func testTheRequestCarriesNothingAboutTheUser() async throws {
        stub(status: 200, headers: ["ETag": "\"new\""], body: "{}")

        let response = try await client().fetch(etag: nil)

        XCTAssertEqual(response, .document(Data("{}".utf8), etag: "\"new\""))
        let request = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(request.url, ModelPriceClient.url)
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        // An allowlist, so any header added later has to be justified here.
        XCTAssertEqual(request.allHTTPHeaderFields, [
            "Accept": "application/json",
            "Accept-Language": "en",
            "User-Agent": "MeterBar"
        ])
    }

    func testUnchangedPricesAreRecognizedByETag() async throws {
        stub(status: 304)

        let response = try await client().fetch(etag: "\"known\"")

        XCTAssertEqual(response, .notModified)
        XCTAssertEqual(
            StubURLProtocol.requests.first?.value(forHTTPHeaderField: "If-None-Match"),
            "\"known\""
        )
    }

    func testOnlyAnExpectedAnswerIsAccepted() async {
        stub(status: 304)
        await assertFetchFails(.unexpectedStatus(304))
        for status in [204, 404, 429, 500] {
            stub(status: status, body: "{}")
            await assertFetchFails(etag: "\"known\"", .unexpectedStatus(status))
        }
    }

    func testAnOversizedETagIsNotKept() async throws {
        stub(status: 200, headers: ["ETag": String(repeating: "a", count: 257)], body: "{}")
        let response = try await client().fetch(etag: nil)
        XCTAssertEqual(response, .document(Data("{}".utf8), etag: nil))
    }
}
