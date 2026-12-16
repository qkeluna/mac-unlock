import AppKit
import CoreBluetooth
import ProximityCore

/// Glues Bluetooth readings, the proximity policy and the screen controller together.
final class ProximityEngine: BluetoothMonitorDelegate {
    struct Status: Equatable {
        var bluetoothState: CBManagerState
        var hasDevice: Bool
        var isConnected: Bool
        var rssi: Double?
        var distance: Double?
        var secondsSinceSignal: TimeInterval
        var zone: ProximityZone
        var isLocked: Bool
        var enabled: Bool
    }

    struct ActivityEntry {
        let date: Date
        let text: String
    }

    struct UnlockReport {
        let date: Date
        let outcome: ScreenController.UnlockOutcome
    }

    let settings: Settings
    let bluetooth = BluetoothMonitor()
    let screen = ScreenController()

    /// Called (on the main thread) after every tick and state change.
    var onUpdate: (() -> Void)?

    /// Long window: decides that you left. Short window: notices you're back.
    private let estimator = DistanceEstimator(window: 6)
    private let returnWindow: TimeInterval = 2.5

    private var policy = ProximityPolicy()
    private var lastSignal = Date()
    /// No decisions before this time (app launch, wake from sleep, settings change).
    private var graceUntil = Date().addingTimeInterval(10)
    private var timer: Timer?
    private var appNapActivity: NSObjectProtocol?

    /// Only auto-unlock a lock that we caused; manual locks stay locked.
    /// Set only when the screen actually locks right after we asked it to, so a
    /// failed proximity lock can never "adopt" a later idle or manual lock.
    private(set) var lockedByUs = false
    private var proximityLockRequestedAt: Date?

    /// Seconds (ticks) the phone was measured *away* while locked by us. Auto-unlock
    /// needs a few of them: a lock caused by a brief signal dip, with the phone
    /// still next to you, is then never undone automatically.
    private var awayEvidence = 0
    private let requiredAwayEvidence = 5

    /// Seconds of keyboard/mouse inactivity after which you count as "not using the Mac".
    private let inUseThreshold: TimeInterval = 10
    private var lockSuppressedLogged = false

    private(set) var activity: [ActivityEntry] = []
    /// Cached so the keychain is never read while the Mac is locked.
    var unlockPassword: String?

    /// Unlock attempts since the last lock. Capped so a problem never turns into
    /// a string of failed password attempts.
    private var unlockAttempts = 0
    private let maxUnlockAttempts = 2
    private var lastUnlockAttempt: Date?
    private(set) var lastUnlock: UnlockReport?

    private lazy var knownDeviceName: String? = settings.deviceName

    private var calibration: (samples: [Int], completion: (Int?) -> Void)?

    init(settings: Settings) {
        self.settings = settings
        bluetooth.delegate = self
        bluetooth.targetID = settings.deviceID


        screen.onLockStateChange = { [weak self] locked in
            guard let self else { return }
            if locked {
                let ours = self.proximityLockRequestedAt.map { Date().timeIntervalSince($0) < 5 } ?? false
                self.lockedByUs = ours
                self.proximityLockRequestedAt = nil
                if !ours { self.note("Locked (not by ProximityLock, won't auto-unlock)") }
            } else {
                self.lockedByUs = false
                self.unlockAttempts = 0
                self.note("Unlocked")
            }
            self.onUpdate?()
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Readings from before sleep are stale; give Bluetooth time to reconnect.
            self?.estimator.reset()
            self?.policy.resetTimers()
            self?.lastSignal = Date()
            self?.startGracePeriod(10)
        }

        updateActivityLevel()
    }

    /// Monitoring is running: a phone is chosen, Bluetooth is on and it's enabled.
    private var isMonitoring: Bool {
        settings.enabled && settings.deviceID != nil && bluetooth.state == .poweredOn
    }

    /// One shared timer drives everything (RSSI polling, decisions, the menu).
    /// - Monitoring: every 1 s, and App Nap is held off, because a menu bar app has
    ///   no windows and would otherwise get its timers throttled while the
    ///   screen is locked, exactly when unlocking needs them.
    /// - Idle (paused, no phone, Bluetooth off): every 5 s, and App Nap is allowed.
    private func updateActivityLevel() {
        let monitoring = isMonitoring
        // The device picker shows live signal bars, so it also gets 1 s updates.
        let interval: TimeInterval = (monitoring || bluetooth.isPickerOpen) ? 1 : 5
        if timer?.timeInterval != interval {
            timer?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
            timer.tolerance = interval * 0.25 // lets macOS coalesce our wakeups with others
            RunLoop.main.add(timer, forMode: .common) // keep ticking while the menu is open
            self.timer = timer
        }
        if monitoring, appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Monitoring iPhone proximity")
        } else if !monitoring, let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
    }

    // MARK: - Public

    var status: Status {
        let now = Date()
        let rssi = estimator.smoothedRSSI(now: now)
        return Status(
            bluetoothState: bluetooth.state,
            hasDevice: settings.deviceID != nil,
            isConnected: bluetooth.isConnected,
            rssi: rssi,
            distance: rssi.map { self.distance(forRSSI: $0) },
            secondsSinceSignal: now.timeIntervalSince(lastSignal),
            zone: policy.zone,
            isLocked: screen.isLocked,
            enabled: settings.enabled
        )
    }

    func selectDevice(_ device: DiscoveredDevice?) {
        settings.deviceID = device?.id
        settings.deviceName = device?.name
        knownDeviceName = device?.name
        bluetooth.targetID = device?.id
        estimator.reset()
        policy = ProximityPolicy()
        lastSignal = Date()
        startGracePeriod(8)
        updateActivityLevel()
        onUpdate?()
    }

    func setPickerOpen(_ open: Bool) {
        bluetooth.isPickerOpen = open
        updateActivityLevel()
    }

    func settingsChanged() {
        updateActivityLevel()
        policy.resetTimers()
        startGracePeriod(2)
        onUpdate?()
    }

    /// Manual lock from the menu: never auto-unlocked.
    func lockNow() {
        proximityLockRequestedAt = nil
        screen.lock()
    }

    private func lockForProximity(reason: String) {
        note("Locked: \(reason)")
        proximityLockRequestedAt = Date()
        unlockAttempts = 0
        lastUnlockAttempt = nil
        awayEvidence = 0
        screen.lock()
    }

    /// Locks now and tries to unlock after `delay` seconds, regardless of distance.
    /// Lets you check the unlock path without walking away.
    func testUnlock(after delay: TimeInterval = 6) {
        lockNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard let password = self.unlockPassword else {
                self.record(.noPassword)
                return
            }
            self.screen.unlock(password: password) { [weak self] outcome in self?.record(outcome) }
        }
    }

    /// Collects raw RSSI for `duration` seconds and reports the median.
    func calibrate(duration: TimeInterval = 8, completion: @escaping (Int?) -> Void) {
        calibration = ([], completion)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, let cal = self.calibration else { return }
            self.calibration = nil
            let median = DistanceEstimator.median(cal.samples.map { Double($0) }).map { Int($0.rounded()) }
            if let median { self.settings.rssiAtOneMeter = Double(median) }
            self.estimator.reset()
            self.settingsChanged()
            cal.completion(median)
        }
    }

    var isCalibrating: Bool { calibration != nil }

    // MARK: - BluetoothMonitorDelegate

    func bluetoothMonitor(_ monitor: BluetoothMonitor, didReceiveRSSI rssi: Int) {
        lastSignal = Date()
        estimator.add(rssi: rssi)
        calibration?.samples.append(rssi)
        // Cheap string compare per sample; UserDefaults is only written when the name changes.
        if let name = monitor.targetName, name != knownDeviceName {
            knownDeviceName = name
            settings.deviceName = name
        }
    }

    func bluetoothMonitorDidChangeState(_ monitor: BluetoothMonitor) {
        if monitor.state != .poweredOn { lastSignal = Date() } // don't treat "Bluetooth off" as "phone gone"
        updateActivityLevel()
        onUpdate?()
    }

    // MARK: - Private

    private func distance(forRSSI rssi: Double) -> Double {
        DistanceEstimator.distance(rssi: rssi, rssiAtOneMeter: settings.rssiAtOneMeter,
                                   pathLossExponent: settings.pathLossExponent)
    }

    private func startGracePeriod(_ seconds: TimeInterval) {
        graceUntil = max(graceUntil, Date().addingTimeInterval(seconds))
    }

    private func record(_ outcome: ScreenController.UnlockOutcome) {
        lastUnlock = UnlockReport(date: Date(), outcome: outcome)
        note("Unlock attempt: \(outcome.description)")
        onUpdate?()
    }

    private func note(_ text: String) {
        appLog.info("\(text, privacy: .public)")
        activity.insert(ActivityEntry(date: Date(), text: text), at: 0)
        if activity.count > 15 { activity.removeLast() }
    }

    /// Seconds since the last keyboard, mouse or trackpad input.
    private static var secondsSinceUserInput: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static func format(_ meters: Double?) -> String {
        meters.map { String(format: "~%.1f m", $0) } ?? "no signal"
    }

    private func tick() {
        defer { onUpdate?() }
        bluetooth.poll()
        let now = Date()
        guard settings.enabled, settings.deviceID != nil, bluetooth.state == .poweredOn,
              now >= graceUntil, !isCalibrating else { return }

        let longDistance = estimator.smoothedRSSI(now: now).map { self.distance(forRSSI: $0) }
        let recentDistance = estimator.smoothedRSSI(now: now, within: returnWindow).map { self.distance(forRSSI: $0) }
        let signalAge = now.timeIntervalSince(lastSignal)
        let config = settings.proximityConfig
        let inUse = settings.dontLockWhileInUse && !screen.isLocked && Self.secondsSinceUserInput < inUseThreshold

        let action = policy.update(distance: longDistance, recentDistance: recentDistance,
                                   signalAge: signalAge, now: now, config: config, suppressLock: inUse)

        // Log once per streak when activity prevents a lock.
        let wouldBeFar = (longDistance.map { $0 > config.lockDistance } ?? false)
            || (config.signalLossTimeout.map { signalAge >= $0 } ?? false)
        if inUse && wouldBeFar && policy.zone != .away {
            if !lockSuppressedLogged { note("Not locking: Mac in use (iPhone \(Self.format(longDistance)))") }
            lockSuppressedLogged = true
        } else {
            lockSuppressedLogged = false
        }

        if action == .lock, !screen.isLocked {
            let signalLost = config.signalLossTimeout.map { signalAge >= $0 } ?? false
            lockForProximity(reason: signalLost
                ? "no signal for \(Int(signalAge)) s"
                : "iPhone \(Self.format(longDistance)) (limit \(String(format: "%.1f", config.lockDistance)) m)")
        }

        // Evidence that you really left, gathered while locked. Uses the short
        // window: the 6 s median lags, and would keep "seeing" you far for a few
        // seconds after a lock caused by a brief dip.
        let farRightNow = recentDistance.map { $0 > config.lockDistance } ?? (signalAge >= 5)
        if screen.isLocked, lockedByUs, farRightNow {
            awayEvidence += 1
        }

        // Unlocking is level-triggered (not just on the away -> near edge) so a
        // failed first attempt, e.g. keystrokes lost while the display was waking,
        // gets one more try while you're standing at the Mac.
        if policy.zone == .near { tryAutoUnlock(now: now) }
    }

    private func tryAutoUnlock(now: Date) {
        guard settings.autoUnlock, screen.isLocked, lockedByUs, !screen.isUnlocking,
              awayEvidence >= requiredAwayEvidence,
              unlockAttempts < maxUnlockAttempts,
              lastUnlockAttempt.map({ now.timeIntervalSince($0) > 6 }) ?? true else { return }
        guard let password = unlockPassword else {
            if lastUnlock?.outcome != .noPassword { record(.noPassword) }
            return
        }
        unlockAttempts += 1
        lastUnlockAttempt = now
        note("iPhone back, unlocking (attempt \(unlockAttempts))")
        screen.unlock(password: password) { [weak self] outcome in
            guard let self else { return }
            self.record(outcome)
            // A missing permission won't fix itself; don't burn the second attempt.
            if outcome == .noPermission { self.unlockAttempts = self.maxUnlockAttempts }
        }
    }
}
