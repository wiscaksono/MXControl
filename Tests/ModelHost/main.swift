import AppCore
import AppRuntime
import DeviceCore
import Foundation
import TearHost

// MARK: - Wire types

struct ModelAction: Codable, Sendable, Equatable {
    var op: String
    var value: Double?
}

struct ModelReply: Codable, Sendable, Equatable {
    var ok: Bool
}

struct ModelSnapshot: Codable, Sendable, Equatable {
    var route: String
    var devices: Int
    var applied: Int
}

// MARK: - Fake device

/// In-memory device service. It accepts every edit and updates its own snapshot so
/// the test can compare what the UI shows with what the device actually holds.
final class FakeDeviceService: DeviceService, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: DeviceSnapshot
    private var applied: [DeviceChange] = []
    private var scanning = false
    private var scanDelayMs = 0
    private var rejectNextApply = false

    init(snapshot: DeviceSnapshot) {
        self.snapshot = snapshot
    }

    func scan() async -> DeviceSnapshot {
        let delay = lock.withLock { scanDelayMs }
        if delay > 0 {
            lock.withLock { scanning = true }
            try? await Task.sleep(for: .milliseconds(delay))
            lock.withLock { scanning = false }
        }
        return currentSnapshot()
    }

    func scan(force: Bool) async -> DeviceSnapshot {
        await scan()
    }

    func refresh() async -> DeviceSnapshot? {
        currentSnapshot()
    }

    func apply(_ change: DeviceChange) async -> DeviceSnapshot? {
        let rejected = lock.withLock { () -> Bool in
            if scanning {
                return true
            }
            if rejectNextApply {
                rejectNextApply = false
                return true
            }
            return false
        }
        if rejected {
            return nil
        }
        return applyLocked(change)
    }

    func setRejectNextApply() {
        lock.withLock { rejectNextApply = true }
    }

    func setScanDelay(_ milliseconds: Int) {
        lock.withLock { scanDelayMs = milliseconds }
    }

    func disconnectMouse() {
        lock.withLock {
            snapshot.devices.removeAll { $0.id == DummyData.mouseID }
            snapshot.details.removeValue(forKey: DummyData.mouseID)
        }
    }

    private func applyLocked(_ change: DeviceChange) -> DeviceSnapshot? {
        lock.withLock {
            applyUnlocked(change)
        }
    }

    private func applyUnlocked(_ change: DeviceChange) -> DeviceSnapshot? {
        guard var detail = snapshot.details[change.deviceID] else { return nil }
        for sectionIndex in detail.sections.indices {
            for itemIndex in detail.sections[sectionIndex].items.indices {
                var item = detail.sections[sectionIndex].items[itemIndex]
                guard item.id == change.itemID else { continue }
                switch (item.control, change.value) {
                case let (.toggle, .bool(isOn)):
                    item.control = .toggle(isOn: isOn)
                case let (.slider(spec), .int(value)):
                    var updated = spec
                    updated.value = Double(value)
                    item.control = .slider(updated)
                case let (.slider(spec), .double(value)):
                    var updated = spec
                    updated.value = value
                    item.control = .slider(updated)
                case let (.picker(options, _), .picker(index)):
                    item.control = .picker(
                        options: options,
                        selectedIndex: min(max(index, 0), options.count - 1)
                    )
                default:
                    break
                }
                detail.sections[sectionIndex].items[itemIndex] = item
            }
        }
        snapshot.details[change.deviceID] = detail
        applied.append(change)
        return snapshot
    }

    func clearSettings() async -> DeviceSnapshot? {
        currentSnapshot()
    }

    func currentSnapshot() -> DeviceSnapshot {
        lock.withLock { snapshot }
    }

    func appliedCount() -> Int {
        lock.withLock { applied.count }
    }
}

// MARK: - Host

@MainActor
final class AppModelHost {
    let model: AppModel
    let service: FakeDeviceService

    init(ctx: HostCtx) throws {
        let service = FakeDeviceService(
            snapshot: DeviceSnapshot(devices: DummyData.devices, details: DummyData.details)
        )
        self.service = service
        model = AppModel(
            state: DummyData.initialState(),
            service: service,
            permissions: DummyPermissionsService(),
            onboarding: InMemoryOnboardingStore(finished: true),
            scanDelay: .zero,
            refreshInterval: .seconds(3600),
            editDelay: .milliseconds(1)
        )
    }

    func act(_ action: ModelAction, ctx: HostCtx) throws -> ModelReply {
        switch action.op {
        case "openMouse":
            model.handle(.openDevice(DummyData.mouseID))
        case "openKeyboard":
            model.handle(.openDevice(DummyData.keyboardID))
        case "openGeneral":
            model.handle(.openGeneral)
        case "back":
            model.handle(.back)
        case "rejectNextEdit":
            service.setRejectNextApply()
        case "slowScan":
            service.setScanDelay(150)
            model.handle(.refresh)
        case "disconnectMouse":
            service.disconnectMouse()
            NotificationCenter.default.post(name: .deviceStateChanged, object: nil)
        default:
            try applyEdit(action)
        }
        settlePendingWork()
        return ModelReply(ok: true)
    }

    private func applyEdit(_ action: ModelAction) throws {
        switch action.op {
        case "toggleSmartShift":
            model.handle(.toggle(itemID: "smartshift.active"))
        case "toggleSmoothScroll":
            model.handle(.toggle(itemID: "smooth_scroll.enabled"))
        case "toggleBacklight":
            model.handle(.toggle(itemID: "backlight.enabled"))
        case "toggleSmartShiftThenBack":
            model.handle(.toggle(itemID: "smartshift.active"))
            model.handle(.back)
        case "toggleSmoothScrollThenOpenKeyboard":
            model.handle(.toggle(itemID: "smooth_scroll.enabled"))
            model.handle(.openDevice(DummyData.keyboardID))
        case "editMouseThenKeyboard":
            model.handle(.openDevice(DummyData.mouseID))
            model.handle(.toggle(itemID: "smartshift.active"))
            model.handle(.openDevice(DummyData.keyboardID))
            model.handle(.toggle(itemID: "backlight.enabled"))
        case "setSpeed":
            model.handle(.setSlider(itemID: "smooth_scroll.speed", value: action.value ?? 3))
        case "setWheelMode":
            model.handle(.selectOption(
                itemID: "smartshift.wheel_mode",
                index: Int(action.value ?? 0)
            ))
        default:
            throw TestFailure.assert("unknown-action", "unknown action \(action.op)")
        }
    }

    func observe(ctx: HostCtx) -> ModelSnapshot? {
        ModelSnapshot(
            route: String(describing: model.state.route),
            devices: model.state.devices.count,
            applied: service.appliedCount()
        )
    }

    func close(ctx: HostCtx) throws {}

    /// Let queued MainActor tasks (the debounced edit and the fake service call) run.
    private func settlePendingWork() {
        let deadline = Date().addingTimeInterval(0.02)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
    }

    func assertInvariants() throws {
        let state = model.state
        if case let .device(id) = state.route, state.details[id] == nil {
            throw TestFailure.assert("route-device-exists", "route points at missing device \(id)")
        }
        let deviceSnapshot = service.currentSnapshot()
        for (id, deviceDetail) in deviceSnapshot.details {
            guard let shownDetail = state.details[id] else {
                throw TestFailure.assert("detail-present", "model has no detail for \(id)")
            }
            let shown = Self.signatures(of: shownDetail)
            let device = Self.signatures(of: deviceDetail)
            for itemID in Set(shown.keys).union(device.keys).sorted() {
                guard shown[itemID] == device[itemID] else {
                    throw TestFailure.assert(
                        "model-matches-device",
                        "\(id.description)/\(itemID): ui=\(shown[itemID] ?? "missing") device=\(device[itemID] ?? "missing")"
                    )
                }
            }
        }
    }

    func tick() {
        settlePendingWork()
    }

    private static func signatures(of detail: DeviceDetail) -> [String: String] {
        var result: [String: String] = [:]
        for item in detail.sections.flatMap(\.items) {
            switch item.control {
            case let .toggle(isOn):
                result[item.id] = "toggle:\(isOn)"
            case let .slider(spec):
                result[item.id] = "slider:\(spec.value)"
            case let .picker(_, selected):
                result[item.id] = "picker:\(selected)"
            case .action, .info:
                continue
            }
        }
        return result
    }
}

/// Bridges the main-actor model to the nonisolated host protocol.
final class ModelHostBox: TearHostApp, @unchecked Sendable {
    typealias Action = ModelAction
    typealias Reply = ModelReply
    typealias Snap = ModelSnapshot

    private let app: AppModelHost

    init(ctx: HostCtx) throws {
        app = try onMainActorSync { try AppModelHost(ctx: ctx) }
    }

    func act(_ action: ModelAction, ctx: HostCtx) throws -> ModelReply {
        try onMainActorSync { try app.act(action, ctx: ctx) }
    }

    func observe(ctx: HostCtx) -> ModelSnapshot? {
        try? onMainActorSync { app.observe(ctx: ctx) }
    }

    func settle(ctx: HostCtx) throws {
        try onMainActorSync { app.tick() }
    }

    func assertInvariants() throws {
        try onMainActorSync { try app.assertInvariants() }
    }
}

// MARK: - Test

struct AppModelTest: TearTest {
    typealias State = Void
    typealias Action = ModelAction

    private static let actions: [ModelAction] = [
        ModelAction(op: "openMouse"),
        ModelAction(op: "openKeyboard"),
        ModelAction(op: "openGeneral"),
        ModelAction(op: "back"),
        ModelAction(op: "toggleSmartShift"),
        ModelAction(op: "toggleSmoothScroll"),
        ModelAction(op: "toggleBacklight"),
        ModelAction(op: "setSpeed", value: 4.5),
        ModelAction(op: "setWheelMode", value: 1),
        ModelAction(op: "toggleSmartShiftThenBack"),
        ModelAction(op: "toggleSmoothScrollThenOpenKeyboard"),
        ModelAction(op: "editMouseThenKeyboard"),
        ModelAction(op: "rejectNextEdit"),
        ModelAction(op: "slowScan"),
        ModelAction(op: "disconnectMouse"),
    ]

    func info() -> TestInfo {
        TestInfo(
            id: "app-model",
            description: "UI state stays consistent with the device across navigation and debounced edits",
            maxSteps: 10
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["app": AnyTearHost(ModelHostBox.self)]
    }

    func choices(_ w: World<Void>) -> [Choice<ModelAction>] {
        Self.actions.map { .exact($0, weight: 1) }
    }

    func act(_ w: inout World<Void>, _ action: ModelAction) throws {
        _ = w.send("app", action)
    }

    func check(_ w: World<Void>) throws {
        let host = w.app("app", ModelHostBox.self)
        try host.assertInvariants()
    }
}

serveTests([
    AnyTearTest(AppModelTest()),
    AnyTearTest(DeviceHealthTest()),
    AnyTearTest(DeviceLifecycleTest()),
    AnyTearTest(TransportRegistryTest()),
    AnyTearTest(CapabilityLifecycleTest()),
])
