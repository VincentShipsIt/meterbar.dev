import Combine
import Foundation
import MeterBar
import Sparkle

/// Sparkle behind the shared code's `SoftwareUpdateDriver`. It lives in the app
/// target so the CLI and the tests, which link the same shared code, never pull
/// in the Sparkle framework.
final class SparkleUpdateDriver: SoftwareUpdateDriver {
    private let controller: SPUStandardUpdaterController
    /// Sparkle references its updater delegate weakly, so it is retained here.
    private let feedDelegate: FeedUpdaterDelegate

    init(feedURLString: @escaping () -> String?) {
        let delegate = FeedUpdaterDelegate(feedURLString: feedURLString)
        feedDelegate = delegate
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
    }

    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    var automaticallyChecksForUpdatesPublisher: AnyPublisher<Bool, Never> {
        controller.updater
            .publisher(for: \.automaticallyChecksForUpdates, options: [.initial, .new])
            .eraseToAnyPublisher()
    }

    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> {
        controller.updater
            .publisher(for: \.canCheckForUpdates, options: [.initial, .new])
            .eraseToAnyPublisher()
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    /// Asks for the feed on every check, so a live channel switch takes effect
    /// without recreating the updater.
    private final class FeedUpdaterDelegate: NSObject, SPUUpdaterDelegate {
        private let feedURLString: () -> String?

        init(feedURLString: @escaping () -> String?) {
            self.feedURLString = feedURLString
        }

        func feedURLString(for updater: SPUUpdater) -> String? {
            feedURLString()
        }
    }
}
