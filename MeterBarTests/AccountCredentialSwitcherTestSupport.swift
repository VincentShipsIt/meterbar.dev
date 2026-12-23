import Foundation
import XCTest
@testable import MeterBar

/// Fixtures shared by the `AccountCredentialSwitcher` test classes.
class AccountCredentialSwitcherTestCase: XCTestCase {
    func exchange(
        fileOperator: TestCredentialFileOperator,
        journal: TestCredentialExchangeJournal
    ) throws -> CredentialFileExchangeRecord {
        try CredentialFileExchangeTransaction.prepareAndExchange(
            request(sourcePath: "/provider/a", targetPath: "/provider/b"),
            fileOperator: fileOperator,
            journal: journal
        )
    }

    func request(
        sourcePath: String,
        targetPath: String,
        sourceLocation: String? = "/provider/a",
        targetLocation: String? = "/provider/b"
    ) -> CredentialFileExchangeRequest {
        CredentialFileExchangeRequest(
            event: event(provider: .codexCli, from: UUID(), to: UUID()),
            sourcePath: sourcePath,
            targetPath: targetPath,
            sourceCredentialLocation: sourceLocation,
            targetCredentialLocation: targetLocation
        )
    }

    func record(
        sourcePath: String,
        targetPath: String,
        phase: CredentialFileExchangePhase
    ) -> CredentialFileExchangeRecord {
        CredentialFileExchangeRecord(
            event: event(provider: .codexCli, from: UUID(), to: UUID()),
            phase: phase,
            sourcePath: sourcePath,
            targetPath: targetPath,
            sourceCredentialLocation: "/provider/a",
            targetCredentialLocation: "/provider/b",
            sourceIdentity: .a,
            targetIdentity: .b
        )
    }

    func event(
        provider: AccountFailoverProvider,
        from: UUID,
        to: UUID
    ) -> AccountFailoverEvent {
        AccountFailoverEvent(
            id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 99)),
            provider: provider,
            fromAccountID: from,
            fromAccountName: "Source",
            toAccountID: to,
            toAccountName: "Target",
            reason: .activeAccountDepleted,
            timestamp: Date(timeIntervalSince1970: 123)
        )
    }
}

enum TestFailure: Error { case injected }

extension CredentialFileIdentity {
    static let a = Self(device: 1, inode: 10)
    static let b = Self(device: 1, inode: 20)
    static let c = Self(device: 1, inode: 30)
    static let d = Self(device: 1, inode: 40)
}

nonisolated final class TestCredentialFileOperator: CredentialFileOperating {
    enum Failure { case beforeExchange, afterExchange }

    private(set) var identities: [String: CredentialFileIdentity] = [:]
    private(set) var exchangeCount = 0
    private let failure: Failure?

    init(failure: Failure? = nil) { self.failure = failure }

    func seed(_ path: String, identity: CredentialFileIdentity) {
        identities[path] = identity
    }

    func identity(at path: String) throws -> CredentialFileIdentity {
        guard let identity = identities[path] else { throw CredentialExchangeError.missingSourceCredential }
        return identity
    }

    func atomicallyExchange(_ sourcePath: String, _ targetPath: String) throws {
        exchangeCount += 1
        if failure == .beforeExchange { throw TestFailure.injected }
        let source = identities[sourcePath]
        identities[sourcePath] = identities[targetPath]
        identities[targetPath] = source
        if failure == .afterExchange { throw TestFailure.injected }
    }
}

nonisolated final class TestCredentialExchangeJournal: CredentialExchangeJournaling {
    var record: CredentialFileExchangeRecord?
    private let saveError: Error?
    private let clearError: Error?

    init(saveError: Error? = nil, clearError: Error? = nil) {
        self.saveError = saveError
        self.clearError = clearError
    }

    func load() throws -> CredentialFileExchangeRecord? { record }

    func save(_ record: CredentialFileExchangeRecord) throws {
        if let saveError { throw saveError }
        self.record = record
    }

    func clear() throws {
        if let clearError { throw clearError }
        record = nil
    }
}

nonisolated final class TestCredentialCompletedStateStore: CredentialCompletedStateStoring {
    var state: CredentialCompletedState?
    var failSaveAttempt: Int?
    private(set) var saveAttempts = 0

    init(failSaveAttempt: Int? = nil) {
        self.failSaveAttempt = failSaveAttempt
    }

    func load() throws -> CredentialCompletedState? { state }

    func save(_ state: CredentialCompletedState) throws {
        saveAttempts += 1
        if saveAttempts == failSaveAttempt { throw TestFailure.injected }
        self.state = state
    }
}

nonisolated final class TestCredentialExchangeProcessLock: CredentialExchangeProcessLocking {
    private(set) var isHeld = false

    func acquire() throws -> Bool {
        let acquiredNow = !isHeld
        isHeld = true
        return acquiredNow
    }

    func release() {
        isHeld = false
    }
}
