import Foundation

public enum PresenceState: Equatable {
    case searching
    case nearby
    case away
}

public struct ProximityTracker {
    public private(set) var state: PresenceState = .searching

    private let nearThreshold: Int
    private let farThreshold: Int
    private let absenceTimeout: TimeInterval
    private var monitoringStartedAt: Date?
    private var lastQualifiedSignalAt: Date?
    private var consecutiveStrongSignals = 0

    public init(
        nearThreshold: Int = -70,
        farThreshold: Int = -85,
        absenceTimeout: TimeInterval = 20
    ) {
        precondition(farThreshold <= nearThreshold)
        precondition(absenceTimeout > 0)
        self.nearThreshold = nearThreshold
        self.farThreshold = farThreshold
        self.absenceTimeout = absenceTimeout
    }

    public mutating func start(at date: Date) {
        state = .searching
        monitoringStartedAt = date
        lastQualifiedSignalAt = nil
        consecutiveStrongSignals = 0
    }

    @discardableResult
    public mutating func observe(rssi: Int, at date: Date) -> PresenceState {
        update(at: date)

        if state == .nearby {
            if rssi >= farThreshold {
                lastQualifiedSignalAt = date
            }
            return state
        }

        if rssi >= nearThreshold {
            consecutiveStrongSignals += 1
            if consecutiveStrongSignals >= 2 {
                state = .nearby
                lastQualifiedSignalAt = date
                consecutiveStrongSignals = 0
            }
        } else {
            consecutiveStrongSignals = 0
        }

        return state
    }

    @discardableResult
    public mutating func update(at date: Date) -> PresenceState {
        guard state != .away,
              let referenceDate = lastQualifiedSignalAt ?? monitoringStartedAt,
              date.timeIntervalSince(referenceDate) >= absenceTimeout else {
            return state
        }

        state = .away
        consecutiveStrongSignals = 0
        return state
    }
}
