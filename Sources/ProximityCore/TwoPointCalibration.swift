import Foundation

/// Fits the log-distance path-loss model to two measurements.
///
/// The model is `RSSI(d) = A − 10·n·log10(d)`, where `A` is the RSSI at 1 m and
/// `n` describes how quickly the signal fades in *your* room (≈2 in open space,
/// 2.5–3.5 with furniture and walls, higher with your body in the way).
/// Single-point calibration only measures `A` and has to guess `n`; a second
/// point at a known distance measures both, which matters most around the
/// lock distance, the range where the guess is most wrong.
public enum TwoPointCalibration {
    public struct Point: Equatable {
        public var distance: Double
        public var rssi: Double
        public init(distance: Double, rssi: Double) {
            self.distance = distance
            self.rssi = rssi
        }
    }

    public struct Result: Equatable {
        /// RSSI expected at 1 m (`A`).
        public var rssiAtOneMeter: Double
        /// Path-loss exponent (`n`), clamped to `exponentRange`.
        public var pathLossExponent: Double
        /// True when the measured exponent was outside `exponentRange` and clamped.
        public var wasClamped: Bool

        public init(rssiAtOneMeter: Double, pathLossExponent: Double, wasClamped: Bool = false) {
            self.rssiAtOneMeter = rssiAtOneMeter
            self.pathLossExponent = pathLossExponent
            self.wasClamped = wasClamped
        }
    }

    public enum Failure: Error, Equatable {
        /// Distances must be positive and the far point farther than the near one.
        case invalidDistances
        /// The far point wasn't clearly weaker (less than `minimumDifference` dB),
        /// e.g. the phone was blocked at the near point or reflected at the far one.
        case signalsTooSimilar(difference: Double)
    }

    /// Physically plausible exponents indoors; outside this the measurement was
    /// almost certainly disturbed, so the value is clamped rather than trusted.
    public static let exponentRange: ClosedRange<Double> = 1.6...4.5
    public static let minimumDifference: Double = 3

    public static func solve(near: Point, far: Point) -> Swift.Result<Result, Failure> {
        guard near.distance > 0, far.distance > near.distance else { return .failure(.invalidDistances) }
        let difference = near.rssi - far.rssi
        guard difference >= minimumDifference else { return .failure(.signalsTooSimilar(difference: difference)) }

        let measured = difference / (10 * log10(far.distance / near.distance))
        let n = min(max(measured, exponentRange.lowerBound), exponentRange.upperBound)
        // Anchor A on the near point (closer = more reliable): A = RSSI + 10·n·log10(d).
        let a = near.rssi + 10 * n * log10(near.distance)
        return .success(Result(rssiAtOneMeter: a, pathLossExponent: n, wasClamped: n != measured))
    }

    /// The RSSI the model predicts at `distance`, useful to show what a lock
    /// distance means in signal terms.
    public static func expectedRSSI(at distance: Double, rssiAtOneMeter: Double, pathLossExponent: Double) -> Double {
        rssiAtOneMeter - 10 * pathLossExponent * log10(max(distance, 0.01))
    }
}
