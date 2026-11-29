import Foundation

public enum AppleHIDTouchPhase: Sendable, Equatable {
    case began, moved, ended, cancelled
}

/// One active contact in Apple's private digitizer report 9.
public struct AppleHIDTouchContact: Sendable, Equatable {
    public let slot: UInt8
    public let identity: UInt8
    public let x: UInt16
    public let y: UInt16
    public let isCancelled: Bool

    public init(slot: UInt8, identity: UInt8, x: UInt16, y: UInt16, isCancelled: Bool = false) {
        self.slot = slot
        self.identity = identity
        self.x = x
        self.y = y
        self.isCancelled = isCancelled
    }
}

/// Snapshot of the active contacts for one server display.
public struct AppleHIDTouchReport: Sendable, Equatable {
    public static let messageType: UInt8 = 0x26
    public static let reportID: UInt8 = 9
    public static let reportByteCount = 58
    public static let maximumContacts = 5

    public let displayID: UInt32
    public let contacts: [AppleHIDTouchContact]

    public init(displayID: UInt32, contacts: [AppleHIDTouchContact]) {
        self.displayID = displayID
        self.contacts = contacts
    }

    /// Serializes the observed Apple RFB HID report framing. This private
    /// extension is sent only after the server advertises message type 0x26.
    public func wireBytes() -> Data {
        var message = Data(repeating: 0, count: 20 + Self.reportByteCount)
        message[0] = Self.messageType
        Self.writeLE(UInt16(16 + Self.reportByteCount), into: &message, at: 2)
        Self.writeLE(UInt16(1), into: &message, at: 4)
        Self.writeLE(displayID, into: &message, at: 14)
        Self.writeLE(UInt16(Self.reportByteCount), into: &message, at: 18)

        let reportOffset = 20
        message[reportOffset] = Self.reportID
        message[reportOffset + 2] = UInt8(Self.maximumContacts)
        var seenSlots = Set<UInt8>()
        let sorted = contacts
            .filter { Int($0.slot) < Self.maximumContacts && seenSlots.insert($0.slot).inserted }
            .sorted { $0.slot < $1.slot }
            .prefix(Self.maximumContacts)
        message[reportOffset + 1] = UInt8(sorted.count)
        for (position, contact) in sorted.enumerated() {
            let record = reportOffset + 3 + position * 5
            message[record] = contact.slot & 0x1f
            if contact.isCancelled {
                let bit = 454 + position
                message[reportOffset + bit / 8] |= 1 << (bit % 8)
            } else {
                message[record] |= 0xc0
            }
            Self.writeLE(contact.x, into: &message, at: record + 1)
            Self.writeLE(contact.y, into: &message, at: record + 3)
            message[reportOffset + 40 + Int(contact.slot)] = contact.identity
        }
        return message
    }

    private static func writeLE<T: FixedWidthInteger>(_ value: T, into data: inout Data, at offset: Int) {
        for byte in 0..<MemoryLayout<T>.size {
            data[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8))
        }
    }
}
