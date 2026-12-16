import Foundation

/// Smooths noisy RSSI readings and converts them to an approximate distance.
///
/// Bluetooth RSSI is very noisy (body blocking, reflections, phone orientation),
/// so we take the median of the samples received in a short sliding window,
/// which rejects single-sample spikes far better than a plain average.
public final class DistanceEstimator {
    public struct Sample {
        public let rssi: Int
        public let time: Date
    }

    /// How long samples are kept for smoothing.
    public var window: TimeInterval

    public private(set) var samples: [Sample] = []

    public init(window: TimeInterval = 6) {
        self.window = window
    }

    public func add(rssi: Int, at time: Date = Date()) {
        // 127 means "RSSI unavailable" in CoreBluetooth; anything >= 0 is bogus.
        guard rssi < 0, rssi > -127 else { return }
        samples.append(Sample(rssi: rssi, time: time))
        prune(now: time)
    }

    public func reset() {
        samples.removeAll()
    }

    /// Median RSSI of the samples in the window (or the last `within` seconds
    /// of it), or nil if there are none.
    public func smoothedRSSI(now: Date = Date(), within: TimeInterval? = nil) -> Double? {
        prune(now: now)
        let cutoff = now.addingTimeInterval(-(within ?? window))
        return Self.median(samples.filter { $0.time >= cutoff }.map { Double($0.rssi) })
    }

    /// Estimated distance in meters, or nil if there is no recent signal.
    public func distance(now: Date = Date(), within: TimeInterval? = nil,
                         rssiAtOneMeter: Double, pathLossExponent: Double) -> Double? {
        guard let rssi = smoothedRSSI(now: now, within: within) else { return nil }
        return Self.distance(rssi: rssi, rssiAtOneMeter: rssiAtOneMeter, pathLossExponent: pathLossExponent)
    }

    /// Log-distance path loss model: d = 10 ^ ((RSSI@1m - RSSI) / (10 * n)).
    ///
    /// `n` is ~2 in free space and ~2.5–3.5 indoors.
    public static func distance(rssi: Double, rssiAtOneMeter: Double, pathLossExponent: Double) -> Double {
        let n = max(pathLossExponent, 0.1)
        return pow(10, (rssiAtOneMeter - rssi) / (10 * n))
    }

    public static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-window)
        samples.removeAll { $0.time < cutoff }
    }
}
