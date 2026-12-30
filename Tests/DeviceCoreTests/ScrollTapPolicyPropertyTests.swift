@testable import DeviceCore
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("ScrollTapPolicy properties")
struct ScrollTapPolicyPropertyTests {
    @Test(.tearProperty(maxRuns: 200))
    func decisionMatchesLifecycleRules() throws {
        let gen = Gen.tuple(Gen.bool(), Gen.bool(), Gen.bool(), Gen.bool())
        try checkProperty(gen) { cx, input in
            let enabled = input.0
            let running = input.1
            let hasOwner = input.2
            let permission = input.3
            let decision = ScrollTapPolicy.decision(
                enabled: enabled,
                running: running,
                hasOwner: hasOwner,
                permissionGranted: permission
            )
            let expected: ScrollTapPolicy.Decision
            if !enabled {
                expected = running ? .stop : .none
            } else if !running, hasOwner, permission {
                expected = .start
            } else {
                expected = .none
            }
            try cx.assert(decision == expected)
            let retry = ScrollTapPolicy.retryDecision(
                enabled: enabled,
                running: running,
                hasOwner: hasOwner,
                permissionGranted: permission
            )
            try cx.assert(retry == (enabled && !running && hasOwner && permission ? .start : .none))
        }
    }
}
