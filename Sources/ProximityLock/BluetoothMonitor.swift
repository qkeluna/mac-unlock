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
    func bluetoothMonitor(_ monitor: BluetoothMonitor, didReceiveRSSI rssi: Int)
    func bluetoothMonitorDidChangeState(_ monitor: BluetoothMonitor)
}

/// Tracks the signal strength of one chosen Bluetooth LE device (your iPhone).
///
/// Two sources of RSSI are combined:
/// 1. Passive: advertisement packets picked up while scanning.
/// 2. Active: a GATT connection to the phone, polled with `readRSSI()`.
///    iPhones advertise rarely when locked in a pocket, so the connection is what
///    keeps readings flowing. Pending connections never time out, so when the
///    phone comes back into range CoreBluetooth reconnects on its own.
final class BluetoothMonitor: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    weak var delegate: BluetoothMonitorDelegate?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    /// Scan mode currently running, so it is only restarted when it changes.
    private var scanningWithDuplicates: Bool?
    private var scanStartedAt = Date.distantPast
    /// Last successful `readRSSI()` on the connection.
    private var lastPolledRSSI: Date?

    /// Every device seen recently, for the device picker.
    private(set) var devices: [UUID: DiscoveredDevice] = [:]

    var targetID: UUID? {
        didSet { if oldValue != targetID { connectToTarget(); updateScanning() } }
    }

    /// Set while the device picker is visible: forces a full scan.
    var isPickerOpen = false {
        didSet {
            updateScanning()
            // Free the picker's device list once it's closed.
            if !isPickerOpen { devices = devices.filter { $0.key == targetID } }
        }
    }

    var state: CBManagerState { central.state }
    var isConnected: Bool { peripheral?.state == .connected }

    /// Name reported by the connected phone (e.g. "Alex's iPhone").
    var targetName: String? {
        peripheral?.name ?? targetID.flatMap { devices[$0]?.name }
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    /// Devices seen in the last 30 s, strongest signal first.
    func recentDevices(appleOnly: Bool) -> [DiscoveredDevice] {
        let cutoff = Date().addingTimeInterval(-30)
        return devices.values
            .filter { $0.lastSeen > cutoff && (!appleOnly || $0.isApple || $0.id == targetID) }
            .sorted { $0.rssi > $1.rssi }
    }

    // MARK: - Central

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            connectToTarget()
            updateScanning()
        } else {
            peripheral = nil
            scanningWithDuplicates = nil
        }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        guard rssi < 0, rssi > -127 else { return }

        // Hot path: in a busy place this can fire hundreds of times a second.
        // Outside the picker only the chosen phone matters, so bail out early.
        let isTarget = peripheral.identifier == targetID
        guard isTarget || isPickerOpen else { return }

        let manufacturer = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data).map { [UInt8]($0) }
        let isApple = (manufacturer?.count ?? 0) >= 2 && manufacturer![0] == 0x4C && manufacturer![1] == 0x00
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String

        var device = devices[peripheral.identifier]
            ?? DiscoveredDevice(id: peripheral.identifier, name: nil, rssi: rssi, lastSeen: Date(), isApple: false)
        device.rssi = rssi
        device.lastSeen = Date()
        device.isApple = device.isApple || isApple
        if let name { device.name = name }
        devices[peripheral.identifier] = device

        if isTarget {
            delegate?.bluetoothMonitor(self, didReceiveRSSI: rssi)
            if self.peripheral == nil { connect(peripheral) }
            if scanningWithDuplicates == false { updateScanning() } // phone is back: get continuous RSSI
        }

        if devices.count > 300 { pruneDevices() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == targetID else { return }
        lastPolledRSSI = Date()
        peripheral.readRSSI()
        updateScanning()
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == targetID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.peripheral?.identifier == peripheral.identifier, self.central.state == .poweredOn else { return }
            self.central.connect(peripheral)
        }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == targetID else { return }
        // Re-issue a pending connection: it completes whenever the phone is back in range.
        if central.state == .poweredOn { central.connect(peripheral) }
        updateScanning()
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    // MARK: - Peripheral

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, peripheral.identifier == targetID else { return }
        let rssi = RSSI.intValue
        guard rssi < 0, rssi > -127 else { return }
        lastPolledRSSI = Date()
        if var device = devices[peripheral.identifier] {
            device.rssi = rssi
            device.lastSeen = Date()
            if let name = peripheral.name { device.name = name }
            devices[peripheral.identifier] = device
        }
        delegate?.bluetoothMonitor(self, didReceiveRSSI: rssi)
    }

    func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        if let name = peripheral.name { devices[peripheral.identifier]?.name = name }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    // MARK: - Private

    /// Called once a second by the engine (one shared timer instead of two):
    /// polls RSSI on the live connection and resets a connection that stalled.
    func poll() {
        guard central.state == .poweredOn else { return }
        if let p = peripheral, p.state == .connected {
            p.readRSSI()
            if let last = lastPolledRSSI, Date().timeIntervalSince(last) > 12 {
                appLog.info("RSSI reads stalled, reconnecting")
                lastPolledRSSI = Date()
                central.cancelPeripheralConnection(p) // didDisconnect re-issues connect()
            }
        }
        updateScanning()
    }

    /// Scanning is the most power-hungry part of BLE, and scanning *with
    /// duplicates* (a callback for every advertisement packet) the most CPU-hungry.
    /// - Picker open: duplicates, for live signal bars.
    /// - Connected and RSSI reads working: no scanning at all.
    /// - Connected but reads stalled, or phone in range but not (yet) connected:
    ///   duplicates, as the signal source.
    /// - Phone out of range: plain scan, one callback per device, restarted every
    ///   30 s so a returning phone is reported again; the pending connection
    ///   does the rest.
    private func updateScanning() {
        guard central.state == .poweredOn else { return }
        let disconnected = targetID != nil && !isConnected
        let targetInRange = targetID.flatMap { devices[$0] }.map { Date().timeIntervalSince($0.lastSeen) < 60 } ?? false
        let wantDuplicates = isPickerOpen || pollingStalled || (disconnected && targetInRange)
        let wanted = wantDuplicates || disconnected
        guard wanted else {
            if central.isScanning { central.stopScan() }
            scanningWithDuplicates = nil
            return
        }
        let plainScanIsOld = !wantDuplicates && Date().timeIntervalSince(scanStartedAt) > 30
        guard scanningWithDuplicates != wantDuplicates || !central.isScanning || plainScanIsOld else { return }
        if central.isScanning { central.stopScan() }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: wantDuplicates])
        scanningWithDuplicates = wantDuplicates
        scanStartedAt = Date()
    }

    private func connectToTarget() {
        if let current = peripheral, current.identifier != targetID {
            central.cancelPeripheralConnection(current)
            peripheral = nil
        }
        guard central.state == .poweredOn, let id = targetID, peripheral == nil else { return }
        // Works even when the phone is out of range: the connection stays pending.
        if let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(known)
        }
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        central.connect(p, options: nil)
    }

    private var pollingStalled: Bool {
        guard isConnected, let last = lastPolledRSSI else { return false }
        return Date().timeIntervalSince(last) > 3
    }

    private func pruneDevices() {
        let cutoff = Date().addingTimeInterval(-60)
        devices = devices.filter { $0.value.lastSeen > cutoff || $0.key == targetID }
    }
}
