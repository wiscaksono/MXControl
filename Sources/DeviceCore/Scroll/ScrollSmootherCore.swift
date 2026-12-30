import HIDPP
import Foundation

/// Pure smoothing state machine: accumulation, interpolation, momentum and
/// sub-pixel carry. ScrollSmoother owns the timer and CGEvent posting.
struct ScrollSmootherCore: Sendable {
    struct StepResult: Equatable, Sendable {
        let emitY: Int
        let emitX: Int
        let preciseY: Double
        let preciseX: Double
        let stopped: Bool

        static let idle = StepResult(emitY: 0, emitX: 0, preciseY: 0, preciseX: 0, stopped: false)
    }

    static let deadZone: Double = 0.1
    static let momentumDeadZone: Double = 2.0
    static let thumbSmoothness: Double = 0.06
    static let thumbMomentumDecay: Double = 0.99

    var speedMultiplier: Double = 1.0
    var momentumDecay: Double = 0.92
    var thumbSpeedMultiplier: Double = 1.0
    var wheelMode: ScrollWheelMode = .ratchet
    var inputStopFrames: Int = 6

    private(set) var remainY: Double = 0
    private(set) var remainX: Double = 0
    private(set) var subPixelY: Double = 0
    private(set) var subPixelX: Double = 0
    private(set) var framesSinceInputY: Int = 0
    private(set) var framesSinceInputX: Int = 0
    private(set) var isAnimating: Bool = false

    mutating func reset() {
        remainY = 0
        remainX = 0
        subPixelY = 0
        subPixelX = 0
        framesSinceInputY = 0
        framesSinceInputX = 0
        isAnimating = false
    }

    mutating func accumulate(deltaY: Double, deltaX: Double) {
        let scaledY = deltaY * speedMultiplier
        let scaledX = deltaX * thumbSpeedMultiplier

        if scaledY != 0, remainY != 0, (scaledY > 0) != (remainY > 0) {
            remainY = scaledY
            subPixelY = 0
        } else {
            remainY += scaledY
        }
        if scaledX != 0, remainX != 0, (scaledX > 0) != (remainX > 0) {
            remainX = scaledX
            subPixelX = 0
        } else {
            remainX += scaledX
        }
        if scaledY != 0 { framesSinceInputY = 0 }
        if scaledX != 0 { framesSinceInputX = 0 }
        isAnimating = true
    }

    mutating func stepFrame() -> StepResult {
        guard isAnimating else { return .idle }

        framesSinceInputY += 1
        framesSinceInputX += 1
        let inputStoppedY = framesSinceInputY > inputStopFrames
        let inputStoppedX = framesSinceInputX > inputStopFrames

        let smoothnessY: Double = wheelMode == .freeSpin ? 0.16 : 0.22
        let effectiveDecayY: Double = wheelMode == .freeSpin
            ? min(momentumDecay + 0.06, 0.98)
            : momentumDecay

        if inputStoppedY { remainY *= effectiveDecayY }
        if inputStoppedX { remainX *= Self.thumbMomentumDecay }

        let absRemainY = abs(remainY)
        let absRemainX = abs(remainX)

        let deadY = absRemainY < Self.momentumDeadZone && inputStoppedY
        let deadX = absRemainX < Self.momentumDeadZone && inputStoppedX
        if deadY {
            remainY = 0
            subPixelY = 0
        }
        if deadX {
            remainX = 0
            subPixelX = 0
        }
        if deadY && deadX {
            isAnimating = false
            return StepResult(emitY: 0, emitX: 0, preciseY: 0, preciseX: 0, stopped: true)
        }

        if !inputStoppedY, absRemainY < Self.deadZone {
            remainY = 0
            subPixelY = 0
        }
        if !inputStoppedX, absRemainX < Self.deadZone {
            remainX = 0
            subPixelX = 0
        }

        let adaptiveY = absRemainY > 1.0
            ? smoothnessY
            : max(smoothnessY, min(1.0, 1.0 / max(absRemainY, 0.01)))
        let adaptiveX = absRemainX > 1.0
            ? Self.thumbSmoothness
            : max(Self.thumbSmoothness, min(1.0, 1.0 / max(absRemainX, 0.01)))

        let frameY = remainY * adaptiveY
        let frameX = remainX * adaptiveX
        remainY -= frameY
        remainX -= frameX
        subPixelY += frameY
        subPixelX += frameX
        let emitY = subPixelY.rounded()
        let emitX = subPixelX.rounded()
        subPixelY -= emitY
        subPixelX -= emitX

        return StepResult(
            emitY: Int(emitY),
            emitX: Int(emitX),
            preciseY: frameY,
            preciseX: frameX,
            stopped: false
        )
    }
}
