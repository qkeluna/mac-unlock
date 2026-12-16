import Foundation

/// All the rules that decide whether ProximityLock may type your password
/// into the lock screen. Pure state machine, so every rule is unit-tested.
///
/// An auto-unlock is allowed only when **all** of these hold:
/// 1. ProximityLock itself caused the lock: the screen locked within
///    `ownLockWindow` of a proximity lock request. Manual, idle, screensaver
///    and lid locks are never undone.
/// 2. You were really gone: the phone was measured away for at least
///    `requiredAwaySeconds` while locked. A lock caused by a brief signal dip,
///    with the phone still beside you, stays locked.
/// 3. The lock is recent: at most `unlockWindow` old (nil = no limit). After
///    that you unlock by hand, which limits what a stolen phone can do later.
/// 4. Attempts are capped (`maxAttempts`, `retryInterval` apart), and the gate
///    can be closed for good (wrong password, no permission) until the next lock.
public struct AutoUnlockGate: Equatable {
    public struct Config: Equatable {
        public var requiredAwaySeconds: Int
        public var maxAttempts: Int
        public var retryInterval: TimeInterval
        public var unlockWindow: TimeInterval?
        public var ownLockWindow: TimeInterval

        public init(requiredAwaySeconds: Int = 5, maxAttempts: Int = 2, retryInterval: TimeInterval = 6,
                    unlockWindow: TimeInterval? = 30 * 60, ownLockWindow: TimeInterval = 5) {
            self.requiredAwaySeconds = requiredAwaySeconds
            self.maxAttempts = maxAttempts
            self.retryInterval = retryInterval
            self.unlockWindow = unlockWindow
            self.ownLockWindow = ownLockWindow
        }
    }

    public enum Decision: Equatable {
        case attempt
        case notOurLock
        case notAwayLongEnough
        case windowExpired
        case closed
        case waitBeforeRetry
    }

    public private(set) var lockRequestedAt: Date?
    public private(set) var lockedByUs = false
    public private(set) var lockedAt: Date?
    public private(set) var awaySeconds = 0
    public private(set) var attempts = 0
    public private(set) var lastAttempt: Date?
    public private(set) var isClosed = false

    public init() {}

    /// ProximityLock is about to lock the screen because you walked away.
    public mutating func proximityLockRequested(at now: Date) {
        lockRequestedAt = now
    }

    /// The screen locked. Returns whether ProximityLock caused it.
    @discardableResult
    public mutating func screenLocked(at now: Date, config: Config) -> Bool {
        let ours = lockRequestedAt.map { now.timeIntervalSince($0) < config.ownLockWindow } ?? false
        lockRequestedAt = nil
        lockedByUs = ours
        lockedAt = now
        awaySeconds = 0
        attempts = 0
        lastAttempt = nil
        isClosed = false
        return ours
    }

    public mutating func screenUnlocked() {
        self = AutoUnlockGate()
    }

    /// Call once per second while locked and the phone is measured away.
    public mutating func phoneAwayTick() {
        if lockedByUs { awaySeconds += 1 }
    }

    /// No more attempts for this lock (wrong password, missing permission).
    public mutating func close() {
        isClosed = true
    }

    /// Whether to try now. `.attempt` also records the attempt.
    public mutating func decide(now: Date, config: Config) -> Decision {
        guard lockedByUs, let lockedAt else { return .notOurLock }
        guard !isClosed, attempts < config.maxAttempts else { return .closed }
        if let window = config.unlockWindow, now.timeIntervalSince(lockedAt) > window { return .windowExpired }
        guard awaySeconds >= config.requiredAwaySeconds else { return .notAwayLongEnough }
        if let last = lastAttempt, now.timeIntervalSince(last) < config.retryInterval { return .waitBeforeRetry }
        attempts += 1
        lastAttempt = now
        return .attempt
    }
}
