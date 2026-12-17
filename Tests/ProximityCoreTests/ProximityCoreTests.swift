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

    // MARK: Stability near the limit

    /// near at 0, then far from 1 s on; returns a policy with a running lock timer.
    private func startedLeaving() -> ProximityPolicy {
        var p = ProximityPolicy()
        _ = p.update(distance: 1, signalAge: 0, now: at(0), config: config)
        return p
    }

    /// Locked by distance at 10 s.
    private func lockedAway() -> ProximityPolicy {
        var p = startedLeaving()
        _ = p.update(distance: 4, signalAge: 0, now: at(1), config: config)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(10), config: config), .lock)
        return p
    }

    func testShortDipDoesNotRestartLockDelay() {
        var p = startedLeaving()
        for t in [1.0, 2, 3] { XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(t), config: config), .none) }
        // Two noisy readings just inside the 3 m limit.
        for t in [4.0, 5] { XCTAssertEqual(p.update(distance: 2.8, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(6), config: config), .lock)
    }

    func testLongDipRestartsLockDelay() {
        var p = startedLeaving()
        for t in [1.0, 2] { _ = p.update(distance: 4, signalAge: 0, now: at(t), config: config) }
        for t in [3.0, 4, 5, 6, 7] { XCTAssertEqual(p.update(distance: 2.8, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.farSince, nil)
        for t in [8.0, 9, 10, 11, 12] { XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(13), config: config), .lock)
    }

    func testComingClearlyBackCancelsTheTimerAtOnce() {
        var p = startedLeaving()
        for t in [1.0, 2, 3, 4] { _ = p.update(distance: 4, signalAge: 0, now: at(t), config: config) }
        _ = p.update(distance: 1, signalAge: 0, now: at(5), config: config)
        XCTAssertEqual(p.farSince, nil)
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(6), config: config), .none)
    }

    func testStayingInsideTheBandCountsAsBack() {
        var p = lockedAway()
        // 2 m: outside the 1.5 m unlock distance, inside the 2.25 m midpoint.
        for t in [11.0, 12, 13, 14] { XCTAssertEqual(p.update(distance: 2, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.update(distance: 2, signalAge: 0, now: at(15), config: config), .unlock)
        XCTAssertEqual(p.zone, .near)
    }

    func testOuterBandNeverCountsAsBack() {
        var p = lockedAway()
        // 2.6 m: inside the lock distance but beyond the midpoint.
        for t in stride(from: 11.0, through: 40, by: 1) {
            XCTAssertEqual(p.update(distance: 2.6, signalAge: 0, now: at(t), config: config), .none)
        }
        XCTAssertEqual(p.zone, .away)
    }

    func testSustainedReturnMustBeUnbroken() {
        var p = lockedAway()
        for t in [11.0, 12, 13] { XCTAssertEqual(p.update(distance: 2, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.update(distance: 2.6, signalAge: 0, now: at(14), config: config), .none) // restarts
        for t in [15.0, 16, 17, 18] { XCTAssertEqual(p.update(distance: 2, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.update(distance: 2, signalAge: 0, now: at(19), config: config), .unlock)
    }

    func testLocksAgainAfterManualUnlockWithPhoneInTheBand() {
        var p = lockedAway()
        // You come back and unlock with Touch ID; the phone in your pocket reads 2.6 m.
        p.screenUnlocked()
        XCTAssertEqual(p.update(distance: 2.6, signalAge: 0, now: at(20), config: config), .none)
        XCTAssertEqual(p.zone, .near)
        // You leave again: it has to lock.
        for t in [21.0, 22, 23, 24, 25] { XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(t), config: config), .none) }
        XCTAssertEqual(p.update(distance: 4, signalAge: 0, now: at(26), config: config), .lock)
    }

    func testManualUnlockWithPhoneElsewhereDoesNotRelock() {
        var p = lockedAway()
        p.screenUnlocked()
        for t in stride(from: 20.0, through: 60, by: 1) {
            XCTAssertEqual(p.update(distance: 6, signalAge: 0, now: at(t), config: config), .none)
        }
        XCTAssertEqual(p.zone, .away)
    }

    func testUnlockDistanceIsClampedToLockDistance() {
        let c = ProximityConfig(lockDistance: 2, unlockDistance: 5, lockDelay: 0, signalLossTimeout: nil)
        XCTAssertEqual(c.unlockDistance, 2)
    }
}
