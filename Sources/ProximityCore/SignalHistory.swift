import Foundation

/// The last couple of minutes of signal readings, one point per device per
/// tick, for the live graph in the settings window. Bounded by age, so it
/// stays tiny (about 120 points per device).
public struct SignalHistory {
    public struct Point: Equatable {
        public let date: Date
        public let device: UUID
        /// Smoothed RSSI in dBm, nil while the device is silent.
        public let rssi: Double?
        /// Distance estimate in meters, nil while the device is silent.
        public let distance: Double?

        public init(date: Date, device: UUID, rssi: Double?, distance: Double?) {
            self.date = date
            self.device = device
            self.rssi = rssi
            self.distance = distance
        }
    }

    /// How far back points are kept.
    public let duration: TimeInterval
    public private(set) var points: [Point] = []

    public init(duration: TimeInterval = 120) {
        self.duration = duration
    }

    public mutating func record(_ point: Point) {
        points.append(point)
        prune(now: point.date)
    }

    public mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-duration)
        if let firstKept = points.firstIndex(where: { $0.date >= cutoff }) {
            if firstKept > 0 { points.removeFirst(firstKept) }
        } else {
            points.removeAll()
        }
    }

    public mutating func removeAll(device: UUID) {
        points.removeAll { $0.device == device }
    }

    public mutating func removeAll() {
        points.removeAll()
    }

    /// One device's readings, split into unbroken runs so a graph doesn't draw
    /// a line across a stretch with no signal. A run ends at a silent point
    /// (`value` returns nil) or a gap longer than `maxGap` seconds.
    public func segments(for device: UUID, maxGap: TimeInterval = 3,
                         value: (Point) -> Double?) -> [[(date: Date, value: Double)]] {
        var result: [[(date: Date, value: Double)]] = []
        var current: [(date: Date, value: Double)] = []
        for point in points where point.device == device {
            guard let v = value(point) else {
                if !current.isEmpty { result.append(current); current = [] }
                continue
            }
            if let last = current.last, point.date.timeIntervalSince(last.date) > maxGap {
                result.append(current)
                current = []
            }
            current.append((point.date, v))
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
