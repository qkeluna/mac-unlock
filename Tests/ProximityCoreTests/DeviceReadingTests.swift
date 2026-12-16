import XCTest
@testable import ProximityCore

final class DeviceReadingTests: XCTestCase {
    let config = ProximityConfig(lockDistance: 3, unlockDistance: 1.5, lockDelay: 0, signalLossTimeout: 30)
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testEmptyListHasNoReading() {
        XCTAssertNil(DeviceReading.nearest(of: []))
    }

    func testSingleDeviceIsUnchanged() {
        let r = DeviceReading(distance: 2, recentDistance: 1, signalAge: 3)
        XCTAssertEqual(DeviceReading.nearest(of: [r]), r)
    }

    func testTakesNearestValuesIndependently() {
        let phone = DeviceReading(distance: 4, recentDistance: nil, signalAge: 2)
        let watch = DeviceReading(distance: 6, recentDistance: 1.2, signalAge: 0.5)
        let merged = DeviceReading.nearest(of: [phone, watch])
        XCTAssertEqual(merged, DeviceReading(distance: 4, recentDistance: 1.2, signalAge: 0.5))
    }

    func testSilentDeviceDoesNotHideAnother() {
        let phone = DeviceReading(distance: nil, recentDistance: nil, signalAge: 120)
        let watch = DeviceReading(distance: 1, recentDistance: 1, signalAge: 0)
        XCTAssertEqual(DeviceReading.nearest(of: [phone, watch])?.distance, 1)
    }

    // MARK: - With the policy

    private func run(_ readings: [DeviceReading], policy: inout ProximityPolicy, at offset: TimeInterval = 0) -> ProximityAction {
        let m = DeviceReading.nearest(of: readings)!
        return policy.update(distance: m.distance, recentDistance: m.recentDistance,
                             signalAge: m.signalAge, now: t0.addingTimeInterval(offset), config: config)
    }

    func testOneNearDeviceKeepsTheMacUnlocked() {
        var policy = ProximityPolicy()
        // Phone left on a desk far away, Watch on your wrist next to the Mac.
        let phone = DeviceReading(distance: 6, recentDistance: 6, signalAge: 0)
        let watch = DeviceReading(distance: 1, recentDistance: 1, signalAge: 0)
        XCTAssertEqual(run([phone, watch], policy: &policy), .none)
        XCTAssertEqual(policy.zone, .near)
        XCTAssertEqual(run([phone, watch], policy: &policy, at: 30), .none)
    }

    func testLocksWhenAllDevicesAreAway() {
        var policy = ProximityPolicy()
        let near = DeviceReading(distance: 1, recentDistance: 1, signalAge: 0)
        _ = run([near, near], policy: &policy)
        let phone = DeviceReading(distance: 5, recentDistance: 5, signalAge: 0)
        let watch = DeviceReading(distance: 4, recentDistance: 4, signalAge: 0)
        XCTAssertEqual(run([phone, watch], policy: &policy, at: 1), .lock)
    }

    func testSignalLossNeedsEveryDeviceSilent() {
        var policy = ProximityPolicy()
        let lost = DeviceReading(distance: nil, recentDistance: nil, signalAge: 60)
        let stillHeard = DeviceReading(distance: 2, recentDistance: 2, signalAge: 1)
        // One device still heard in the hysteresis band: no lock.
        XCTAssertEqual(run([lost, stillHeard], policy: &policy), .none)
        XCTAssertEqual(run([lost, lost], policy: &policy, at: 1), .lock)
    }

    func testAnyReturningDeviceCountsAsBack() {
        var policy = ProximityPolicy()
        let away = DeviceReading(distance: 5, recentDistance: 5, signalAge: 0)
        XCTAssertEqual(run([away, away], policy: &policy), .lock)
        let back = DeviceReading(distance: 5, recentDistance: 1, signalAge: 0) // long window still lagging
        XCTAssertEqual(run([away, back], policy: &policy, at: 10), .unlock)
    }
}
