import AppKit
import CoreBluetooth
import ProximityCore

/// Glues Bluetooth readings, the proximity policy and the screen controller together.
final class ProximityEngine: BluetoothMonitorDelegate {
    struct DeviceStatus: Equatable {
        var id: UUID
        var name: String
        var isConnected: Bool
        var rssi: Double?
        var distance: Double?
        var secondsSinceSignal: TimeInterval
    }

    struct Status: Equatable {
        var bluetoothState: CBManagerState
        /// The chosen devices, in the order they were picked.
        var devices: [DeviceStatus]
        /// You are as near as your nearest device.
        var distance: Double?
        var zone: ProximityZone
        var isLocked: Bool
        var enabled: Bool
        /// The phone seems away but something holds the lock off, e.g. "Mac in use".
        var holdReason: String?

        var hasDevice: Bool { !devices.isEmpty }

        /// The device with the strongest claim that you're here.
        var nearest: DeviceStatus? {
            devices.min { ($0.distance ?? .infinity, $0.secondsSinceSignal) < ($1.distance ?? .infinity, $1.secondsSinceSignal) }
        }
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
    let notifier = Notifier()

    /// Called (on the main thread) after every tick and state change.
    var onUpdate: (() -> Void)?

    /// Signal history of one chosen device. Each device has its own: their
    /// signals can't be mixed (a Watch is much weaker than a phone at the same
    /// distance), so each is turned into a distance with its own calibration first.
    private final class Track {
        /// Long window: decides that you left. Short window: notices you're back.
        let estimator = DistanceEstimator(window: 6)
        var lastSignal = Date()
        var knownName: String?
        init(knownName: String?) { self.knownName = knownName }
    }

    private var tracks: [UUID: Track] = [:]

    /// Recent readings for the settings window's live graph (the graph shows 60 s).
    private(set) var history = SignalHistory(duration: 65)

    /// The settings window is showing the live graph: tick every second.
    var isGraphVisible = false {
        didSet { if oldValue != isGraphVisible { updateActivityLevel() } }
    }
    private let returnWindow: TimeInterval = 2.5

    private var policy = ProximityPolicy()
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

    private var lockSuppressedLogged = false
    /// Why the last tick didn't lock although the phone seemed away.
    private var holdReason: String?

    private(set) var activity: [ActivityEntry] = []
    /// Cached so the keychain is never read while the Mac is locked.
    var unlockPassword: String?

    private(set) var lastUnlock: UnlockReport?

    /// Raw samples being collected for one calibration step.
    private var measurement: (samples: [Int], completion: ([Int]) -> Void)?
    /// The device being calibrated, for the whole calibration wizard. Lock
    /// decisions pause, so carrying it to the second point doesn't lock the Mac midway.
    private(set) var calibratingDevice: UUID?

    init(settings: Settings) {
        self.settings = settings
        bluetooth.delegate = self
        syncDevices()

        screen.onLockStateChange = { [weak self] locked in
            guard let self else { return }
            if locked {
                self.lastGateRefusal = nil
                let ours = self.gate.screenLocked(at: Date(), config: self.settings.unlockGateConfig)
                if !ours { self.note("Locked (not by ProximityLock, won't auto-unlock)") }
                if ours { self.holdAwakeForUnlock() }
            } else {
                self.gate.screenUnlocked()
                // Unlocked by hand while the phone still reads away: arm again.
                self.policy.screenUnlocked()
                self.screen.releaseAwake()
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
            self?.resetSignals()
            self?.policy.resetTimers()
            self?.startGracePeriod(10)
        }

        updateActivityLevel()
    }

    /// Monitoring is running: a device is chosen, Bluetooth is on and it's enabled.
    private var isMonitoring: Bool {
        settings.enabled && !tracks.isEmpty && bluetooth.state == .poweredOn
    }

    /// One shared timer drives everything (RSSI polling, decisions, the menu).
    /// - Monitoring: every 1 s, and App Nap is held off, because a menu bar app has
    ///   no windows and would otherwise get its timers throttled while the
    ///   screen is locked, exactly when unlocking needs them.
    /// - Idle (paused, no phone, Bluetooth off): every 5 s, and App Nap is allowed.
    private func updateActivityLevel() {
        let monitoring = isMonitoring
        // The device picker shows live signal bars, so it also gets 1 s updates.
        let interval: TimeInterval = (monitoring || bluetooth.isPickerOpen || isGraphVisible) ? 1 : 5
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
        let devices = settings.deviceIDs.compactMap { id -> DeviceStatus? in
            guard let track = tracks[id] else { return nil }
            let rssi = track.estimator.smoothedRSSI(now: now)
            return DeviceStatus(
                id: id,
                name: name(for: id),
                isConnected: bluetooth.isConnected(id),
                rssi: rssi,
                distance: rssi.map { self.distance(forRSSI: $0, device: id) },
                secondsSinceSignal: now.timeIntervalSince(track.lastSignal))
        }
        return Status(
            bluetoothState: bluetooth.state,
            devices: devices,
            distance: devices.compactMap(\.distance).min(),
            zone: policy.zone,
            isLocked: screen.isLocked,
            enabled: settings.enabled,
            holdReason: holdReason
        )
    }

    /// Best known name for a chosen device.
    func name(for id: UUID) -> String {
        bluetooth.name(for: id) ?? settings.deviceName(for: id) ?? "Device \(id.uuidString.prefix(8))"
    }

    func isChosen(_ id: UUID) -> Bool { tracks[id] != nil }

    /// Adds a device to the ones that count as "you", or removes it.
    /// Returns false when it can't be added because the limit is reached.
    @discardableResult
    func toggleDevice(_ id: UUID, name: String?) -> Bool {
        var ids = settings.deviceIDs
        if let index = ids.firstIndex(of: id) {
            ids.remove(at: index)
            note("Stopped tracking \(self.name(for: id))")
        } else {
            guard ids.count < Settings.maxDevices else { return false }
            ids.append(id)
            if let name { settings.setDeviceName(name, for: id) }
            note("Tracking \(self.name(for: id))")
        }
        setDevices(ids)
        return true
    }

    func removeDevice(_ id: UUID) {
        guard isChosen(id) else { return }
        toggleDevice(id, name: nil)
    }

    func removeAllDevices() {
        setDevices([])
    }

    private func setDevices(_ ids: [UUID]) {
        settings.deviceIDs = ids
        syncDevices()
        policy = ProximityPolicy()
        startGracePeriod(8)
        updateActivityLevel()
        onUpdate?()
    }

    /// Matches `tracks` and the Bluetooth targets to the saved device list.
    private func syncDevices() {
        let ids = settings.deviceIDs
        for id in tracks.keys where !ids.contains(id) { history.removeAll(device: id) }
        tracks = tracks.filter { ids.contains($0.key) }
        for id in ids where tracks[id] == nil {
            tracks[id] = Track(knownName: settings.deviceName(for: id))
        }
        bluetooth.targetIDs = Set(ids)
    }

    private func resetSignals() {
        for track in tracks.values {
            track.estimator.reset()
            track.lastSignal = Date()
        }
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

    /// - reason: short, for the activity log.
    /// - notice: a sentence for the notification.
    private func lockForProximity(reason: String, notice: String) {
        note("Locked: \(reason)")
        gate.proximityLockRequested(at: Date())
        screen.lock()
        confirmLock(retry: true)
        guard settings.notifyOnLock else { return }
        var body = notice
        if settings.autoUnlock, unlockPassword != nil {
            body += " It unlocks when you come back."
        }
        notifier.remove([.unlockFailed])
        notifier.post(.locked, title: "Mac locked", body: body)
    }

    /// Checks 2 s after a lock request that the screen really locked, and asks
    /// once more if it didn't. Without this a lock that macOS dropped would
    /// leave the Mac open until you came back and left again.
    private func confirmLock(retry: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.screen.reconcileLockState(immediately: true)
            // A request still open means no lock happened since (so you
            // didn't unlock it yourself in the meantime either).
            guard !self.screen.isLocked, self.gate.lockRequestedAt != nil,
                  self.policy.zone == .away, self.settings.enabled, self.sessionActive else { return }
            if retry {
                self.note("The screen didn't lock, trying again")
                self.gate.proximityLockRequested(at: Date())
                self.screen.lock()
                self.confirmLock(retry: false)
            } else {
                self.note("Couldn't lock the screen")
                if self.settings.notifyOnLock {
                    self.notifier.post(.unlockFailed, title: "Couldn't lock your Mac",
                                       body: "macOS didn't lock the screen. Lock it yourself if you're away.")
                }
            }
            self.onUpdate?()
        }
    }

    /// Bluetooth stops when the Mac goes to sleep, so a sleeping Mac can't see
    /// you come back. After our own lock, keep it awake (the display still
    /// sleeps) for as long as an auto-unlock is possible, an hour at most.
    private func holdAwakeForUnlock() {
        guard settings.autoUnlock, unlockPassword != nil else { return }
        let window = settings.unlockWindowMinutes.map { $0 * 60 } ?? 3600
        screen.holdAwake(for: min(window, 3600))
    }

    /// Sentence for the lock notification.
    private func lockNotice(signalLost: Bool, signalAge: TimeInterval, distance: Double?, limit: Double) -> String {
        let single = tracks.count == 1 ? tracks.keys.first.map { name(for: $0) } : nil
        if signalLost {
            return "No signal from \(single ?? "any of your devices") for \(Int(signalAge)) seconds."
        }
        let away = Self.format(distance)
        let limitText = String(format: "%.1f m", limit)
        if let single {
            return "\(single) was \(away) away (limit \(limitText))."
        }
        return "All your devices were away; the nearest was \(away) (limit \(limitText))."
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

    func beginCalibration(of device: UUID) {
        calibratingDevice = device
        onUpdate?()
    }

    /// Ends the wizard. `result` (nil = cancelled) replaces the device's distance model.
    func endCalibration(saving result: TwoPointCalibration.Result?) {
        if let id = calibratingDevice, let result {
            settings.setCalibration(rssiAtOneMeter: result.rssiAtOneMeter,
                                    pathLossExponent: result.pathLossExponent, for: id)
            note(String(format: "Calibrated %@: %.0f dBm at 1 m, fade factor n = %.2f",
                        name(for: id), result.rssiAtOneMeter, result.pathLossExponent))
        }
        calibratingDevice = nil
        measurement = nil
        resetSignals()
        policy.resetTimers()
        startGracePeriod(5)
        onUpdate?()
    }

    /// Collects raw RSSI samples of the device being calibrated for `duration` seconds.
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

    var isCalibrating: Bool { calibratingDevice != nil || measurement != nil }
    var isMeasuring: Bool { measurement != nil }

    // MARK: - BluetoothMonitorDelegate

    func bluetoothMonitor(_ monitor: BluetoothMonitor, didReceiveRSSI rssi: Int, from id: UUID) {
        guard let track = tracks[id] else { return }
        let now = Date()
        track.lastSignal = now
        track.estimator.add(rssi: rssi)
        // Locked and waiting for you: decide on this reading right away
        // instead of on the next 1 s tick.
        if waitingToUnlock, now.timeIntervalSince(lastEvaluation) >= 0.25 {
            evaluate(now: now, onTimer: false)
            onUpdate?()
        }
        if id == calibratingDevice { measurement?.samples.append(rssi) }
        // Cheap string compare per sample; UserDefaults is only written when the name changes.
        if let name = monitor.name(for: id), name != track.knownName {
            track.knownName = name
            settings.setDeviceName(name, for: id)
        }
    }

    func bluetoothMonitorDidChangeState(_ monitor: BluetoothMonitor) {
        // Don't treat "Bluetooth off" as "devices gone".
        if monitor.state != .poweredOn { for track in tracks.values { track.lastSignal = Date() } }
        updateActivityLevel()
        onUpdate?()
    }

    // MARK: - Private

    private func distance(forRSSI rssi: Double, device id: UUID) -> Double {
        let model = settings.calibration(for: id)
        return DistanceEstimator.distance(rssi: rssi, rssiAtOneMeter: model.rssiAtOneMeter,
                                          pathLossExponent: model.pathLossExponent)
    }

    private func reading(for id: UUID, track: Track, now: Date) -> DeviceReading {
        DeviceReading(
            distance: track.estimator.smoothedRSSI(now: now).map { distance(forRSSI: $0, device: id) },
            recentDistance: track.estimator.smoothedRSSI(now: now, within: returnWindow).map { distance(forRSSI: $0, device: id) },
            signalAge: now.timeIntervalSince(track.lastSignal))
    }

    /// "Alex's iPhone ~3.2 m" with one device, "nearest device ~3.2 m" with several.
    private func proximityText(_ meters: Double?) -> String {
        if tracks.count == 1, let id = tracks.keys.first {
            return "\(name(for: id)) \(Self.format(meters))"
        }
        return "nearest device \(Self.format(meters))"
    }

    private func startGracePeriod(_ seconds: TimeInterval) {
        graceUntil = max(graceUntil, Date().addingTimeInterval(seconds))
    }

    /// Tells you why the Mac is still locked when you're back.
    private func notifyUnlockFailed(_ outcome: ScreenController.UnlockOutcome) {
        guard settings.notifyOnLock else { return }
        let fix: String
        switch outcome {
        case .wrongPassword, .noPassword: fix = "Set your login password again in ProximityLock."
        case .noPermission: fix = "Re-add ProximityLock under Privacy & Security › Accessibility."
        default: fix = "Unlock with your password or Touch ID."
        }
        notifier.post(.unlockFailed, title: "Couldn't unlock automatically", body: "\(outcome.description). \(fix)")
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

    private static func format(_ meters: Double?) -> String {
        meters.map { String(format: "~%.1f m", $0) } ?? "no signal"
    }

    /// Our own lock is on and an auto-unlock is still possible.
    private var waitingToUnlock: Bool {
        screen.isLocked && gate.lockedByUs && !gate.isClosed && settings.autoUnlock
            && unlockPassword != nil && !screen.isUnlocking
    }

    private var lastEvaluation = Date.distantPast
    private var ticks = 0

    private func tick() {
        defer { onUpdate?() }
        ticks += 1
        // Catches a lock or unlock notification that never arrived.
        if ticks % 5 == 0 { screen.reconcileLockState() }
        bluetooth.fastReturn = waitingToUnlock
        bluetooth.poll()
        let now = Date()
        recordHistory(now: now)
        evaluate(now: now, onTimer: true)
    }

    /// One decision. Runs on every tick, and between ticks on a fresh reading
    /// while the Mac waits to unlock.
    private func evaluate(now: Date, onTimer: Bool) {
        lastEvaluation = now
        guard settings.enabled, bluetooth.state == .poweredOn,
              sessionActive, !isCalibrating else {
            holdReason = nil
            return
        }
        // Right after launch or wake the readings are thin: don't lock on them.
        // Unlocking still runs, so coming back to a sleeping Mac isn't delayed.
        let inGrace = now < graceUntil

        // You count as near while any device is near; away once all of them are.
        let readings = tracks.map { reading(for: $0.key, track: $0.value, now: now) }
        guard let merged = DeviceReading.nearest(of: readings) else {
            holdReason = nil
            return
        }
        let longDistance = merged.distance
        let recentDistance = merged.recentDistance
        let signalAge = merged.signalAge
        let config = settings.proximityConfig
        let wouldBeFar = (longDistance.map { $0 > config.lockDistance } ?? false)
            || (config.signalLossTimeout.map { signalAge >= $0 } ?? false)

        // Reasons not to lock even though the phone seems away. The display check
        // asks IOKit, so it only runs when a lock is actually on the table.
        var holdReason: String?
        var idle: TimeInterval?
        if !inGrace, !screen.isLocked, wouldBeFar, policy.zone != .away {
            let secondsIdle = ScreenController.secondsSinceUserInput()
            idle = secondsIdle
            // You count as using the Mac while your last input is more recent
            // than the chosen time (default 30 s, to cover reading or watching).
            if let hold = settings.inUseHold, secondsIdle < hold {
                holdReason = "Mac in use"
            } else if settings.dontLockWhileScreenKeptAwake, let app = ScreenController.displayAwakeHolder() {
                holdReason = "\(app) is keeping the screen awake"
            }
        }

        let action = policy.update(distance: longDistance, recentDistance: recentDistance,
                                   signalAge: signalAge, now: now, config: config,
                                   suppressLock: holdReason != nil || inGrace)
        self.holdReason = holdReason

        // Log once per streak when something holds off a lock.
        if let holdReason {
            if !lockSuppressedLogged { note("Not locking: \(holdReason) (\(proximityText(longDistance)))") }
            lockSuppressedLogged = true
        } else {
            lockSuppressedLogged = false
        }

        if action == .lock, !screen.isLocked {
            let signalLost = config.signalLossTimeout.map { signalAge >= $0 } ?? false
            // The idle time goes in the log, to tell "away" from "sitting still".
            let idleText = idle.map { ", no input for \(Int($0)) s" } ?? ""
            lockForProximity(
                reason: (signalLost
                    ? "no signal for \(Int(signalAge)) s"
                    : "\(proximityText(longDistance)) (limit \(String(format: "%.1f", config.lockDistance)) m)") + idleText,
                notice: lockNotice(signalLost: signalLost, signalAge: signalAge,
                                   distance: longDistance, limit: config.lockDistance))
        }

        // Evidence that you really left, gathered while locked. Uses the short
        // window: the 6 s median lags, and would keep "seeing" you far for a few
        // seconds after a lock caused by a brief dip.
        let farRightNow = recentDistance.map { $0 > config.lockDistance } ?? (signalAge >= 5)
        if onTimer, screen.isLocked, farRightNow { // counted in seconds, so ticks only
            gate.phoneAwayTick()
        }

        // Unlocking is level-triggered (not just on the away -> near edge) so a
        // failed first attempt, e.g. keystrokes lost while the display was waking,
        // gets one more try while you're standing at the Mac.
        if policy.zone == .near { tryAutoUnlock(now: now) }
    }

    /// One point per device for the live graph. The short (2.5 s) window is
    /// what notices you're back and gathers "away" evidence, and it's the
    /// liveliest view of the signal.
    private func recordHistory(now: Date) {
        for (id, track) in tracks {
            let rssi = track.estimator.smoothedRSSI(now: now, within: returnWindow)
            history.record(SignalHistory.Point(date: now, device: id, rssi: rssi,
                                               distance: rssi.map { distance(forRSSI: $0, device: id) }))
        }
    }

    /// The device that is nearest right now, for the activity log.
    private var returningName: String {
        status.nearest?.name ?? "Device"
    }

    private func tryAutoUnlock(now: Date) {
        guard settings.autoUnlock, screen.isLocked, !screen.isUnlocking else { return }
        let decision = gate.decide(now: now, config: settings.unlockGateConfig)
        guard decision == .attempt else {
            // Explain once per lock why a returning phone didn't unlock the Mac.
            if decision != lastGateRefusal, decision == .windowExpired || decision == .notAwayLongEnough {
                note(decision == .windowExpired
                     ? "\(returningName) back, but the lock is older than the auto-unlock limit"
                     : "\(returningName) back, but it wasn't away long enough to auto-unlock")
            }
            lastGateRefusal = decision
            return
        }
        guard let password = unlockPassword else {
            gate.close()
            record(.noPassword)
            notifyUnlockFailed(.noPassword)
            return
        }
        note("\(returningName) back, unlocking (attempt \(gate.attempts))")
        screen.unlock(password: password) { [weak self] outcome in
            guard let self else { return }
            self.record(outcome)
            switch outcome {
            case .unlocked:
                // You're back and the Mac is open: the lock notice has served its purpose.
                self.notifier.remove([.locked, .unlockFailed])
            case .wrongPassword:
                self.gate.close()
                self.rejectPassword()
                self.notifyUnlockFailed(outcome)
            case .noPermission:
                // Won't fix itself within this lock; don't burn the second attempt.
                self.gate.close()
                self.notifyUnlockFailed(outcome)
            case .notOnConsole:
                self.gate.close()
            case .stillLocked:
                // Only once the last attempt failed.
                if self.gate.attempts >= self.settings.unlockGateConfig.maxAttempts { self.notifyUnlockFailed(outcome) }
            default:
                break
            }
        }
    }
}
