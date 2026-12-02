import CoreGraphics
import Testing
@testable import OpenScreensUI

@Suite("Keyboard obstruction")
struct KeyboardObstructionTests {
    private let canvas = CGRect(x: 0, y: 0, width: 800, height: 600)

    @Test func aDockedKeyboardUsesOnlyTheHeightInsideTheCanvas() {
        let keyboard = CGRect(x: -200, y: 420, width: 1_200, height: 260)

        #expect(KeyboardObstruction(frame: keyboard, in: canvas) == .docked(bottomInset: 180))
    }

    @Test func aKeyboardAwayFromTheBottomIsFloatingEvenWhenItSpansTheCanvas() {
        let keyboard = CGRect(x: 0, y: 300, width: 800, height: 160)

        #expect(KeyboardObstruction(frame: keyboard, in: canvas) == .floating(keyboard))
    }

    @Test func aPartialWidthKeyboardTouchingTheBottomRemainsFloating() {
        let keyboard = CGRect(x: 650, y: 490, width: 250, height: 150)
        let clipped = CGRect(x: 650, y: 490, width: 150, height: 110)

        #expect(KeyboardObstruction(frame: keyboard, in: canvas) == .floating(clipped))
    }

    @Test func noKeyboardOrNoOverlapLeavesTheCanvasUnobstructed() {
        #expect(KeyboardObstruction(frame: nil, in: canvas) == .none)
        #expect(KeyboardObstruction(frame: CGRect(x: 0, y: 600, width: 800, height: 200), in: canvas) == .none)
        #expect(KeyboardObstruction(frame: CGRect(x: 850, y: 300, width: 150, height: 150), in: canvas) == .none)
    }
}
