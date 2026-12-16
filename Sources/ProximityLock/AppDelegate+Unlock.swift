import AppKit

/// Auto-unlock: turning it on, the login password and Test Unlock.
extension AppDelegate {
    @objc func testUnlock() {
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

    @objc func toggleAutoUnlock() {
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

    @objc func setPassword() {
        _ = promptForPassword()
        refresh()
    }

    // MARK: - Password

    /// Returns true if a valid password was saved.
    func promptForPassword() -> Bool {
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
}
