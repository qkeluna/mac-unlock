import XCTest
@testable import MacUnlockCore

final class ProximityTrackerTests: XCTestCase {
    func testDoesNotMarkNearbyUntilTwoStrongSignals() {
        var tracker = ProximityTracker(absenceTimeout: 30)
        let start = Date(timeIntervalSince1970: 0)
        tracker.start(at: start)

        XCTAssertEqual(tracker.observe(rssi: -65, at: start.addingTimeInterval(1)), .searching)
        XCTAssertEqual(tracker.observe(rssi: -65, at: start.addingTimeInterval(2)), .nearby)
    }

    func testWeakSignalDoesNotMarkNearby() {
        var tracker = ProximityTracker(absenceTimeout: 30)
        let start = Date(timeIntervalSince1970: 0)
        tracker.start(at: start)

        XCTAssertEqual(tracker.observe(rssi: -75, at: start.addingTimeInterval(1)), .searching)
        XCTAssertEqual(tracker.observe(rssi: -65, at: start.addingTimeInterval(2)), .searching)
    }

    func testNearbyBecomesAwayAfterSignalTimeout() {
        var tracker = ProximityTracker(absenceTimeout: 10)
        let start = Date(timeIntervalSince1970: 0)
        tracker.start(at: start)
        tracker.observe(rssi: -65, at: start)
        tracker.observe(rssi: -65, at: start.addingTimeInterval(1))

        XCTAssertEqual(tracker.update(at: start.addingTimeInterval(10)), .nearby)
        XCTAssertEqual(tracker.update(at: start.addingTimeInterval(11)), .away)
    }

    func testAwayReturnsToNearbyAfterTwoStrongSignals() {
        var tracker = ProximityTracker(absenceTimeout: 5)
        let start = Date(timeIntervalSince1970: 0)
        tracker.start(at: start)
        tracker.update(at: start.addingTimeInterval(5))

        XCTAssertEqual(tracker.state, .away)
        XCTAssertEqual(tracker.observe(rssi: -65, at: start.addingTimeInterval(6)), .away)
        XCTAssertEqual(tracker.observe(rssi: -65, at: start.addingTimeInterval(7)), .nearby)
    }
}
