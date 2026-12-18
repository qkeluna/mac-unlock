# ProximityLock

A small macOS menu bar app for personal use. It watches your iPhone's Bluetooth signal and:

- **locks your Mac** when the phone moves farther away than a distance you choose (1–5 m), and
- **unlocks it again** when you come back (optional; off by default).

No iPhone app is needed. The Mac reads the signal strength (RSSI) your iPhone already broadcasts over Bluetooth LE.

> Built for personal use, not the App Store. It calls one private macOS function (`SACLockScreenImmediate`, the same one behind  › Lock Screen), and it unlocks by typing your password into the lock screen.

## Requirements

- macOS 13 Ventura or later
- Xcode 15+ or the Xcode Command Line Tools (`xcode-select --install`)
- An iPhone with Bluetooth on. Using the same Apple ID on the iPhone and the Mac helps the Mac recognize the phone reliably (see Troubleshooting).

## Build and install

```bash
git clone <this repo> && cd mac-unlock
./scripts/create-signing-identity.sh   # once: stable signature, so permissions survive rebuilds
./scripts/build-app.sh --install       # builds, copies to /Applications, launches
```

The ProximityLock icon appears in the menu bar. Each push also runs the GitHub Actions workflow, which runs the tests and uploads a zipped, ad-hoc-signed `ProximityLock.app` as a build artifact.

### Why the signing step matters for auto-unlock

macOS grants the Accessibility permission to one exact code signature. An ad-hoc signature changes with every build. After a rebuild, the switch in System Settings › Privacy & Security › Accessibility still *looks* on, but it no longer applies to the new app, so typing into the lock screen is silently blocked. Locking needs no permission, so it keeps working.

`create-signing-identity.sh` creates a self-signed certificate, "ProximityLock Self-Signed", in your login keychain, trusted only by you and only for code signing. `build-app.sh` uses it automatically. After switching to it, remove ProximityLock from the Accessibility list with **–**, add it back from /Applications with **+**, and it then stays granted through future rebuilds.

If you'd rather make the certificate by hand: **Keychain Access › Certificate Assistant › Create a Certificate…**, name *ProximityLock Self-Signed*, Identity Type *Self Signed Root*, Certificate Type *Code Signing*.

## Setup

1. **Allow Bluetooth** when macOS asks.
2. Unlock your iPhone and hold it next to the Mac. Open the menu, go to **Device: Choose your iPhone…**, and pick your phone. It is usually the strongest signal at the top. Until your phone connects it may show up as "Unnamed Apple device"; after you select it, it gets its real name (for example "Alex's iPhone").

   Optional: tick up to two more devices you carry, such as an Apple Watch (see [Several devices](#several-devices)).
3. **Calibrate Distance…** (two steps, about 30 s; locking is paused meanwhile). With several devices, calibrate each one; the wizard asks which:
   1. Put the phone 1 m away and measure.
   2. Move it farther, ideally to about your lock distance, pick that distance (2–5 m) and measure again.

   The first point sets how strong your phone's signal is at 1 m. The second measures how quickly the signal fades in *your* room: the fade factor *n*. With both, distances are most accurate around the lock distance, which is where accuracy matters. You can stop after step 1 with **Use 1 m Only**. Calibrate again if you change desks or rooms.
4. Choose **Lock When Farther Than** (1, 1.5, 2, 3, 4 or 5 m) and a **Lock Delay**.
5. Optional: turn on **Unlock When I Return**:
   - Enter your login password. It is checked against your account and saved in your login keychain.
   - Grant **Accessibility** permission in System Settings › Privacy & Security › Accessibility, so the app can type into the lock screen.
   - Click **Test Unlock (locks for 6 s)**. It locks the Mac, waits, and unlocks it, then shows the result under *Last unlock* in the menu.
6. Optional: turn on **Launch at Login**. This works only when the app is in /Applications.
7. Optional: turn on **Notify When It Locks**. When ProximityLock locks the Mac because you walked away, a silent notification says why, for example "Alex's iPhone was ~4.2 m away (limit 2.0 m)". It waits in Notification Center for when you're back. If auto-unlock then fails (password changed, Accessibility permission lost), a second notification says what to fix. A successful auto-unlock clears both. Click a notification to open Settings.

## Settings window

**Settings…** (⌘, while the menu is open) opens a window with everything from the menu plus a **live signal graph**:

- The last 60 seconds, one line per device, smoothed over 2.5 s. Switch between **Distance** (meters) and **Signal** (dBm).
- Dashed lines show where the Mac locks (red) and where you count as back (green). Drag the **Lock when farther than** slider and watch the red line move against your real signal. That's the easiest way to pick a distance that doesn't trigger while you sit at the desk.
- A gap in a line means that device sent nothing for a while.
- Each device row shows its distance, signal, connection, and whether it's calibrated, with **Calibrate…** and **Remove** buttons.
- Recent Activity is listed at the bottom.

The window's views are created when it opens and released when it closes, so it costs nothing while closed.

## Several devices

You can tick up to 3 devices in the device menu, for example your iPhone **and** your Apple Watch:

- You count as **nearby while any of them is near**. The Mac locks only once **all** of them are beyond the lock distance (or silent for the signal-lost timeout).
- **Any** device coming back counts as you coming back, for auto-unlock.
- Each device has its own signal history and **its own calibration**. A Watch transmits much more weakly than a phone, so one shared calibration would make it look meters farther away than it is. A device that was never calibrated uses the shared defaults; the wizard marks it *not calibrated*.
- The menu lists every device with its distance; the header names the nearest one.

Leaving a second device at your desk, such as an iPad, keeps the Mac from ever locking, so only pick devices you carry. Some Apple Watches don't accept a Bluetooth connection from the Mac; the app then follows the Watch's advertisements instead, which arrive less often, so its readings are coarser.

## How it works

| Piece | What it does |
| --- | --- |
| `BluetoothMonitor` | Keeps a GATT connection to each chosen device and reads its RSSI every second, even when the phone is locked in your pocket. It scans for advertisements only while a device is disconnected or the device picker is open, which saves battery. If a device goes out of range, a pending connection reconnects automatically when it comes back. |
| `DistanceEstimator` | Takes the **median** RSSI to reject spikes, then converts it to meters using the log-distance path-loss model: `d = 10^((RSSI@1m − RSSI) / (10·n))`, where the reference and *n* come from calibration (defaults: −59 dBm and 2.5). `TwoPointCalibration` fits both from the two measurements. It rejects a far point that isn't clearly weaker and limits *n* to a realistic 1.6–4.5. Leaving is judged over a 6 s window, which is conservative. Returning is judged over 2.5 s, so it reacts quickly. |
| `DeviceReading` | With several devices, turns each one's distance into one reading: you are as near as your nearest device. |
| `ProximityPolicy` | Locks when the phone stays beyond the lock distance for the lock delay, or when no signal arrives for the signal-lost timeout. It counts the phone as back inside **70 %** of the lock distance (at least 0.75 m). That gap stops the Mac flapping between locked and unlocked at the boundary. Two rules keep a noisy signal from stalling it: a dip back inside the lock distance of up to 3 s doesn't restart the lock delay, and a phone that stays inside the midpoint of the two distances for 4 s also counts as back (a phone in a pocket often never reads fully close). Locking fires only on the near → away transition, so if you unlock by hand while the phone is away, the Mac isn't re-locked right away; it is armed again as soon as the phone reads inside the lock distance. |
| `ScreenController` | Locks with `SACLockScreenImmediate`, falling back to `pmset displaysleepnow`. To unlock, it first waits until the display is actually on, then taps Shift to focus the password field and clears the field. It types the password as real key presses for your current keyboard layout, presses Return, and checks that the Mac unlocked. Before typing, it confirms that the lock screen is really showing. |
| App Nap | Turned off for this app. A menu bar app has no windows, so macOS would otherwise throttle its timers while the screen is locked, which is exactly when unlocking needs them. |

Safety rules:

- It auto-unlocks **only if ProximityLock caused the lock**. A lock you start yourself (Ctrl-⌘-Q, hot corner, closing the lid) is never undone.
- **It only unlocks after you were really gone.** While locked, the phone has to be measured away for at least 5 s. A lock caused by a brief signal dip, with the phone still next to you, stays locked until you unlock it yourself.
- **It never locks while you're using the Mac.** Keyboard, mouse or trackpad input within the last 30 s (by default) holds off locking, whatever the Bluetooth signal says, so reading or watching counts as using it. The idle time is read from two independent system sources. Choose 10 s, 30 s, 1 min, 2 min or Off under **Don't Lock While I'm Using the Mac**. The trade-off: after you walk away, the Mac locks that long after your last input at the earliest.
- It counts a lock as its own only if the screen locks within 5 s of its request. A lock from idle, the screensaver or the lid is never auto-unlocked.
- **Auto-unlock has a time limit.** By default only locks less than 30 minutes old are auto-unlocked; older ones need your password or Touch ID. This limits what a stolen or forgotten phone can do later. Change it under **Auto-Unlock Only Within**.
- **A changed login password is caught silently.** The saved password is checked against your account at launch and before every unlock, without typing anything at the lock screen. If it no longer matches, auto-unlock pauses and the menu asks you to set it again, so no failed attempts build up toward macOS's lockout.
- **It never locks during video, calls or presentations** (any app keeping the display awake), unless you turn off **Don't Lock During Video or Calls**. Recent Activity names the app that held off a lock.
- **Fast User Switching:** while another user is on screen, ProximityLock neither locks nor types anything.
- **At most 2 unlock attempts** per lock, 6 s apart. The second attempt covers keystrokes lost while the display wakes, and a problem never turns into a string of failed password attempts.
- **Lock Now** from the menu is treated as a manual lock and is never auto-unlocked.
- 10 second grace period after launch, after wake from sleep, and after changing the device. The Mac is not locked then, while Bluetooth reconnects. Unlocking still works.
- **It stays awake to see you come back.** Bluetooth stops when the Mac sleeps. After ProximityLock locks the Mac, with auto-unlock on, it keeps the Mac (not the display) from idle sleep for the auto-unlock time limit, an hour at most. This uses some battery. Closing the lid still puts the Mac to sleep.
- If Bluetooth itself is turned off, that is not treated as "phone gone".
- **A lock is confirmed.** 2 s after asking macOS to lock, it checks that the screen really locked, asks once more if not, and tells you if that fails too.
- The lock state is compared with the window server every 5 s, so a missed lock or unlock event can't leave the app out of step.

## Tuning tips

- RSSI distance is an *estimate*, typically ±1 m indoors. Your body between the phone and the Mac can cost 5–10 dB. For a reliable lock when you walk away, use **2–3 m** with a **5–10 s delay**.
- If it locks while you're sitting at the desk, open **Settings…** and watch the graph while you work: if your line touches the red one, increase the distance or the delay, or recalibrate.
- If the Mac locked and you don't know why, turn on **Notify When It Locks**, or check **Recent Activity**.
- If it takes too long to lock, shorten the delay or the **When Signal Is Lost** timeout.

## Troubleshooting

- **The phone doesn't appear or keeps changing identity.** iPhones rotate their Bluetooth address for privacy. The Mac can follow the rotation when the phone is signed in to the same Apple ID, or has been paired with the Mac in Bluetooth settings. Otherwise it can lose track of the phone after about 15 minutes.
- **The Mac doesn't unlock.** Use **Test Unlock** and read the *Last unlock* line in the menu:
  - *Accessibility permission missing*: remove ProximityLock from Privacy & Security › Accessibility with **–**, then add it back. This happens after any rebuild with an ad-hoc signature; see the signing step above.
  - *Password typed but the Mac stayed locked*: set the password again with **Change Login Password…**. Also check that the lock screen uses the same keyboard layout as your desktop.
  - No *Last unlock* line after you come back: the phone wasn't measured as close enough. Recalibrate, or raise the lock distance; you're "back" at 70 % of it, or after 4 s inside 85 % of it.
- **The Mac doesn't lock.** The menu's status line says why when something holds it off, for example *Not locking: Mac in use*. Otherwise watch the graph in **Settings…**: the line has to stay above the red one for the lock delay.
  - **Recent Activity** in the menu shows each lock and unlock with its reason (distance, signal lost, Mac in use), and for a lock how long there had been no keyboard or mouse input.
  - Logs: `log stream --predicate 'subsystem == "dev.personal.ProximityLock"'`
- **Keychain prompt on launch.** That happens after a rebuild changes the signature. Click *Always Allow*. The password is read at launch, while you are at the Mac, so the prompt never appears behind the lock screen.

## Speed

Coming back is the part that should feel instant, so while the Mac waits to unlock:

- A device that went out of range is searched for with the most responsive scan, so its first packet is heard at once.
- Each new reading is judged as it arrives, not on the next 1 s tick.
- The saved password is checked while the display wakes, not before. When the display is already on, the settling pauses are shorter (about 0.65 s less).

Outside that window nothing changes: one read per second, and no scanning while connected.

## Resource use

ProximityLock is built to be close to invisible to the rest of the system:

- **One timer.** A single 1 s tick polls the phone and makes decisions. It is tolerance-tagged, so macOS can batch it with other wakeups. When the app is paused, has no phone chosen, or Bluetooth is off, the tick drops to every 5 s and App Nap is allowed again.
- **Little Bluetooth work.** While the phone is connected there is no scanning at all, just one signal-strength read per second on the existing connection. Advertisement packets from other nearby devices are dropped immediately unless the device picker is open.
- **Bounded memory.** The app keeps 6 s of signal samples per device (at most 3), 15 activity entries, and a device list that exists only while the picker is open.
- **The menu does no work while closed.** Its contents update only while it is open; the menu bar icon and tooltip are redrawn only when they change.

CI launches the app on every push and fails if it averages more than 1 % CPU or uses more than 60 MB of memory (`scripts/measure-resources.sh`). You can run the same check on your Mac:

```bash
./scripts/measure-resources.sh 60 /Applications/ProximityLock.app
```

Quit the copy in the menu bar first, so the script measures a fresh instance. Activity Monitor › Energy also shows the app's live Energy Impact.

## Security notes

Auto-unlock trades security for convenience. Anyone who has your iPhone and gets close to your Mac can unlock it. So can someone who relays its Bluetooth signal, which is a known attack on BLE proximity systems. Leave auto-unlock off if that matters to you. Auto-lock on its own is always safe.

## Development

```bash
swift test                    # unit tests for the distance + policy logic
swift build                   # debug build (run the .app from build-app.sh for Bluetooth permissions)
```

```
Sources/ProximityCore/    pure logic, unit-tested (DistanceEstimator, ProximityPolicy, DeviceReading,
                          AutoUnlockGate, TwoPointCalibration)
Sources/ProximityLock/    the app (AppKit menu, CoreBluetooth, lock/unlock, keychain)
Support/Info.plist        bundle metadata: LSUIElement (no Dock icon), Bluetooth usage string
Support/AppIcon.icns      app icon; Support/MenuBarIcons/ holds the menu bar template icons
scripts/make-icons.py     re-renders all icons (pip install pillow)
scripts/build-app.sh      builds, bundles, signs, and optionally installs the .app
scripts/create-signing-identity.sh   one-time stable code signing identity
```
