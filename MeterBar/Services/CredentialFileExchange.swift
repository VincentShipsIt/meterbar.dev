import Darwin
import Foundation
import os

nonisolated enum CredentialExchangeError: Error, Equatable {
    case sameLocation
    case missingSourceCredential
    case missingTargetCredential
    case unsupportedCredentialLayout
    case crossVolume
    case nonRegularFile
    case journalWriteFailed
    case journalAlreadyPending
    case authoritativeStateMismatch
    case transactionLockContended
    case transactionLockUnavailable(Int32)
    case atomicExchangeFailed(Int32)
    case duplicateCredentialIdentity
    case liveAccountUnavailable
    case notificationEventMismatch
    case postconditionFailed
    case recoveryRequired
}

nonisolated struct CredentialFileIdentity: Codable, Equatable, Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
}

nonisolated struct CredentialFileExchangeRequest: Equatable, Sendable {
    let event: AccountFailoverEvent
    let sourcePath: String
    let targetPath: String
    let sourceCredentialLocation: String?
    let targetCredentialLocation: String?
}

nonisolated enum CredentialFileExchangePhase: String, Codable, Equatable, Sendable {
    case prepared
    case committed
}

nonisolated struct CredentialFileExchangeRecord: Codable, Equatable, Sendable {
    let event: AccountFailoverEvent
    var phase: CredentialFileExchangePhase
    let sourcePath: String
    let targetPath: String
    let sourceCredentialLocation: String?
    let targetCredentialLocation: String?
    let sourceIdentity: CredentialFileIdentity
    let targetIdentity: CredentialFileIdentity
}

nonisolated enum CredentialFileExchangeState: Equatable, Sendable {
    case original
    case swapped
    case inconsistent
}

nonisolated protocol CredentialFileOperating {
    func identity(at path: String) throws -> CredentialFileIdentity
    func atomicallyExchange(_ sourcePath: String, _ targetPath: String) throws
}

nonisolated protocol CredentialExchangeJournaling {
    func load() throws -> CredentialFileExchangeRecord?
    func save(_ record: CredentialFileExchangeRecord) throws
    func clear() throws
}

nonisolated struct CredentialCompletedAccountState: Codable, Equatable, Hashable, Sendable {
    let accountID: UUID
    let credentialLocation: String?
    let credentialPath: String
    let credentialIdentity: CredentialFileIdentity
}

nonisolated struct CredentialCompletedPathOwnership: Codable, Equatable, Hashable, Sendable {
    let accountID: UUID
    let credentialLocation: String?
    let credentialPath: String

    init(account: CredentialCompletedAccountState) {
        accountID = account.accountID
        credentialLocation = account.credentialLocation
        credentialPath = account.credentialPath
    }
}

nonisolated struct CredentialCompletedProviderState: Codable, Equatable, Sendable {
    let provider: AccountFailoverProvider
    let generation: UInt64
    let accounts: [CredentialCompletedAccountState]
    let pathOwnership: [CredentialCompletedPathOwnership]

    init(
        provider: AccountFailoverProvider,
        generation: UInt64,
        accounts: [CredentialCompletedAccountState],
        pathOwnership: [CredentialCompletedPathOwnership]? = nil
    ) {
        self.provider = provider
        self.generation = generation
        self.accounts = accounts
        self.pathOwnership = Self.mergedPathOwnership(pathOwnership ?? [], with: accounts)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(AccountFailoverProvider.self, forKey: .provider)
        generation = try container.decode(UInt64.self, forKey: .generation)
        accounts = try container.decode([CredentialCompletedAccountState].self, forKey: .accounts)
        let legacyBindings = try container.decodeIfPresent(
            [CredentialCompletedAccountState].self,
            forKey: .bindingHistory
        ) ?? []
        pathOwnership = Self.mergedPathOwnership(
            try container.decodeIfPresent(
                [CredentialCompletedPathOwnership].self,
                forKey: .pathOwnership
            ) ?? legacyBindings.map(CredentialCompletedPathOwnership.init(account:)),
            with: accounts
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(provider, forKey: .provider)
        try container.encode(generation, forKey: .generation)
        try container.encode(accounts, forKey: .accounts)
        try container.encode(pathOwnership, forKey: .pathOwnership)
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case generation
        case accounts
        case pathOwnership
        case bindingHistory
    }

    private static func mergedPathOwnership(
        _ history: [CredentialCompletedPathOwnership],
        with accounts: [CredentialCompletedAccountState]
    ) -> [CredentialCompletedPathOwnership] {
        Array(Set(history + accounts.map(CredentialCompletedPathOwnership.init(account:)))).sorted {
            if $0.accountID != $1.accountID {
                return $0.accountID.uuidString < $1.accountID.uuidString
            }
            if $0.credentialPath != $1.credentialPath {
                return $0.credentialPath < $1.credentialPath
            }
            return ($0.credentialLocation ?? "") < ($1.credentialLocation ?? "")
        }
    }
}

/// Shared, secret-free authority for the last completed provider-file mapping.
/// Unlike bundle-local UserDefaults, this file is common to release and debug
/// builds, so a stale process cannot authorize a second exchange after WAL ack.
nonisolated struct CredentialCompletedState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    private(set) var providers: [CredentialCompletedProviderState]

    init(providers: [CredentialCompletedProviderState] = []) {
        schemaVersion = Self.currentSchemaVersion
        self.providers = providers
    }

    func state(for provider: AccountFailoverProvider) -> CredentialCompletedProviderState? {
        providers.first { $0.provider == provider }
    }

    mutating func setState(_ state: CredentialCompletedProviderState) {
        providers.removeAll { $0.provider == state.provider }
        providers.append(state)
        providers.sort { $0.provider.rawValue < $1.provider.rawValue }
    }
}

nonisolated protocol CredentialCompletedStateStoring {
    func load() throws -> CredentialCompletedState?
    func save(_ state: CredentialCompletedState) throws
}

/// Cross-process ownership for the WAL, provider-file exchange, recovery, and
/// notification acknowledgement. `flock` ownership is descriptor-scoped and
/// the kernel releases it if a process exits or crashes.
nonisolated protocol CredentialExchangeProcessLocking: AnyObject {
    /// Returns `true` when this call acquired the descriptor and `false` when
    /// the same lock object already owns it.
    func acquire() throws -> Bool
    func release()
}

nonisolated final class CredentialExchangeProcessLock: CredentialExchangeProcessLocking, @unchecked Sendable {
    private let fileURL: URL
    private let stateLock = NSLock()
    private var descriptor: Int32 = -1

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    func acquire() throws -> Bool {
        try stateLock.withLock {
            guard descriptor < 0 else { return false }
            do {
                try SecureFileWriter.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            } catch {
                throw CredentialExchangeError.transactionLockUnavailable(Int32((error as NSError).code))
            }
            let candidate = open(fileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard candidate >= 0 else {
                throw CredentialExchangeError.transactionLockUnavailable(errno)
            }
            guard fchmod(candidate, 0o600) == 0 else {
                let code = errno
                close(candidate)
                throw CredentialExchangeError.transactionLockUnavailable(code)
            }
            guard flock(candidate, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                close(candidate)
                if code == EWOULDBLOCK || code == EAGAIN {
                    throw CredentialExchangeError.transactionLockContended
                }
                throw CredentialExchangeError.transactionLockUnavailable(code)
            }
            descriptor = candidate
            return true
        }
    }

    func release() {
        stateLock.withLock {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
    }

    private static func defaultFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "\(ServiceSupport.realHomeDirectory())/Library/Application Support")
        return support
            .appendingPathComponent("MeterBar", isDirectory: true)
            .appendingPathComponent("account-failover", isDirectory: true)
            .appendingPathComponent("transaction.lock")
    }

    deinit { release() }
}

/// Uses Darwin's same-volume `RENAME_SWAP`. The syscall is the only credential
/// mutation: it exchanges directory entries atomically and never reads or copies
/// credential bytes into MeterBar storage.
nonisolated struct DarwinCredentialFileOperator: CredentialFileOperating {
    func identity(at path: String) throws -> CredentialFileIdentity {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw errno == ENOENT
                ? CredentialExchangeError.missingSourceCredential
                : CredentialExchangeError.atomicExchangeFailed(errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw CredentialExchangeError.nonRegularFile
        }
        guard info.st_size > 0 else {
            throw CredentialExchangeError.missingSourceCredential
        }
        return CredentialFileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    func atomicallyExchange(_ sourcePath: String, _ targetPath: String) throws {
        guard renamex_np(sourcePath, targetPath, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            if code == EXDEV { throw CredentialExchangeError.crossVolume }
            throw CredentialExchangeError.atomicExchangeFailed(code)
        }
    }
}

/// Secret-free durable WAL and local-notification outbox. It contains only
/// provider/account metadata, file paths, inode identities, and display-safe
/// event metadata. Credential bytes never enter this app-owned file.
nonisolated final class DurableCredentialExchangeJournal: CredentialExchangeJournaling {
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    func load() throws -> CredentialFileExchangeRecord? {
        try DurableCredentialMetadataFile.load(CredentialFileExchangeRecord.self, from: fileURL)
    }

    func save(_ record: CredentialFileExchangeRecord) throws {
        try DurableCredentialMetadataFile.save(record, to: fileURL)
        guard try load() == record else { throw CredentialExchangeError.journalWriteFailed }
    }

    func clear() throws {
        try DurableCredentialMetadataFile.clear(fileURL)
    }

    private static func defaultFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "\(ServiceSupport.realHomeDirectory())/Library/Application Support")
        return support
            .appendingPathComponent("MeterBar", isDirectory: true)
            .appendingPathComponent("account-failover", isDirectory: true)
            .appendingPathComponent("transaction.json")
    }
}

nonisolated final class DurableCredentialCompletedStateStore: CredentialCompletedStateStoring {
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    func load() throws -> CredentialCompletedState? {
        guard let state = try DurableCredentialMetadataFile.load(CredentialCompletedState.self, from: fileURL),
              state.schemaVersion == CredentialCompletedState.currentSchemaVersion else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                throw CredentialExchangeError.authoritativeStateMismatch
            }
            return nil
        }
        return state
    }

    func save(_ state: CredentialCompletedState) throws {
        try DurableCredentialMetadataFile.save(state, to: fileURL)
        guard try load() == state else { throw CredentialExchangeError.journalWriteFailed }
    }

    private static func defaultFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "\(ServiceSupport.realHomeDirectory())/Library/Application Support")
        return support
            .appendingPathComponent("MeterBar", isDirectory: true)
            .appendingPathComponent("account-failover", isDirectory: true)
            .appendingPathComponent("completed-state.json")
    }
}

nonisolated private enum DurableCredentialMetadataFile {
    static let maximumBytes = 64 * 1024

    static func load<Value: Decodable>(_ type: Value.Type, from fileURL: URL) throws -> Value? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        guard data.count <= maximumBytes else { throw CredentialExchangeError.journalWriteFailed }
        return try JSONDecoder().decode(type, from: data)
    }

    static func save<Value: Encodable>(_ value: Value, to destination: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        guard data.count <= maximumBytes else { throw CredentialExchangeError.journalWriteFailed }
        try replaceDurably(data, at: destination)
    }

    static func clear(_ fileURL: URL) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard unlink(fileURL.path) == 0 else { throw CredentialExchangeError.atomicExchangeFailed(errno) }
        try syncDirectory(fileURL.deletingLastPathComponent())
        guard !FileManager.default.fileExists(atPath: fileURL.path) else {
            throw CredentialExchangeError.journalWriteFailed
        }
    }

    private static func replaceDurably(_ data: Data, at destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        try SecureFileWriter.ensurePrivateDirectory(directory)
        let staging = directory.appendingPathComponent(".credential-metadata.\(UUID().uuidString).partial")
        let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CredentialExchangeError.atomicExchangeFailed(errno) }
        var isOpen = true
        var published = false
        defer {
            if isOpen { close(descriptor) }
            if !published { try? FileManager.default.removeItem(at: staging) }
        }
        guard fchmod(descriptor, 0o600) == 0 else {
            throw CredentialExchangeError.atomicExchangeFailed(errno)
        }
        try writeAll(data, descriptor: descriptor)
        try fullSync(descriptor)
        guard close(descriptor) == 0 else { throw CredentialExchangeError.atomicExchangeFailed(errno) }
        isOpen = false
        guard rename(staging.path, destination.path) == 0 else {
            throw CredentialExchangeError.atomicExchangeFailed(errno)
        }
        published = true
        try syncDirectory(directory)
    }

    private static func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base + offset, bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw CredentialExchangeError.atomicExchangeFailed(errno)
                }
                offset += count
            }
        }
    }

    private static func fullSync(_ descriptor: Int32) throws {
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        let fullSyncError = errno
        if fullSyncError == EINVAL || fullSyncError == ENOTSUP {
            guard fsync(descriptor) == 0 else { throw CredentialExchangeError.atomicExchangeFailed(errno) }
            return
        }
        throw CredentialExchangeError.atomicExchangeFailed(fullSyncError)
    }

    private static func syncDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CredentialExchangeError.atomicExchangeFailed(errno) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw CredentialExchangeError.atomicExchangeFailed(errno) }
    }
}

/// A two-state transaction: before or after one atomic filesystem exchange.
/// The persisted inode identities let startup recovery distinguish those states
/// even if the process dies immediately after the syscall.
nonisolated enum CredentialFileExchangeTransaction {
    static func prepareAndExchange(
        _ request: CredentialFileExchangeRequest,
        fileOperator: CredentialFileOperating,
        journal: CredentialExchangeJournaling
    ) throws -> CredentialFileExchangeRecord {
        guard request.sourcePath != request.targetPath else { throw CredentialExchangeError.sameLocation }
        guard try journal.load() == nil else { throw CredentialExchangeError.journalAlreadyPending }
        let sourceIdentity = try fileOperator.identity(at: request.sourcePath)
        let targetIdentity: CredentialFileIdentity
        do {
            targetIdentity = try fileOperator.identity(at: request.targetPath)
        } catch CredentialExchangeError.missingSourceCredential {
            throw CredentialExchangeError.missingTargetCredential
        }
        guard sourceIdentity.device == targetIdentity.device else {
            throw CredentialExchangeError.crossVolume
        }
        guard sourceIdentity != targetIdentity else {
            throw CredentialExchangeError.duplicateCredentialIdentity
        }
        let record = CredentialFileExchangeRecord(
            event: request.event,
            phase: .prepared,
            sourcePath: request.sourcePath,
            targetPath: request.targetPath,
            sourceCredentialLocation: request.sourceCredentialLocation,
            targetCredentialLocation: request.targetCredentialLocation,
            sourceIdentity: sourceIdentity,
            targetIdentity: targetIdentity
        )
        try journal.save(record)
        try fileOperator.atomicallyExchange(request.sourcePath, request.targetPath)
        guard try state(of: record, fileOperator: fileOperator) == .swapped else {
            throw CredentialExchangeError.postconditionFailed
        }
        return record
    }

    static func state(
        of record: CredentialFileExchangeRecord,
        fileOperator: CredentialFileOperating
    ) throws -> CredentialFileExchangeState {
        let source = try fileOperator.identity(at: record.sourcePath)
        let target = try fileOperator.identity(at: record.targetPath)
        if source == record.sourceIdentity, target == record.targetIdentity { return .original }
        if source == record.targetIdentity, target == record.sourceIdentity { return .swapped }
        return .inconsistent
    }
}
