import CoreBluetooth
import Foundation

struct DiscoveredDevice {
    let id: UUID
    var name: String?
    var rssi: Int
    var lastSeen: Date
    /// Advertises Apple manufacturer data (iPhone, Watch, AirPods, Macs...).
    var isApple: Bool

    var displayName: String {
        name ?? "Unnamed \(isApple ? "Apple " : "")device (\(id.uuidString.prefix(8)))"
    }
}

protocol BluetoothMonitorDelegate: AnyObject {
    func bluetoothMonitor(_ monitor: BluetoothMonitor, didReceiveRSSI rssi: Int, from id: UUID)
    func bluetoothMonitorDidChangeState(_ monitor: BluetoothMonitor)
}

/// Tracks the signal strength of the chosen Bluetooth LE devices (your iPhone,
/// and optionally an Apple Watch or another device you carry).
///
/// Two sources of RSSI are combined, per device:
/// 1. Passive: advertisement packets picked up while scanning.
/// 2. Active: a GATT connection, polled with `readRSSI()`.
///    iPhones advertise rarely when locked in a pocket, so the connection is what
///    keeps readings flowing. Pending connections never time out, so when a
///    device comes back into range CoreBluetooth reconnects on its own. Devices
///    that refuse connections (some Watches) are followed by advertisements.
final class BluetoothMonitor: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    weak var delegate: BluetoothMonitorDelegate?

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    /// Scan mode currently running, so it is only restarted when it changes.
    private var scanningWithDuplicates: Bool?
    private var scanStartedAt = Date.distantPast
    /// Last successful `readRSSI()` per connected device.
    private var lastPolledRSSI: [UUID: Date] = [:]

    /// Every device seen recently, for the device picker.
    private(set) var devices: [UUID: DiscoveredDevice] = [:]

    var targetIDs: Set<UUID> = [] {
        didSet { if oldValue != targetIDs { connectToTargets(); updateScanning() } }
    }

    /// Set while the device picker is visible: forces a full scan.
    var isPickerOpen = false {
        didSet {
            updateScanning()
            // Free the picker's device list once it's closed.
            if !isPickerOpen { devices = devices.filter { targetIDs.contains($0.key) } }
        }
    }

    /// Set while the Mac is locked and waiting for you: a device that is out of
    /// range is then searched for with the most responsive scan, so its first
    /// packet on your way back is heard at once instead of on the next 30 s rescan.
    var fastReturn = false {
        didSet { if oldValue != fastReturn { updateScanning() } }
    }

    var state: CBManagerState { central.state }

    func isConnected(_ id: UUID) -> Bool { peripherals[id]?.state == .connected }

    /// Name the device reports (e.g. "Alex's iPhone"), once known.
    func name(for id: UUID) -> String? {
        peripherals[id]?.name ?? devices[id]?.name
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    /// Devices seen in the last 30 s, strongest signal first.
    func recentDevices(appleOnly: Bool) -> [DiscoveredDevice] {
        let cutoff = Date().addingTimeInterval(-30)
        return devices.values
            .filter { $0.lastSeen > cutoff && (!appleOnly || $0.isApple || targetIDs.contains($0.id)) }
            .sorted { $0.rssi > $1.rssi }
    }

    // MARK: - Central

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            connectToTargets()
            updateScanning()
        } else {
            peripherals = [:]
            lastPolledRSSI = [:]
            scanningWithDuplicates = nil
        }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        guard rssi < 0, rssi > -127 else { return }

        // Hot path: in a busy place this can fire hundreds of times a second.
        // Outside the picker only the chosen devices matter, so bail out early.
        let id = peripheral.identifier
        let isTarget = targetIDs.contains(id)
        guard isTarget || isPickerOpen else { return }

        let manufacturer = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data).map { [UInt8]($0) }
        let isApple = (manufacturer?.count ?? 0) >= 2 && manufacturer![0] == 0x4C && manufacturer![1] == 0x00
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String

        var device = devices[id]
            ?? DiscoveredDevice(id: id, name: nil, rssi: rssi, lastSeen: Date(), isApple: false)
        device.rssi = rssi
        device.lastSeen = Date()
        device.isApple = device.isApple || isApple
        if let name { device.name = name }
        devices[id] = device

        if isTarget {
            delegate?.bluetoothMonitor(self, didReceiveRSSI: rssi, from: id)
            // Also covers a device whose pending connection was lost: it's
            // advertising again, so connect to it.
            if (peripherals[id]?.state ?? .disconnected) == .disconnected { connect(peripheral) }
            if scanningWithDuplicates == false { updateScanning() } // device is back: get continuous RSSI
        }

        if devices.count > 300 { pruneDevices() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        guard targetIDs.contains(id) else { return }
        lastPolledRSSI[id] = Date()
        peripheral.readRSSI()
        updateScanning()
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        guard targetIDs.contains(id) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.targetIDs.contains(id), self.central.state == .poweredOn,
                  (self.peripherals[id]?.state ?? .disconnected) == .disconnected else { return }
            self.connect(peripheral)
        }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        lastPolledRSSI[id] = nil
        // Matched by identifier, not by object: CoreBluetooth may hand out a
        // different CBPeripheral for the same device, and skipping the
        // reconnect then left the device unheard ("no signal") for good.
        guard targetIDs.contains(id) else { return }
        // Re-issue a pending connection: it completes whenever the device is back in range.
        if central.state == .poweredOn { connect(peripheral) }
        updateScanning()
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    // MARK: - Peripheral

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let id = peripheral.identifier
        guard error == nil, targetIDs.contains(id) else { return }
        let rssi = RSSI.intValue
        guard rssi < 0, rssi > -127 else { return }
        lastPolledRSSI[id] = Date()
        if var device = devices[id] {
            device.rssi = rssi
            device.lastSeen = Date()
            if let name = peripheral.name { device.name = name }
            devices[id] = device
        }
        delegate?.bluetoothMonitor(self, didReceiveRSSI: rssi, from: id)
    }

    func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        if let name = peripheral.name { devices[peripheral.identifier]?.name = name }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    // MARK: - Private

    /// Called once a second by the engine (one shared timer instead of several):
    /// polls RSSI on every live connection and resets connections that stalled.
    func poll() {
        guard central.state == .poweredOn else { return }
        let now = Date()
        // Self-healing: a chosen device must always be connected or have a
        // pending connection. Anything else (a dropped request) is re-issued.
        for (id, p) in peripherals where p.state == .disconnected && targetIDs.contains(id) {
            appLog.info("Re-issuing a lost connection request")
            central.connect(p)
        }
        for (id, p) in peripherals where p.state == .connected {
            p.readRSSI()
            if let last = lastPolledRSSI[id], now.timeIntervalSince(last) > 12 {
                appLog.info("RSSI reads stalled, reconnecting")
                lastPolledRSSI[id] = now
                central.cancelPeripheralConnection(p) // didDisconnect re-issues connect()
            }
        }
        updateScanning()
    }

    /// Scanning is the most power-hungry part of BLE, and scanning *with
    /// duplicates* (a callback for every advertisement packet) the most CPU-hungry.
    /// - Picker open: duplicates, for live signal bars.
    /// - Every device connected and its RSSI reads working: no scanning at all.
    /// - A connection whose reads stalled, or a device in range but not (yet)
    ///   connected: duplicates, as that device's signal source.
    /// - Locked and waiting for you, a device out of range: duplicates, so the
    ///   unlock isn't held up.
    /// - A device out of range otherwise: plain scan, one callback per device, restarted
    ///   every 30 s so a returning device is reported again; the pending
    ///   connection does the rest.
    private func updateScanning() {
        guard central.state == .poweredOn else { return }
        let now = Date()
        let disconnected = targetIDs.filter { !isConnected($0) }
        let disconnectedInRange = disconnected.contains { id in
            devices[id].map { now.timeIntervalSince($0.lastSeen) < 60 } ?? false
        }
        let wantDuplicates = isPickerOpen || pollingStalled(now: now) || disconnectedInRange
            || (fastReturn && !disconnected.isEmpty)
        let wanted = wantDuplicates || !disconnected.isEmpty
        guard wanted else {
            if central.isScanning { central.stopScan() }
            scanningWithDuplicates = nil
            return
        }
        let plainScanIsOld = !wantDuplicates && now.timeIntervalSince(scanStartedAt) > 30
        guard scanningWithDuplicates != wantDuplicates || !central.isScanning || plainScanIsOld else { return }
        if central.isScanning { central.stopScan() }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: wantDuplicates])
        scanningWithDuplicates = wantDuplicates
        scanStartedAt = now
    }

    /// Drops devices no longer chosen and starts (pending) connections to new ones.
    private func connectToTargets() {
        for (id, p) in peripherals where !targetIDs.contains(id) {
            central.cancelPeripheralConnection(p)
            peripherals[id] = nil
            lastPolledRSSI[id] = nil
        }
        guard central.state == .poweredOn else { return }
        let missing = targetIDs.filter { peripherals[$0] == nil }
        guard !missing.isEmpty else { return }
        // Works even when a device is out of range: the connection stays pending.
        for p in central.retrievePeripherals(withIdentifiers: Array(missing)) {
            connect(p)
        }
    }

    private func connect(_ p: CBPeripheral) {
        peripherals[p.identifier] = p
        p.delegate = self
        central.connect(p, options: nil)
    }

    private func pollingStalled(now: Date) -> Bool {
        peripherals.contains { id, p in
            guard p.state == .connected, let last = lastPolledRSSI[id] else { return false }
            return now.timeIntervalSince(last) > 3
        }
    }

    private func pruneDevices() {
        let cutoff = Date().addingTimeInterval(-60)
        devices = devices.filter { $0.value.lastSeen > cutoff || targetIDs.contains($0.key) }
    }
}
