import XCTest
@testable import ProximityCore

final class TwoPointCalibrationTests: XCTestCase {
    typealias P = TwoPointCalibration.Point

    func testRecoversModelParameters() throws {
        // Generate points from A = -60, n = 3.
        let a = -60.0, n = 3.0
        let near = P(distance: 1, rssi: TwoPointCalibration.expectedRSSI(at: 1, rssiAtOneMeter: a, pathLossExponent: n))
        let far = P(distance: 3, rssi: TwoPointCalibration.expectedRSSI(at: 3, rssiAtOneMeter: a, pathLossExponent: n))
        let r = try TwoPointCalibration.solve(near: near, far: far).get()
        XCTAssertEqual(r.rssiAtOneMeter, a, accuracy: 1e-9)
        XCTAssertEqual(r.pathLossExponent, n, accuracy: 1e-9)
        XCTAssertFalse(r.wasClamped)
    }

    func testNearPointNeedNotBeOneMeter() throws {
        let a = -58.0, n = 2.2
        let near = P(distance: 0.5, rssi: TwoPointCalibration.expectedRSSI(at: 0.5, rssiAtOneMeter: a, pathLossExponent: n))
        let far = P(distance: 4, rssi: TwoPointCalibration.expectedRSSI(at: 4, rssiAtOneMeter: a, pathLossExponent: n))
        let r = try TwoPointCalibration.solve(near: near, far: far).get()
        XCTAssertEqual(r.rssiAtOneMeter, a, accuracy: 1e-9)
        XCTAssertEqual(r.pathLossExponent, n, accuracy: 1e-9)
    }

    func testRoundTripsThroughDistanceEstimator() throws {
        let r = try TwoPointCalibration.solve(near: P(distance: 1, rssi: -59), far: P(distance: 3, rssi: -72)).get()
        let d = DistanceEstimator.distance(rssi: -72, rssiAtOneMeter: r.rssiAtOneMeter, pathLossExponent: r.pathLossExponent)
        XCTAssertEqual(d, 3, accuracy: 1e-9)
    }

    func testImplausibleExponentIsClamped() throws {
        // 30 dB drop over 1 -> 2 m would mean n ≈ 10: a disturbed measurement.
        let r = try TwoPointCalibration.solve(near: P(distance: 1, rssi: -55), far: P(distance: 2, rssi: -85)).get()
        XCTAssertEqual(r.pathLossExponent, TwoPointCalibration.exponentRange.upperBound)
        XCTAssertTrue(r.wasClamped)
        XCTAssertEqual(r.rssiAtOneMeter, -55, accuracy: 1e-9) // anchored on the near point
    }

    func testRejectsFarPointThatIsNotWeaker() {
        let result = TwoPointCalibration.solve(near: P(distance: 1, rssi: -65), far: P(distance: 3, rssi: -63))
        XCTAssertEqual(result, .failure(.signalsTooSimilar(difference: -2)))
    }

    func testRejectsInvalidDistances() {
        XCTAssertEqual(TwoPointCalibration.solve(near: P(distance: 3, rssi: -60), far: P(distance: 1, rssi: -70)),
                       .failure(.invalidDistances))
        XCTAssertEqual(TwoPointCalibration.solve(near: P(distance: 0, rssi: -60), far: P(distance: 1, rssi: -70)),
                       .failure(.invalidDistances))
    }
}
