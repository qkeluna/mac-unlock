import Foundation

public enum ProximityZone: Equatable {
    /// Not enough information yet (just launched).
    case unknown
    /// Phone is close to the Mac.
    case near
    /// Phone is out of range (or the signal was lost).
    case away
}

public enum ProximityAction: Equatable {
    case none
    case lock
    case unlock
}

public struct ProximityConfig: Equatable {
    /// Lock once the phone is estimated farther than this (meters).
    public var lockDistance: Double
    /// Consider the phone "back" once it is closer than this (meters).
    /// Must be smaller than `lockDistance` so the two thresholds form a
    /// hysteresis band and the Mac does not flap between locked/unlocked.
    public var unlockDistance: Double
    /// The phone must stay beyond `lockDistance` this long before locking (seconds).
    public var lockDelay: TimeInterval
    /// Lock when no Bluetooth signal was received for this long (seconds); nil = never.
    public var signalLossTimeout: TimeInterval?

    public init(lockDistance: Double, unlockDistance: Double, lockDelay: TimeInterval, signalLossTimeout: TimeInterval?) {
        self.lockDistance = lockDistance
        self.unlockDistance = min(unlockDistance, lockDistance)
        self.lockDelay = lockDelay
        self.signalLossTimeout = signalLossTimeout
    }
}

/// Decides when to lock or unlock, based on the estimated distance.
///
/// Actions only fire on *transitions* (near → away locks, away → near unlocks).
/// That means if you unlock the Mac by hand while your phone is away, it won't
/// immediately lock again, and a manual lock is never undone by this policy alone.
public struct ProximityPolicy {
    public private(set) var zone: ProximityZone = .unknown
    public private(set) var farSince: Date?

    public init() {}

    /// Forget any pending "far" timer (e.g. after the Mac wakes from sleep).
    /// The zone is kept so that returning to a Mac that was locked while you
    /// were away still unlocks it.
    public mutating func resetTimers() {
        farSince = nil
    }

    /// - Parameters:
    ///   - distance: smoothed distance estimate in meters, nil if no recent samples.
    ///     Used to decide that you left (conservative, long window).
    ///   - recentDistance: estimate over a shorter window, used to notice quickly
    ///     that you came back. Defaults to `distance`.
    ///   - signalAge: seconds since the phone was last heard from.
    ///   - suppressLock: someone is using the Mac right now; never lock, and
    ///     restart the lock delay.
    public mutating func update(distance: Double?, recentDistance: Double? = nil, signalAge: TimeInterval,
                                now: Date, config: ProximityConfig, suppressLock: Bool = false) -> ProximityAction {
        let signalLost = config.signalLossTimeout.map { signalAge >= $0 } ?? false
        let returnDistance = recentDistance ?? distance
        let closeEnough = !signalLost && (returnDistance.map { $0 <= config.unlockDistance } ?? false)
        // Coming back wins over a stale long-window "too far", and both windows
        // must agree you're far before locking.
        let tooFar = !closeEnough
            && (distance.map { $0 > config.lockDistance } ?? false)
            && (recentDistance.map { $0 > config.lockDistance } ?? true)

        if (signalLost || tooFar) && suppressLock {
            farSince = nil
            return .none
        }

        if signalLost || tooFar {
            let since = farSince ?? now
            farSince = since
            // A lost signal already waited `signalLossTimeout`, don't add the delay on top.
            let delay = signalLost ? 0 : config.lockDelay
            if zone != .away, now.timeIntervalSince(since) >= delay {
                zone = .away
                return .lock
            }
            return .none
        }

        farSince = nil

        if closeEnough, zone != .near {
            let wasAway = zone == .away
            zone = .near
            return wasAway ? .unlock : .none
        }

        // In the hysteresis band (between unlock and lock distance): hold the current zone.
        return .none
    }
}
