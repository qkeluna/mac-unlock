# Mac Unlock

A personal-use macOS menu bar utility that locks your Mac after a configured Bluetooth LE beacon goes out of range. When the beacon returns, the app reports that the phone is nearby; macOS still requires its normal authentication to unlock the session.

## Important limitations

- The app scans for a Bluetooth LE service UUID, not an iPhone hardware identity. iPhones do not continuously advertise a stable, app-independent identifier. Install a compatible beacon app on the iPhone, configure it to advertise a 128-bit service UUID, and keep it advertising. Background advertising may be limited by iOS.
- Bluetooth RSSI is only a rough proximity estimate and varies with walls, pockets, interference, and orientation. The default near threshold is -70 dBm and the app considers the phone away after 20 seconds without a qualifying signal. These values do not guarantee a precise 5–10 meter boundary.
- Third-party macOS apps cannot safely bypass the login window to unlock a session. Returning within range is detected, but you must unlock using macOS authentication (or use Apple's supported Auto Unlock feature).
- The app calls macOS's `CGSession -suspend` command to lock the current session. It does not collect or store Bluetooth data beyond the service UUID preference.

## Build and run

Requires macOS 13 or later and Xcode command line tools.

```sh
make app
open build/MacUnlock.app
```

Allow Bluetooth access when prompted. Select **Set Bluetooth Service UUID…** in the menu bar menu and enter the UUID advertised by the iPhone beacon app, then select **Start Monitoring**. The first run may require the Mac's normal user confirmation to lock a session.

Run the proximity state tests with:

```sh
make test
```
