import Foundation
import CoreGraphics

struct NativeTouchCoordinateMapper {
    struct Coordinate: Equatable {
        let x: UInt16
        let y: UInt16
    }

    struct Target {
        let displayID: UInt32
        let bounds: CGRect
    }

    static func normalizedRegions(
        _ regions: [UInt32: CGRect],
        order: [UInt32],
        displayCount: Int,
        framebufferSize: CGSize
    ) -> [UInt32: CGRect] {
        let orderedRegions = order.compactMap { regions[$0] }
        guard let first = orderedRegions.first else { return [:] }
        let desktop = orderedRegions.dropFirst().reduce(first) { $0.union($1) }
        let selectedCount = min(max(1, displayCount), orderedRegions.count)
        let selected = orderedRegions.prefix(selectedCount).dropFirst().reduce(first) {
            $0.union($1)
        }
        let origin = framebufferSize == selected.size && selected.size != desktop.size
            ? selected.origin
            : desktop.origin
        return regions.mapValues {
            $0.offsetBy(dx: -origin.x, dy: -origin.y)
        }
    }

    static func target(
        x: Int,
        y: Int,
        regions: [UInt32: CGRect],
        order: [UInt32]
    ) -> Target? {
        let point = CGPoint(x: CGFloat(x), y: CGFloat(y))
        if let displayID = order.first(where: { regions[$0]?.contains(point) == true }),
           let bounds = regions[displayID] {
            return Target(displayID: displayID, bounds: bounds)
        }
        guard order.count == 1,
              let displayID = order.first,
              let bounds = regions[displayID] else { return nil }
        return Target(displayID: displayID, bounds: bounds)
    }

    static func normalizedPoint(x: Int, y: Int, in bounds: CGRect) -> Coordinate {
        Coordinate(
            x: normalizedCoordinate(x - Int(bounds.minX), size: Int(bounds.width)),
            y: normalizedCoordinate(y - Int(bounds.minY), size: Int(bounds.height)))
    }

    private static func normalizedCoordinate(_ value: Int, size: Int) -> UInt16 {
        guard size > 0 else { return 0 }
        let largestPixel = size - 1
        guard largestPixel > 0 else { return 0 }
        let clamped = min(max(value, 0), largestPixel)
        return UInt16(clamped * Int(UInt16.max) / largestPixel)
    }
}
