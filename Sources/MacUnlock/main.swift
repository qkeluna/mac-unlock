#if os(macOS)
import AppKit
import CoreBluetooth
import MacUnlockCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, CBCentralManagerDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let serviceUUIDKey = "serviceUUID"
    private var central: CBCentralManager!
    private var timer: Timer?
    private var tracker = ProximityTracker()
    private var monitoring = false
    private var statusText = "Not monitoring"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        central.stopScan()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard monitoring else { return }
        if central.state == .poweredOn {
            scan()
        } else {
            statusText = "Bluetooth unavailable"
            buildMenu()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let previousState = tracker.state
        tracker.observe(rssi: RSSI.intValue, at: Date())
        handleTransition(from: previousState)
    }

    private func buildMenu() {
        let menu = NSMenu()
        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let monitorItem = NSMenuItem(
            title: monitoring ? "Stop Monitoring" : "Start Monitoring",
            action: #selector(toggleMonitoring),
            keyEquivalent: ""
        )
        monitorItem.target = self
        menu.addItem(monitorItem)

        let configureItem = NSMenuItem(
            title: "Set Bluetooth Service UUID…",
            action: #selector(configureServiceUUID),
            keyEquivalent: ""
        )
        configureItem.target = self
        menu.addItem(configureItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
        statusItem.button?.title = tracker.state == .nearby ? "Phone Near" : "Mac Unlock"
    }

    @objc private func toggleMonitoring() {
        if monitoring {
            monitoring = false
            timer?.invalidate()
            timer = nil
            central.stopScan()
            statusText = "Not monitoring"
        } else {
            guard serviceUUID() != nil else {
                configureServiceUUID()
                return
            }
            monitoring = true
            tracker.start(at: Date())
            statusText = "Searching for iPhone"
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshPresence() }
            }
            scan()
        }
        buildMenu()
    }

    @objc private func configureServiceUUID() {
        let alert = NSAlert()
        alert.messageText = "Bluetooth Service UUID"
        alert.informativeText = "Enter the 128-bit service UUID advertised by your iPhone’s beacon app."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: UserDefaults.standard.string(forKey: serviceUUIDKey) ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let uuid = UUID(uuidString: field.stringValue) else {
            statusText = "Invalid service UUID"
            buildMenu()
            return
        }

        UserDefaults.standard.set(uuid.uuidString, forKey: serviceUUIDKey)
        if monitoring {
            central.stopScan()
            scan()
        }
        statusText = "Service UUID saved"
        buildMenu()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func serviceUUID() -> CBUUID? {
        guard let value = UserDefaults.standard.string(forKey: serviceUUIDKey),
              UUID(uuidString: value) != nil else {
            return nil
        }
        return CBUUID(string: value)
    }

    private func scan() {
        guard monitoring, central.state == .poweredOn, let uuid = serviceUUID() else { return }
        central.scanForPeripherals(
            withServices: [uuid],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func refreshPresence() {
        let previousState = tracker.state
        tracker.update(at: Date())
        handleTransition(from: previousState)
    }

    private func handleTransition(from previousState: PresenceState) {
        guard tracker.state != previousState else { return }

        switch tracker.state {
        case .searching:
            statusText = "Searching for iPhone"
        case .nearby:
            statusText = "Phone nearby — unlock manually if Mac is locked"
        case .away:
            statusText = "Phone out of range — locking Mac"
            lockMac()
        }
        buildMenu()
    }

    private func lockMac() {
        let lockCommand = "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession"
        guard FileManager.default.isExecutableFile(atPath: lockCommand) else {
            statusText = "Could not find macOS session lock command"
            buildMenu()
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lockCommand)
        process.arguments = ["-suspend"]
        do {
            try process.run()
        } catch {
            statusText = "Failed to lock Mac"
            buildMenu()
        }
    }
}

@main
@MainActor
struct MacUnlockApplication {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.run()
    }
}
#else
@main
enum MacUnlockUnsupportedPlatform {
    static func main() {}
}
#endif
