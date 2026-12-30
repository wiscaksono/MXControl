@testable import AppCore
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("AppState properties")
struct AppStatePropertyTests {
    private static let toggleIDs = ["smartshift.active", "smooth_scroll.enabled", "hires.inverted"]
    private static let sliderIDs = [
        "dpi",
        "smartshift.torque",
        "smooth_scroll.speed",
        "smooth_scroll.momentum",
        "smooth_scroll.thumb_speed",
    ]
    private static let pickerID = "smartshift.wheel_mode"

    private struct Step: Sendable {
        let op: Int
        let index: Int
        let value: Double
    }

    private static func control(_ state: AppState, _ itemID: String) -> SettingControl? {
        state.sections.flatMap(\.items).first { $0.id == itemID }?.control
    }

    @Test(.tearProperty(maxRuns: 200))
    func sliderAlwaysClampsToRange() throws {
        let gen = Gen.tuple(
            Gen.int(in: 0 ... Self.sliderIDs.count - 1),
            Gen.float64(in: -1_000_000 ... 1_000_000)
        )
        try checkProperty(gen) { cx, input in
            var state = DummyData.initialState(route: .device(DummyData.mouseID))
            let itemID = Self.sliderIDs[input.0]
            state.setSlider(itemID, to: input.1)

            guard case let .slider(spec)? = Self.control(state, itemID) else {
                try cx.fail("\(itemID) is not a slider")
            }
            try cx.assert(spec.value.isFinite)
            try cx.assert(spec.value >= spec.range.lowerBound)
            try cx.assert(spec.value <= spec.range.upperBound)
            try cx.assert(spec.value == min(
                max(input.1, spec.range.lowerBound),
                spec.range.upperBound
            ))
        }
    }

    @Test(.tearProperty(maxRuns: 200))
    func pickerSelectionAlwaysStaysInBounds() throws {
        try checkProperty(Gen.int(in: -50 ... 50)) { cx, index in
            var state = DummyData.initialState(route: .device(DummyData.mouseID))
            state.selectOption(Self.pickerID, index: index)

            guard case let .picker(options, selected)? = Self.control(state, Self.pickerID) else {
                try cx.fail("\(Self.pickerID) is not a picker")
            }
            try cx.assert(options.indices.contains(selected))
            try cx.assert(selected == min(max(index, 0), options.count - 1))
        }
    }

    @Test(.tearProperty(maxRuns: 200))
    func finishScanNeverLeavesADanglingDeviceRoute() throws {
        let gen = Gen.tuple(
            Gen.bool(),
            Gen.array(Gen.int(in: -100 ... 3000), maxLength: 8)
        )
        try checkProperty(gen) { cx, input in
            let keepsMouse = input.0
            var state = DummyData.initialState(route: .device(DummyData.mouseID))
            let devices = input.1.map { offset in
                DeviceSummary(
                    id: DeviceID(transport: .ble, unitID: UInt8(clamping: offset)),
                    name: "Device \(offset)",
                    kind: .other,
                    transport: .ble,
                    battery: BatteryState(level: 50, isCharging: false)
                )
            }
            let details = keepsMouse ? DummyData.details : [:]

            state.finishScan(devices: devices, details: details)

            if keepsMouse {
                try cx.assert(state.route == .device(DummyData.mouseID))
                try cx.assert(state.activeDetail != nil)
            } else {
                try cx.assert(state.route == .root)
                try cx.assert(state.activeDetail == nil)
            }
        }
    }

    @Test(.tearProperty(maxRuns: 200))
    func arbitraryEditSequencesKeepControlsValid() throws {
        // op code: 0 = toggle, 1 = slider, 2 = picker; index selects the item.
        let stepGen = Gen.tuple(
            Gen.int(in: 0 ... 2),
            Gen.int(in: 0 ... 10),
            Gen.float64(in: -10000 ... 10000)
        ).map { Step(op: $0.0, index: $0.1, value: $0.2) }
        try checkProperty(Gen.array(stepGen, maxLength: 25)) { cx, steps in
            var state = DummyData.initialState(route: .device(DummyData.mouseID))
            for step in steps {
                try Self.apply(step, to: &state, cx: cx)
            }
            try Self.assertControlsValid(state, cx: cx)
        }
    }

    private static func apply(
        _ step: Step,
        to state: inout AppState,
        cx: PropertyContext
    ) throws {
        switch step.op {
        case 0:
            let id = toggleIDs[step.index % toggleIDs.count]
            guard case .toggle? = control(state, id) else {
                try cx.fail("expected toggle for \(id)")
            }
            state.toggleItem(id)
        case 1:
            let id = sliderIDs[step.index % sliderIDs.count]
            guard case .slider? = control(state, id) else {
                try cx.fail("expected slider for \(id)")
            }
            state.setSlider(id, to: step.value)
        default:
            guard case .picker? = control(state, pickerID) else {
                try cx.fail("expected picker for \(pickerID)")
            }
            state.selectOption(pickerID, index: Int(step.value))
        }
    }

    private static func assertControlsValid(_ state: AppState, cx: PropertyContext) throws {
        for item in state.sections.flatMap(\.items) {
            switch item.control {
            case let .slider(spec):
                try cx.assert(spec.value.isFinite)
                try cx.assert(spec.range.contains(spec.value))
            case let .picker(options, selected):
                try cx.assert(options.indices.contains(selected))
            case .toggle:
                try cx.assert(state.settingValue(item.id) != nil)
            case .action, .info:
                break
            }
        }
    }
}
