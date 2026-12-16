import AppKit
import ApplicationServices
import CoreGraphics
import IOKit.pwr_mgt

/// Locks the screen, tracks whether it is locked, and (optionally) unlocks it
/// by typing the stored login password into the lock screen.
final class ScreenController {
    /// Called on the main thread whenever the lock state changes.
    var onLockStateChange: ((Bool) -> Void)?

    private(set) var isLocked: Bool = ScreenController.sessionIsLocked()

    private var observers: [NSObjectProtocol] = []
    private let typingQueue = DispatchQueue(label: "ProximityLock.typing")

    init() {
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.setLocked(true)
        })
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.setLocked(false)
        })
    }

    deinit {
        observers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
    }

    private func setLocked(_ locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        onLockStateChange?(locked)
    }

    /// Asks the window server directly (used to double-check before typing).
    static func sessionIsLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    // MARK: - Lock

    func lock() {
        // Same call used by the "Lock Screen" menu item (Ctrl-Cmd-Q). Private API, fine for personal use.
        typealias LockFn = @convention(c) () -> Int32
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let symbol = dlsym(handle, "SACLockScreenImmediate") {
            _ = unsafeBitCast(symbol, to: LockFn.self)()
            return
        }
        // Fallback: sleep the display. Locks only if "Require password immediately" is set.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        try? task.run()
    }

    // MARK: - Unlock

    static var hasAccessibilityPermission: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that sends the user to Privacy & Security › Accessibility.
    @discardableResult
    static func requestAccessibilityPermission() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Wakes the display and types `password` + Return into the lock screen.
    func unlock(password: String) {
        guard Self.hasAccessibilityPermission else { return }
        wakeDisplay()
        typingQueue.asyncAfter(deadline: .now() + 1.2) {
            // Never type the password anywhere but the lock screen.
            guard Self.sessionIsLocked() else { return }
            Self.type(password)
            Self.pressKey(36) // Return
        }
    }

    private func wakeDisplay() {
        var assertion: IOPMAssertionID = 0
        let result = IOPMAssertionDeclareUserActivity("ProximityLock unlock" as CFString, kIOPMUserActiveLocal, &assertion)
        if result == kIOReturnSuccess {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { IOPMAssertionRelease(assertion) }
        }
    }

    private static func type(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        for unit in text.utf16 {
            var char = unit
            for keyDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                event?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
                event?.post(tap: .cghidEventTap)
            }
            usleep(15_000)
        }
    }

    private static func pressKey(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)?.post(tap: .cghidEventTap)
    }
}
