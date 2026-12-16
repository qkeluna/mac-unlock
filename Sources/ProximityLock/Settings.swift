import Foundation
import ProximityCore

/// User preferences, persisted in UserDefaults.
final class Settings {
    private let defaults = UserDefaults.standard

    private enum Key {
        static let enabled = "enabled"
        static let deviceID = "deviceID"     // single device, before 1.2
        static let deviceName = "deviceName" // single device, before 1.2
        static let deviceIDs = "deviceIDs"
        static let deviceNames = "deviceNames"
        static let deviceCalibrations = "deviceCalibrations"
        static let lockDistance = "lockDistance"
        static let lockDelay = "lockDelay"
        static let signalLossTimeout = "signalLossTimeout"
        static let rssiAtOneMeter = "rssiAtOneMeter"
        static let pathLossExponent = "pathLossExponent"
        static let autoUnlock = "autoUnlock"
        static let dontLockWhileInUse = "dontLockWhileInUse"
        static let inUseSeconds = "inUseSeconds"
        static let dontLockWhileScreenKeptAwake = "dontLockWhileScreenKeptAwake"
        static let unlockWindowMinutes = "unlockWindowMinutes"
        static let notifyOnLock = "notifyOnLock"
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
            Key.inUseSeconds: 30.0,
            Key.dontLockWhileScreenKeptAwake: true,
            Key.unlockWindowMinutes: 30.0, // 0 = no limit
            Key.notifyOnLock: false,
        ])
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    /// Most devices you can track at once.
    static let maxDevices = 3

    /// The devices that count as "you" (iPhone, Apple Watch...), in the order chosen.
    var deviceIDs: [UUID] {
        get {
            if let ids = defaults.stringArray(forKey: Key.deviceIDs) {
                return ids.compactMap(UUID.init(uuidString:))
            }
            // Before 1.2 only one device could be chosen.
            return defaults.string(forKey: Key.deviceID).flatMap(UUID.init(uuidString:)).map { [$0] } ?? []
        }
        set {
            // Carry over the name a pre-1.2 version saved for its one device.
            if let legacy = defaults.string(forKey: Key.deviceID).flatMap(UUID.init(uuidString:)) {
                let name = defaults.string(forKey: Key.deviceName)
                defaults.removeObject(forKey: Key.deviceID)
                defaults.removeObject(forKey: Key.deviceName)
                if deviceName(for: legacy) == nil, let name { setDeviceName(name, for: legacy) }
            }
            defaults.set(newValue.prefix(Self.maxDevices).map(\.uuidString), forKey: Key.deviceIDs)
        }
    }

    func deviceName(for id: UUID) -> String? {
        if let name = (defaults.dictionary(forKey: Key.deviceNames) as? [String: String])?[id.uuidString] {
            return name
        }
        // Name saved by a version before 1.2, for its one device.
        return defaults.string(forKey: Key.deviceID) == id.uuidString ? defaults.string(forKey: Key.deviceName) : nil
    }

    func setDeviceName(_ name: String?, for id: UUID) {
        var names = defaults.dictionary(forKey: Key.deviceNames) as? [String: String] ?? [:]
        names[id.uuidString] = name
        defaults.set(names, forKey: Key.deviceNames)
    }

    /// Distance model for one device. Devices differ a lot (a Watch transmits
    /// much weaker than a phone), so each is calibrated on its own. Devices that
    /// were never calibrated use the shared `rssiAtOneMeter`/`pathLossExponent`.
    func calibration(for id: UUID) -> (rssiAtOneMeter: Double, pathLossExponent: Double) {
        if let values = (defaults.dictionary(forKey: Key.deviceCalibrations) as? [String: [Double]])?[id.uuidString],
           values.count == 2 {
            return (values[0], values[1])
        }
        return (rssiAtOneMeter, pathLossExponent)
    }

    func isCalibrated(_ id: UUID) -> Bool {
        (defaults.dictionary(forKey: Key.deviceCalibrations) as? [String: [Double]])?[id.uuidString] != nil
    }

    func setCalibration(rssiAtOneMeter: Double, pathLossExponent: Double, for id: UUID) {
        var all = defaults.dictionary(forKey: Key.deviceCalibrations) as? [String: [Double]] ?? [:]
        all[id.uuidString] = [rssiAtOneMeter, pathLossExponent]
        defaults.set(all, forKey: Key.deviceCalibrations)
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

    /// Shared distance model, used by devices without their own calibration
    /// (and, before 1.2, the calibration of the single device).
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

    /// How recent the last keyboard/mouse input must be for the Mac to count as in use.
    var inUseSeconds: TimeInterval {
        get { defaults.double(forKey: Key.inUseSeconds) }
        set { defaults.set(newValue, forKey: Key.inUseSeconds) }
    }

    /// Both in-use settings as one value: nil = off (lock regardless of input).
    /// Setting a time also turns the option on, so a menu choice is one click.
    var inUseHold: TimeInterval? {
        get { dontLockWhileInUse ? inUseSeconds : nil }
        set {
            if let seconds = newValue, seconds > 0 {
                inUseSeconds = seconds
                dontLockWhileInUse = true
            } else {
                dontLockWhileInUse = false
            }
        }
    }

    /// Choices offered in the menu and the settings window (0 = off).
    static let inUseChoices: [(title: String, seconds: Double)] = [
        ("Input in the last 10 seconds", 10), ("Input in the last 30 seconds", 30),
        ("Input in the last minute", 60), ("Input in the last 2 minutes", 120),
        ("Off (lock regardless)", 0),
    ]

    /// Skip locking while an app keeps the display awake (video, calls, slides).
    var dontLockWhileScreenKeptAwake: Bool {
        get { defaults.bool(forKey: Key.dontLockWhileScreenKeptAwake) }
        set { defaults.set(newValue, forKey: Key.dontLockWhileScreenKeptAwake) }
    }

    /// Auto-unlock only locks younger than this (minutes); nil = no limit.
    var unlockWindowMinutes: Double? {
        get { let v = defaults.double(forKey: Key.unlockWindowMinutes); return v > 0 ? v : nil }
        set { defaults.set(newValue ?? 0, forKey: Key.unlockWindowMinutes) }
    }

    /// Post a notification when ProximityLock locks the Mac, or can't unlock it.
    var notifyOnLock: Bool {
        get { defaults.bool(forKey: Key.notifyOnLock) }
        set { defaults.set(newValue, forKey: Key.notifyOnLock) }
    }

    var unlockGateConfig: AutoUnlockGate.Config {
        AutoUnlockGate.Config(unlockWindow: unlockWindowMinutes.map { $0 * 60 })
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
