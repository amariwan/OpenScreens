import Foundation

/// Reverse-engineered server metadata carried by framebuffer encoding 0x455.
/// This is not a remote text-focus signal and is not an Apple public API.
public struct AppleKeyboardInputSourceMetadata: Sendable, Equatable {
    public let identifier: String
    public let isSecureInputActive: Bool

    /// Parses the observed KeyboardInputSource payload after its RFB rect
    /// header. Reject unknown flags and malformed lengths rather than guessing.
    public init?(payload: Data) {
        guard payload.count >= 10 else { return nil }
        let bytes = [UInt8](payload)
        let prefixLength = Int(bytes[0]) << 8 | Int(bytes[1])
        let version = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let flags = UInt32(bytes[4]) << 24
            | UInt32(bytes[5]) << 16
            | UInt32(bytes[6]) << 8
            | UInt32(bytes[7])
        let identifierLength = Int(bytes[8]) << 8 | Int(bytes[9])

        guard version == 1,
              flags <= 1,
              prefixLength == payload.count - 2,
              identifierLength == payload.count - 10,
              identifierLength > 0,
              let identifier = String(bytes: bytes.dropFirst(10), encoding: .utf8),
              !identifier.contains("\0") else { return nil }

        self.identifier = identifier
        self.isSecureInputActive = flags == 1
    }
}
