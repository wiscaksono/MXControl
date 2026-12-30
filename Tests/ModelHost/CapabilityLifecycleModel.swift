import DeviceCore
import Foundation
import HIDPP
import TearHost

struct CapabilityAction: Codable, Sendable, Equatable {
    var op: String
}

struct CapabilityReply: Codable, Sendable, Equatable {
    var ok: Bool
}

struct CapabilitySnapshot: Codable, Sendable, Equatable {
    var masterLoaded: Bool
    var keysLoaded: Bool
    var masterErrors: Int
    var keyErrors: Int
}

enum ScriptedHostsMode: Sendable {
    case primary
    case fallback
}

final class ScriptedCapabilityTransport: HIDTransport, @unchecked Sendable {
    enum Kind: Sendable {
        case mouse
        case keyboard
    }

    struct Request: Sendable {
        let featureIndex: UInt8
        let functionId: UInt8
        let params: [UInt8]
    }

    let kind: Kind
    private let lock = NSLock()
    private var requests: [Request] = []
    private var failNext = false
    private var failHostsPrimary = false
    private var echoMismatch = false
    private var delayMs = 0
    private var fnInverted = false

    init(kind: Kind) {
        self.kind = kind
    }

    func requestsSnapshot() -> [Request] {
        lock.withLock { requests }
    }

    func setFailNext(_ value: Bool) {
        lock.withLock { failNext = value }
    }

    func setEchoMismatch(_ value: Bool) {
        lock.withLock { echoMismatch = value }
    }

    func setDelay(_ milliseconds: Int) {
        lock.withLock { delayMs = milliseconds }
    }

    func setHostsFallback(_ fallback: Bool) {
        lock.withLock { failHostsPrimary = fallback }
    }

    func setFnInverted(_ inverted: Bool) {
        lock.withLock { fnInverted = inverted }
    }

    func open() async throws {}
    func close() {}

    func send(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        params: [UInt8]
    ) async throws -> HIDPPResponse {
        let state = lock.withLock { () -> (fail: Bool, delay: Int, hostsFallback: Bool) in
            requests.append(Request(
                featureIndex: featureIndex,
                functionId: functionId,
                params: params
            ))
            let fail = failNext
            failNext = false
            return (fail, delayMs, failHostsPrimary)
        }
        if state.delay > 0 {
            try? await Task.sleep(for: .milliseconds(state.delay))
        }
        if state.fail {
            throw HIDPPError.timeout
        }
        if kind == .keyboard, state.hostsFallback, featureIndex == 6 {
            throw HIDPPError.timeout
        }
        return respond(
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            params: params
        )
    }

    private func pad(_ bytes: [UInt8]) -> [UInt8] {
        var result = bytes
        if result.count < 16 {
            result += [UInt8](repeating: 0, count: 16 - result.count)
        }
        return Array(result.prefix(16))
    }

    private func respond(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        params: [UInt8]
    ) -> HIDPPResponse {
        let snapshot = lock.withLock { (echoMismatch, fnInverted) }
        var body: [UInt8] = switch kind {
        case .mouse:
            mouseResponse(
                featureIndex: featureIndex,
                functionId: functionId,
                params: params,
                echoMismatch: snapshot.0
            )
        case .keyboard:
            keyboardResponse(
                featureIndex: featureIndex,
                functionId: functionId,
                params: params,
                fnInverted: snapshot.1
            )
        }
        let raw: [UInt8] = [0x11, deviceIndex, featureIndex, (functionId << 4) | 0x01] + body
        return HIDPPResponse.parse(raw)!
    }

    private func mouseResponse(
        featureIndex: UInt8,
        functionId: UInt8,
        params: [UInt8],
        echoMismatch: Bool
    ) -> [UInt8] {
        switch (featureIndex, functionId) {
        case (3, 1):
            return pad([75, 4, 0])
        case (4, 0):
            return pad([0x01, 50, 50, 100])
        case (4, 1):
            return pad([2, 50, 50])
        case (4, 2):
            let requestedMode = params.count > 0 ? params[0] : 0
            let requestedAD = params.count > 1 ? params[1] : 0
            let requestedTorque = params.count > 2 ? params[2] : 0
            let mode: UInt8 = requestedMode == 0 ? 2 : requestedMode
            let ad: UInt8 = if echoMismatch {
                requestedAD == 0xFF ? 50 : 0xFF
            } else if requestedAD == 0 {
                50
            } else {
                requestedAD
            }
            let torque: UInt8 = requestedTorque == 0 ? 50 : requestedTorque
            return pad([mode, ad, torque])
        case (5, 0):
            return pad([15, 0x0C, 0, 0])
        case (5, 1):
            return pad([0x02, 0xAA, 0xBB])
        case (6, 0):
            return pad([1])
        case (6, 1):
            return pad([0x00, 0xC3, 0, 0, 0x60, 0, 0, 0, 0x01])
        case (6, 2):
            return pad([0x00, 0xC3])
        default:
            return pad([])
        }
    }

    private func keyboardResponse(
        featureIndex: UInt8,
        functionId: UInt8,
        params: [UInt8],
        fnInverted: Bool
    ) -> [UInt8] {
        switch (featureIndex, functionId) {
        case (3, 1):
            return pad([65, 4, 1])
        case (4, 0):
            // Backlight V2: enabled, options (manual mode 3 << 3), supported, level = 4.
            return pad([1, 0x18, 0x38, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0])
        case (4, 2):
            return pad([9])
        case (5, 0):
            return pad([fnInverted ? 1 : 0])
        case (6, 0):
            return pad([0x00, 0x00, 3, 1])
        case (6, 1):
            let host = params.first ?? 0
            return pad([host, 1, 2, 0, 0, 0])
        case (7, 0):
            return pad([4, 1])
        default:
            return pad([])
        }
    }
}

@MainActor
final class CapabilityLifecycleHost {
    private let mouseTransport = ScriptedCapabilityTransport(kind: .mouse)
    private let keyboardTransport = ScriptedCapabilityTransport(kind: .keyboard)
    private let master: CapabilityLifecycleHarness
    private let keys: CapabilityLifecycleHarness
    private var prepared = false

    private var lastOp = ""
    private var expectedEchoActive: Bool?
    private var savedBeforeFail: Bool?
    private var savedBeforeEditDuringLoad: Bool?
    private var editDuringLoadWasLoaded = false

    init(deviceIndex: UInt8) throws {
        master = try CapabilityLifecycleHarness(
            descriptorID: "mx-master-3s",
            deviceIndex: deviceIndex,
            transport: mouseTransport
        )
        keys = try CapabilityLifecycleHarness(
            descriptorID: "mx-keys-mini",
            deviceIndex: deviceIndex,
            transport: keyboardTransport
        )
        master.clearSettings()
        keys.clearSettings()
    }

    func close() {
        master.clearSettings()
        keys.clearSettings()
    }

    private func ensurePrepared() {
        guard !prepared else { return }
        prepared = true
        run {
            await self.master.configure(features: [
                CapabilityFeatureFixture(featureId: 0x1004, index: 3),
                CapabilityFeatureFixture(featureId: 0x2111, index: 4),
                CapabilityFeatureFixture(featureId: 0x2121, index: 5),
                CapabilityFeatureFixture(featureId: 0x1B04, index: 6),
            ])
            await self.keys.configure(features: [
                CapabilityFeatureFixture(featureId: 0x1004, index: 3),
                CapabilityFeatureFixture(featureId: 0x1982, index: 4),
                CapabilityFeatureFixture(featureId: 0x40A2, index: 5),
                CapabilityFeatureFixture(featureId: 0x1815, index: 6),
                CapabilityFeatureFixture(featureId: 0x1814, index: 7),
            ])
        }
    }

    func act(_ action: CapabilityAction) throws {
        ensurePrepared()
        lastOp = action.op
        switch action.op {
        case "loadMaster":
            run { await self.master.loadAll() }
            pump(40)
        case "toggleSmartShift":
            let current = master.toggle("smartshift.active") ?? true
            master.setToggle("smartshift.active", !current)
            run { await self.master.commit("smartshift.active") }
            pump(20)
        case "echoMismatch":
            let current = master.toggle("smartshift.active") ?? true
            let requested = !current
            master.setToggle("smartshift.active", requested)
            mouseTransport.setEchoMismatch(true)
            run { await self.master.commit("smartshift.active") }
            mouseTransport.setEchoMismatch(false)
            pump(20)
            expectedEchoActive = !requested
        case "failCommit":
            savedBeforeFail = master.savedBoolPref("smartshift.active")
            let current = master.toggle("smartshift.active") ?? true
            master.setToggle("smartshift.active", !current)
            mouseTransport.setFailNext(true)
            run { await self.master.commit("smartshift.active") }
            pump(20)
        case "rapidHiRes":
            if !master.isFeaturesLoaded {
                run { await self.master.loadAll() }
                pump(40)
            }
            mouseTransport.setDelay(8)
            master.setToggle("smooth_scroll.enabled", false)
            run { await self.master.commit("smooth_scroll.enabled") }
            master.setToggle("smooth_scroll.enabled", true)
            run { await self.master.commit("smooth_scroll.enabled") }
            pump(120)
            mouseTransport.setDelay(0)
        case "loadKeys":
            run { await self.keys.loadAll() }
            pump(40)
        case "keysCommitBacklight":
            run { await self.keys.load("backlight.enabled") }
            pump(20)
            keys.setToggle("backlight.enabled", true)
            keys.setInt("backlight.level", 5)
            run { await self.keys.commit("backlight.enabled") }
            pump(20)
        case "fnLegacy":
            keys.clearSettings()
            keys.saveBoolPref("fn.inverted", true)
            keyboardTransport.setFnInverted(false)
            run { await self.keys.load("fn.standard_keys") }
            pump(20)
        case "hostsPrimary":
            keyboardTransport.setHostsFallback(false)
            run { await self.keys.load("hosts") }
            pump(20)
        case "hostsFallback":
            keyboardTransport.setHostsFallback(true)
            run { await self.keys.load("hosts") }
            pump(20)
        case "editDuringLoad":
            savedBeforeEditDuringLoad = master.savedBoolPref("smooth_scroll.enabled")
            mouseTransport.setDelay(6)
            var done = false
            Task { @MainActor in
                await self.master.loadAll()
                done = true
            }
            pump(10)
            master.setToggle("smooth_scroll.enabled", false)
            let deadline = Date().addingTimeInterval(2)
            while !done, Date() < deadline {
                pump(5)
            }
            mouseTransport.setDelay(0)
            editDuringLoadWasLoaded = master.isFeaturesLoaded && done
            pump(20)
        default:
            throw TestFailure.assert("unknown-action", "unknown action \(action.op)")
        }
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        var done = false
        Task { @MainActor in
            await work()
            done = true
        }
        let deadline = Date().addingTimeInterval(2)
        while !done, Date() < deadline {
            pump(1)
        }
    }

    func observe() -> CapabilitySnapshot {
        CapabilitySnapshot(
            masterLoaded: master.isFeaturesLoaded,
            keysLoaded: keys.isFeaturesLoaded,
            masterErrors: master.loadErrors.count,
            keyErrors: keys.loadErrors.count
        )
    }

    func checkInvariants() throws {
        try assert(
            master.loadErrors.isEmpty,
            "master-no-load-errors",
            master.loadErrors.joined(separator: ";")
        )
        try assert(
            keys.loadErrors.isEmpty,
            "keys-no-load-errors",
            keys.loadErrors.joined(separator: ";")
        )
        if keys.hostCount > 0 {
            try assert(
                (0 ..< keys.hostCount).contains(keys.currentHostIndex),
                "host-index-in-range",
                "current=\(keys.currentHostIndex) count=\(keys.hostCount)"
            )
        }
        if let level = keys.intValue("backlight.level") {
            try assert((0 ... 8).contains(level), "backlight-level-range", "\(level)")
        }
        switch lastOp {
        case "toggleSmartShift":
            try assert(
                master.savedBoolPref("smartshift.active") == master.toggle("smartshift.active"),
                "toggle-persists-echo"
            )
        case "echoMismatch":
            if let expected = expectedEchoActive {
                try assert(master.toggle("smartshift.active") == expected, "echo-wins-ui")
                try assert(master.savedBoolPref("smartshift.active") == expected, "echo-wins-pref")
            }
        case "failCommit":
            try assert(
                master.savedBoolPref("smartshift.active") == savedBeforeFail,
                "failed-commit-does-not-persist"
            )
        case "rapidHiRes":
            let lastTarget = mouseTransport.requestsSnapshot()
                .last { $0.featureIndex == 5 && $0.functionId == 0x02 }
            try assert(lastTarget != nil, "rapid-hires-wrote-target")
            try assert(((lastTarget?.params.first ?? 0) & 0x01) == 1, "rapid-hires-last-wins")
        case "keysCommitBacklight":
            try assert(keys.savedBoolPref("backlight.enabled") == true, "backlight-enabled-saved")
            try assert(keys.savedIntPref("backlight.level") == 5, "backlight-level-saved")
            let lastWrite = keyboardTransport.requestsSnapshot()
                .last { $0.featureIndex == 4 && $0.functionId == 0x01 }
            try assert(lastWrite?.params.first == 1, "backlight-write-enabled")
            try assert(lastWrite?.params.count ?? 0 >= 4, "backlight-write-params")
        case "fnLegacy":
            try assert(keys.toggle("fn.standard_keys") == false, "fn-legacy-standard-sense")
            let lastWrite = keyboardTransport.requestsSnapshot()
                .last { $0.featureIndex == 5 && $0.functionId == 0x01 }
            try assert(lastWrite?.params.first == 1, "fn-legacy-writes-inverted")
        case "hostsFallback":
            try assert(keys.hostCount == 4, "hosts-fallback-count", "\(keys.hostCount)")
            try assert(keys.currentHostIndex == 1, "hosts-fallback-current")
            try assert(
                keys.hostEntries.count == 4 && keys.hostEntries
                    .allSatisfy { $0.contains(":Slot ") },
                "hosts-fallback-names",
                keys.hostEntries.joined(separator: ",")
            )
        case "hostsPrimary":
            try assert(keys.hostCount == 3, "hosts-primary-count", "\(keys.hostCount)")
            try assert(keys.currentHostIndex == 1, "hosts-primary-current")
        case "editDuringLoad":
            try assert(editDuringLoadWasLoaded, "edit-during-load-completes")
            try assert(
                master.savedBoolPref("smooth_scroll.enabled") == savedBeforeEditDuringLoad,
                "edit-during-load-keeps-pref"
            )
        default:
            break
        }
    }

    private func pump(_ milliseconds: Int) {
        let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
    }
}

final class CapabilityLifecycleHostBox: TearHostApp, @unchecked Sendable {
    typealias Action = CapabilityAction
    typealias Reply = CapabilityReply
    typealias Snap = CapabilitySnapshot

    private let app: CapabilityLifecycleHost

    init(ctx: HostCtx) throws {
        let deviceIndex = UInt8(truncatingIfNeeded: ctx.seed)
        app = try onMainActorSync { try CapabilityLifecycleHost(deviceIndex: deviceIndex) }
    }

    func act(_ action: CapabilityAction, ctx: HostCtx) throws -> CapabilityReply {
        try onMainActorSync { try app.act(action) }
        return CapabilityReply(ok: true)
    }

    func observe(ctx: HostCtx) -> CapabilitySnapshot? {
        try? onMainActorSync { app.observe() }
    }

    func close(ctx: HostCtx) throws {
        try onMainActorSync { app.close() }
    }

    func checkInvariants() throws {
        try onMainActorSync { try app.checkInvariants() }
    }
}

struct CapabilityLifecycleTest: TearTest {
    typealias State = Void
    typealias Action = CapabilityAction

    private static let actions = [
        "loadMaster", "toggleSmartShift", "echoMismatch", "failCommit", "rapidHiRes",
        "loadKeys", "keysCommitBacklight", "fnLegacy", "hostsPrimary", "hostsFallback",
        "editDuringLoad",
    ]

    func info() -> TestInfo {
        TestInfo(
            id: "capability-lifecycle",
            description: "capability load/commit, echo mismatch, fallbacks and migration",
            maxSteps: 14
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["capability-lifecycle": AnyTearHost(CapabilityLifecycleHostBox.self)]
    }

    func choices(_ w: World<Void>) -> [Choice<CapabilityAction>] {
        Self.actions.map { .exact(CapabilityAction(op: $0), weight: 1) }
    }

    func act(_ w: inout World<Void>, _ action: CapabilityAction) throws {
        _ = w.send("capability-lifecycle", action)
    }

    func check(_ w: World<Void>) throws {
        let host = w.app("capability-lifecycle", CapabilityLifecycleHostBox.self)
        try host.checkInvariants()
    }
}
