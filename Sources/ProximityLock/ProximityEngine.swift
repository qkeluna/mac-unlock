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
    private var activity: NSObjectProtocol?

    /// Only auto-unlock a lock that we caused; manual locks stay locked.
    private(set) var lockedByUs = false
    /// Cached so the keychain is never read while the Mac is locked.
    var unlockPassword: String?

    /// Unlock attempts since the last lock. Capped so a problem never turns into
    /// a string of failed password attempts.
    private var unlockAttempts = 0
    private let maxUnlockAttempts = 2
    private var lastUnlockAttempt: Date?
    private(set) var lastUnlock: UnlockReport?

    private var calibration: (samples: [Int], completion: (Int?) -> Void)?

    init(settings: Settings) {
        self.settings = settings
        bluetooth.delegate = self
        bluetooth.targetID = settings.deviceID

        // A menu bar app has no visible windows, so App Nap would throttle our
        // timers (especially while the screen is locked) and delay unlocking.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Monitoring iPhone proximity")

        screen.onLockStateChange = { [weak self] locked in
            guard let self else { return }
            if !locked {
                self.lockedByUs = false
                self.unlockAttempts = 0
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

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common) // keep ticking while the menu is open
        self.timer = timer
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
        bluetooth.targetID = device?.id
        estimator.reset()
        policy = ProximityPolicy()
        lastSignal = Date()
        startGracePeriod(8)
        onUpdate?()
    }

    func settingsChanged() {
        policy.resetTimers()
        startGracePeriod(2)
        onUpdate?()
    }

    /// Manual lock from the menu: never auto-unlocked.
    func lockNow() {
        lockedByUs = false
        screen.lock()
    }

    private func lockForProximity() {
        lockedByUs = true
        unlockAttempts = 0
        lastUnlockAttempt = nil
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
        if let name = monitor.targetName, name != settings.deviceName { settings.deviceName = name }
    }

    func bluetoothMonitorDidChangeState(_ monitor: BluetoothMonitor) {
        if monitor.state != .poweredOn { lastSignal = Date() } // don't treat "Bluetooth off" as "phone gone"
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
        onUpdate?()
    }

    private func tick() {
        defer { onUpdate?() }
        let now = Date()
        guard settings.enabled, settings.deviceID != nil, bluetooth.state == .poweredOn,
              now >= graceUntil, !isCalibrating else { return }

        let longDistance = estimator.smoothedRSSI(now: now).map { self.distance(forRSSI: $0) }
        let recentDistance = estimator.smoothedRSSI(now: now, within: returnWindow).map { self.distance(forRSSI: $0) }
        let action = policy.update(distance: longDistance, recentDistance: recentDistance,
                                   signalAge: now.timeIntervalSince(lastSignal),
                                   now: now, config: settings.proximityConfig)

        if action == .lock, !screen.isLocked {
            lockForProximity()
        }

        // Unlocking is level-triggered (not just on the away -> near edge) so a
        // failed first attempt, e.g. keystrokes lost while the display was waking,
        // gets one more try while you're standing at the Mac.
        if policy.zone == .near { tryAutoUnlock(now: now) }
    }

    private func tryAutoUnlock(now: Date) {
        guard settings.autoUnlock, screen.isLocked, lockedByUs, !screen.isUnlocking,
              unlockAttempts < maxUnlockAttempts,
              lastUnlockAttempt.map({ now.timeIntervalSince($0) > 6 }) ?? true else { return }
        guard let password = unlockPassword else {
            if lastUnlock?.outcome != .noPassword { record(.noPassword) }
            return
        }
        unlockAttempts += 1
        lastUnlockAttempt = now
        screen.unlock(password: password) { [weak self] outcome in
            guard let self else { return }
            self.record(outcome)
            // A missing permission won't fix itself; don't burn the second attempt.
            if outcome == .noPermission { self.unlockAttempts = self.maxUnlockAttempts }
        }
    }
}
