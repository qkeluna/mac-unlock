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
./scripts/build-app.sh --install     # builds, copies to /Applications, launches
```

A phone icon appears in the menu bar. Each push also runs the GitHub Actions workflow, which runs the tests and uploads a zipped, ad-hoc-signed `ProximityLock.app` as a build artifact.

### Avoid re-granting permissions after every rebuild (recommended)

macOS ties the Accessibility permission and keychain access to the app's code signature. Ad-hoc signatures change on every build. To keep a stable signature:

1. Open **Keychain Access › Certificate Assistant › Create a Certificate…**
2. Name: `ProximityLock Dev`, Identity Type: *Self Signed Root*, Certificate Type: *Code Signing*.
3. Build with: `SIGN_IDENTITY="ProximityLock Dev" ./scripts/build-app.sh --install`

## Setup

1. **Allow Bluetooth** when macOS asks.
2. Unlock your iPhone and hold it next to the Mac. Open the menu, go to **iPhone: Choose…**, and pick your phone. It is usually the strongest signal at the top. Until your phone connects it may show up as "Unnamed Apple device"; after you select it, it gets its real name (for example "Alex's iPhone").
3. **Calibrate at 1 Meter…**: put the phone 1 m away and click Start. This sets the reference signal strength, which makes the distance estimates much more accurate for your phone and room.
4. Choose **Lock When Farther Than** (1, 1.5, 2, 3, 4 or 5 m) and a **Lock Delay**.
5. Optional: turn on **Unlock When I Return**:
   - Enter your login password. It is checked against your account and saved in your login keychain.
   - Grant **Accessibility** permission in System Settings › Privacy & Security › Accessibility, so the app can type into the lock screen.
6. Optional: turn on **Launch at Login**. This works only when the app is in /Applications.

## How it works

| Piece | What it does |
| --- | --- |
| `BluetoothMonitor` | Scans for BLE advertisements and keeps a GATT connection to the chosen phone, reading its RSSI every second. The connection keeps readings flowing even when the phone is locked in your pocket. If the phone goes out of range, a pending connection reconnects automatically when it comes back. |
| `DistanceEstimator` | Takes the **median** RSSI over a 6-second window to reject spikes, then converts it to meters using the log-distance path-loss model: `d = 10^((RSSI@1m − RSSI) / (10·n))`, with `n = 2.5` for indoors. |
| `ProximityPolicy` | Locks when the phone stays beyond the lock distance for the lock delay, or when no signal arrives for the signal-lost timeout. It counts the phone as back only inside **60 %** of the lock distance. That gap (hysteresis) stops the Mac flapping between locked and unlocked at the boundary. Actions fire only on transitions, so if you unlock by hand while the phone is away, the Mac isn't re-locked right away. |
| `ScreenController` | Locks with `SACLockScreenImmediate`, falling back to `pmset displaysleepnow`. It tracks lock state through `com.apple.screenIsLocked` / `screenIsUnlocked`. To unlock, it wakes the display and types the password with `CGEvent`, after checking again that the lock screen is really showing. |

Safety rules:

- It auto-unlocks **only if ProximityLock caused the lock**. A lock you start yourself (Ctrl-⌘-Q, hot corner, closing the lid) is never undone.
- One unlock attempt per return, so a wrong password is never retried in a loop.
- 10–15 second grace period after launch, after wake from sleep, and after changing the device. No decisions are made then, while Bluetooth reconnects.
- If Bluetooth itself is turned off, that is not treated as "phone gone".

## Tuning tips

- RSSI distance is an *estimate*, typically ±1 m indoors. Your body between the phone and the Mac can cost 5–10 dB. For a reliable lock when you walk away, use **2–3 m** with a **5–10 s delay**.
- If it locks while you're sitting at the desk, increase the distance or the delay, or recalibrate.
- If it takes too long to lock, shorten the delay or the **When Signal Is Lost** timeout.

## Troubleshooting

- **The phone doesn't appear or keeps changing identity.** iPhones rotate their Bluetooth address for privacy. The Mac can follow the rotation when the phone is signed in to the same Apple ID, or has been paired with the Mac in Bluetooth settings. Otherwise it can lose track of the phone after about 15 minutes.
- **The Mac doesn't unlock.** Check the ⚠︎ line in the menu: it shows a missing Accessibility permission or password. After a rebuild with ad-hoc signing, remove ProximityLock from the Accessibility list and add it again.
- **Keychain prompt on launch.** That happens after a rebuild changes the signature. Click *Always Allow*. The password is read at launch, while you are at the Mac, so the prompt never appears behind the lock screen.

## Security notes

Auto-unlock trades security for convenience. Anyone who has your iPhone and gets close to your Mac can unlock it. So can someone who relays its Bluetooth signal, which is a known attack on BLE proximity systems. Leave auto-unlock off if that matters to you. Auto-lock on its own is always safe.

## Development

```bash
swift test                    # unit tests for the distance + policy logic
swift build                   # debug build (run the .app from build-app.sh for Bluetooth permissions)
```

```
Sources/ProximityCore/    pure logic, unit-tested (DistanceEstimator, ProximityPolicy)
Sources/ProximityLock/    the app (AppKit menu, CoreBluetooth, lock/unlock, keychain)
Support/Info.plist        bundle metadata: LSUIElement (no Dock icon), Bluetooth usage string
scripts/build-app.sh      builds, bundles, signs, and optionally installs the .app
```
