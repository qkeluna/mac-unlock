import AppKit
import Charts
import ProximityCore
import ServiceManagement
import SwiftUI

/// Things the window asks the app delegate to do, because they use its alerts
/// and wizards (password prompt, calibration, permission dialogs).
struct SettingsActions {
    var toggleAutoUnlock: () -> Void
    var setPassword: () -> Void
    var testUnlock: () -> Void
    var calibrate: (UUID) -> Void
    var toggleLaunchAtLogin: () -> Void
    var toggleNotifications: () -> Void
    var openAccessibility: () -> Void
}

// MARK: - Model

/// Bridges `Settings` and `ProximityEngine` to SwiftUI. Refreshed by the app
/// delegate on every engine update (once a second) while the window is open.
final class SettingsModel: ObservableObject {
    enum GraphMode: String, CaseIterable, Identifiable {
        case distance = "Distance"
        case signal = "Signal"
        var id: String { rawValue }
    }

    struct GraphPoint: Identifiable {
        let id: String
        /// Seconds before now (negative).
        let seconds: Double
        let value: Double
        /// One unbroken run of one device: lines aren't drawn across silences.
        let run: String
        let device: String
    }

    struct Threshold: Identifiable {
        let id: String
        let value: Double
        let label: String
        let color: Color
    }

    struct Choice: Hashable {
        let title: String
        let value: Double
    }

    static let graphSpan: Double = 60
    /// Device line colors, in the order devices were chosen. Red and green are
    /// kept for the lock and "back" lines.
    static let palette: [Color] = [.blue, .orange, .purple]

    static let delays = [Choice(title: "Immediately", value: 0), Choice(title: "3 seconds", value: 3),
                         Choice(title: "5 seconds", value: 5), Choice(title: "10 seconds", value: 10),
                         Choice(title: "30 seconds", value: 30)]
    static let signalLoss = [Choice(title: "Lock after 15 seconds", value: 15), Choice(title: "Lock after 30 seconds", value: 30),
                             Choice(title: "Lock after 1 minute", value: 60), Choice(title: "Don't lock", value: 0)]
    static let inUse = Settings.inUseChoices.map { Choice(title: $0.title, value: $0.seconds) }
    static let unlockWindows = [Choice(title: "5 minutes of locking", value: 5), Choice(title: "15 minutes of locking", value: 15),
                                Choice(title: "30 minutes of locking", value: 30), Choice(title: "1 hour of locking", value: 60),
                                Choice(title: "No limit", value: 0)]

    let settings: Settings
    let engine: ProximityEngine
    let actions: SettingsActions

    @Published private(set) var headline = ""
    @Published private(set) var warning: String?
    @Published private(set) var status: ProximityEngine.Status
    @Published private(set) var points: [GraphPoint] = []
    @Published private(set) var thresholds: [Threshold] = []
    @Published var graphMode: GraphMode = .distance {
        didSet { rebuildGraph() }
    }

    init(settings: Settings, engine: ProximityEngine, actions: SettingsActions) {
        self.settings = settings
        self.engine = engine
        self.actions = actions
        self.status = engine.status
    }

    func refresh(headline: String, warning: String?) {
        self.headline = headline
        self.warning = warning
        status = engine.status
        rebuildGraph()
    }

    var deviceNames: [String] { status.devices.map(\.name) }

    var yDomain: ClosedRange<Double> {
        switch graphMode {
        case .distance: return 0...max(6, (settings.lockDistance + 1.5).rounded(.up))
        case .signal: return -100 ... -30
        }
    }

    var yLabel: String { graphMode == .distance ? "meters" : "dBm" }

    private func rebuildGraph() {
        let now = Date()
        let mode = graphMode
        let domain = yDomain
        var result: [GraphPoint] = []
        for device in status.devices {
            let runs = engine.history.segments(for: device.id) { mode == .distance ? $0.distance : $0.rssi }
            for (r, run) in runs.enumerated() {
                for (i, sample) in run.enumerated() {
                    let seconds = sample.date.timeIntervalSince(now)
                    guard seconds >= -Self.graphSpan - 2 else { continue }
                    // Clamp, so a far reading (say 20 m) sits on the top edge instead of off the chart.
                    result.append(GraphPoint(
                        id: "\(device.id)-\(r)-\(i)",
                        seconds: max(-Self.graphSpan, min(0, seconds)),
                        value: min(max(sample.value, domain.lowerBound), domain.upperBound),
                        run: "\(device.id)-\(r)",
                        device: device.name))
                }
            }
        }
        points = result

        let lock = settings.lockDistance
        let back = settings.unlockDistance
        switch mode {
        case .distance:
            thresholds = [
                Threshold(id: "lock", value: lock, label: "Lock beyond \(Self.format(meters: lock))", color: .red),
                Threshold(id: "back", value: back, label: "Back within \(Self.format(meters: back))", color: .green),
            ]
        case .signal:
            // Signal thresholds depend on each device's calibration, so they're
            // only drawn when there is exactly one device.
            if status.devices.count == 1, let id = status.devices.first?.id {
                let model = settings.calibration(for: id)
                let lockRSSI = TwoPointCalibration.expectedRSSI(at: lock, rssiAtOneMeter: model.rssiAtOneMeter,
                                                                pathLossExponent: model.pathLossExponent)
                let backRSSI = TwoPointCalibration.expectedRSSI(at: back, rssiAtOneMeter: model.rssiAtOneMeter,
                                                                pathLossExponent: model.pathLossExponent)
                thresholds = [
                    Threshold(id: "lock", value: lockRSSI, label: String(format: "Lock below %.0f dBm", lockRSSI), color: .red),
                    Threshold(id: "back", value: backRSSI, label: String(format: "Back above %.0f dBm", backRSSI), color: .green),
                ]
            } else {
                thresholds = []
            }
        }
    }

    // MARK: Bindings

    /// Writes go straight to `Settings`; the engine picks them up and the
    /// resulting update refreshes the window (and the menu).
    func binding<T>(_ keyPath: ReferenceWritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(
            get: { self.settings[keyPath: keyPath] },
            set: { self.settings[keyPath: keyPath] = $0; self.engine.settingsChanged() })
    }

    /// For optional settings where 0 means "off".
    func optionalBinding(_ keyPath: ReferenceWritableKeyPath<Settings, Double?>) -> Binding<Double> {
        Binding(
            get: { self.settings[keyPath: keyPath] ?? 0 },
            set: { self.settings[keyPath: keyPath] = $0 > 0 ? $0 : nil; self.engine.settingsChanged() })
    }

    /// Runs an action after SwiftUI finishes the current update, because most
    /// of them open a modal alert.
    func perform(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

    static func format(meters: Double) -> String {
        meters != meters.rounded() ? String(format: "%.1f m", meters) : String(format: "%.0f m", meters)
    }

    func deviceDetail(_ device: ProximityEngine.DeviceStatus) -> String {
        var parts: [String] = []
        parts.append(device.distance.map { "~" + Self.format(meters: $0) } ?? "no signal")
        if let rssi = device.rssi { parts.append("\(Int(rssi.rounded())) dBm") }
        parts.append(device.isConnected ? "connected" : (device.rssi != nil ? "advertising" : "searching…"))
        parts.append(settings.isCalibrated(device.id) ? "calibrated" : "not calibrated")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Views

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(model.headline).font(.headline)
                        Spacer()
                        Picker("Show", selection: $model.graphMode) {
                            ForEach(SettingsModel.GraphMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 170)
                    }
                    SignalGraph(model: model)
                        .frame(height: 190)
                    Text(model.graphMode == .distance
                         ? "Each line is one device, smoothed over 2.5 s. The Mac locks when every device stays beyond the red line for the lock delay, and counts you back inside the green one."
                         : "Raw signal strength. Higher is closer; a body or wall in between can cost 5–10 dB.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }

            Section("Devices") {
                if model.status.devices.isEmpty {
                    Text("Choose your iPhone in the menu bar, under Device.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(model.status.devices.enumerated()), id: \.element.id) { index, device in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(SettingsModel.palette[index % SettingsModel.palette.count])
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            Text(model.deviceDetail(device))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Button("Calibrate…") { model.perform { model.actions.calibrate(device.id) } }
                            .disabled(model.engine.isCalibrating)
                        Button("Remove") { model.perform { model.engine.removeDevice(device.id) } }
                    }
                }
                if !model.status.devices.isEmpty, model.status.devices.count < Settings.maxDevices {
                    Text("Add another device you carry, like an Apple Watch, in the menu bar under Devices.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Locking") {
                Toggle("Proximity Lock enabled", isOn: model.binding(\.enabled))
                LabeledContent("Lock when farther than") {
                    HStack {
                        Slider(value: model.binding(\.lockDistance), in: 1...5, step: 0.5)
                            .frame(width: 180)
                        Text(SettingsModel.format(meters: model.settings.lockDistance))
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                Picker("Lock delay", selection: model.binding(\.lockDelay)) {
                    ForEach(SettingsModel.delays, id: \.self) { Text($0.title).tag($0.value) }
                }
                Picker("When the signal is lost", selection: model.optionalBinding(\.signalLossTimeout)) {
                    ForEach(SettingsModel.signalLoss, id: \.self) { Text($0.title).tag($0.value) }
                }
                Picker(selection: model.optionalBinding(\.inUseHold)) {
                    ForEach(SettingsModel.inUse, id: \.self) { Text($0.title).tag($0.value) }
                } label: {
                    Text("Don't lock while I'm using the Mac")
                    Text("Longer covers reading or watching without touching anything, but locks later after you walk away.")
                }
                Toggle("Don't lock during video or calls", isOn: model.binding(\.dontLockWhileScreenKeptAwake))
                Toggle(isOn: Binding(
                    get: { model.settings.notifyOnLock },
                    set: { _ in model.perform { model.actions.toggleNotifications() } })) {
                    Text("Notify when it locks")
                    Text("A silent notification says why the Mac locked, and tells you if it couldn't unlock.")
                }
            }

            Section("Unlocking") {
                Toggle("Unlock when I return", isOn: Binding(
                    get: { model.settings.autoUnlock },
                    set: { _ in model.perform { model.actions.toggleAutoUnlock() } }))
                if let warning = model.warning {
                    HStack {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        if model.settings.autoUnlock, !ScreenController.canPostKeyboardEvents {
                            Button("Open Settings…") { model.perform { model.actions.openAccessibility() } }
                        }
                    }
                }
                Picker("Auto-unlock only within", selection: model.optionalBinding(\.unlockWindowMinutes)) {
                    ForEach(SettingsModel.unlockWindows, id: \.self) { Text($0.title).tag($0.value) }
                }
                .disabled(!model.settings.autoUnlock)
                HStack {
                    Button(model.engine.unlockPassword != nil ? "Change Login Password…" : "Set Login Password…") {
                        model.perform { model.actions.setPassword() }
                    }
                    Button("Test Unlock") { model.perform { model.actions.testUnlock() } }
                        .disabled(!model.settings.autoUnlock)
                        .help("Locks the Mac for 6 seconds, then unlocks it")
                    Spacer()
                }
                if let report = model.engine.lastUnlock {
                    Text("Last unlock \(report.date.formatted(date: .omitted, time: .shortened)): \(report.outcome.description)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("General") {
                Toggle("Launch at login", isOn: Binding(
                    get: { SMAppService.mainApp.status == .enabled },
                    set: { _ in model.perform { model.actions.toggleLaunchAtLogin() } }))
            }

            Section("Recent activity") {
                if model.engine.activity.isEmpty {
                    Text("Nothing yet").foregroundStyle(.secondary)
                }
                ForEach(Array(model.engine.activity.enumerated()), id: \.offset) { _, entry in
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.date.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(entry.text)
                    }
                    .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 760)
    }
}

/// Live graph of the last minute, one line per device, with the lock and
/// "back" thresholds.
struct SignalGraph: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Chart {
            ForEach(model.points) { point in
                LineMark(
                    x: .value("Seconds", point.seconds),
                    y: .value(model.yLabel, point.value),
                    series: .value("Run", point.run))
                    .foregroundStyle(by: .value("Device", point.device))
                    .interpolationMethod(.monotone)
            }
            ForEach(model.thresholds) { threshold in
                RuleMark(y: .value("Threshold", threshold.value))
                    .foregroundStyle(threshold.color.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .top, alignment: .leading) {
                        Text(threshold.label)
                            .font(.caption2)
                            .foregroundStyle(threshold.color)
                    }
            }
        }
        .chartForegroundStyleScale(domain: model.deviceNames,
                                   range: Array(SettingsModel.palette.prefix(max(1, model.deviceNames.count))))
        .chartXScale(domain: -SettingsModel.graphSpan...0)
        .chartYScale(domain: model.yDomain)
        .chartXAxis {
            AxisMarks(values: [-60.0, -45, -30, -15, 0]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let seconds = value.as(Double.self) {
                        Text(seconds == 0 ? "now" : "\(Int(seconds)) s")
                    }
                }
            }
        }
        .chartYAxisLabel(model.yLabel)
        .chartLegend(model.deviceNames.count > 1 ? .visible : .hidden)
        .overlay {
            if model.points.isEmpty {
                Text(model.status.hasDevice ? "Waiting for a signal…" : "No device chosen")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Window

/// Owns the settings window. The SwiftUI view tree is created when the window
/// opens and released when it closes, so it costs nothing the rest of the time.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private var window: NSWindow?

    init(model: SettingsModel) {
        self.model = model
    }

    var isVisible: Bool { window?.isVisible == true }

    func show(headline: String, warning: String?) {
        model.refresh(headline: headline, warning: warning)
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "ProximityLock Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        // Tick every second so the graph moves even when monitoring is paused.
        model.engine.isGraphVisible = true
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.engine.isGraphVisible = false
        // Let AppKit finish closing before dropping the last reference.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window?.isVisible != true else { return }
            self.window?.delegate = nil
            self.window = nil
        }
    }
}
