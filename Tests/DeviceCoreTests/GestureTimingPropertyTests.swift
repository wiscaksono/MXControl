@testable import DeviceCore
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("GestureEngine timing properties")
struct GestureTimingPropertyTests {
    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant: ContinuousClock.Instant

        init() {
            instant = ContinuousClock.now
        }

        func read() -> ContinuousClock.Instant {
            lock.withLock { instant }
        }

        func advance(by duration: Duration) {
            lock.withLock { instant = instant.advanced(by: duration) }
        }
    }

    private final class Spy: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []

        func record(_ name: String) {
            lock.withLock { events.append(name) }
        }

        func snapshot() -> [String] {
            lock.withLock { events }
        }
    }

    private static let thumbCID: UInt16 = 0x00C3

    private func makeEngine() -> (engine: GestureEngine, clock: ManualClock, spy: Spy) {
        let clock = ManualClock()
        let spy = Spy()
        let engine = GestureEngine(thumbCID: Self.thumbCID, now: { clock.read() })
        engine.updateConfig(clickTimeLimit: 0.2, dragThreshold: 200)
        engine.onClick = { spy.record("click") }
        engine.onDragLeft = { spy.record("dragLeft") }
        engine.onDragRight = { spy.record("dragRight") }
        engine.onDragUp = { spy.record("dragUp") }
        engine.onDragDown = { spy.record("dragDown") }
        return (engine, clock, spy)
    }

    @Test(.tearProperty(maxRuns: 100))
    func quickReleaseIsAlwaysClick() throws {
        let gen = Gen.tuple(
            Gen.int(in: -500 ... 500),
            Gen.int(in: -500 ... 500),
            Gen.int(in: 0 ... 199)
        )
        try checkProperty(gen) { cx, input in
            let (engine, clock, spy) = makeEngine()
            engine.handleButtonEvent(pressedCIDs: [Self.thumbCID])
            clock.advance(by: .milliseconds(input.2))
            engine.handleRawXY(deltaX: Int16(input.0), deltaY: Int16(input.1))
            engine.handleButtonEvent(pressedCIDs: [])
            try cx.assert(spy.snapshot() == ["click"])
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func timedDragFiresOnlyItsDirection() throws {
        let gen = Gen.tuple(
            Gen.int(in: 0 ... 3),
            Gen.int(in: 200 ... 500),
            Gen.int(in: 200 ... 400)
        )
        try checkProperty(gen) { cx, input in
            let (engine, clock, spy) = makeEngine()
            engine.handleButtonEvent(pressedCIDs: [Self.thumbCID])
            clock.advance(by: .milliseconds(input.2))
            let magnitude = Int16(input.1)
            let (dx, dy, expected): (Int16, Int16, String) = switch input.0 {
            case 0: (-magnitude, 0, "dragLeft")
            case 1: (magnitude, 0, "dragRight")
            case 2: (0, -magnitude, "dragUp")
            default: (0, magnitude, "dragDown")
            }
            engine.handleRawXY(deltaX: dx, deltaY: dy)
            engine.handleButtonEvent(pressedCIDs: [])
            try cx.assert(spy.snapshot() == [expected])
        }
    }
}
