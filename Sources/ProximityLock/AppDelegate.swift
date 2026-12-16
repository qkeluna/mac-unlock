import AppKit
import CoreBluetooth
import ProximityCore
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings()
    private lazy var engine = ProximityEngine(settings: settings)

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let deviceMenu = NSMenu()
    private var deviceMenuOpen = false
    private var mainMenuOpen = false
    private var showAllDevices = false
    private var currentIcon: String?

    // Items that change while the menu is open.
    private let headerItem = NSMenuItem()
    /// One line per chosen device (up to `Settings.maxDevices`).
    private let detailItems = (0..<Settings.maxDevices).map { _ in NSMenuItem() }
    private let warningItem = NSMenuItem()
    private let fixPermissionItem = NSMenuItem(title: "Open Accessibility Settings…", action: #selector(openAccessibility), keyEquivalent: "")
    private let lastUnlockItem = NSMenuItem()
    private let testUnlockItem = NSMenuItem(title: "Test Unlock (locks for 6 s)", action: #selector(testUnlock), keyEquivalent: "")
    private let enabledItem = NSMenuItem(title: "Proximity Lock Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
    private let deviceItem = NSMenuItem(title: "Devices", action: nil, keyEquivalent: "")
    private let distanceMenu = NSMenu()
    private let delayMenu = NSMenu()
    private let signalLossMenu = NSMenu()
    private let inUseItem = NSMenuItem(title: "Don't Lock While I'm Using the Mac", action: #selector(toggleInUse), keyEquivalent: "")
    private let notifyItem = NSMenuItem(title: "Notify When It Locks", action: #selector(toggleNotify), keyEquivalent: "")
    private let screenAwakeItem = NSMenuItem(title: "Don't Lock During Video or Calls", action: #selector(toggleScreenAwake), keyEquivalent: "")
    private let unlockWindowMenu = NSMenu()
    private let activityMenu = NSMenu()
    private let calibrateItem = NSMenuItem(title: "Calibrate Distance…", action: #selector(calibrate), keyEquivalent: "")
    private let autoUnlockItem = NSMenuItem(title: "Unlock When I Return", action: #selector(toggleAutoUnlock), keyEquivalent: "")
    private let passwordItem = NSMenuItem(title: "Set Login Password…", action: #selector(setPassword), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    /// Created the first time Settings… is opened.
    private lazy var settingsWindow = SettingsWindowController(model: SettingsModel(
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
    private var settingsWindowCreated = false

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

    // MARK: - Menu construction

    private func buildMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        headerItem.isEnabled = false
        warningItem.isEnabled = false
        menu.addItem(headerItem)
        for item in detailItems {
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(warningItem)
        fixPermissionItem.target = self
        menu.addItem(fixPermissionItem)
        menu.addItem(.separator())

        enabledItem.target = self
        menu.addItem(enabledItem)

        deviceMenu.delegate = self
        deviceMenu.autoenablesItems = false
        deviceItem.submenu = deviceMenu
        menu.addItem(deviceItem)

        let distanceItem = NSMenuItem(title: "Lock When Farther Than", action: nil, keyEquivalent: "")
        for meters in [1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 4.5, 5.0] {
            let item = NSMenuItem(title: Self.format(meters: meters), action: #selector(selectDistance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = meters
            distanceMenu.addItem(item)
        }
        distanceItem.submenu = distanceMenu
        menu.addItem(distanceItem)

        let delayItem = NSMenuItem(title: "Lock Delay", action: nil, keyEquivalent: "")
        for (title, seconds) in [("Immediately", 0.0), ("3 seconds", 3.0), ("5 seconds", 5.0), ("10 seconds", 10.0), ("30 seconds", 30.0)] {
            let item = NSMenuItem(title: title, action: #selector(selectDelay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = seconds
            delayMenu.addItem(item)
        }
        delayItem.submenu = delayMenu
        menu.addItem(delayItem)

        let lossItem = NSMenuItem(title: "When Signal Is Lost", action: nil, keyEquivalent: "")
        for (title, seconds) in [("Lock after 15 seconds", 15.0), ("Lock after 30 seconds", 30.0), ("Lock after 1 minute", 60.0), ("Don't lock", 0.0)] {
            let item = NSMenuItem(title: title, action: #selector(selectSignalLoss(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = seconds
            signalLossMenu.addItem(item)
        }
        lossItem.submenu = signalLossMenu
        menu.addItem(lossItem)

        inUseItem.target = self
        menu.addItem(inUseItem)
        screenAwakeItem.target = self
        menu.addItem(screenAwakeItem)
        notifyItem.target = self
        menu.addItem(notifyItem)
        calibrateItem.target = self
        menu.addItem(calibrateItem)
        menu.addItem(.separator())

        autoUnlockItem.target = self
        passwordItem.target = self
        menu.addItem(autoUnlockItem)
        menu.addItem(passwordItem)

        let windowItem = NSMenuItem(title: "Auto-Unlock Only Within", action: nil, keyEquivalent: "")
        for (title, minutes) in [("5 minutes of locking", 5.0), ("15 minutes of locking", 15.0), ("30 minutes of locking", 30.0),
                                 ("1 hour of locking", 60.0), ("No limit", 0.0)] {
            let item = NSMenuItem(title: title, action: #selector(selectUnlockWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = minutes
            unlockWindowMenu.addItem(item)
        }
        windowItem.submenu = unlockWindowMenu
        menu.addItem(windowItem)
        testUnlockItem.target = self
        menu.addItem(testUnlockItem)
        lastUnlockItem.isEnabled = false
        menu.addItem(lastUnlockItem)
        menu.addItem(.separator())

        let activityItem = NSMenuItem(title: "Recent Activity", action: nil, keyEquivalent: "")
        activityMenu.autoenablesItems = false
        activityItem.submenu = activityMenu
        menu.addItem(activityItem)

        let lockItem = NSMenuItem(title: "Lock Now", action: #selector(lockNow), keyEquivalent: "l")
        lockItem.target = self
        menu.addItem(lockItem)
        loginItem.target = self
        menu.addItem(loginItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit ProximityLock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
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

    private func refresh() {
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
        inUseItem.state = settings.dontLockWhileInUse ? .on : .off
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

    private func describe(_ s: ProximityEngine.Status) -> (symbol: String, text: String) {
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
        switch s.zone {
        case .near:
            let who = single ? "iPhone" : (s.nearest?.name ?? "Device")
            return ("near", "\(who) nearby — \(distance)")
        case .away:
            return (s.isLocked ? "locked" : "away", single ? "iPhone away — \(distance)" : "All devices away — nearest \(distance)")
        case .unknown: return ("idle", "Measuring — \(distance)")
        }
    }

    private func currentWarning() -> String? {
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

    // MARK: - Device picker

    private func rebuildDeviceMenu() {
        deviceMenu.removeAllItems()
        let devices = engine.bluetooth.recentDevices(appleOnly: !showAllDevices)
        let chosen = settings.deviceIDs
        let full = chosen.count >= Settings.maxDevices

        let hint = NSMenuItem(title: "Hold your iPhone next to the Mac — it's usually the top entry", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        deviceMenu.addItem(hint)
        let multi = NSMenuItem(title: "Pick up to \(Settings.maxDevices) (e.g. iPhone and Apple Watch): you're nearby while any of them is", action: nil, keyEquivalent: "")
        multi.isEnabled = false
        deviceMenu.addItem(multi)
        deviceMenu.addItem(.separator())

        // Chosen devices that aren't advertising right now, so they can still be removed.
        for id in chosen where !devices.contains(where: { $0.id == id }) {
            let item = NSMenuItem(title: "\(engine.name(for: id)) — not in range", action: #selector(toggleDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = .on
            deviceMenu.addItem(item)
        }

        if devices.isEmpty {
            let item = NSMenuItem(title: "Scanning…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            deviceMenu.addItem(item)
        }

        for device in devices.prefix(25) {
            let isChosen = chosen.contains(device.id)
            let item = NSMenuItem(title: "\(device.displayName)   \(device.rssi) dBm", action: #selector(toggleDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.id
            item.state = isChosen ? .on : .off
            item.isEnabled = isChosen || !full
            item.image = NSImage(systemSymbolName: Self.signalSymbol(rssi: device.rssi), accessibilityDescription: nil)
            deviceMenu.addItem(item)
        }

        deviceMenu.addItem(.separator())
        let all = NSMenuItem(title: "Show Non-Apple Devices", action: #selector(toggleShowAll), keyEquivalent: "")
        all.target = self
        all.state = showAllDevices ? .on : .off
        deviceMenu.addItem(all)
        if !chosen.isEmpty {
            let forget = NSMenuItem(title: chosen.count == 1 ? "Forget Device" : "Forget All Devices",
                                    action: #selector(forgetDevices), keyEquivalent: "")
            forget.target = self
            deviceMenu.addItem(forget)
        }
    }

    private static func signalSymbol(rssi: Int) -> String {
        switch rssi {
        case (-60)...: return "cellularbars"
        case (-75)...: return "chart.bar.fill"
        default: return "chart.bar"
        }
    }

    // MARK: - Actions

    @objc private func toggleScreenAwake() {
        settings.dontLockWhileScreenKeptAwake.toggle()
        engine.settingsChanged()
    }

    @objc private func selectUnlockWindow(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Double else { return }
        settings.unlockWindowMinutes = minutes > 0 ? minutes : nil
        engine.settingsChanged()
    }

    @objc private func toggleNotify() {
        if settings.notifyOnLock {
            settings.notifyOnLock = false
            engine.notifier.remove([.locked, .unlockFailed])
            refresh()
            return
        }
        engine.notifier.requestAuthorization { [weak self] granted in
            guard let self else { return }
            if granted {
                self.settings.notifyOnLock = true
            } else {
                let alert = NSAlert()
                alert.messageText = "Notifications are turned off for ProximityLock"
                alert.informativeText = "Allow them in System Settings › Notifications › ProximityLock, then turn this on again."
                alert.addButton(withTitle: "Open Settings")
                alert.addButton(withTitle: "Cancel")
                if self.runModal(alert) == .alertFirstButtonReturn,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                    NSWorkspace.shared.open(url)
                }
            }
            self.refresh()
        }
    }

    @objc private func toggleInUse() {
        settings.dontLockWhileInUse.toggle()
        engine.settingsChanged()
    }

    @objc private func toggleEnabled() {
        settings.enabled.toggle()
        engine.settingsChanged()
    }

    @objc private func toggleDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        engine.toggleDevice(id, name: engine.bluetooth.devices[id]?.name)
        if deviceMenuOpen { rebuildDeviceMenu() }
    }

    @objc private func forgetDevices() {
        engine.removeAllDevices()
    }

    @objc private func toggleShowAll() {
        showAllDevices.toggle()
        rebuildDeviceMenu()
    }

    @objc private func selectDistance(_ sender: NSMenuItem) {
        guard let meters = sender.representedObject as? Double else { return }
        settings.lockDistance = meters
        engine.settingsChanged()
    }

    @objc private func selectDelay(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        settings.lockDelay = seconds
        engine.settingsChanged()
    }

    @objc private func selectSignalLoss(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        settings.signalLossTimeout = seconds > 0 ? seconds : nil
        engine.settingsChanged()
    }

    @objc private func openSettings() {
        settingsWindowCreated = true
        settingsWindow.show(headline: describe(engine.status).text, warning: currentWarning())
    }

    @objc private func lockNow() {
        engine.lockNow()
    }

    @objc private func openAccessibility() {
        ScreenController.requestKeyboardPermission()
        ScreenController.openAccessibilitySettings()
    }

    @objc private func testUnlock() {
        guard ScreenController.canPostKeyboardEvents else {
            let alert = NSAlert()
            alert.messageText = "Accessibility permission needed"
            alert.informativeText = "Turn on ProximityLock in System Settings › Privacy & Security › Accessibility. If it's already on, select it, click “–” to remove it, then add it again with “+” from /Applications."
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Cancel")
            if runModal(alert) == .alertFirstButtonReturn { openAccessibility() }
            return
        }
        guard engine.unlockPassword != nil || promptForPassword() else { return }
        engine.testUnlock()
    }

    // MARK: - Calibration wizard

    /// Two steps: 1 m, then a second, farther distance. Locking is paused for
    /// the whole wizard so carrying the device away doesn't lock the Mac.
    /// Each device is calibrated on its own.
    @objc private func calibrate() {
        startCalibration(of: nil)
    }

    /// `device`: calibrate this one without asking (from the settings window).
    private func startCalibration(of device: UUID?) {
        guard !engine.isCalibrating else { return }
        let ids = device.map { [$0] } ?? settings.deviceIDs
        guard let first = ids.first else { return }

        let alert = NSAlert()
        alert.messageText = "Calibrate distance — step 1 of 2"
        var popup: NSPopUpButton?
        if ids.count > 1 {
            // Several devices: choose one, preferring one that was never calibrated.
            let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
            p.addItems(withTitles: ids.map { engine.name(for: $0) + (settings.isCalibrated($0) ? "" : " (not calibrated)") })
            p.selectItem(at: ids.firstIndex { !settings.isCalibrated($0) } ?? 0)
            alert.accessoryView = p
            popup = p
        }
        let intro = ids.count > 1 ? "Choose the device to calibrate. Each one is calibrated separately.\n\n" : ""
        alert.informativeText = intro + """
        Put the device 1 meter (about 3 ft) from your Mac, with nothing in between. \
        Keep it still while measuring (8 seconds).

        Locking is paused until calibration is finished.
        """
        alert.addButton(withTitle: "Measure at 1 m")
        alert.addButton(withTitle: "Cancel")
        engine.beginCalibration(of: first)
        guard runModal(alert) == .alertFirstButtonReturn else { return finishCalibration(nil) }
        if let popup, ids.indices.contains(popup.indexOfSelectedItem) {
            engine.beginCalibration(of: ids[popup.indexOfSelectedItem])
        }

        measureStep { [weak self] near in
            guard let self else { return }
            guard let near else { return self.finishCalibration(nil) }
            self.calibrateSecondPoint(nearRSSI: near)
        }
    }

    private func calibrateSecondPoint(nearRSSI: Double) {
        let distances = [2.0, 3.0, 4.0, 5.0]
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 140, height: 26), pullsDown: false)
        popup.addItems(withTitles: distances.map { Self.format(meters: $0) })
        // Best accuracy comes from measuring near where it matters: the lock distance.
        let preferred = distances.min { abs($0 - max(2, settings.lockDistance)) < abs($1 - max(2, settings.lockDistance)) } ?? 3
        popup.selectItem(at: distances.firstIndex(of: preferred) ?? 1)

        let alert = NSAlert()
        alert.messageText = "Step 2 of 2 — farther away"
        alert.informativeText = String(format: """
        1 m measured: %.0f dBm.

        Now move %@ farther away, ideally about your lock distance (%@). \
        Pick how far it is, keep it still, and measure.
        """, nearRSSI, calibratingName, Self.format(meters: settings.lockDistance))
        alert.accessoryView = popup
        alert.addButton(withTitle: "Measure")
        alert.addButton(withTitle: "Use 1 m Only")
        alert.addButton(withTitle: "Cancel")

        switch runModal(alert) {
        case .alertFirstButtonReturn:
            let farDistance = distances[max(0, popup.indexOfSelectedItem)]
            measureStep { [weak self] far in
                guard let self else { return }
                guard let far else { return self.finishCalibration(nil) }
                self.reviewCalibration(near: nearRSSI, far: far, farDistance: farDistance)
            }
        case .alertSecondButtonReturn:
            // Single point: new reference, keep the current fade factor.
            confirmCalibration(TwoPointCalibration.Result(rssiAtOneMeter: nearRSSI,
                                                          pathLossExponent: currentExponent),
                               twoPoint: false)
        default:
            finishCalibration(nil)
        }
    }

    private func reviewCalibration(near: Double, far: Double, farDistance: Double) {
        switch TwoPointCalibration.solve(near: .init(distance: 1, rssi: near), far: .init(distance: farDistance, rssi: far)) {
        case .success(let result):
            confirmCalibration(result, twoPoint: true)
        case .failure(let failure):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "That measurement doesn't look right"
            switch failure {
            case .signalsTooSimilar(let difference):
                alert.informativeText = String(format: """
                The signal at %@ (%.0f dBm) was not clearly weaker than at 1 m (%.0f dBm, %.0f dB difference). \
                Something was probably blocking the phone at 1 m, or reflecting the signal farther away. \
                Check nothing is in the way, and try the far point again.
                """, Self.format(meters: farDistance), far, near, difference)
            case .invalidDistances:
                alert.informativeText = "The distances weren't valid. Try again."
            }
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Use 1 m Only")
            alert.addButton(withTitle: "Cancel")
            switch runModal(alert) {
            case .alertFirstButtonReturn:
                calibrateSecondPoint(nearRSSI: near)
            case .alertSecondButtonReturn:
                confirmCalibration(TwoPointCalibration.Result(rssiAtOneMeter: near,
                                                              pathLossExponent: currentExponent),
                                   twoPoint: false)
            default:
                finishCalibration(nil)
            }
        }
    }

    private func confirmCalibration(_ result: TwoPointCalibration.Result, twoPoint: Bool) {
        let lockRSSI = TwoPointCalibration.expectedRSSI(at: settings.lockDistance, rssiAtOneMeter: result.rssiAtOneMeter,
                                                        pathLossExponent: result.pathLossExponent)
        var lines = [String(format: "At 1 m: %.0f dBm", result.rssiAtOneMeter)]
        if twoPoint {
            let feel = result.pathLossExponent > 2.8 ? "faster than in open space (walls, furniture)"
                : result.pathLossExponent < 2.2 ? "slowly (open space)" : "at a typical indoor rate"
            lines.append(String(format: "Fade factor n = %.2f: the signal fades %@", result.pathLossExponent, feel))
            if result.wasClamped {
                lines.append("The measured fade was unusually steep or flat and was limited to a realistic value. Recalibrating may give a better result.")
            }
        } else {
            lines.append(String(format: "Fade factor n = %.2f (unchanged)", result.pathLossExponent))
        }
        lines.append(String(format: "Your lock distance (%@) now means a signal weaker than about %.0f dBm.",
                            Self.format(meters: settings.lockDistance), lockRSSI))

        let alert = NSAlert()
        alert.messageText = "Save calibration for \(calibratingName)?"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        finishCalibration(runModal(alert) == .alertFirstButtonReturn ? result : nil)
    }

    private var calibratingName: String {
        engine.calibratingDevice.map { engine.name(for: $0) } ?? "the device"
    }

    /// Fade factor the device being calibrated uses now, kept by a 1-point calibration.
    private var currentExponent: Double {
        engine.calibratingDevice.map { settings.calibration(for: $0).pathLossExponent } ?? settings.pathLossExponent
    }

    private func finishCalibration(_ result: TwoPointCalibration.Result?) {
        engine.endCalibration(saving: result)
        refresh()
    }

    /// Measures for 8 s and returns the median RSSI, or nil after telling the
    /// user why there wasn't enough signal.
    private func measureStep(_ completion: @escaping (Double?) -> Void) {
        refresh()
        engine.measure { [weak self] samples in
            guard let self else { return }
            if samples.count >= 4, let median = DistanceEstimator.median(samples.map { Double($0) }) {
                completion(median)
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Not enough signal"
            alert.informativeText = "Only \(samples.count) readings came in from \(self.calibratingName). Make sure it's within reach, Bluetooth is on and the device is unlocked, then calibrate again."
            self.runModal(alert)
            completion(nil)
        }
    }

    @objc private func toggleAutoUnlock() {
        if settings.autoUnlock {
            settings.autoUnlock = false
            engine.unlockPassword = nil
            refresh()
            return
        }

        let warning = NSAlert()
        warning.messageText = "Unlock automatically when you return?"
        warning.informativeText = """
        ProximityLock will type your login password into the lock screen when your iPhone comes back within range. \
        It only does this after it locked the Mac itself — a lock you start yourself is never undone.

        This requires:
        • Your login password, stored in your keychain
        • Accessibility permission (to type into the lock screen)

        Anyone holding your iPhone near your Mac could unlock it. Use at your own risk.
        """
        warning.addButton(withTitle: "Continue")
        warning.addButton(withTitle: "Cancel")
        guard runModal(warning) == .alertFirstButtonReturn else { return }

        // Reuse the saved password only if it still matches the account.
        if engine.unlockPassword == nil, let saved = Keychain.password(), ScreenController.verifyLoginPassword(saved) {
            engine.passwordUpdated(saved)
        }
        if engine.unlockPassword == nil, !promptForPassword() { return }

        settings.autoUnlock = true
        if !ScreenController.canPostKeyboardEvents {
            ScreenController.requestKeyboardPermission()
        }
        refresh()
    }

    @objc private func setPassword() {
        _ = promptForPassword()
        refresh()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.informativeText = "Move ProximityLock.app to /Applications and try again.\n\n\(error.localizedDescription)"
            runModal(alert)
        }
        refresh()
    }

    // MARK: - Password

    /// Returns true if a valid password was saved.
    private func promptForPassword() -> Bool {
        while true {
            let alert = NSAlert()
            alert.messageText = "Your Mac login password"
            alert.informativeText = "Used only to unlock this Mac when your iPhone returns. It's checked against your account and saved in your login keychain."
            let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            field.placeholderString = "Password for \(NSUserName())"
            alert.accessoryView = field
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            guard runModal(alert) == .alertFirstButtonReturn else { return false }

            let password = field.stringValue
            guard ScreenController.verifyLoginPassword(password) else {
                let wrong = NSAlert()
                wrong.messageText = "That password didn't work"
                wrong.informativeText = "Enter the password you use to log in to this Mac."
                wrong.alertStyle = .warning
                runModal(wrong)
                continue
            }
            guard Keychain.setPassword(password) else {
                let failed = NSAlert()
                failed.messageText = "Couldn't save to the keychain"
                runModal(failed)
                return false
            }
            engine.passwordUpdated(password)
            return true
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    /// Custom template icons from the app bundle, with SF Symbols as a fallback
    /// (e.g. when running the bare executable with `swift run`).
    private static func menuBarIcon(_ name: String) -> NSImage? {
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

    private static func format(meters: Double) -> String {
        meters < 10 && meters != meters.rounded() ? String(format: "%.1f m", meters) : String(format: "%.0f m", meters)
    }
}
