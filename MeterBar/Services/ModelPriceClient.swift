import Foundation

nonisolated enum ModelPriceResponse: Equatable, Sendable {
    case notModified
    case document(Data, etag: String?)
}

nonisolated enum ModelPriceClientError: Error, Equatable {
    case unexpectedStatus(Int)
    case notHTTP
}

/// Downloads the model price file from MeterBar's public repository.
///
/// A plain GET of a public file: no account, no identifier, no cookies and no
/// redirects. `ModelPriceStore` owns how often it runs and what is accepted.
nonisolated struct ModelPriceClient: Sendable {
    /// Released apps read this path, so moving the file on `master` strands them.
    static let url = URL(
        string: "https://raw.githubusercontent.com/VincentShipsIt/meterbar.dev/master/Packages/MeterBarShared/Sources/MeterBarShared/Resources/model-pricing.json"
    )!

    private static let maximumETagLength = 256

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        let safe = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        safe.urlCache = nil
        safe.requestCachePolicy = .reloadIgnoringLocalCacheData
        safe.httpCookieStorage = nil
        safe.httpShouldSetCookies = false
        safe.urlCredentialStorage = nil
        safe.waitsForConnectivity = false
        // A cost scan waits for this, so it gives up early.
        safe.timeoutIntervalForRequest = 10
        safe.timeoutIntervalForResource = 15
        session = URLSession(configuration: safe, delegate: PublicProfileRedirectBlocker(), delegateQueue: nil)
    }

    func fetch(etag: String?) async throws -> ModelPriceResponse {
        var request = URLRequest(url: Self.url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The system defaults name the app build, the OS and the user's languages.
        request.setValue("MeterBar", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        if let etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await ServiceSupport.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else { throw ModelPriceClientError.notHTTP }
        switch http.statusCode {
        case 200:
            let newTag = http.value(forHTTPHeaderField: "ETag")
                .flatMap { $0.count <= Self.maximumETagLength ? $0 : nil }
            return .document(data, etag: newTag)
        case 304 where etag != nil:
            return .notModified
        default:
            throw ModelPriceClientError.unexpectedStatus(http.statusCode)
        }
    }
}
