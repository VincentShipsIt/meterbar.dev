import Foundation
import Security

/// Decides whether securityd may put a dialog on screen for one keychain
/// operation.
///
/// This exists because there are **two** independent interaction surfaces on a
/// keychain read, and MeterBar was only closing one of them:
///
/// 1. **LocalAuthentication** — biometrics / passcode for items protected by a
///    `kSecAccessControl`. Suppressed by `kSecUseAuthenticationUIFail` and
///    `LAContext.interactionNotAllowed`, which is what
///    `ClaudeKeychainQuery.applyingAccessMode` already sets.
/// 2. **The legacy login-keychain ACL dialog** — "MeterBar wants to use the
///    <item> key in your keychain", raised by securityd whenever a decrypting
///    read targets a generic password whose trusted-application list does not
///    include the caller. Claude Code writes its credentials item, so MeterBar
///    is not in that list. **Nothing in the `SecItem` query dictionary
///    suppresses this one.** Only the process-level interaction flag does.
///
/// That gap is the bug: `ClaudeCodeLocalService.init` probes credentials from a
/// detached task on every launch, so every launch raised the ACL dialog. Saying
/// "Always Allow" did not end it, because a *successful* password entry records
/// no denial and therefore suppresses nothing on the next launch, and because
/// the walk visits several candidate services, each with an independent ACL.
///
/// Measured on the affected machine: with the query flags alone a background
/// read blocked on the dialog until it was killed; with the process flag it
/// returned `errSecAuthFailed` in 12 ms and drew nothing.
///
/// Suppression blocks **UI, not access**. A caller already in the item's ACL
/// still gets the data silently, so granting access remains permanent and only
/// the unsolicited prompt disappears.
nonisolated protocol KeychainInteractionGate: Sendable {
    /// Runs `perform` with securityd interaction forced to `allowed`, restoring
    /// the prior process state afterwards. Deliberately non-generic over
    /// `OSStatus`: `perform` stays non-escaping so callers can write to an
    /// `inout` result buffer inside it.
    func withUserInteraction(allowed: Bool, perform: () -> OSStatus) -> OSStatus
}

/// Whether this process may ever put a keychain approval dialog on screen.
///
/// The app grants it: an explicit Refresh is the user asking for the prompt.
/// The bundled `meterbar` CLI revokes it at launch. A grant made from the CLI
/// would land on the `meterbar` binary rather than on MeterBar.app, so it fixes
/// nothing for the app, and the CLI is usually run by scripts and launchd
/// agents that have nobody to answer a dialog. With the permission revoked,
/// every gated read fails fast and Claude falls back to `claude /usage`.
nonisolated public final class KeychainPromptPermission: @unchecked Sendable {
    public static let process = KeychainPromptPermission()

    private let lock = NSLock()
    private var granted = true

    public var isGranted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return granted
    }

    /// One-way for the life of the process: nothing re-grants it.
    public func revoke() {
        lock.lock()
        defer { lock.unlock() }
        granted = false
    }
}

/// Statuses the gate and the bounded interactive read return in place of a
/// Security result. Both are four-character codes outside Security's negative
/// range, so they can never collide with a real keychain status, and both map
/// to `ClaudeKeychainReadOutcome.failure`: neither records a denial, both fall
/// through to the CLI.
nonisolated enum KeychainInteractionStatus {
    /// Another read held the process-wide interaction flag for longer than the
    /// gate waits, almost always an approval dialog nobody has answered yet.
    static let busy: OSStatus = 0x6D62_427A // 'mbBz'
    /// An interactive read was still waiting on its approval dialog when the
    /// caller's deadline passed. The dialog stays up and its answer still
    /// counts, but the refresh no longer waits for it.
    static let promptTimedOut: OSStatus = 0x6D62_546F // 'mbTo'
}

/// Production gate, built on `SecKeychainSetUserInteractionAllowed`.
///
/// The API is deprecated (macOS 10.10) and warns at build time, which is
/// accepted on purpose: it is the only supported way to suppress the legacy ACL
/// dialog, it still functions on current macOS, and the modern
/// `kSecUseAuthenticationUI` family does not cover this surface. The warning is
/// the reminder to revisit if a replacement ever ships.
nonisolated struct LegacyKeychainInteractionGate: KeychainInteractionGate {
    /// The flag is process-global, so concurrent reads would otherwise stomp on
    /// each other's saved state — a background probe could leave interaction
    /// suppressed for a user-initiated refresh running beside it. Recursive so a
    /// nested read cannot deadlock against itself.
    private static let lock = NSRecursiveLock()

    /// An interactive read holds the lock for as long as its approval dialog is
    /// on screen, which has no upper bound. Waiting that long would freeze every
    /// other keychain read in the process (Claude, Cursor, Muse) behind one
    /// unanswered dialog, so a read that cannot get the lock in this window
    /// gives up with `KeychainInteractionStatus.busy`. Uncontended reads finish
    /// in milliseconds, so this only ever trips behind a pending dialog.
    static let defaultLockWait: TimeInterval = 3

    private let lockWait: TimeInterval
    private let permission: KeychainPromptPermission

    init(
        lockWait: TimeInterval = LegacyKeychainInteractionGate.defaultLockWait,
        permission: KeychainPromptPermission = .process
    ) {
        self.lockWait = lockWait
        self.permission = permission
    }

    /// Current process state, or nil when securityd will not report it.
    /// Exposed for tests, which assert the save/restore contract.
    static func currentUserInteractionAllowed() -> Bool? {
        var state: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&state) == errSecSuccess else { return nil }
        return state.boolValue
    }

    func withUserInteraction(allowed: Bool, perform: () -> OSStatus) -> OSStatus {
        guard Self.lock.lock(before: Date().addingTimeInterval(lockWait)) else {
            return KeychainInteractionStatus.busy
        }
        defer { Self.lock.unlock() }

        // A process that may not prompt never lifts the suppression, whatever
        // the caller asked for. This is the backstop for readers (Cursor, Muse)
        // that choose `allowed` from their own trigger.
        let effectiveAllowed = allowed && permission.isGranted

        // If either half of the save/restore pair is unavailable, run the
        // operation unwrapped rather than risk leaving the process in a state
        // that cannot be put back. Worst case is the pre-existing behaviour.
        guard let previous = Self.currentUserInteractionAllowed(),
              SecKeychainSetUserInteractionAllowed(effectiveAllowed) == errSecSuccess else {
            return perform()
        }
        defer { _ = SecKeychainSetUserInteractionAllowed(previous) }

        return perform()
    }
}

/// Runs a read that may sit on an approval dialog, but stops waiting for it
/// after `timeout`.
///
/// securityd gives an interactive read no deadline: it returns when the user
/// answers. A Refresh that hit an unanswered dialog (hidden behind a window, or
/// raised while the user was away) therefore never finished, and the card sat
/// on its cached reading as "Stale" with the Refresh pill stuck. Here the read
/// runs on its own thread; the caller gets `nil` at the deadline and can fall
/// back, while the dialog stays up. Whatever the user answers later is handed
/// to `onLateResult`, so a late "Always Allow" or "Deny" is still recorded.
nonisolated enum BoundedInteractiveRead {
    static func run<Value: Sendable>(
        timeout: TimeInterval,
        read: @escaping @Sendable () -> Value,
        onLateResult: @escaping @Sendable (Value) -> Void
    ) -> Value? {
        let handoff = Handoff<Value>()
        let finished = DispatchSemaphore(value: 0)
        // A dedicated thread rather than a GCD worker: the read can block for
        // as long as the dialog stays up, and must not hold a pool thread.
        Thread.detachNewThread {
            let value = read()
            if handoff.deliver(value) {
                finished.signal()
            } else {
                onLateResult(value)
            }
        }
        if finished.wait(timeout: .now() + timeout) == .success {
            return handoff.take()
        }
        return handoff.abandon()
    }

    /// Settles the race between the reader finishing and the caller giving up:
    /// exactly one side ends up owning the value.
    nonisolated private final class Handoff<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value?
        private var abandoned = false

        /// False when the caller already gave up; the reader then owns `value`.
        func deliver(_ newValue: Value) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !abandoned else { return false }
            value = newValue
            return true
        }

        func take() -> Value? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        /// The value if the reader beat the deadline by a hair, else nil, after
        /// which a late delivery goes to `onLateResult` instead.
        func abandon() -> Value? {
            lock.lock()
            defer { lock.unlock() }
            if let value { return value }
            abandoned = true
            return nil
        }
    }
}
