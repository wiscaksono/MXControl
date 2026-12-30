@testable import DeviceCore
@testable import HIDPP
import Foundation
import TearPBT
import TearPBTSwiftTesting
import Testing

@Suite("Capability properties", .serialized, .scrollSerialized)
@MainActor
struct CapabilityPropertyTests {
    @Test(.tearProperty(maxRuns: 100))
    func loadedDPIAlwaysClampsAndSnapsToStep() async throws {
        try await checkPropertyAsync(Gen.int(in: -2000 ... 20000)) { cx, saved in
            let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S, deviceIndex: 0x02)
            let device = fixture.device
            let transport = fixture.transport
            device.features = [
                FeatureSetFeature.FeatureEntry(
                    featureId: AdjustableDPIFeature.featureId,
                    index: 0x05,
                    type: 0
                ),
            ]
            await device.featureIndexCache.set(AdjustableDPIFeature.featureId, index: 0x05)
            let pad8 = [UInt8](repeating: 0, count: 8)
            let pad13 = [UInt8](repeating: 0, count: 13)
            // Range 200...8000, step 50 (indicator 0x2000).
            transport.respond(
                featureIndex: 0x05,
                functionId: 0x01,
                params: [0x00, 0xC8, 0x20, 0x32, 0x1F, 0x40, 0x00, 0x00] + pad8
            )
            // Current and default 1000.
            transport.respond(
                featureIndex: 0x05,
                functionId: 0x02,
                params: [0x00, 0x03, 0xE8, 0x03, 0xE8] + pad13
            )
            transport.respond(featureIndex: 0x05, functionId: 0x03, params: [0x00] + pad13)

            CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
            let scope = device.settingScope
            SettingsStore.clearSettings(for: scope)
            defer { SettingsStore.clearSettings(for: scope) }
            SettingsStore.saveValue(saved, CapabilityID.dpi, scope: scope)

            await CapabilityHandlers.load(.dpi, on: device)

            guard let write = transport.sent.last(where: { $0.functionId == 0x03 }),
                  write.params.count >= 3
            else {
                try cx.fail("expected a DPI write")
            }
            let sent = (Int(write.params[1]) << 8) | Int(write.params[2])
            let expected = min(max(saved, 200), 8000) / 50 * 50
            try cx.assert(sent == expected)
            try cx.assert(device.ints[CapabilityID.dpi]?.value == expected)
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func dpiCommitPersistsClampedSnappedValue() async throws {
        try await checkPropertyAsync(Gen.int(in: -2000 ... 20000)) { cx, requested in
            let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S, deviceIndex: 0x02)
            let device = fixture.device
            let transport = fixture.transport
            device.features = [
                FeatureSetFeature.FeatureEntry(
                    featureId: AdjustableDPIFeature.featureId,
                    index: 0x05,
                    type: 0
                ),
            ]
            await device.featureIndexCache.set(AdjustableDPIFeature.featureId, index: 0x05)
            transport.respond(
                featureIndex: 0x05,
                functionId: 0x03,
                params: [0x00] + [UInt8](repeating: 0, count: 13)
            )
            CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
            let scope = device.settingScope
            SettingsStore.clearSettings(for: scope)
            defer { SettingsStore.clearSettings(for: scope) }
            device.ints[CapabilityID.dpi]?.range = 200 ... 8000
            device.ints[CapabilityID.dpi]?.step = 50
            device.ints[CapabilityID.dpi]?.value = requested

            await CapabilityHandlers.commit(.dpi, on: device)

            guard let write = transport.sent.last(where: { $0.functionId == 0x03 }),
                  write.params.count >= 3
            else {
                try cx.fail("expected a DPI write")
            }
            let sent = (Int(write.params[1]) << 8) | Int(write.params[2])
            let expected = min(max(requested, 200), 8000) / 50 * 50
            try cx.assert(sent == expected)
            try cx.assert(device.ints[CapabilityID.dpi]?.value == expected)
            let saved: Int? = SettingsStore.savedValue(CapabilityID.dpi, scope: scope)
            try cx.assert(saved == expected)
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func clearingOneScopeNeverTouchesAnother() throws {
        let gen = Gen.tuple(Gen.int(in: -10_000 ... 10_000), Gen.bool())
        try checkProperty(gen) { cx, input in
            let scopeA = "scopeA-\(UUID().uuidString)"
            let scopeB = "scopeB-\(UUID().uuidString)"
            defer {
                SettingsStore.clearSettings(for: scopeA)
                SettingsStore.clearSettings(for: scopeB)
            }
            SettingsStore.saveValue(input.0, CapabilityID.dpi, scope: scopeA)
            SettingsStore.saveValue(input.1, CapabilityID.smoothScrollEnabled, scope: scopeB)

            SettingsStore.clearSettings(for: scopeA)

            let cleared: Int? = SettingsStore.savedValue(CapabilityID.dpi, scope: scopeA)
            let kept: Bool? = SettingsStore.savedValue(
                CapabilityID.smoothScrollEnabled,
                scope: scopeB
            )
            try cx.assert(cleared == nil)
            try cx.assert(kept == input.1)
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func thumbWheelCommitPreservesReportingMode() async throws {
        let gen = Gen.tuple(Gen.bool(), Gen.bool())
        try await checkPropertyAsync(gen) { cx, input in
            let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S, deviceIndex: 0x02)
            let device = fixture.device
            let transport = fixture.transport
            device.features = [
                FeatureSetFeature.FeatureEntry(
                    featureId: ThumbWheelFeature.featureId,
                    index: 0x0C,
                    type: 0
                ),
            ]
            await device.featureIndexCache.set(ThumbWheelFeature.featureId, index: 0x0C)
            transport.respond(
                featureIndex: 0x0C,
                functionId: 0x02,
                params: [0x00] + [UInt8](repeating: 0, count: 13)
            )
            CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
            let scope = device.settingScope
            SettingsStore.clearSettings(for: scope)
            defer { SettingsStore.clearSettings(for: scope) }
            let diverted = input.0
            let inverted = input.1
            device.thumbDiverted = diverted
            device.toggles[CapabilityID.thumbWheelInverted]?.value = inverted

            await CapabilityHandlers.commit(.thumbWheelInverted, on: device)

            guard let write = transport.sent.last(where: { $0.functionId == 0x02 }),
                  write.params.count >= 2
            else {
                try cx.fail("expected a thumb wheel write")
            }
            try cx.assert(write.params[0] == (diverted ? 1 : 0))
            try cx.assert(write.params[1] == (inverted ? 1 : 0))
            let saved: Bool? = SettingsStore.savedValue(
                CapabilityID.thumbWheelInverted,
                scope: scope
            )
            try cx.assert(saved == inverted)
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func backlightCommitPersistsOnlyAfterDeviceWriteSucceeds() async throws {
        let gen = Gen.tuple(Gen.bool(), Gen.int(in: 0 ... 8), Gen.bool())
        try await checkPropertyAsync(gen) { cx, input in
            let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxKeysMini, deviceIndex: 0x02)
            let device = fixture.device
            let transport = fixture.transport
            device.features = [
                FeatureSetFeature.FeatureEntry(
                    featureId: BacklightFeature.featureIdV3,
                    index: 0x09,
                    type: 0
                ),
            ]
            await device.featureIndexCache.set(BacklightFeature.featureIdV3, index: 0x09)
            let pad13 = [UInt8](repeating: 0, count: 13)
            transport.respond(featureIndex: 0x09, functionId: 0x01, params: [0x00] + pad13)
            CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
            device.backlightFid = BacklightFeature.featureIdV3
            let scope = device.settingScope
            SettingsStore.clearSettings(for: scope)
            defer { SettingsStore.clearSettings(for: scope) }
            let enabled = input.0
            let level = input.1
            let fails = input.2
            let oldEnabled: Bool? = SettingsStore.savedValue(
                CapabilityID.backlightEnabled,
                scope: scope
            )
            device.toggles[CapabilityID.backlightEnabled]?.value = enabled
            device.ints[CapabilityID.backlightLevel]?.value = level
            transport.shouldFail = fails

            await CapabilityHandlers.commit(.backlightEnabled, on: device)

            let savedEnabled: Bool? = SettingsStore.savedValue(
                CapabilityID.backlightEnabled,
                scope: scope
            )
            let savedLevel: Int? = SettingsStore.savedValue(
                CapabilityID.backlightLevel,
                scope: scope
            )
            if fails {
                try cx.assert(savedEnabled == oldEnabled)
                try cx.assert(savedLevel == nil)
            } else {
                try cx.assert(savedEnabled == enabled)
                try cx.assert(savedLevel == level)
                guard let write = transport.sent.last(where: { $0.functionId == 0x01 }),
                      write.params.count >= 2
                else {
                    try cx.fail("expected a backlight write")
                }
                try cx.assert(write.params[0] == (enabled ? 1 : 0))
                try cx.assert(write.params[1] == UInt8(clamping: level))
            }
        }
    }

    @Test(.tearProperty(maxRuns: 100))
    func smartShiftToggleWritesValidThreshold() async throws {
        let gen = Gen.tuple(Gen.int(in: 1 ... 254), Gen.bool())
        try await checkPropertyAsync(gen) { cx, input in
            let threshold = input.0
            let enabled = input.1
            let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S, deviceIndex: 0x03)
            let device = fixture.device
            let transport = fixture.transport
            device.features = [
                FeatureSetFeature.FeatureEntry(
                    featureId: SmartShiftFeature.featureId,
                    index: 0x07,
                    type: 0
                ),
            ]
            await device.featureIndexCache.set(SmartShiftFeature.featureId, index: 0x07)
            let pad13 = [UInt8](repeating: 0, count: 13)
            let expectedAD = enabled ? threshold : 0xFF
            transport.respond(
                featureIndex: 0x07,
                functionId: 0x02,
                params: [0x02, UInt8(expectedAD), 50] + pad13
            )

            CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
            let scope = device.settingScope
            SettingsStore.clearSettings(for: scope)
            defer { SettingsStore.clearSettings(for: scope) }
            device.smartShiftFid = SmartShiftFeature.featureId
            device.smartShiftFeatureIndex = 0x07
            device.smartShiftAutoDisengage = threshold
            device.toggles[CapabilityID.smartShiftActive]?.value = enabled

            await CapabilityHandlers.commit(.smartShiftActive, on: device)

            guard let write = transport.sent.last(where: { $0.functionId == 0x02 }),
                  write.params.count >= 2
            else {
                try cx.fail("expected a SmartShift write")
            }
            try cx.assert(write.params[1] == UInt8(expectedAD))
            try cx.assert(device.toggles[CapabilityID.smartShiftActive]?.value == enabled)
            let saved: Bool? = SettingsStore.savedValue(CapabilityID.smartShiftActive, scope: scope)
            try cx.assert(saved == enabled)
        }
    }
}
