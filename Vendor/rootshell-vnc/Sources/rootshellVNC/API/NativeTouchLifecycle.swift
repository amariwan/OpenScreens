import CoreGraphics

/// Keeps a local touch on the display where it began, until it ends or is
/// cancelled. Sending contacts and assigning wire identifiers is separate.
struct NativeTouchLifecycle: Sendable {
    struct Contact: Equatable, Sendable {
        let id: Int64
        let displayID: UInt32
        let point: NativeTouchCoordinateMapper.Coordinate
    }

    private struct ActiveContact: Sendable {
        let target: NativeTouchCoordinateMapper.Target
        var contact: Contact
    }

    private var contacts: [Int64: ActiveContact] = [:]

    var activeContacts: [Contact] {
        contacts.values.map(\.contact).sorted { $0.id < $1.id }
    }

    mutating func begin(id: Int64, at point: CGPoint, regions: [UInt32: CGRect], order: [UInt32]) -> Contact? {
        guard contacts[id] == nil,
              let target = NativeTouchCoordinateMapper.target(at: point, regions: regions, order: order) else {
            return nil
        }
        let contact = Self.contact(id: id, at: point, target: target)
        contacts[id] = ActiveContact(target: target, contact: contact)
        return contact
    }

    mutating func move(id: Int64, to point: CGPoint) -> Contact? {
        guard point.x.isFinite, point.y.isFinite, let active = contacts[id] else { return nil }
        let contact = Self.contact(id: id, at: point, target: active.target)
        contacts[id]?.contact = contact
        return contact
    }

    mutating func end(id: Int64, at point: CGPoint) -> Contact? {
        guard let active = contacts.removeValue(forKey: id) else { return nil }
        guard point.x.isFinite, point.y.isFinite else { return active.contact }
        return Self.contact(id: id, at: point, target: active.target)
    }

    mutating func cancel(id: Int64) -> Contact? {
        contacts.removeValue(forKey: id)?.contact
    }

    mutating func cancelAll() -> [Contact] {
        let cancelled = activeContacts
        contacts.removeAll(keepingCapacity: true)
        return cancelled
    }

    private static func contact(id: Int64, at point: CGPoint, target: NativeTouchCoordinateMapper.Target) -> Contact {
        Contact(id: id, displayID: target.displayID,
                point: NativeTouchCoordinateMapper.normalizedPoint(point, in: target.bounds))
    }
}
