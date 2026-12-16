import XCTest
@testable import ProximityCore

final class DistanceEstimatorTests: XCTestCase {
    func testDistanceAtCalibrationPointIsOneMeter() {
        XCTAssertEqual(DistanceEstimator.distance(rssi: -59, rssiAtOneMeter: -59, pathLossExponent: 2.5), 1, accuracy: 0.0001)
    }

    func testWeakerSignalMeansFarther() {
        let near = DistanceEstimator.distance(rssi: -60, rssiAtOneMeter: -59, pathLossExponent: 2.5)
        let far = DistanceEstimator.distance(rssi: -80, rssiAtOneMeter: -59, pathLossExponent: 2.5)
        XCTAssertGreaterThan(far, near)
        // 25 dB weaker with n = 2.5 -> 10x the distance.
        XCTAssertEqual(DistanceEstimator.distance(rssi: -84, rssiAtOneMeter: -59, pathLossExponent: 2.5), 10, accuracy: 0.0001)
    }

    func testMedianRejectsSpikes() {
        let e = DistanceEstimator(window: 10)
        let t = Date()
        for (i, r) in [-60, -61, -95, -59, -60].enumerated() {
            e.add(rssi: r, at: t.addingTimeInterval(Double(i)))
        }
        XCTAssertEqual(e.smoothedRSSI(now: t.addingTimeInterval(4)), -60)
    }

    func testOldSamplesExpire() {
        let e = DistanceEstimator(window: 5)
        let t = Date()
        e.add(rssi: -60, at: t)
        XCTAssertNotNil(e.smoothedRSSI(now: t.addingTimeInterval(4)))
        XCTAssertNil(e.smoothedRSSI(now: t.addingTimeInterval(6)))
    }

    func testIgnoresInvalidRSSI() {
        let e = DistanceEstimator()
        e.add(rssi: 127)
        e.add(rssi: 0)
        XCTAssertNil(e.smoothedRSSI())
    }
}

final class ProximityPolicyTests: XCTestCase {
    let config = ProximityConfig(lockDistance: 3, unlockDistance: 1.5, lockDelay: 5, signalLossTimeout: 30)
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testLocksOnlyAfterDelay() {
        var p = ProximityPolicy()
        XCTAssertEqual(p.update(distance: 1, signalAge: 0, now: at(0), config: config), .none)
        XCTAssertEqual(p.zone, .near)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(1), config: config), .none)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(4), config: config), .none)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(6), config: config), .lock)
        XCTAssertEqual(p.zone, .away)
        // Doesn't lock again while still away.
        XCTAssertEqual(p.update(distance: 5, signalAge: 0, now: at(20), config: config), .none)
    }

    func testBriefExcursionDoesNotLock() {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        _ = p.update(distance: 4, signalAge: 0, now: at(1), config: config)
        _ = p.update(distance: 2, signalAge: 0, now: at(3), config: config) // back within range: timer resets
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(7), config: config), .none)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(11), config: config), .none)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(12), config: config), .lock)
    }

    func testUnlocksOnlyInsideHysteresis() {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        _ = p.update(distance: 4, signalAge: 0, now: at(1), config: config)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(10), config: config), .lock)
        // 2 m is inside the lock distance but outside the unlock distance: hold.
        XCTAssertEqual(p.update(distance: 2, signalAge: 0, now: at(11), config: config), .none)
        XCTAssertEqual(p.zone, .away)
        XCTAssertEqual(p.update(distance: 1.2, signalAge: 0, now: at(12), config: config), .unlock)
        XCTAssertEqual(p.zone, .near)
    }

    func testSignalLossLocksWithoutExtraDelay() {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        XCTAssertEqual(p.update(distance: nil, signalAge: 29, now: at(29), config: config), .none)
        XCTAssertEqual(p.update(distance: nil, signalAge: 30, now: at(30), config: config), .lock)
    }

    func testSignalLossDisabled() {
        var p = ProximityPolicy()
        var c = config
        c.signalLossTimeout = nil
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: c)
        XCTAssertEqual(p.update(distance: nil, signalAge: 3600, now: at(3600), config: c), .none)
    }

    func testFirstNearReadingDoesNotUnlock() {
        var p = ProximityPolicy()
        XCTAssertEqual(p.update(distance: 0.5, signalAge: 0, now: at(0), config: config), .none)
    }

    func testUnlockDistanceIsClampedToLockDistance() {
        let c = ProximityConfig(lockDistance: 2, unlockDistance: 5, lockDelay: 0, signalLossTimeout: nil)
        XCTAssertEqual(c.unlockDistance, 2)
    }
}
