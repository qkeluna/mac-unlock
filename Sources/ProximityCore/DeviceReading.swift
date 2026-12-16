import Foundation

/// What one tracked device (iPhone, Apple Watch...) says about how near you are.
public struct DeviceReading: Equatable {
    /// Long-window distance estimate in meters; nil when there are no recent samples.
    public var distance: Double?
    /// Short-window distance estimate in meters; nil when there are no samples in it.
    public var recentDistance: Double?
    /// Seconds since this device was last heard.
    public var signalAge: TimeInterval

    public init(distance: Double?, recentDistance: Double?, signalAge: TimeInterval) {
        self.distance = distance
        self.recentDistance = recentDistance
        self.signalAge = signalAge
    }

    /// Merges several devices into one reading for `ProximityPolicy`.
    ///
    /// You are as near as your nearest device: each value is the minimum over
    /// the devices that have one. So you count as nearby while *any* device is
    /// near, the Mac locks only once *all* of them are away (or silent), and a
    /// signal-loss lock needs every device to have gone quiet.
    ///
    /// Returns nil for an empty list.
    public static func nearest(of readings: [DeviceReading]) -> DeviceReading? {
        guard !readings.isEmpty else { return nil }
        return DeviceReading(
            distance: readings.compactMap(\.distance).min(),
            recentDistance: readings.compactMap(\.recentDistance).min(),
            signalAge: readings.map(\.signalAge).min()!
        )
    }
}
