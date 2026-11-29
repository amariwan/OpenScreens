import Foundation
import RFBProtocol

/// Ordered UI input waiting for the RFB control channel.
///
/// Pointer and scroll callbacks can arrive faster than an encrypted TCP write
/// completes. Keeping every intermediate position creates an ever-growing
/// latency tail: the remote cursor faithfully replays where the pointer used to
/// be. This queue preserves transitions and total scroll displacement while
/// coalescing only redundant samples within one uninterrupted input run.
enum SessionInputEvent: Sendable, Equatable {
    case key(downFlag: Bool, keysym: UInt32)
    /// A key known by position: `keyCode` is the macOS virtual key code.
    case physicalKey(downFlag: Bool, keysym: UInt32, keyCode: UInt16)
    /// An ordering barrier used for input sequences that remote login fields
    /// can otherwise process too quickly. This never produces an RFB message.
    case pause(nanoseconds: UInt64)
    case pointer(buttonMask: UInt8, x: UInt16, y: UInt16)
    case scroll(AppleScrollEvent)
    case gesture(AppleGestureEvent)
    case appleHIDTouch(
        report: AppleHIDTouchReport,
        coalescible: Bool)
    case clipboard(ClipboardContent)
    /// A prebuilt file-transfer message kept in order with pointer input.
    case fileTransfer(Data)
    case clipboardRequest
    case sharedClipboard(Bool)
    case curtain(enabled: Bool, message: String)
    case keyboardInputSource(String)
}

struct SessionInputQueue: Sendable {
    static let maximumPendingEvents = 512
    static let maximumPendingPayloadBytes = 16 * 1024 * 1024

    private(set) var pending: [SessionInputEvent] = []
    private(set) var pendingPayloadBytes = 0

    var count: Int { pending.count }
    var isEmpty: Bool { pending.isEmpty }

    /// Returns `false` when preserving the ordered event would exceed the
    /// queue limit. The owning session must terminate the transport because
    /// dropping a key or contact transition could leave remote input held.
    @discardableResult
    mutating func enqueue(_ event: SessionInputEvent) -> Bool {
        guard let last = pending.last else {
            return append(event)
        }

        switch (last, event) {
        case let (
            .pointer(lastMask, _, _),
            .pointer(newMask, newX, newY)
        ) where lastMask == newMask:
            // Retain the first sample after a button transition so a delayed
            // drag still presses on the intended control. Thereafter only the
            // newest absolute position matters.
            if pending.count >= 2,
               case .pointer(let previousMask, _, _) = pending[pending.count - 2],
               previousMask == newMask {
                return replaceLast(with: .pointer(
                    buttonMask: newMask,
                    x: newX,
                    y: newY))
            } else {
                return append(event)
            }

        case let (.scroll(lastScroll), .scroll(newScroll)):
            if let merged = lastScroll.mergingQueuedContinuousSample(newScroll) {
                return replaceLast(with: .scroll(merged))
            } else {
                return append(event)
            }

        case let (
            .appleHIDTouch(lastReport, true),
            .appleHIDTouch(newReport, true)
        ) where !lastReport.contacts.isEmpty
            && !newReport.contacts.isEmpty
            && lastReport.displayID == newReport.displayID:
            return replaceLast(with: event)

        default:
            // Key transitions, button transitions, touch lifecycle boundaries,
            // scroll lifecycle boundaries,
            // and clipboard and curtain messages are ordering barriers and are
            // never merged.
            return append(event)
        }
    }

    mutating func dequeue() -> SessionInputEvent? {
        guard !pending.isEmpty else { return nil }
        let event = pending.removeFirst()
        pendingPayloadBytes -= event.retainedPayloadByteCount
        return event
    }

    func peek() -> SessionInputEvent? {
        pending.first
    }

    mutating func removeAll() {
        pending.removeAll(keepingCapacity: true)
        pendingPayloadBytes = 0
    }

    private mutating func append(_ event: SessionInputEvent) -> Bool {
        let byteCount = event.retainedPayloadByteCount
        guard pending.count < Self.maximumPendingEvents,
              byteCount <= Self.maximumPendingPayloadBytes - pendingPayloadBytes else {
            return false
        }
        pending.append(event)
        pendingPayloadBytes += byteCount
        return true
    }

    private mutating func replaceLast(with event: SessionInputEvent) -> Bool {
        let previousByteCount = pending[pending.count - 1].retainedPayloadByteCount
        let byteCount = event.retainedPayloadByteCount
        let bytesWithoutLast = pendingPayloadBytes - previousByteCount
        guard byteCount <= Self.maximumPendingPayloadBytes - bytesWithoutLast else {
            return false
        }
        pending[pending.count - 1] = event
        pendingPayloadBytes = bytesWithoutLast + byteCount
        return true
    }
}

private extension SessionInputEvent {
    var retainedPayloadByteCount: Int {
        switch self {
        case .appleHIDTouch:
            return 20 + AppleHIDTouchReport.reportByteCount
        case .fileTransfer(let message):
            return message.count
        case .clipboard(let content):
            return content.byteCount
        case .curtain(_, let message):
            return message.utf8.count
        case .keyboardInputSource(let identifier):
            return identifier.utf8.count
        default:
            return 0
        }
    }
}

private extension AppleScrollEvent {
    func mergingQueuedContinuousSample(_ newer: AppleScrollEvent) -> AppleScrollEvent? {
        let changedScroll = scrollPhase == .changed
            && newer.scrollPhase == .changed
            && momentumPhase == .none
            && newer.momentumPhase == .none
        let changedMomentum = momentumPhase == .changed
            && newer.momentumPhase == .changed
            && scrollPhase == .none
            && newer.scrollPhase == .none
        guard changedScroll || changedMomentum else { return nil }

        return AppleScrollEvent(
            deltaX: Self.saturatingAdd(deltaX, newer.deltaX),
            deltaY: Self.saturatingAdd(deltaY, newer.deltaY),
            deltaZ: Self.saturatingAdd(deltaZ, newer.deltaZ),
            fixedDeltaX: Self.saturatingAdd(fixedDeltaX, newer.fixedDeltaX),
            fixedDeltaY: Self.saturatingAdd(fixedDeltaY, newer.fixedDeltaY),
            fixedDeltaZ: Self.saturatingAdd(fixedDeltaZ, newer.fixedDeltaZ),
            pointDeltaX: Self.saturatingAdd(pointDeltaX, newer.pointDeltaX),
            pointDeltaY: Self.saturatingAdd(pointDeltaY, newer.pointDeltaY),
            pointDeltaZ: Self.saturatingAdd(pointDeltaZ, newer.pointDeltaZ),
            scrollPhase: newer.scrollPhase,
            momentumPhase: newer.momentumPhase,
            scrollCount: scrollCount.addingReportingOverflow(newer.scrollCount).overflow
                ? .max
                : scrollCount + newer.scrollCount,
            flags: flags.union(newer.flags),
            x: newer.x,
            y: newer.y)
    }

    static func saturatingAdd(_ lhs: Int16, _ rhs: Int16) -> Int16 {
        Int16(clamping: Int32(lhs) + Int32(rhs))
    }

    static func saturatingAdd(_ lhs: Int32, _ rhs: Int32) -> Int32 {
        Int32(clamping: Int64(lhs) + Int64(rhs))
    }
}
