import AppKit
import CoreBluetooth
import ProximityCore

/// Glues Bluetooth readings, the proximity policy and the screen controller together.
final class ProximityEngine: BluetoothMonitorDelegate {
    struct Status {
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

    let settings: Settings
    let bluetooth = BluetoothMonitor()
    let screen = ScreenController()

    /// Called (on the main thread) after every tick and state change.
    var onUpdate: (() -> Void)?

    private let estimator = DistanceEstimator(window: 6)
    private var policy = ProximityPolicy()
    private var lastSignal = Date()
    /// No decisions before this time (app launch, wake from sleep, settings change).
    private var graceUntil = Date().addingTimeInterval(10)
    private var timer: Timer?

    /// Only auto-unlock a lock that we caused; manual locks stay locked.
    private(set) var lockedByUs = false
    /// Cached so the keychain is never read while the Mac is locked.
    var unlockPassword: String?

    private var calibration: (samples: [Int], completion: (Int?) -> Void)?

    init(settings: Settings) {
        self.settings = settings
        bluetooth.delegate = self
        bluetooth.targetID = settings.deviceID

        screen.onLockStateChange = { [weak self] locked in
            guard let self else { return }
            if !locked { self.lockedByUs = false }
            self.onUpdate?()
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Readings from before sleep are stale; give Bluetooth time to reconnect.
            self?.estimator.reset()
            self?.policy.resetTimers()
            self?.lastSignal = Date()
            self?.startGracePeriod(15)
        }

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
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
            distance: rssi.map {
                DistanceEstimator.distance(rssi: $0, rssiAtOneMeter: settings.rssiAtOneMeter,
                                           pathLossExponent: settings.pathLossExponent)
            },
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
        startGracePeriod(10)
        onUpdate?()
    }

    func settingsChanged() {
        policy.resetTimers()
        startGracePeriod(3)
        onUpdate?()
    }

    func lockNow() {
        lockedByUs = true
        screen.lock()
    }

    /// Collects raw RSSI for `duration` seconds and reports the median.
    func calibrate(duration: TimeInterval = 8, completion: @escaping (Int?) -> Void) {
        calibration = ([], completion)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, let cal = self.calibration else { return }
            self.calibration = nil
            let median = DistanceEstimator.median(cal.samples.map { Double($0) }).map { Int($0.rounded()) }
            if let median { self.settings.rssiAtOneMeter = Double(median) }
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

    private func startGracePeriod(_ seconds: TimeInterval) {
        graceUntil = max(graceUntil, Date().addingTimeInterval(seconds))
    }

    private func tick() {
        defer { onUpdate?() }
        let now = Date()
        guard settings.enabled, settings.deviceID != nil, bluetooth.state == .poweredOn,
              now >= graceUntil, !isCalibrating else { return }

        let s = status
        let action = policy.update(distance: s.distance, signalAge: s.secondsSinceSignal,
                                   now: now, config: settings.proximityConfig)
        switch action {
        case .none:
            break
        case .lock:
            if !screen.isLocked { lockNow() }
        case .unlock:
            guard settings.autoUnlock, screen.isLocked, lockedByUs, let password = unlockPassword else { return }
            screen.unlock(password: password)
        }
    }
}
