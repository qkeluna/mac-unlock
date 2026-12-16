import AppKit
import ProximityCore

/// The two-point calibration wizard (alerts and measuring steps).
extension AppDelegate {
    // MARK: - Calibration wizard

    /// Two steps: 1 m, then a second, farther distance. Locking is paused for
    /// the whole wizard so carrying the device away doesn't lock the Mac.
    /// Each device is calibrated on its own.
    @objc func calibrate() {
        startCalibration(of: nil)
    }

    /// `device`: calibrate this one without asking (from the settings window).
    func startCalibration(of device: UUID?) {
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

    func calibrateSecondPoint(nearRSSI: Double) {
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

    func reviewCalibration(near: Double, far: Double, farDistance: Double) {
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

    func confirmCalibration(_ result: TwoPointCalibration.Result, twoPoint: Bool) {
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

    var calibratingName: String {
        engine.calibratingDevice.map { engine.name(for: $0) } ?? "the device"
    }

    /// Fade factor the device being calibrated uses now, kept by a 1-point calibration.
    var currentExponent: Double {
        engine.calibratingDevice.map { settings.calibration(for: $0).pathLossExponent } ?? settings.pathLossExponent
    }

    func finishCalibration(_ result: TwoPointCalibration.Result?) {
        engine.endCalibration(saving: result)
        refresh()
    }

    /// Measures for 8 s and returns the median RSSI, or nil after telling the
    /// user why there wasn't enough signal.
    func measureStep(_ completion: @escaping (Double?) -> Void) {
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
}
