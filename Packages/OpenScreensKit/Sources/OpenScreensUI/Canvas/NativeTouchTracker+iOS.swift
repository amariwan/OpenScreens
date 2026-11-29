#if os(iOS)
import UIKit

/// Tracks UIKit touch objects independently from remote HID contact state.
struct NativeTouchTracker {
    private var nextIdentifier: Int64 = 0
    private var identifiers: [ObjectIdentifier: Int64] = [:]
    private var lastLocations: [Int64: CGPoint] = [:]
    private var initialViewLocations: [Int64: CGPoint] = [:]
    private var movedBeyondTapThreshold = Set<Int64>()
    private var hasSeenMultipleContacts = false

    var activeIdentifiers: [Int64] { Array(identifiers.values) }
    var hasActiveContacts: Bool { !identifiers.isEmpty }

    func identifier(for touch: UITouch) -> Int64? {
        identifiers[ObjectIdentifier(touch)]
    }

    func lastLocation(for identifier: Int64) -> CGPoint? {
        lastLocations[identifier]
    }

    mutating func begin(_ touch: UITouch, at viewLocation: CGPoint) -> Int64 {
        hasSeenMultipleContacts = hasSeenMultipleContacts || !identifiers.isEmpty
        nextIdentifier &+= 1
        identifiers[ObjectIdentifier(touch)] = nextIdentifier
        initialViewLocations[nextIdentifier] = viewLocation
        return nextIdentifier
    }

    func isTap(_ touch: UITouch, in view: UIView) -> Bool {
        guard !hasSeenMultipleContacts,
              let identifier = identifier(for: touch),
              !movedBeyondTapThreshold.contains(identifier),
              let start = initialViewLocations[identifier] else { return false }
        let end = touch.location(in: view)
        return hypot(end.x - start.x, end.y - start.y) <= 12
    }

    mutating func recordMovement(_ touch: UITouch, in view: UIView) {
        guard let identifier = identifier(for: touch),
              let start = initialViewLocations[identifier] else { return }
        let location = touch.location(in: view)
        if hypot(location.x - start.x, location.y - start.y) > 12 {
            movedBeyondTapThreshold.insert(identifier)
        }
    }

    mutating func record(_ location: CGPoint, for identifier: Int64) {
        lastLocations[identifier] = location
    }

    mutating func finish(_ touch: UITouch, identifier: Int64) {
        identifiers[ObjectIdentifier(touch)] = nil
        lastLocations[identifier] = nil
        initialViewLocations[identifier] = nil
        movedBeyondTapThreshold.remove(identifier)
        if identifiers.isEmpty {
            hasSeenMultipleContacts = false
        }
    }

    mutating func reset() {
        identifiers.removeAll(keepingCapacity: true)
        lastLocations.removeAll(keepingCapacity: true)
        initialViewLocations.removeAll(keepingCapacity: true)
        movedBeyondTapThreshold.removeAll(keepingCapacity: true)
        hasSeenMultipleContacts = false
    }
}
#endif
