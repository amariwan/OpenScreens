import CoreGraphics
import XCTest
@testable import rootshellVNC

final class NativeTouchGeometryTests: XCTestCase {
    private let displays: [UInt32: CGRect] = [
        1: CGRect(x: 0, y: 0, width: 100, height: 80),
        2: CGRect(x: 100, y: 0, width: 200, height: 120),
    ]

    func testCoordinatesAreLocalToTheSelectedDisplay() throws {
        let target = try XCTUnwrap(NativeTouchCoordinateMapper.target(
            at: CGPoint(x: 150, y: 60), regions: displays, order: [1, 2]))
        XCTAssertEqual(target.displayID, 2)
        XCTAssertEqual(
            NativeTouchCoordinateMapper.normalizedPoint(CGPoint(x: 150, y: 60), in: target.bounds),
            .init(x: 16_466, y: 33_042))
    }

    func testCoordinatesClampToTheLastPixelAndHandleOnePixelDisplays() {
        let bounds = CGRect(x: -10, y: 30, width: 100, height: 80)
        XCTAssertEqual(
            NativeTouchCoordinateMapper.normalizedPoint(CGPoint(x: 150, y: 250), in: bounds),
            .init(x: .max, y: .max))
        XCTAssertEqual(
            NativeTouchCoordinateMapper.normalizedPoint(CGPoint(x: 10, y: 10), in: CGRect(x: 0, y: 0, width: 1, height: 1)),
            .init(x: 0, y: 0))
    }

    func testFramebufferOriginMatchesTheSelectedDisplays() {
        let positioned: [UInt32: CGRect] = [
            1: CGRect(x: 50, y: -20, width: 100, height: 80),
            2: CGRect(x: -150, y: -20, width: 200, height: 120),
        ]
        let selected = NativeTouchCoordinateMapper.normalizedRegions(
            positioned, order: [1, 2], displayCount: 1, framebufferSize: CGSize(width: 100, height: 80))
        let all = NativeTouchCoordinateMapper.normalizedRegions(
            positioned, order: [1, 2], displayCount: 2, framebufferSize: CGSize(width: 300, height: 120))
        XCTAssertEqual(selected[1]?.origin, .zero)
        XCTAssertEqual(all[1]?.origin, CGPoint(x: 200, y: 0))
    }

    func testAContactInTheGapCannotHitAnUnselectedDisplay() {
        let regions: [UInt32: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 100, height: 100),
            2: CGRect(x: 200, y: 0, width: 100, height: 100),
            3: CGRect(x: 100, y: 0, width: 100, height: 200),
        ]
        let order: [UInt32] = [1, 2, 3]
        let active = NativeTouchCoordinateMapper.normalizedRegions(
            regions, order: order, displayCount: 2, framebufferSize: CGSize(width: 300, height: 100))

        XCTAssertEqual(Set(active.keys), [1, 2])
        XCTAssertNil(NativeTouchCoordinateMapper.target(at: CGPoint(x: 150, y: 50), regions: active, order: order))
        XCTAssertEqual(
            NativeTouchCoordinateMapper.target(at: CGPoint(x: 250, y: 50), regions: active, order: order)?.displayID, 2)
    }

    func testAFullDesktopFramebufferKeepsEveryDisplay() {
        let active = NativeTouchCoordinateMapper.normalizedRegions(
            displays, order: [1, 2], displayCount: 1, framebufferSize: CGSize(width: 300, height: 120))

        XCTAssertEqual(Set(active.keys), [1, 2])
        XCTAssertEqual(
            NativeTouchCoordinateMapper.target(at: CGPoint(x: 150, y: 50), regions: active, order: [1, 2])?.displayID, 2)
    }

    func testEqualFramebufferBoundsPreferTheSelectedDisplays() {
        let regions: [UInt32: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 100, height: 100),
            2: CGRect(x: 200, y: 0, width: 100, height: 100),
            3: CGRect(x: 100, y: 0, width: 100, height: 100),
        ]
        let order: [UInt32] = [1, 2, 3]
        let active = NativeTouchCoordinateMapper.normalizedRegions(
            regions, order: order, displayCount: 2, framebufferSize: CGSize(width: 300, height: 100))

        XCTAssertEqual(Set(active.keys), [1, 2])
        XCTAssertNil(NativeTouchCoordinateMapper.target(at: CGPoint(x: 150, y: 50), regions: active, order: order))
    }

    func testAMismatchedFramebufferDoesNotGuessWhichDisplaysAreActive() {
        let active = NativeTouchCoordinateMapper.normalizedRegions(
            displays, order: [1, 2], displayCount: 1, framebufferSize: CGSize(width: 175, height: 85))

        XCTAssertTrue(active.isEmpty)
    }

    func testBlankSpaceBetweenDisplaysDoesNotStartAContact() {
        let separated: [UInt32: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 100, height: 80),
            2: CGRect(x: 120, y: 0, width: 200, height: 120),
        ]
        XCTAssertNil(NativeTouchCoordinateMapper.target(
            at: CGPoint(x: 111, y: 40), regions: separated, order: [1, 2]))
    }

    func testContactStaysOnItsStartingDisplayWhenThePointerCrossesTheEdge() throws {
        var lifecycle = NativeTouchLifecycle()
        let began = try XCTUnwrap(lifecycle.begin(id: 7, at: CGPoint(x: 50, y: 40), regions: displays, order: [1, 2]))
        let moved = try XCTUnwrap(lifecycle.move(id: 7, to: CGPoint(x: 119, y: 40)))
        XCTAssertEqual(began.displayID, 1)
        XCTAssertEqual(moved.displayID, 1)
        XCTAssertEqual(moved.point.x, .max)
    }

    func testEndingOneContactLeavesTheOtherActive() throws {
        var lifecycle = NativeTouchLifecycle()
        _ = try XCTUnwrap(lifecycle.begin(id: 7, at: CGPoint(x: 50, y: 40), regions: displays, order: [1, 2]))
        _ = try XCTUnwrap(lifecycle.begin(id: 2, at: CGPoint(x: 150, y: 40), regions: displays, order: [1, 2]))

        XCTAssertNil(lifecycle.begin(id: 7, at: CGPoint(x: 150, y: 40), regions: displays, order: [1, 2]))
        XCTAssertEqual(lifecycle.end(id: 7, at: CGPoint(x: 55, y: 40))?.displayID, 1)
        XCTAssertNil(lifecycle.move(id: 7, to: CGPoint(x: 65, y: 40)))
        XCTAssertEqual(lifecycle.activeContacts.map(\.id), [2])
    }

    func testCancellingOneContactReturnsItsLastValidPosition() throws {
        var lifecycle = NativeTouchLifecycle()
        let began = try XCTUnwrap(lifecycle.begin(
            id: 7, at: CGPoint(x: 50, y: 40), regions: displays, order: [1, 2]))
        XCTAssertNil(lifecycle.move(id: 7, to: CGPoint(x: CGFloat.nan, y: 40)))

        XCTAssertEqual(lifecycle.cancel(id: 7), began)
        XCTAssertNil(lifecycle.cancel(id: 7))
        XCTAssertTrue(lifecycle.activeContacts.isEmpty)
    }

    func testCancellingAllContactsDoesNotLeaveStaleState() throws {
        var lifecycle = NativeTouchLifecycle()
        _ = try XCTUnwrap(lifecycle.begin(id: 7, at: CGPoint(x: 50, y: 40), regions: displays, order: [1, 2]))
        _ = try XCTUnwrap(lifecycle.begin(id: 2, at: CGPoint(x: 150, y: 40), regions: displays, order: [1, 2]))

        XCTAssertEqual(lifecycle.cancelAll().map(\.id), [2, 7])
        XCTAssertTrue(lifecycle.activeContacts.isEmpty)
        XCTAssertTrue(lifecycle.cancelAll().isEmpty)
        XCTAssertNil(lifecycle.end(id: 2, at: CGPoint(x: 150, y: 40)))
    }
}
