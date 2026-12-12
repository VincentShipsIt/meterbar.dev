import Security
import XCTest
@testable import MeterBar

/// The real gate touches process-global securityd state, so these tests assert
/// the two properties that make that safe: the suppression is in force for the
/// duration of the operation, and the prior state is always put back.
final class KeychainInteractionGateTests: XCTestCase {
    func testSuppressionIsInForceForTheDurationOfTheOperation() throws {
        let gate = LegacyKeychainInteractionGate()
        var observedInside: Bool?

        let status = gate.withUserInteraction(allowed: false) {
            observedInside = LegacyKeychainInteractionGate.currentUserInteractionAllowed()
            return errSecSuccess
        }

        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(
            try XCTUnwrap(observedInside),
            false,
            "The keychain operation must run with securityd UI suppressed."
        )
    }

    func testAllowedOperationRunsWithInteractionPermitted() throws {
        let gate = LegacyKeychainInteractionGate()
        var observedInside: Bool?

        _ = gate.withUserInteraction(allowed: true) {
            observedInside = LegacyKeychainInteractionGate.currentUserInteractionAllowed()
            return errSecSuccess
        }

        XCTAssertEqual(try XCTUnwrap(observedInside), true)
    }

    func testPreviousProcessStateIsRestoredAfterwards() throws {
        let gate = LegacyKeychainInteractionGate()
        let before = try XCTUnwrap(LegacyKeychainInteractionGate.currentUserInteractionAllowed())

        _ = gate.withUserInteraction(allowed: !before) { errSecSuccess }

        XCTAssertEqual(LegacyKeychainInteractionGate.currentUserInteractionAllowed(), before)
    }

    func testOperationStatusIsReturnedUnchanged() {
        let gate = LegacyKeychainInteractionGate()

        XCTAssertEqual(
            gate.withUserInteraction(allowed: false) { errSecAuthFailed },
            errSecAuthFailed
        )
    }

    /// The gate serializes on a process-global flag. A recursive lock is the
    /// point: a nested read must not deadlock, and the innermost restore must
    /// not leak out past the outer scope.
    func testNestedUseRestoresEachScopeInTurn() throws {
        let gate = LegacyKeychainInteractionGate()
        let before = try XCTUnwrap(LegacyKeychainInteractionGate.currentUserInteractionAllowed())
        var observedAfterInnerScope: Bool?

        _ = gate.withUserInteraction(allowed: false) {
            _ = gate.withUserInteraction(allowed: true) { errSecSuccess }
            observedAfterInnerScope = LegacyKeychainInteractionGate.currentUserInteractionAllowed()
            return errSecSuccess
        }

        XCTAssertEqual(try XCTUnwrap(observedAfterInnerScope), false)
        XCTAssertEqual(LegacyKeychainInteractionGate.currentUserInteractionAllowed(), before)
    }

    /// A dialog nobody answers held the lock indefinitely, so every later
    /// read on another thread (Cursor, Muse, the next refresh) hung behind it.
    func testReadOnAnotherThreadGivesUpWhileTheFlagIsHeld() {
        let holder = LegacyKeychainInteractionGate()
        let waiter = LegacyKeychainInteractionGate(lockWait: 0.05)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holderDone = DispatchSemaphore(value: 0)

        Thread.detachNewThread {
            _ = holder.withUserInteraction(allowed: true) {
                entered.signal()
                release.wait()
                return errSecSuccess
            }
            holderDone.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        var ran = false
        let status = waiter.withUserInteraction(allowed: false) {
            ran = true
            return errSecSuccess
        }

        release.signal()
        XCTAssertEqual(holderDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(status, KeychainInteractionStatus.busy)
        XCTAssertFalse(ran, "A busy gate must not run the keychain operation.")
    }

    func testRevokedPermissionRunsAnAllowedReadWithInteractionSuppressed() throws {
        let permission = KeychainPromptPermission()
        permission.revoke()
        let gate = LegacyKeychainInteractionGate(permission: permission)
        var observedInside: Bool?

        _ = gate.withUserInteraction(allowed: true) {
            observedInside = LegacyKeychainInteractionGate.currentUserInteractionAllowed()
            return errSecSuccess
        }

        XCTAssertFalse(permission.isGranted)
        XCTAssertEqual(try XCTUnwrap(observedInside), false)
    }

    // MARK: - BoundedInteractiveRead

    func testBoundedReadReturnsAValueThatArrivesInTime() {
        let value = BoundedInteractiveRead.run(
            timeout: 5,
            read: { 42 },
            onLateResult: { _ in XCTFail("An in-time value is never late.") }
        )

        XCTAssertEqual(value, 42)
    }

    func testBoundedReadGivesUpAtTheDeadlineAndHandsTheLateValueOn() {
        let release = DispatchSemaphore(value: 0)
        let late = expectation(description: "late result delivered")
        let lateValue = LockedBox<Int?>(nil)

        let value = BoundedInteractiveRead.run(
            timeout: 0.05,
            read: { () -> Int in
                release.wait()
                return 7
            },
            onLateResult: { value in
                lateValue.set(value)
                late.fulfill()
            }
        )

        XCTAssertNil(value)
        release.signal()
        wait(for: [late], timeout: 5)
        XCTAssertEqual(lateValue.get(), 7)
    }
}

nonisolated private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}
