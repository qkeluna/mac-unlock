import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import IOKit
import IOKit.pwr_mgt
import OpenDirectory
import os

let appLog = Logger(subsystem: "dev.personal.ProximityLock", category: "proximity")

/// Locks the screen, tracks whether it is locked, and (optionally) unlocks it
/// by typing the stored login password into the lock screen.
final class ScreenController {
    /// Called on the main thread whenever the lock state changes.
    var onLockStateChange: ((Bool) -> Void)?

    private(set) var isLocked: Bool = ScreenController.sessionIsLocked()
    private(set) var isUnlocking = false

    private var observers: [NSObjectProtocol] = []
    private let typingQueue = DispatchQueue(label: "ProximityLock.typing", qos: .userInteractive)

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

    /// The lock state arrives as notifications; one that gets lost would leave
    /// this wrong for good. Called every few seconds to compare with the window server.
    /// The two sources can disagree for a moment while the screen is locking
    /// or unlocking, so a difference only counts the second time in a row,
    /// unless `immediately` is set.
    func reconcileLockState(immediately: Bool = false) {
        let actual = Self.sessionIsLocked()
        guard actual != isLocked else { mismatchSeen = false; return }
        if immediately || mismatchSeen {
            mismatchSeen = false
            setLocked(actual)
        } else {
            mismatchSeen = true
        }
    }

    private var mismatchSeen = false

    private func setLocked(_ locked: Bool) {
        mismatchSeen = false
        guard locked != isLocked else { return }
        isLocked = locked
        appLog.info("Screen \(locked ? "locked" : "unlocked", privacy: .public)")
        onLockStateChange?(locked)
    }

    /// Asks the window server directly (used to double-check before typing).
    static func sessionIsLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Whether this user's session is the one on the screen. With Fast User
    /// Switching another user can be in front; then ProximityLock must neither
    /// lock nor type anything.
    static func sessionIsOnConsole() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["kCGSSessionOnConsoleKey"] as? Bool) ?? false
    }

    /// The app currently keeping the display awake (video playback, a call, a
    /// presentation), or nil. Our own process is ignored.
    /// Seconds since the last keyboard, mouse or trackpad input.
    ///
    /// Two independent sources, and the smaller wins, so a source that can't
    /// see input (and reports a huge idle time) never makes the Mac look unused:
    /// - the window server's per-session counter (CGEventSource),
    /// - the HID system's idle timer (`HIDIdleTime`), which needs no permission.
    static func secondsSinceUserInput() -> TimeInterval {
        let session = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                              eventType: CGEventType(rawValue: ~0)!)
        guard let hid = hidIdleSeconds() else { return session }
        return min(session, hid)
    }

    private static func hidIdleSeconds() -> TimeInterval? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let property = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString,
                                                             kCFAllocatorDefault, 0)?.takeRetainedValue() else { return nil }
        let nanoseconds: UInt64
        if let number = property as? NSNumber {
            nanoseconds = number.uint64Value
        } else if let data = property as? Data, data.count >= 8 {
            nanoseconds = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        } else {
            return nil
        }
        return TimeInterval(nanoseconds) / 1_000_000_000
    }

    static func displayAwakeHolder() -> String? {
        var byProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
              let dict = byProcess?.takeRetainedValue() as NSDictionary? else { return nil }
        let me = getpid()
        let displayTypes: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]
        for case let (pidNumber as NSNumber, assertions as [[String: Any]]) in dict {
            let pid = pidNumber.int32Value
            guard pid != me else { continue }
            for assertion in assertions {
                guard let type = assertion["AssertType"] as? String, displayTypes.contains(type) else { continue }
                return NSRunningApplication(processIdentifier: pid)?.localizedName
                    ?? (assertion["Process Name"] as? String)
                    ?? (assertion["AssertName"] as? String)
                    ?? "an app"
            }
        }
        return nil
    }

    /// Checks a password against this user's account without touching the lock
    /// screen. Used before typing, so a changed login password costs one silent
    /// check instead of failed attempts at the lock screen.
    static func verifyLoginPassword(_ password: String) -> Bool {
        guard !password.isEmpty else { return false }
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Lock

    func lock() {
        // Same call used by the  › Lock Screen menu item. Private API, fine for personal use.
        typealias LockFn = @convention(c) () -> Int32
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let symbol = dlsym(handle, "SACLockScreenImmediate") {
            appLog.info("Locking screen")
            _ = unsafeBitCast(symbol, to: LockFn.self)()
            return
        }
        // Fallback: sleep the display. Locks only if "Require password immediately" is set.
        appLog.info("SACLockScreenImmediate unavailable, sleeping display instead")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        try? task.run()
    }

    // MARK: - Permission

    /// Posting keyboard events requires the Accessibility permission. Note that
    /// the permission is bound to the app's code signature: after rebuilding with
    /// a different signature the toggle in System Settings still *looks* on, but
    /// this returns false until the app is removed from the list and re-added.
    static var canPostKeyboardEvents: Bool {
        CGPreflightPostEventAccess() && AXIsProcessTrusted()
    }

    /// Shows the system prompt that sends the user to Privacy & Security › Accessibility.
    static func requestKeyboardPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        _ = CGRequestPostEventAccess()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Unlock

    enum UnlockOutcome {
        case unlocked
        case notLocked
        case noPermission
        case noPassword
        case wrongPassword
        case notOnConsole
        case stillLocked
        case busy

        var description: String {
            switch self {
            case .unlocked: return "Unlocked"
            case .notLocked: return "Screen was not locked"
            case .noPermission: return "Accessibility permission missing"
            case .noPassword: return "No login password saved"
            case .wrongPassword: return "Saved password no longer matches your login password"
            case .notOnConsole: return "Another user is using the screen"
            case .stillLocked: return "Password typed but the Mac stayed locked"
            case .busy: return "Already unlocking"
            }
        }
    }

    /// Wakes the display, focuses the lock screen and types `password` + Return.
    /// `completion` runs on the main thread.
    func unlock(password: String, completion: @escaping (UnlockOutcome) -> Void) {
        guard !isUnlocking else { completion(.busy); return }
        guard Self.canPostKeyboardEvents else {
            appLog.error("Unlock skipped: no permission to post keyboard events")
            completion(.noPermission)
            return
        }
        guard Self.sessionIsOnConsole() else {
            completion(.notOnConsole)
            return
        }
        isUnlocking = true
        appLog.info("Unlock: waking display")
        let assertion = Self.declareUserActivity()
        // Text Input Sources APIs must run on the main thread.
        let strokes = KeyTyper.strokes(for: password)

        // The password check (Open Directory can take a moment) runs while the
        // display wakes, instead of before it.
        let check = PasswordCheck()
        DispatchQueue.global(qos: .userInitiated).async {
            check.matches = Self.verifyLoginPassword(password)
            check.done.signal()
        }

        typingQueue.async { [weak self] in
            let outcome = Self.performUnlock(strokes: strokes, check: check)
            DispatchQueue.main.async {
                if let assertion { IOPMAssertionRelease(assertion) }
                self?.isUnlocking = false
                appLog.info("Unlock finished: \(outcome.description, privacy: .public)")
                completion(outcome)
            }
        }
    }

    /// Runs on the typing queue.
    private static func performUnlock(strokes: [KeyTyper.Stroke], check: PasswordCheck) -> UnlockOutcome {
        // 1. Wait for the display to actually be on: keystrokes sent while it is
        //    still waking are swallowed.
        let display = CGMainDisplayID()
        let wasAsleep = CGDisplayIsAsleep(display) != 0
        let deadline = Date().addingTimeInterval(5)
        while CGDisplayIsAsleep(display) != 0 && Date() < deadline {
            _ = declareUserActivity().map { IOPMAssertionRelease($0) }
            usleep(100_000)
        }
        // A display that was already on needs no time to settle.
        usleep(wasAsleep ? 700_000 : 200_000)

        // Nothing is typed unless the saved password is still the right one.
        check.done.wait()
        guard check.matches else { return .wrongPassword }

        // 2. Never type the password anywhere but our own, locked session.
        guard sessionIsOnConsole() else { return .notOnConsole }
        guard sessionIsLocked() else { return .notLocked }

        // 3. A modifier-only key press brings up / focuses the password field
        //    without typing anything into it.
        tap(keyCode: CGKeyCode(kVK_Shift))
        usleep(wasAsleep ? 500_000 : 350_000)
        guard sessionIsOnConsole() else { return .notOnConsole }
        guard sessionIsLocked() else { return .notLocked }

        // 4. Clear anything left in the field, then type.
        tap(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
        tap(keyCode: CGKeyCode(kVK_Delete))
        usleep(100_000)
        KeyTyper.post(strokes)
        usleep(150_000)
        tap(keyCode: CGKeyCode(kVK_Return))

        // 5. Verify.
        for _ in 0..<60 {
            usleep(50_000)
            if !sessionIsLocked() { return .unlocked }
        }
        return .stillLocked
    }

    /// Result of the background password check, handed to the typing queue.
    private final class PasswordCheck {
        var matches = false
        let done = DispatchSemaphore(value: 0)
    }

    // MARK: - Staying awake while locked

    private var awakeAssertion: IOPMAssertionID?

    /// Keeps the Mac (not the display) from idle-sleeping for `seconds`.
    /// Closing the lid still puts it to sleep.
    func holdAwake(for seconds: TimeInterval) {
        releaseAwake()
        var assertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithDescription(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            "ProximityLock waiting to unlock" as CFString,
            nil, nil, nil,
            seconds,
            kIOPMAssertionTimeoutActionRelease as CFString,
            &assertion)
        if result == kIOReturnSuccess { awakeAssertion = assertion }
    }

    func releaseAwake() {
        if let assertion = awakeAssertion { IOPMAssertionRelease(assertion) }
        awakeAssertion = nil
    }

    private static func declareUserActivity() -> IOPMAssertionID? {
        var assertion: IOPMAssertionID = 0
        let result = IOPMAssertionDeclareUserActivity("ProximityLock unlock" as CFString, kIOPMUserActiveLocal, &assertion)
        return result == kIOReturnSuccess ? assertion : nil
    }

    private static func tap(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
    }
}

/// Types text as real key presses for the current keyboard layout.
///
/// Sending only a Unicode string on a dummy key code is unreliable on the lock
/// screen (secure input). Instead we look up which physical key (plus Shift /
/// Option) produces each character, send that key code with the right
/// modifier flags, *and* attach the Unicode string.
enum KeyTyper {
    struct Stroke {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
        let text: [UniChar]
    }

    /// Main thread only (uses Text Input Sources).
    static func strokes(for text: String) -> [Stroke] {
        let map = currentLayoutMap()
        return text.map { character in
            let key = map[character]
            return Stroke(keyCode: key?.keyCode ?? 0, flags: key?.flags ?? [], text: Array(String(character).utf16))
        }
    }

    /// Safe to call from any thread.
    static func post(_ strokes: [Stroke]) {
        let source = CGEventSource(stateID: .hidSystemState)
        for stroke in strokes {
            var units = stroke.text
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: down)
                event?.flags = stroke.flags
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                event?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
            usleep(18_000)
        }
    }

    /// Character -> key stroke for the active keyboard layout.
    private static func currentLayoutMap() -> [Character: (keyCode: CGKeyCode, flags: CGEventFlags)] {
        var map: [Character: (keyCode: CGKeyCode, flags: CGEventFlags)] = [:]
        func unicodeLayout(_ source: Unmanaged<TISInputSource>?) -> CFData? {
            guard let source = source?.takeRetainedValue(),
                  let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
            return Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue()
        }
        guard let layoutData = unicodeLayout(TISCopyCurrentKeyboardLayoutInputSource())
            ?? unicodeLayout(TISCopyCurrentASCIICapableKeyboardLayoutInputSource()) else { return map }

        let modifierSets: [(carbon: Int, flags: CGEventFlags)] = [
            (0, []),
            (shiftKey, .maskShift),
            (optionKey, .maskAlternate),
            (shiftKey | optionKey, [.maskShift, .maskAlternate]),
        ]
        let data = layoutData as Data
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            for (carbon, flags) in modifierSets {
                for keyCode in 0..<128 {
                    var deadKeyState: UInt32 = 0
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDown),
                                                UInt32((carbon >> 8) & 0xFF), UInt32(LMGetKbdType()),
                                                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                                &deadKeyState, 4, &length, &chars)
                    guard status == noErr, length > 0,
                          let character = String(utf16CodeUnits: chars, count: length).first,
                          map[character] == nil else { continue }
                    // Skip the keypad so digits come from the main row.
                    if (65...92).contains(keyCode) { continue }
                    map[character] = (CGKeyCode(keyCode), flags)
                }
            }
        }
        return map
    }
}
