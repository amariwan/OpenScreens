import Foundation
import RFBProtocol

struct NativeTouchReportSnapshot {
    let displayID: UInt32
    let contacts: [AppleHIDTouchContact]
    let isCoalescible: Bool
}

struct NativeTouchDeliveryState {
    private(set) var activeDisplayIDs: Set<UInt32> = []

    mutating func record(displayID: UInt32, hasActiveContacts: Bool) {
        if hasActiveContacts {
            activeDisplayIDs.insert(displayID)
        } else {
            activeDisplayIDs.remove(displayID)
        }
    }

    func releaseReports() -> [NativeTouchReportSnapshot] {
        activeDisplayIDs.sorted().map { displayID in
            NativeTouchReportSnapshot(
                displayID: displayID,
                contacts: [],
                isCoalescible: false)
        }
    }

    mutating func reset() {
        activeDisplayIDs.removeAll(keepingCapacity: true)
    }
}

struct NativeTouchLifecycle {
    private struct Contact {
        let slot: UInt8
        let identity: UInt8
        let target: NativeTouchCoordinateMapper.Target
        var point: NativeTouchCoordinateMapper.Coordinate
    }

    private var contacts: [Int64: Contact] = [:]
    private var nextIdentity: UInt8 = 0

    var hasActiveContacts: Bool { !contacts.isEmpty }

    func contains(contact id: Int64) -> Bool {
        contacts[id] != nil
    }

    mutating func transition(
        id: Int64,
        phase: AppleHIDTouchPhase,
        x: Int,
        y: Int,
        regions: [UInt32: CGRect],
        order: [UInt32]
    ) -> [NativeTouchReportSnapshot] {
        if phase == .began, contacts[id] == nil {
            guard contacts.count < AppleHIDTouchReport.maximumContacts else { return [] }
            guard let target = NativeTouchCoordinateMapper.target(
                x: x, y: y, regions: regions, order: order) else { return [] }
            let usedSlots = Set(contacts.values.map(\.slot))
            guard let slot = (0..<AppleHIDTouchReport.maximumContacts)
                .map(UInt8.init)
                .first(where: { !usedSlots.contains($0) }) else { return [] }
            guard let identity = nextAvailableIdentity() else { return [] }
            contacts[id] = Contact(
                slot: slot,
                identity: identity,
                target: target,
                point: NativeTouchCoordinateMapper.normalizedPoint(x: x, y: y, in: target.bounds))
            return [snapshot(for: target.displayID, isCoalescible: false)]
        }

        guard var contact = contacts[id] else { return [] }
        let target = contact.target
        contact.point = NativeTouchCoordinateMapper.normalizedPoint(x: x, y: y, in: target.bounds)
        contacts[id] = contact

        let cancelledID = phase == .cancelled ? id : nil
        var snapshots = [snapshot(
            for: target.displayID,
            isCoalescible: phase == .moved,
            cancelledIDs: cancelledID.map { Set([$0]) } ?? [])]
        guard phase == .ended || phase == .cancelled else { return snapshots }

        contacts[id] = nil
        snapshots.append(snapshot(for: target.displayID, isCoalescible: false))
        return snapshots
    }

    mutating func cancelAll() -> [NativeTouchReportSnapshot] {
        let displayIDs = Set(contacts.values.map(\.target.displayID)).sorted()
        guard !displayIDs.isEmpty else { return [] }
        let reports = displayIDs.flatMap { displayID in
            [
                snapshot(
                    for: displayID,
                    isCoalescible: false,
                    cancelledIDs: Set(contacts.compactMap { id, contact in
                        contact.target.displayID == displayID ? id : nil
                    })),
                NativeTouchReportSnapshot(
                    displayID: displayID,
                    contacts: [],
                    isCoalescible: false),
            ]
        }
        contacts.removeAll(keepingCapacity: true)
        return reports
    }

    mutating func reset() {
        contacts.removeAll(keepingCapacity: true)
    }

    private mutating func nextAvailableIdentity() -> UInt8? {
        let usedIdentities = Set(contacts.values.map(\.identity))
        for _ in 0..<Int(UInt8.max) {
            nextIdentity = nextIdentity == .max ? 1 : nextIdentity + 1
            if !usedIdentities.contains(nextIdentity) {
                return nextIdentity
            }
        }
        return nil
    }

    private func snapshot(
        for displayID: UInt32,
        isCoalescible: Bool,
        cancelledIDs: Set<Int64> = []
    ) -> NativeTouchReportSnapshot {
        let contacts = self.contacts.compactMap { id, contact -> AppleHIDTouchContact? in
            guard contact.target.displayID == displayID else { return nil }
            return AppleHIDTouchContact(
                slot: contact.slot,
                identity: contact.identity,
                x: contact.point.x,
                y: contact.point.y,
                isCancelled: cancelledIDs.contains(id))
        }
        return NativeTouchReportSnapshot(
            displayID: displayID,
            contacts: contacts,
            isCoalescible: isCoalescible)
    }
}
