import XCTest
@testable import ProximityCore

final class AutoUnlockGateTests: XCTestCase {
    let config = AutoUnlockGate.Config(requiredAwaySeconds: 5, maxAttempts: 2, retryInterval: 6,
                                       unlockWindow: 30 * 60, ownLockWindow: 5)
    let t0 = Date(timeIntervalSince1970: 2_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    /// Proximity lock at t0, screen locks at t0+1, phone away for `away` seconds.
    func lockedGate(away: Int = 5) -> AutoUnlockGate {
        var g = AutoUnlockGate()
        g.proximityLockRequested(at: at(0))
        XCTAssertTrue(g.screenLocked(at: at(1), config: config))
        for _ in 0..<away { g.phoneAwayTick() }
        return g
    }

    func testUnlocksAfterRealAbsence() {
        var g = lockedGate()
        XCTAssertEqual(g.decide(now: at(60), config: config), .attempt)
        XCTAssertEqual(g.attempts, 1)
    }

    func testManualLockIsNeverUnlocked() {
        var g = AutoUnlockGate()
        XCTAssertFalse(g.screenLocked(at: at(0), config: config))
        for _ in 0..<60 { g.phoneAwayTick() }
        XCTAssertEqual(g.decide(now: at(60), config: config), .notOurLock)
    }

    func testStaleLockRequestDoesNotAdoptLaterLock() {
        var g = AutoUnlockGate()
        g.proximityLockRequested(at: at(0))
        // The proximity lock never happened; the screensaver locks 10 min later.
        XCTAssertFalse(g.screenLocked(at: at(600), config: config))
        XCTAssertEqual(g.decide(now: at(700), config: config), .notOurLock)
    }

    func testBriefDipIsNotEnoughAbsence() {
        var g = lockedGate(away: 2)
        XCTAssertEqual(g.decide(now: at(10), config: config), .notAwayLongEnough)
    }

    func testAwayTicksDoNotCountForOtherLocks() {
        var g = AutoUnlockGate()
        g.screenLocked(at: at(0), config: config)
        g.phoneAwayTick()
        XCTAssertEqual(g.awaySeconds, 0)
    }

    func testUnlockWindowExpires() {
        var g = lockedGate()
        XCTAssertEqual(g.decide(now: at(1 + 30 * 60 + 1), config: config), .windowExpired)
        XCTAssertEqual(g.attempts, 0)
    }

    func testNoWindowMeansNoLimit() {
        var g = lockedGate()
        var c = config
        c.unlockWindow = nil
        XCTAssertEqual(g.decide(now: at(24 * 3600), config: c), .attempt)
    }

    func testRetryIsSpacedAndCapped() {
        var g = lockedGate()
        XCTAssertEqual(g.decide(now: at(60), config: config), .attempt)
        XCTAssertEqual(g.decide(now: at(63), config: config), .waitBeforeRetry)
        XCTAssertEqual(g.decide(now: at(66), config: config), .attempt)
        XCTAssertEqual(g.decide(now: at(80), config: config), .closed)
    }

    func testCloseStopsAttemptsUntilNextLock() {
        var g = lockedGate()
        g.close()
        XCTAssertEqual(g.decide(now: at(60), config: config), .closed)
        g.screenUnlocked()
        g.proximityLockRequested(at: at(100))
        g.screenLocked(at: at(101), config: config)
        for _ in 0..<5 { g.phoneAwayTick() }
        XCTAssertEqual(g.decide(now: at(120), config: config), .attempt)
    }

    func testUnlockResetsEverything() {
        var g = lockedGate()
        _ = g.decide(now: at(60), config: config)
        g.screenUnlocked()
        XCTAssertEqual(g, AutoUnlockGate())
    }
}
