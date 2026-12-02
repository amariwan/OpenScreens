import CoreGraphics

/// The part of the canvas actually covered by the software keyboard.
enum KeyboardObstruction: Equatable {
    case none
    case docked(bottomInset: CGFloat)
    case floating(CGRect)

    init(frame: CGRect?, in canvas: CGRect) {
        guard let frame else {
            self = .none
            return
        }

        let overlap = canvas.intersection(frame)
        guard !overlap.isNull, !overlap.isEmpty else {
            self = .none
            return
        }

        // Allow a point of rounding in screen-to-canvas conversion.
        let tolerance: CGFloat = 1
        let touchesBottom = overlap.maxY >= canvas.maxY - tolerance
        let spansCanvas = overlap.width >= canvas.width - tolerance
        self = touchesBottom && spansCanvas
            ? .docked(bottomInset: canvas.maxY - overlap.minY)
            : .floating(overlap)
    }

    var bottomInset: CGFloat {
        if case .docked(let inset) = self { return inset }
        return 0
    }

    var floatingFrame: CGRect {
        if case .floating(let frame) = self { return frame }
        return .null
    }
}
