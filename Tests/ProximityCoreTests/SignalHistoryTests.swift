import XCTest
@testable import ProximityCore

final class SignalHistoryTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let phone = UUID()
    let watch = UUID()

    private func point(_ offset: TimeInterval, _ device: UUID, _ distance: Double?) -> SignalHistory.Point {
        SignalHistory.Point(date: t0.addingTimeInterval(offset), device: device,
                            rssi: distance.map { -59 - $0 }, distance: distance)
    }

    func testDropsPointsOlderThanDuration() {
        var history = SignalHistory(duration: 10)
        for i in 0..<30 { history.record(point(TimeInterval(i), phone, 1)) }
        XCTAssertEqual(history.points.count, 11) // 19...29
        XCTAssertEqual(history.points.first?.date, t0.addingTimeInterval(19))
    }

    func testPruneCanEmptyTheHistory() {
        var history = SignalHistory(duration: 10)
        history.record(point(0, phone, 1))
        history.prune(now: t0.addingTimeInterval(60))
        XCTAssertTrue(history.points.isEmpty)
    }

    func testSegmentsSplitAtSilenceAndGaps() {
        var history = SignalHistory()
        for (offset, distance) in [(0.0, 1.0), (1, 1.2), (2, nil), (3, 2.0), (4, 2.1), (10, 3.0)] as [(Double, Double?)] {
            history.record(point(offset, phone, distance))
        }
        let runs = history.segments(for: phone) { $0.distance }
        XCTAssertEqual(runs.map { $0.map { $0.value } }, [[1.0, 1.2], [2.0, 2.1], [3.0]])
    }

    func testSegmentsArePerDevice() {
        var history = SignalHistory()
        history.record(point(0, phone, 1))
        history.record(point(0, watch, 2))
        history.record(point(1, phone, 1.5))
        history.record(point(1, watch, 2.5))
        XCTAssertEqual(history.segments(for: phone) { $0.distance }.map { $0.map { $0.value } }, [[1, 1.5]])
        XCTAssertEqual(history.segments(for: watch) { $0.distance }.map { $0.map { $0.value } }, [[2, 2.5]])
        history.removeAll(device: phone)
        XCTAssertTrue(history.segments(for: phone) { $0.distance }.isEmpty)
        XCTAssertEqual(history.points.count, 2)
    }
}
