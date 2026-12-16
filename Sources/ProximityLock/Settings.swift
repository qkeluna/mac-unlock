import Foundation
import ProximityCore

/// User preferences, persisted in UserDefaults.
final class Settings {
    private let defaults = UserDefaults.standard

    private enum Key {
        static let enabled = "enabled"
        static let deviceID = "deviceID"
        static let deviceName = "deviceName"
        static let lockDistance = "lockDistance"
        static let lockDelay = "lockDelay"
        static let signalLossTimeout = "signalLossTimeout"
        static let rssiAtOneMeter = "rssiAtOneMeter"
        static let pathLossExponent = "pathLossExponent"
        static let autoUnlock = "autoUnlock"
        static let dontLockWhileInUse = "dontLockWhileInUse"
    }

    init() {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.lockDistance: 2.0,
            Key.lockDelay: 5.0,
            Key.signalLossTimeout: 30.0, // 0 = never
            Key.rssiAtOneMeter: -59.0,   // typical iPhone; use "Calibrate" to measure yours
            Key.pathLossExponent: 2.5,   // indoor environment
            Key.autoUnlock: false,
            Key.dontLockWhileInUse: true,
        ])
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    var deviceID: UUID? {
        get { defaults.string(forKey: Key.deviceID).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Key.deviceID) }
    }

    var deviceName: String? {
        get { defaults.string(forKey: Key.deviceName) }
        set { defaults.set(newValue, forKey: Key.deviceName) }
    }

    /// Meters, 1–5.
    var lockDistance: Double {
        get { defaults.double(forKey: Key.lockDistance) }
        set { defaults.set(newValue, forKey: Key.lockDistance) }
    }

    /// The phone has to come back to 70 % of the lock distance (min 0.75 m) before
    /// it counts as "back". The gap prevents lock/unlock flapping at the boundary.
    var unlockDistance: Double {
        min(lockDistance, max(0.75, lockDistance * 0.7))
    }

    var lockDelay: TimeInterval {
        get { defaults.double(forKey: Key.lockDelay) }
        set { defaults.set(newValue, forKey: Key.lockDelay) }
    }

    /// nil = never lock because of signal loss alone.
    var signalLossTimeout: TimeInterval? {
        get { let v = defaults.double(forKey: Key.signalLossTimeout); return v > 0 ? v : nil }
        set { defaults.set(newValue ?? 0, forKey: Key.signalLossTimeout) }
    }

    var rssiAtOneMeter: Double {
        get { defaults.double(forKey: Key.rssiAtOneMeter) }
        set { defaults.set(newValue, forKey: Key.rssiAtOneMeter) }
    }

    var pathLossExponent: Double {
        get { defaults.double(forKey: Key.pathLossExponent) }
        set { defaults.set(newValue, forKey: Key.pathLossExponent) }
    }

    var autoUnlock: Bool {
        get { defaults.bool(forKey: Key.autoUnlock) }
        set { defaults.set(newValue, forKey: Key.autoUnlock) }
    }

    /// Skip locking while there was keyboard/mouse input in the last few seconds:
    /// if you're typing, you're at the Mac, whatever the Bluetooth signal says.
    var dontLockWhileInUse: Bool {
        get { defaults.bool(forKey: Key.dontLockWhileInUse) }
        set { defaults.set(newValue, forKey: Key.dontLockWhileInUse) }
    }

    var proximityConfig: ProximityConfig {
        ProximityConfig(
            lockDistance: lockDistance,
            unlockDistance: unlockDistance,
            lockDelay: lockDelay,
            signalLossTimeout: signalLossTimeout
        )
    }
}
