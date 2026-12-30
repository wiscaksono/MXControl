@testable import DeviceCore
import CoreGraphics
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("ScrollPipelineState properties")
struct ScrollPipelinePropertyTests {
    private static let ownerA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private static let ownerB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    @Test(.tearProperty(maxRuns: 150))
    func ownerTransitionsKeepInvariants() throws {
        // op: 0 claim A, 1 claim B, 2 setActive A, 3 setActive B, 4 detach A,
        // 5 detach B, 6 transfer A->B, 7 transfer B->A, 8 release A, 9 release B
        let stepGen = Gen.tuple(
            Gen.int(in: 0 ... 9),
            Gen.bool(),
            Gen.uint64(in: 0 ... 5_000_000_000)
        )
        try checkProperty(Gen.array(stepGen, maxLength: 20)) { cx, steps in
            var state = ScrollPipelineState()
            for step in steps {
                let before = state
                let op = step.0
                let active = step.1
                let now = step.2
                switch op {
                case 0:
                    state.claim(owner: Self.ownerA)
                    try cx.assert(state.owner == Self.ownerA)
                    if before.owner != Self.ownerA {
                        try cx.assert(!state.hiResActive)
                    }
                case 1:
                    state.claim(owner: Self.ownerB)
                    try cx.assert(state.owner == Self.ownerB)
                    if before.owner != Self.ownerB {
                        try cx.assert(!state.hiResActive)
                    }
                case 2:
                    let changed = state.setHiResActive(active, owner: Self.ownerA, now: now)
                    if before.owner == Self.ownerA {
                        try cx.assert(state.hiResActive == active)
                        try cx.assert(changed == (before.hiResActive != active))
                        if active {
                            try cx.assert(state.lastHiResEventAt == now)
                        }
                    } else {
                        try cx.assert(state == before)
                        try cx.assert(!changed)
                    }
                case 3:
                    let changed = state.setHiResActive(active, owner: Self.ownerB, now: now)
                    if before.owner == Self.ownerB {
                        try cx.assert(state.hiResActive == active)
                        try cx.assert(changed == (before.hiResActive != active))
                    } else {
                        try cx.assert(state == before)
                        try cx.assert(!changed)
                    }
                case 4:
                    let changed = state.detachHiRes(owner: Self.ownerA)
                    if before.owner == Self.ownerA {
                        try cx.assert(!state.hiResActive)
                        try cx.assert(changed == before.hiResActive)
                    } else {
                        try cx.assert(state == before)
                        try cx.assert(!changed)
                    }
                case 5:
                    let changed = state.detachHiRes(owner: Self.ownerB)
                    if before.owner == Self.ownerB {
                        try cx.assert(!state.hiResActive)
                        try cx.assert(changed == before.hiResActive)
                    } else {
                        try cx.assert(state == before)
                        try cx.assert(!changed)
                    }
                case 6:
                    let moved = state.transferOwnership(from: Self.ownerA, to: Self.ownerB)
                    if before.owner == Self.ownerA {
                        try cx.assert(moved)
                        try cx.assert(state.owner == Self.ownerB)
                        try cx.assert(state.hiResActive == before.hiResActive)
                    } else {
                        try cx.assert(!moved)
                        try cx.assert(state == before)
                    }
                case 7:
                    let moved = state.transferOwnership(from: Self.ownerB, to: Self.ownerA)
                    if before.owner == Self.ownerB {
                        try cx.assert(moved)
                        try cx.assert(state.owner == Self.ownerA)
                        try cx.assert(state.hiResActive == before.hiResActive)
                    } else {
                        try cx.assert(!moved)
                        try cx.assert(state == before)
                    }
                case 8:
                    let released = state.releaseAll(owner: Self.ownerA)
                    if before.owner == Self.ownerA {
                        try cx.assert(released)
                        try cx.assert(state.owner == nil)
                        try cx.assert(!state.isEnabled)
                        try cx.assert(!state.hiResActive)
                    } else {
                        try cx.assert(!released)
                        try cx.assert(state == before)
                    }
                default:
                    let released = state.releaseAll(owner: Self.ownerB)
                    if before.owner == Self.ownerB {
                        try cx.assert(released)
                        try cx.assert(state.owner == nil)
                        try cx.assert(!state.isEnabled)
                    } else {
                        try cx.assert(!released)
                        try cx.assert(state == before)
                    }
                }
            }
        }
    }

    @Test(.tearProperty(maxRuns: 150))
    func nativeScrollDecisionsCoverSuppressFallbackAndPassThrough() throws {
        let gen = Gen.tuple(
            Gen.uint64(in: 0 ... 1_000_000_000),
            Gen.uint64(in: 0 ... 3_000_000_000),
            Gen.int(in: -40 ... 40),
            Gen.bool()
        )
        try checkProperty(gen) { cx, input in
            let lastEvent = input.0
            let now = input.1
            let lineY = Double(input.2) / 10.0
            let active = input.3
            var state = ScrollPipelineState()
            state.claim(owner: Self.ownerA)
            state.hiResActive = active
            state.lastHiResEventAt = lastEvent

            let before = state
            let decision = state.nativeScrollDecision(lineY: lineY, now: now)
            if !active || lineY == 0 {
                try cx.assert(decision == .passThrough)
                try cx.assert(state == before)
            } else if ScrollPipelineState.isRecentHiResEvent(lastEventAt: lastEvent, now: now) {
                try cx.assert(decision == .suppress)
                try cx.assert(state == before)
            } else {
                try cx.assert(decision == .fallback(owner: Self.ownerA))
                try cx.assert(!state.hiResActive)
                try cx.assert(state.owner == Self.ownerA)
            }
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func recordHiResEventRequiresMatchingOwner() throws {
        let gen = Gen.tuple(Gen.bool(), Gen.bool(), Gen.bool(), Gen.uint64(in: 0 ... 3_000_000_000))
        try checkProperty(gen) { cx, input in
            var state = ScrollPipelineState()
            state.isEnabled = input.0
            let hasOwner = input.1
            let matching = input.2
            let now = input.3
            state.claim(owner: Self.ownerA)
            if !hasOwner {
                state.owner = nil
            }

            let before = state
            let ownerArg: UUID? = matching ? Self.ownerA : Self.ownerB
            let tuning = state.recordHiResEvent(owner: ownerArg, now: now)
            if state.owner == nil || (state.owner != ownerArg && ownerArg != nil) {
                try cx.assert(tuning == nil)
                try cx.assert(state == before)
            } else {
                try cx.assert(tuning != nil)
                try cx.assert(state.lastHiResEventAt == now)
                if input.0 {
                    try cx.assert(state.hiResActive)
                }
            }
        }
    }

    @Test(.tearProperty(maxRuns: 200))
    func syntheticMarkerIsExact() throws {
        try checkProperty(Gen.int64()) { cx, value in
            let expected = value == ScrollPipelineState.syntheticMarker
            try cx.assert(ScrollPipelineState.isSyntheticEvent(userData: value) == expected)
        }
    }

    @Test(.tearProperty(maxRuns: 150))
    func trackpadClassificationFollowsPhaseFlags() throws {
        let flagsGen = Gen.tuple(
            Gen.int(in: 0 ... 3),
            Gen.int(in: 0 ... 3),
            Gen.bool()
        )
        try checkProperty(flagsGen) { cx, flags in
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .line,
                wheelCount: 1,
                wheel1: 1,
                wheel2: 0,
                wheel3: 0
            ) else {
                try cx.fail("could not create scroll event")
            }
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(flags.0))
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(flags.1))
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: flags.2 ? 1 : 0)
            let expected = flags.0 != 0 || flags.1 != 0 || flags.2
            try cx.assert(
                ScrollInterceptor.isTrackpadEvent(event) == expected,
                "phase=\(flags.0) momentum=\(flags.1) continuous=\(flags.2)"
            )
        }
    }
}
