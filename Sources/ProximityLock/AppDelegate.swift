import AppKit
import CoreBluetooth
import ProximityCore
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = Settings()
    lazy var engine = ProximityEngine(settings: settings)

    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let deviceMenu = NSMenu()
    var deviceMenuOpen = false
    var mainMenuOpen = false
    var showAllDevices = false
    var currentIcon: String?

    // Items that change while the menu is open.
    let headerItem = NSMenuItem()
    /// One line per chosen device (up to `Settings.maxDevices`).
    let detailItems = (0..<Settings.maxDevices).map { _ in NSMenuItem() }
    let warningItem = NSMenuItem()
    let fixPermissionItem = NSMenuItem(title: "Open Accessibility Settings…", action: #selector(openAccessibility), keyEquivalent: "")
    let lastUnlockItem = NSMenuItem()
    let testUnlockItem = NSMenuItem(title: "Test Unlock (locks for 6 s)", action: #selector(testUnlock), keyEquivalent: "")
    let enabledItem = NSMenuItem(title: "Proximity Lock Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
    let deviceItem = NSMenuItem(title: "Devices", action: nil, keyEquivalent: "")
    let distanceMenu = NSMenu()
    let delayMenu = NSMenu()
    let signalLossMenu = NSMenu()
    let inUseItem = NSMenuItem(title: "Don't Lock While I'm Using the Mac", action: nil, keyEquivalent: "")
    let inUseMenu = NSMenu()
    let notifyItem = NSMenuItem(title: "Notify When It Locks", action: #selector(toggleNotify), keyEquivalent: "")
    let screenAwakeItem = NSMenuItem(title: "Don't Lock During Video or Calls", action: #selector(toggleScreenAwake), keyEquivalent: "")
    let unlockWindowMenu = NSMenu()
    let activityMenu = NSMenu()
    let calibrateItem = NSMenuItem(title: "Calibrate Distance…", action: #selector(calibrate), keyEquivalent: "")
    let autoUnlockItem = NSMenuItem(title: "Unlock When I Return", action: #selector(toggleAutoUnlock), keyEquivalent: "")
    let passwordItem = NSMenuItem(title: "Set Login Password…", action: #selector(setPassword), keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    /// Created the first time Settings… is opened.
    lazy var settingsWindow = SettingsWindowController(model: SettingsModel(
        settings: settings,
        engine: engine,
        actions: SettingsActions(
            toggleAutoUnlock: { [weak self] in self?.toggleAutoUnlock() },
            setPassword: { [weak self] in self?.setPassword() },
            testUnlock: { [weak self] in self?.testUnlock() },
            calibrate: { [weak self] id in self?.startCalibration(of: id) },
            toggleLaunchAtLogin: { [weak self] in self?.toggleLaunchAtLogin() },
            toggleNotifications: { [weak self] in self?.toggleNotify() },
            openAccessibility: { [weak self] in self?.openAccessibility() })))
    var settingsWindowCreated = false

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        statusItem.menu = menu

        // Read the password now, while you're at the Mac, so any keychain prompt can be answered.
        if settings.autoUnlock {
            engine.unlockPassword = Keychain.password()
            // Catch a changed login password now, not at the lock screen.
            engine.verifySavedPassword()
        }

        engine.onUpdate = { [weak self] in self?.refresh() }
        engine.notifier.onChange = { [weak self] in self?.refresh() }
        engine.notifier.onOpen = { [weak self] in self?.openSettings() }
        refresh()

        if settings.deviceIDs.isEmpty {
            // First run: open the menu so the device picker is one click away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.statusItem.button?.performClick(nil) }
        }
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu {
            mainMenuOpen = true
            // Notifications may have been switched off in System Settings meanwhile.
            if settings.notifyOnLock { engine.notifier.refreshAuthorization() }
        }
        if menu === deviceMenu {
            deviceMenuOpen = true
            engine.setPickerOpen(true) // full scan only while picking
            rebuildDeviceMenu()
        }
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu { mainMenuOpen = false }
        if menu === deviceMenu {
            deviceMenuOpen = false
            engine.setPickerOpen(false)
        }
    }

    // MARK: - Refresh

    func refresh() {
        let s = engine.status
        let (symbol, header) = describe(s)

        if let button = statusItem?.button {
            if symbol != currentIcon {
                currentIcon = symbol
                let image = Self.menuBarIcon(symbol)
                button.image = image
                button.title = image == nil ? "PL" : ""
            }
            // No toolTip on purpose: a tooltip that changes at runtime on a status
            // item can leak into neighbouring menu bar items' hover areas, showing
            // "ProximityLock — …" over other apps. The status is in the menu's first
            // line, and VoiceOver gets it from the accessibility label instead.
            button.toolTip = nil
            let label = "ProximityLock, \(header)"
            if button.accessibilityLabel() != label { button.setAccessibilityLabel(label) }
        }

        if settingsWindowCreated, settingsWindow.isVisible {
            settingsWindow.model.refresh(headline: header, warning: currentWarning())
        }

        // The menu's contents are only rebuilt while you can see them.
        guard mainMenuOpen || deviceMenuOpen else { return }

        headerItem.attributedTitle = NSAttributedString(string: header, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])

        for (index, item) in detailItems.enumerated() {
            guard index < s.devices.count else { item.isHidden = true; continue }
            let device = s.devices[index]
            var detail = [device.name]
            if s.devices.count > 1 { detail.append(device.distance.map { "~" + Self.format(meters: $0) } ?? "no signal") }
            detail.append(device.isConnected ? "connected" : (device.rssi != nil ? "advertising" : "searching…"))
            if let rssi = device.rssi { detail.append("\(Int(rssi.rounded())) dBm") }
            item.title = detail.joined(separator: " · ")
            item.isHidden = false
        }

        let warning = currentWarning()
        warningItem.title = warning.map { "⚠︎ \($0)" } ?? ""
        warningItem.isHidden = warning == nil
        fixPermissionItem.isHidden = !(settings.autoUnlock && !ScreenController.canPostKeyboardEvents)

        if let report = engine.lastUnlock {
            let time = DateFormatter.localizedString(from: report.date, dateStyle: .none, timeStyle: .short)
            lastUnlockItem.title = "Last unlock \(time): \(report.outcome.description)"
            lastUnlockItem.isHidden = false
        } else {
            lastUnlockItem.isHidden = true
        }
        testUnlockItem.isEnabled = settings.autoUnlock
        let hold = settings.inUseHold ?? 0
        for item in inUseMenu.items { item.state = (item.representedObject as? Double) == hold ? .on : .off }
        screenAwakeItem.state = settings.dontLockWhileScreenKeptAwake ? .on : .off
        notifyItem.state = settings.notifyOnLock ? .on : .off
        let window = settings.unlockWindowMinutes ?? 0
        for item in unlockWindowMenu.items { item.state = (item.representedObject as? Double) == window ? .on : .off }

        activityMenu.removeAllItems()
        if engine.activity.isEmpty {
            let empty = NSMenuItem(title: "Nothing yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            activityMenu.addItem(empty)
        }
        for entry in engine.activity {
            let time = DateFormatter.localizedString(from: entry.date, dateStyle: .none, timeStyle: .medium)
            let item = NSMenuItem(title: "\(time)  \(entry.text)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            activityMenu.addItem(item)
        }

        enabledItem.state = settings.enabled ? .on : .off
        deviceItem.title = s.hasDevice
            ? "\(s.devices.count == 1 ? "Device" : "Devices"): \(s.devices.map(\.name).joined(separator: ", "))"
            : "Device: Choose your iPhone…"
        for item in distanceMenu.items { item.state = (item.representedObject as? Double) == settings.lockDistance ? .on : .off }
        for item in delayMenu.items { item.state = (item.representedObject as? Double) == settings.lockDelay ? .on : .off }
        let loss = settings.signalLossTimeout ?? 0
        for item in signalLossMenu.items { item.state = (item.representedObject as? Double) == loss ? .on : .off }
        calibrateItem.isEnabled = s.hasDevice && !engine.isCalibrating
        autoUnlockItem.state = settings.autoUnlock ? .on : .off
        passwordItem.title = engine.unlockPassword != nil ? "Change Login Password…" : "Set Login Password…"
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off

        if deviceMenuOpen { rebuildDeviceMenu() }
    }

    func describe(_ s: ProximityEngine.Status) -> (symbol: String, text: String) {
        switch s.bluetoothState {
        case .poweredOn: break
        case .unauthorized: return ("warning", "Bluetooth access not allowed")
        case .poweredOff: return ("warning", "Bluetooth is off")
        case .unsupported: return ("warning", "Bluetooth LE not supported")
        default: return ("idle", "Starting Bluetooth…")
        }
        if !s.hasDevice { return ("idle", "Choose your iPhone to start") }
        // One device: "iPhone nearby". Several: name the one that counts.
        let single = s.devices.count == 1
        if engine.isMeasuring { return ("idle", "Measuring — keep your iPhone still") }
        if engine.isCalibrating { return ("paused", "Calibrating — locking paused") }
        if !s.enabled { return ("paused", "Paused") }

        let distance = s.distance.map { "~" + Self.format(meters: $0) } ?? "no signal"
        if let hold = s.holdReason, !s.isLocked { return ("near", "Not locking: \(hold) — \(distance)") }
        switch s.zone {
        case .near:
            let who = single ? "iPhone" : (s.nearest?.name ?? "Device")
            return ("near", "\(who) nearby — \(distance)")
        case .away:
            return (s.isLocked ? "locked" : "away", single ? "iPhone away — \(distance)" : "All devices away — nearest \(distance)")
        case .unknown: return ("idle", "Measuring — \(distance)")
        }
    }

    func currentWarning() -> String? {
        if engine.bluetooth.state == .unauthorized {
            return "Allow Bluetooth in System Settings › Privacy & Security"
        }
        if settings.notifyOnLock, engine.notifier.isAuthorized == false {
            return "Notifications are off for ProximityLock in System Settings › Notifications"
        }
        if settings.autoUnlock {
            if !ScreenController.canPostKeyboardEvents {
                return "Unlock needs Accessibility permission (re-add the app after a rebuild)"
            }
            if engine.passwordRejected { return "Saved password no longer works: set it again below" }
            if engine.unlockPassword == nil { return "Unlock needs your login password" }
        }
        return nil
    }

    // MARK: - Helpers

    @discardableResult
    func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    /// Custom template icons from the app bundle, with SF Symbols as a fallback
    /// (e.g. when running the bare executable with `swift run`).
    static func menuBarIcon(_ name: String) -> NSImage? {
        if let image = NSImage(named: "menubar-\(name)") {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            return image
        }
        let fallback: [String: String] = [
            "near": "iphone.radiowaves.left.and.right", "away": "iphone.slash", "locked": "lock.fill",
            "paused": "pause.circle", "warning": "exclamationmark.triangle", "idle": "iphone",
        ]
        let image = NSImage(systemSymbolName: fallback[name] ?? "iphone", accessibilityDescription: "ProximityLock")
        image?.isTemplate = true
        return image
    }

    static func format(meters: Double) -> String {
        meters < 10 && meters != meters.rounded() ? String(format: "%.1f m", meters) : String(format: "%.0f m", meters)
    }
}
