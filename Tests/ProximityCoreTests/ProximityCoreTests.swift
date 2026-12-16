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

    func testShortWindowReactsFaster() {
        let e = DistanceEstimator(window: 6)
        let t = Date()
        for i in 0..<5 { e.add(rssi: -85, at: t.addingTimeInterval(Double(i))) }
        e.add(rssi: -58, at: t.addingTimeInterval(5))
        e.add(rssi: -57, at: t.addingTimeInterval(5.5))
        let now = t.addingTimeInterval(5.6)
        XCTAssertEqual(e.smoothedRSSI(now: now), -85)
        // The last 1 s holds only the two "back at the desk" readings.
        XCTAssertEqual(e.smoothedRSSI(now: now, within: 1), -57.5)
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

    func testRecentDistanceUnlocksBeforeLongWindowCatchesUp() {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        _ = p.update(distance: 4, signalAge: 0, now: at(1), config: config)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(10), config: config), .lock)
        // Long window still says 4 m, short window already sees you at the desk.
        XCTAssertEqual(p.update(distance: 4, recentDistance: 1, signalAge: 0, now: at(11), config: config), .unlock)
        XCTAssertEqual(p.farSince, nil)
    }

    func testNoLockWhileMacIsInUse() {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        for t in stride(from: 1.0, through: 20, by: 1) {
            XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(t), config: config, suppressLock: true), .none)
        }
        XCTAssertEqual(p.zone, .near)
        // Once you stop using it, the full lock delay starts over.
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(21), config: config), .none)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(26), config: config), .lock)
    }

    func testNoLockWhileShortWindowSaysNear() {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        for t in stride(from: 1.0, through: 10, by: 1) {
            XCTAssertNotEqual(p.update(distance: 4, recentDistance: 2, signalAge: 0, now: at(t), config: config), .lock)
        }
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
