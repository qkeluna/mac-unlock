import AppKit
import ServiceManagement

/// Menu construction, the device picker and the menu's simple actions.
extension AppDelegate {
    // MARK: - Menu construction

    func buildMenu() {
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

        for choice in Settings.inUseChoices {
            let item = NSMenuItem(title: choice.title, action: #selector(selectInUse(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.seconds
            inUseMenu.addItem(item)
        }
        inUseItem.submenu = inUseMenu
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

    // MARK: - Device picker

    func rebuildDeviceMenu() {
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

    static func signalSymbol(rssi: Int) -> String {
        switch rssi {
        case (-60)...: return "cellularbars"
        case (-75)...: return "chart.bar.fill"
        default: return "chart.bar"
        }
    }

    // MARK: - Actions

    @objc func toggleScreenAwake() {
        settings.dontLockWhileScreenKeptAwake.toggle()
        engine.settingsChanged()
    }

    @objc func selectUnlockWindow(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Double else { return }
        settings.unlockWindowMinutes = minutes > 0 ? minutes : nil
        engine.settingsChanged()
    }

    @objc func toggleNotify() {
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

    @objc func selectInUse(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        settings.inUseHold = seconds > 0 ? seconds : nil
        engine.settingsChanged()
    }

    @objc func toggleEnabled() {
        settings.enabled.toggle()
        engine.settingsChanged()
    }

    @objc func toggleDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        engine.toggleDevice(id, name: engine.bluetooth.devices[id]?.name)
        if deviceMenuOpen { rebuildDeviceMenu() }
    }

    @objc func forgetDevices() {
        engine.removeAllDevices()
    }

    @objc func toggleShowAll() {
        showAllDevices.toggle()
        rebuildDeviceMenu()
    }

    @objc func selectDistance(_ sender: NSMenuItem) {
        guard let meters = sender.representedObject as? Double else { return }
        settings.lockDistance = meters
        engine.settingsChanged()
    }

    @objc func selectDelay(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        settings.lockDelay = seconds
        engine.settingsChanged()
    }

    @objc func selectSignalLoss(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        settings.signalLossTimeout = seconds > 0 ? seconds : nil
        engine.settingsChanged()
    }

    @objc func openSettings() {
        settingsWindowCreated = true
        settingsWindow.show(headline: describe(engine.status).text, warning: currentWarning())
    }

    @objc func lockNow() {
        engine.lockNow()
    }

    @objc func openAccessibility() {
        ScreenController.requestKeyboardPermission()
        ScreenController.openAccessibilitySettings()
    }

    @objc func toggleLaunchAtLogin() {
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
}
