@testable import DeviceCore
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("GestureEngine properties")
struct GesturePropertyTests {
    private final class Spy: @unchecked Sendable {
        var clicks = 0
        var drags = 0
    }

    private static let thumbCID: UInt16 = 0x00C3

    @Test(.tearProperty(maxRuns: 200))
    func shortMovementAlwaysClicksOncePerPress() throws {
        let cycleGen = Gen.array(
            Gen.tuple(
                Gen.int(in: -20 ... 20),
                Gen.int(in: -20 ... 20)
            ),
            maxLength: 5
        )
        try checkProperty(Gen.array(cycleGen, minLength: 1, maxLength: 4)) { cx, cycles in
            let spy = Spy()
            let engine = GestureEngine(thumbCID: Self.thumbCID)
            // Fixed defaults: 200 ms click window, 200 units drag threshold.
            engine.onClick = { spy.clicks += 1 }
            engine.onDragLeft = { spy.drags += 1 }
            engine.onDragRight = { spy.drags += 1 }
            engine.onDragUp = { spy.drags += 1 }
            engine.onDragDown = { spy.drags += 1 }

            // Moving while idle must never fire an action.
            engine.handleRawXY(deltaX: 500, deltaY: 500)
            try cx.assert(spy.clicks == 0 && spy.drags == 0)

            for (index, deltas) in cycles.enumerated() {
                engine.handleButtonEvent(pressedCIDs: [Self.thumbCID])
                // Cumulative movement per axis is at most 5 * 20 = 100, below
                // the 200-unit threshold, so release must always be a click.
                for delta in deltas {
                    engine.handleRawXY(deltaX: Int16(delta.0), deltaY: Int16(delta.1))
                }
                engine.handleButtonEvent(pressedCIDs: [])
                try cx.assert(spy.clicks == index + 1, "each press/release must click exactly once")
                try cx.assert(spy.drags == 0)
            }
        }
    }
}
