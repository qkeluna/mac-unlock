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
    private var rssiTimer: Timer?
    /// Last successful `readRSSI()` on the connection.
    private var lastPolledRSSI: Date?

    /// Every device seen recently, for the device picker.
    private(set) var devices: [UUID: DiscoveredDevice] = [:]

    var targetID: UUID? {
        didSet { if oldValue != targetID { connectToTarget(); updateScanning() } }
    }

    /// Set while the device picker is visible: forces a full scan.
    var isPickerOpen = false {
        didSet { updateScanning() }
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
            stopPolling()
            peripheral = nil
        }
        delegate?.bluetoothMonitorDidChangeState(self)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        guard rssi < 0, rssi > -127 else { return }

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

        if peripheral.identifier == targetID {
            delegate?.bluetoothMonitor(self, didReceiveRSSI: rssi)
            if self.peripheral == nil { connect(peripheral) }
        }

        if devices.count > 300 { pruneDevices() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == targetID else { return }
        startPolling()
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
        stopPolling()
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

    /// Scanning with duplicates is the most power-hungry part of BLE. Once the
    /// phone is connected, RSSI comes from `readRSSI()` and scanning stops.
    private func updateScanning() {
        guard central.state == .poweredOn else { return }
        // Also scan while the connection is "up" but RSSI reads have stalled, so
        // advertisements keep the signal fresh instead of looking like the phone left.
        let wanted = isPickerOpen || (targetID != nil && (!isConnected || pollingStalled))
        if wanted, !central.isScanning {
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if !wanted, central.isScanning {
            central.stopScan()
        }
    }

    private func connectToTarget() {
        if let current = peripheral, current.identifier != targetID {
            central.cancelPeripheralConnection(current)
            peripheral = nil
            stopPolling()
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

    private func startPolling() {
        stopPolling()
        lastPolledRSSI = Date()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, let p = self.peripheral, p.state == .connected else { return }
            p.readRSSI()
            self.updateScanning()
            // A connection that stopped answering for a while is reset; a fresh
            // connection usually brings readings back.
            if let last = self.lastPolledRSSI, Date().timeIntervalSince(last) > 12 {
                appLog.info("RSSI reads stalled, reconnecting")
                self.lastPolledRSSI = Date()
                self.central.cancelPeripheralConnection(p) // didDisconnect re-issues connect()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rssiTimer = timer
        peripheral?.readRSSI()
    }

    private var pollingStalled: Bool {
        guard isConnected, let last = lastPolledRSSI else { return false }
        return Date().timeIntervalSince(last) > 3
    }

    private func stopPolling() {
        rssiTimer?.invalidate()
        rssiTimer = nil
    }

    private func pruneDevices() {
        let cutoff = Date().addingTimeInterval(-60)
        devices = devices.filter { $0.value.lastSeen > cutoff || $0.key == targetID }
    }
}
