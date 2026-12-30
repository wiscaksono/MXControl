@testable import DeviceCore
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("ScrollSmootherCore properties")
struct ScrollSmootherCorePropertyTests {
    private func runUntilStopped(
        _ core: inout ScrollSmootherCore,
        maxFrames: Int = 4000
    ) -> (frames: Int, emittedY: [Int], emittedX: [Int]) {
        var frames = 0
        var emittedY: [Int] = []
        var emittedX: [Int] = []
        while core.isAnimating, frames < maxFrames {
            let step = core.stepFrame()
            frames += 1
            if step.emitY != 0 { emittedY.append(step.emitY) }
            if step.emitX != 0 { emittedX.append(step.emitX) }
            if step.stopped { break }
        }
        return (frames, emittedY, emittedX)
    }

    @Test(.tearProperty(maxRuns: 100))
    func emittedScrollNeverExceedsInputAndTerminates() throws {
        let gen = Gen.tuple(
            Gen.int(in: -500 ... 500),
            Gen.int(in: -300 ... 300),
            Gen.bool()
        )
        try checkProperty(gen) { cx, input in
            var core = ScrollSmootherCore()
            core.wheelMode = input.2 ? .freeSpin : .ratchet
            core.speedMultiplier = 2.0
            core.thumbSpeedMultiplier = 1.5
            let expectedY = Double(input.0) * core.speedMultiplier
            let expectedX = Double(input.1) * core.thumbSpeedMultiplier
            core.accumulate(deltaY: Double(input.0), deltaX: Double(input.1))
            let result = runUntilStopped(&core)

            try cx.assert(result.frames < 4000, "scroll must terminate frames=\(result.frames)")
            try cx.assert(!core.isAnimating)
            let sumY = result.emittedY.reduce(0, +)
            let sumX = result.emittedX.reduce(0, +)
            let toleranceY = max(6.0, abs(expectedY) * 0.3)
            let toleranceX = max(6.0, abs(expectedX) * 0.3)
            try cx.assert(abs(Double(sumY) - expectedY) <= toleranceY, "sumY=\(sumY) expectedY=\(expectedY) frames=\(result.frames)")
            try cx.assert(abs(Double(sumX) - expectedX) <= toleranceX, "sumX=\(sumX) expectedX=\(expectedX) frames=\(result.frames)")
            try cx.assert(abs(Double(sumY)) <= abs(expectedY) + 2.0, "no overshoot Y")
            try cx.assert(abs(Double(sumX)) <= abs(expectedX) + 2.0, "no overshoot X")
            if let firstY = result.emittedY.first {
                try cx.assert((Double(firstY) > 0) == (expectedY > 0) || expectedY == 0)
            }
            if let firstX = result.emittedX.first {
                try cx.assert((Double(firstX) > 0) == (expectedX > 0) || expectedX == 0)
            }
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func reversalDiscardsOldDirection() throws {
        let gen = Gen.tuple(
            Gen.int(in: 50 ... 800),
            Gen.int(in: 1 ... 20),
            Gen.int(in: -800 ... -50)
        )
        try checkProperty(gen) { cx, input in
            var core = ScrollSmootherCore()
            core.accumulate(deltaY: Double(input.0), deltaX: 0)
            for _ in 0 ..< input.1 {
                _ = core.stepFrame()
            }
            core.accumulate(deltaY: Double(input.2), deltaX: 0)
            let result = runUntilStopped(&core)
            try cx.assert(!result.emittedY.isEmpty)
            try cx.assert(result.emittedY.allSatisfy { $0 <= 0 }, "reversal must only emit new direction")
        }
    }

    @Test(.tearProperty(maxRuns: 80))
    func freeSpinCoastsAtLeastAsLongAsRatchet() throws {
        let gen = Gen.tuple(Gen.int(in: 10 ... 400), Gen.int(in: 80 ... 98))
        try checkProperty(gen) { cx, input in
            var ratchet = ScrollSmootherCore()
            ratchet.momentumDecay = Double(input.1) / 100.0
            ratchet.wheelMode = .ratchet
            ratchet.accumulate(deltaY: Double(input.0), deltaX: 0)
            let ratchetResult = runUntilStopped(&ratchet)

            var freeSpin = ScrollSmootherCore()
            freeSpin.momentumDecay = Double(input.1) / 100.0
            freeSpin.wheelMode = .freeSpin
            freeSpin.accumulate(deltaY: Double(input.0), deltaX: 0)
            let freeSpinResult = runUntilStopped(&freeSpin)

            let freeSum = freeSpinResult.emittedY.reduce(0, +)
            let ratchetSum = ratchetResult.emittedY.reduce(0, +)
            try cx.assert(freeSpinResult.frames >= ratchetResult.frames, "freeFrames=\(freeSpinResult.frames) ratchetFrames=\(ratchetResult.frames) delta=\(input.0) momentum=\(input.1)")
            let tolerance = max(6, Int(Double(abs(input.0)) * 0.3))
            try cx.assert(abs(freeSum - input.0) <= tolerance, "freeSum=\(freeSum) expected=\(input.0)")
            try cx.assert(abs(ratchetSum - input.0) <= tolerance, "ratchetSum=\(ratchetSum) expected=\(input.0)")
        }
    }
}
