import CoreGraphics

/// Maps framebuffer pixels to the coordinate space of a single display.
enum NativeTouchCoordinateMapper {
    struct Coordinate: Equatable, Sendable {
        let x: UInt16
        let y: UInt16
    }

    struct Target: Equatable, Sendable {
        let displayID: UInt32
        let bounds: CGRect
    }

    static func normalizedRegions(
        _ regions: [UInt32: CGRect],
        order: [UInt32],
        displayCount: Int,
        framebufferSize: CGSize
    ) -> [UInt32: CGRect] {
        var seen = Set<UInt32>()
        let ordered = order.compactMap { id -> Target? in
            guard let bounds = regions[id], isUsable(bounds), seen.insert(id).inserted else { return nil }
            return Target(displayID: id, bounds: bounds)
        }
        guard !ordered.isEmpty else { return [:] }

        let selected = ordered.prefix(max(1, displayCount))
        let selectedBounds = selected.reduce(CGRect.null) { $0.union($1.bounds) }
        let desktopBounds = ordered.reduce(CGRect.null) { $0.union($1.bounds) }

        let active: ArraySlice<Target>
        let origin: CGPoint
        // When the bounds match both layouts, keep the requested selection:
        // an unselected display can still occupy a gap inside those bounds.
        if framebufferSize == selectedBounds.size {
            active = selected
            origin = selectedBounds.origin
        } else if framebufferSize == desktopBounds.size {
            active = ordered[...]
            origin = desktopBounds.origin
        } else {
            // The mapping is not known while the framebuffer and display
            // layout disagree. Do not select a display by guessing.
            return [:]
        }

        return Dictionary(uniqueKeysWithValues: active.map {
            ($0.displayID, $0.bounds.offsetBy(dx: -origin.x, dy: -origin.y))
        })
    }

    static func target(at point: CGPoint, regions: [UInt32: CGRect], order: [UInt32]) -> Target? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        if let match = order.lazy.compactMap({ id -> Target? in
            guard let bounds = regions[id], isUsable(bounds), bounds.contains(point) else { return nil }
            return Target(displayID: id, bounds: bounds)
        }).first {
            return match
        }
        // A single display can safely clamp points beyond its edges. A gap
        // in a multi-display arrangement does not identify a display.
        guard order.count == 1, let id = order.first, let bounds = regions[id], isUsable(bounds) else {
            return nil
        }
        return Target(displayID: id, bounds: bounds)
    }

    static func normalizedPoint(_ point: CGPoint, in bounds: CGRect) -> Coordinate {
        Coordinate(
            x: normalizedAxis(point.x - bounds.minX, extent: bounds.width),
            y: normalizedAxis(point.y - bounds.minY, extent: bounds.height))
    }

    private static func normalizedAxis(_ value: CGFloat, extent: CGFloat) -> UInt16 {
        let lastPixel = extent - 1
        guard value.isFinite, lastPixel.isFinite, lastPixel > 0 else { return 0 }
        let fraction = min(max(value / lastPixel, 0), 1)
        return UInt16(fraction * CGFloat(UInt16.max))
    }

    private static func isUsable(_ bounds: CGRect) -> Bool {
        !bounds.isNull && !bounds.isInfinite
            && bounds.size.width >= 1 && bounds.size.height >= 1
            && bounds.minX.isFinite && bounds.minY.isFinite
            && bounds.maxX.isFinite && bounds.maxY.isFinite
    }
}
