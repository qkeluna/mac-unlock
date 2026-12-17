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
    /// A dip back inside the lock distance shorter than this doesn't restart the
    /// lock delay. Bluetooth readings near the limit jump around; without this a
    /// phone a few meters away may never read "far" for the whole delay in one go.
    public var farInterruptionTolerance: TimeInterval
    /// Staying this long inside `sustainedReturnDistance` also counts as being
    /// back. A phone in a pocket, with your body in the way, can sit just
    /// outside `unlockDistance` for as long as you're at the desk.
    public var sustainedReturnDelay: TimeInterval

    public init(lockDistance: Double, unlockDistance: Double, lockDelay: TimeInterval, signalLossTimeout: TimeInterval?,
                farInterruptionTolerance: TimeInterval = 3, sustainedReturnDelay: TimeInterval = 4) {
        self.lockDistance = lockDistance
        self.unlockDistance = min(unlockDistance, lockDistance)
        self.lockDelay = lockDelay
        self.signalLossTimeout = signalLossTimeout
        self.farInterruptionTolerance = farInterruptionTolerance
        self.sustainedReturnDelay = sustainedReturnDelay
    }

    /// Halfway between the unlock and the lock distance.
    public var sustainedReturnDistance: Double {
        (unlockDistance + lockDistance) / 2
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
    /// First not-far tick since the last far one; tells a short dip from a real return.
    private var notFarSince: Date?
    /// Since when the phone has been inside the sustained-return distance while away.
    private var returnSince: Date?
    /// The screen was unlocked by hand while the phone counted as away.
    private var unlockedWhileAway = false

    public init() {}

    /// Forget any pending "far" timer (e.g. after the Mac wakes from sleep).
    /// The zone is kept so that returning to a Mac that was locked while you
    /// were away still unlocks it.
    public mutating func resetTimers() {
        farSince = nil
        notFarSince = nil
        returnSince = nil
    }

    /// The screen was unlocked (by you or by auto-unlock).
    ///
    /// If the phone still counts as away, the policy would otherwise wait for
    /// it to come inside `unlockDistance` before it could ever lock again, and
    /// a phone in your pocket may not read that close. So from now on any
    /// reading inside the lock distance counts as "the phone is with you".
    /// A phone that really is elsewhere keeps the Mac from re-locking, as before.
    public mutating func screenUnlocked() {
        if zone == .away { unlockedWhileAway = true }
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
            notFarSince = nil
            returnSince = nil
            return .none
        }

        if signalLost || tooFar {
            returnSince = nil
            // A long enough stretch inside the lock distance restarts the delay;
            // a short dip doesn't.
            if let dip = notFarSince, now.timeIntervalSince(dip) > config.farInterruptionTolerance {
                farSince = nil
            }
            notFarSince = nil
            let since = farSince ?? now
            farSince = since
            // A lost signal already waited `signalLossTimeout`, don't add the delay on top.
            let delay = signalLost ? 0 : config.lockDelay
            if zone != .away, now.timeIntervalSince(since) >= delay {
                zone = .away
                unlockedWhileAway = false
                return .lock
            }
            return .none
        }

        // Not far on this tick. Keep the lock timer through a short dip, but
        // being clearly back, or inside the lock distance for longer, clears it.
        let dipStart = notFarSince ?? now
        notFarSince = dipStart
        if closeEnough || now.timeIntervalSince(dipStart) > config.farInterruptionTolerance {
            farSince = nil
        }

        if closeEnough {
            returnSince = nil
            unlockedWhileAway = false
            if zone != .near {
                let wasAway = zone == .away
                zone = .near
                return wasAway ? .unlock : .none
            }
            return .none
        }

        guard zone == .away, let returnDistance else {
            returnSince = nil
            return .none
        }

        // Unlocked by hand while away: the first reading inside the lock
        // distance re-arms locking. Nothing to unlock, so no action.
        if unlockedWhileAway, returnDistance <= config.lockDistance {
            unlockedWhileAway = false
            returnSince = nil
            farSince = nil // left over from before the lock
            zone = .near
            return .none
        }

        // Inside the hysteresis band: hold the zone, unless you've been well
        // inside the lock distance for a while.
        if returnDistance <= config.sustainedReturnDistance {
            let since = returnSince ?? now
            returnSince = since
            if now.timeIntervalSince(since) >= config.sustainedReturnDelay {
                returnSince = nil
                farSince = nil
                zone = .near
                return .unlock
            }
        } else {
            returnSince = nil
        }
        return .none
    }
}
