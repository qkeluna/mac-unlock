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

    /// Every rule for whether an auto-unlock may happen (our own lock, really
    /// away, within the time window, attempts capped). Unit-tested in ProximityCore.
    private var gate = AutoUnlockGate()
    /// Logged once per lock when the gate says no while the phone is back.
    private var lastGateRefusal: AutoUnlockGate.Decision?

    /// False while another user is in front (Fast User Switching).
    private var sessionActive = ScreenController.sessionIsOnConsole()
    /// The saved password failed verification; auto-unlock is off until it's set again.
    private(set) var passwordRejected = false

    /// Seconds of keyboard/mouse inactivity after which you count as "not using the Mac".
    private let inUseThreshold: TimeInterval = 10
    private var lockSuppressedLogged = false

    private(set) var activity: [ActivityEntry] = []
    /// Cached so the keychain is never read while the Mac is locked.
    var unlockPassword: String?

    private(set) var lastUnlock: UnlockReport?

    private lazy var knownDeviceName: String? = settings.deviceName

    /// Raw samples being collected for one calibration step.
    private var measurement: (samples: [Int], completion: ([Int]) -> Void)?
    /// True for the whole calibration wizard. Lock decisions pause, so carrying
    /// the phone to the second point doesn't lock the Mac midway.
    private var calibrationSession = false

    init(settings: Settings) {
        self.settings = settings
        bluetooth.delegate = self
        bluetooth.targetID = settings.deviceID


        screen.onLockStateChange = { [weak self] locked in
            guard let self else { return }
            if locked {
                self.lastGateRefusal = nil
                let ours = self.gate.screenLocked(at: Date(), config: self.settings.unlockGateConfig)
                if !ours { self.note("Locked (not by ProximityLock, won't auto-unlock)") }
            } else {
                self.gate.screenUnlocked()
                self.note("Unlocked")
            }
            self.onUpdate?()
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        // Fast User Switching: do nothing while another user is in front.
        wsnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = false
            self?.note("Paused: another user is using the screen")
        }
        wsnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = true
            self?.policy.resetTimers()
            self?.startGracePeriod(10)
        }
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
        screen.lock()
    }

    private func lockForProximity(reason: String) {
        note("Locked: \(reason)")
        gate.proximityLockRequested(at: Date())
        screen.lock()
    }

    /// A password was (re)entered and verified in the menu.
    func passwordUpdated(_ password: String?) {
        unlockPassword = password
        passwordRejected = false
        onUpdate?()
    }

    /// Re-checks the saved password against the account (e.g. at launch), so a
    /// changed login password is caught while you're at the Mac.
    func verifySavedPassword() {
        guard let password = unlockPassword else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = ScreenController.verifyLoginPassword(password)
            DispatchQueue.main.async { if !ok { self?.rejectPassword() } }
        }
    }

    private func rejectPassword() {
        unlockPassword = nil
        passwordRejected = true
        note("Saved password no longer works; auto-unlock paused until you set it again")
        onUpdate?()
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
            self.screen.unlock(password: password) { [weak self] outcome in
                self?.record(outcome)
                if outcome == .wrongPassword { self?.rejectPassword() }
            }
        }
    }

    func beginCalibration() {
        calibrationSession = true
        onUpdate?()
    }

    /// Ends the wizard. `result` (nil = cancelled) replaces the distance model.
    func endCalibration(saving result: TwoPointCalibration.Result?) {
        calibrationSession = false
        measurement = nil
        if let result {
            settings.rssiAtOneMeter = result.rssiAtOneMeter
            settings.pathLossExponent = result.pathLossExponent
            note(String(format: "Calibrated: %.0f dBm at 1 m, fade factor n = %.2f",
                        result.rssiAtOneMeter, result.pathLossExponent))
        }
        estimator.reset()
        policy.resetTimers()
        lastSignal = Date()
        startGracePeriod(5)
        onUpdate?()
    }

    /// Collects raw RSSI samples for `duration` seconds.
    func measure(duration: TimeInterval = 8, completion: @escaping ([Int]) -> Void) {
        measurement = ([], completion)
        onUpdate?()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, let m = self.measurement else { return }
            self.measurement = nil
            self.onUpdate?()
            m.completion(m.samples)
        }
    }

    var isCalibrating: Bool { calibrationSession || measurement != nil }
    var isMeasuring: Bool { measurement != nil }

    // MARK: - BluetoothMonitorDelegate

    func bluetoothMonitor(_ monitor: BluetoothMonitor, didReceiveRSSI rssi: Int) {
        lastSignal = Date()
        estimator.add(rssi: rssi)
        measurement?.samples.append(rssi)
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
              sessionActive, now >= graceUntil, !isCalibrating else { return }

        let longDistance = estimator.smoothedRSSI(now: now).map { self.distance(forRSSI: $0) }
        let recentDistance = estimator.smoothedRSSI(now: now, within: returnWindow).map { self.distance(forRSSI: $0) }
        let signalAge = now.timeIntervalSince(lastSignal)
        let config = settings.proximityConfig
        let wouldBeFar = (longDistance.map { $0 > config.lockDistance } ?? false)
            || (config.signalLossTimeout.map { signalAge >= $0 } ?? false)

        // Reasons not to lock even though the phone seems away. The display check
        // asks IOKit, so it only runs when a lock is actually on the table.
        var holdReason: String?
        if !screen.isLocked, wouldBeFar, policy.zone != .away {
            if settings.dontLockWhileInUse, Self.secondsSinceUserInput < inUseThreshold {
                holdReason = "Mac in use"
            } else if settings.dontLockWhileScreenKeptAwake, let app = ScreenController.displayAwakeHolder() {
                holdReason = "\(app) is keeping the screen awake"
            }
        }

        let action = policy.update(distance: longDistance, recentDistance: recentDistance,
                                   signalAge: signalAge, now: now, config: config,
                                   suppressLock: holdReason != nil)

        // Log once per streak when something holds off a lock.
        if let holdReason {
            if !lockSuppressedLogged { note("Not locking: \(holdReason) (iPhone \(Self.format(longDistance)))") }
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
        if screen.isLocked, farRightNow {
            gate.phoneAwayTick()
        }

        // Unlocking is level-triggered (not just on the away -> near edge) so a
        // failed first attempt, e.g. keystrokes lost while the display was waking,
        // gets one more try while you're standing at the Mac.
        if policy.zone == .near { tryAutoUnlock(now: now) }
    }

    private func tryAutoUnlock(now: Date) {
        guard settings.autoUnlock, screen.isLocked, !screen.isUnlocking else { return }
        let decision = gate.decide(now: now, config: settings.unlockGateConfig)
        guard decision == .attempt else {
            // Explain once per lock why a returning phone didn't unlock the Mac.
            if decision != lastGateRefusal, decision == .windowExpired || decision == .notAwayLongEnough {
                note(decision == .windowExpired
                     ? "iPhone back, but the lock is older than the auto-unlock limit"
                     : "iPhone back, but it wasn't away long enough to auto-unlock")
            }
            lastGateRefusal = decision
            return
        }
        guard let password = unlockPassword else {
            gate.close()
            record(.noPassword)
            return
        }
        note("iPhone back, unlocking (attempt \(gate.attempts))")
        screen.unlock(password: password) { [weak self] outcome in
            guard let self else { return }
            self.record(outcome)
            switch outcome {
            case .wrongPassword:
                self.gate.close()
                self.rejectPassword()
            case .noPermission, .notOnConsole:
                // Won't fix itself within this lock; don't burn the second attempt.
                self.gate.close()
            default:
                break
            }
        }
    }
}
