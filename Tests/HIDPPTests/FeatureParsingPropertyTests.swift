@testable import HIDPP
import TearPBT
import TearPBTXCTest
import XCTest

final class FeatureParsingPropertyTests: XCTestCase {
    private static let bytesGen = Gen.array(Gen.uint8(), maxLength: 64)

    func testFeatureGettersRejectShortResponses() async {
        await assertPropertyAsync(Self.bytesGen, in: self, maxRuns: 150) { cx, params in
            let mock = { (featureIndex: UInt8, functionId: UInt8) -> MockHIDTransport in
                let transport = MockHIDTransport()
                transport.respond(featureIndex: featureIndex, functionId: functionId, params: params)
                return transport
            }
            func check(
                required: Int,
                _ call: @escaping () async throws -> Void
            ) async throws {
                if params.count >= required {
                    do {
                        try await call()
                    } catch {
                        try cx.fail("expected success for \(params.count) params: \(error)")
                    }
                } else {
                    do {
                        try await call()
                        try cx.fail("expected throw for \(params.count) params")
                    } catch HIDPPError.invalidResponse {
                        // expected
                    } catch {
                        try cx.fail("wrong error: \(error)")
                    }
                }
            }

            try await check(required: 2) {
                _ = try await BatteryFeature.getCapabilities(
                    transport: mock(0x10, 0), deviceIndex: 1, featureIndex: 0x10
                )
            }
            try await check(required: 1) {
                _ = try await BacklightFeature.getBacklightLevelCount(
                    transport: mock(0x11, 2), deviceIndex: 1, featureIndex: 0x11
                )
            }
            try await check(required: 1) {
                _ = try await DeviceNameFeature.getNameLength(
                    transport: mock(0x12, 0), deviceIndex: 1, featureIndex: 0x12
                )
            }
            try await check(required: 2) {
                _ = try await PointerSpeedFeature.getSpeed(
                    transport: mock(0x13, 0), deviceIndex: 1, featureIndex: 0x13
                )
            }
            try await check(required: 1) {
                _ = try await AdjustableDPIFeature.getSensorCount(
                    transport: mock(0x14, 0), deviceIndex: 1, featureIndex: 0x14
                )
            }
            try await check(required: 3) {
                _ = try await AdjustableDPIFeature.getSensorDPI(
                    transport: mock(0x14, 2), deviceIndex: 1, featureIndex: 0x14
                )
            }
            try await check(required: 2) {
                _ = try await RootFeature.getFeature(
                    transport: mock(0x00, 0), deviceIndex: 1, featureId: 0x0005
                )
            }
            try await check(required: 3) {
                _ = try await RootFeature.ping(
                    transport: mock(0x00, 1), deviceIndex: 1
                )
            }
            try await check(required: 1) {
                _ = try await FeatureSetFeature.getCount(
                    transport: mock(0x15, 0), deviceIndex: 1, featureIndex: 0x15
                )
            }
            try await check(required: 2) {
                _ = try await FeatureSetFeature.getFeatureId(
                    transport: mock(0x15, 1), deviceIndex: 1, featureIndex: 0x15, index: 0
                )
            }
            try await check(required: 1) {
                _ = try await HiResScrollFeature.getWheelCapability(
                    transport: mock(0x16, 0), deviceIndex: 1, featureIndex: 0x16
                )
            }
            try await check(required: 1) {
                _ = try await SpecialKeysFeature.getCount(
                    transport: mock(0x17, 0), deviceIndex: 1, featureIndex: 0x17
                )
            }
            try await check(required: 4) {
                _ = try await SpecialKeysFeature.getCtrlIdInfo(
                    transport: mock(0x17, 1), deviceIndex: 1, featureIndex: 0x17, index: 0
                )
            }
            try await check(required: 2) {
                _ = try await SpecialKeysFeature.getCtrlIdReporting(
                    transport: mock(0x17, 2), deviceIndex: 1, featureIndex: 0x17, controlId: 0x00C3
                )
            }
            try await check(required: 2) {
                _ = try await ThumbWheelFeature.getInfo(
                    transport: mock(0x18, 0), deviceIndex: 1, featureIndex: 0x18
                )
            }
        }
    }

    func testFeatureParsersHandleArbitraryPayloads() {
        assertProperty(Self.bytesGen, in: self, maxRuns: 200) { cx, params in
            // HID++ 2.0 error payloads normalize to [requestedFeature, code, ...].
            if let response = HIDPPResponse.parse(params) {
                try cx.assert(response.params.count == response.reportId.maxParams)
                try cx.assert(response.params.count >= 2)
            }

            if params.count < 3 {
                do {
                    _ = try BatteryFeature.parseInfo(params: params)
                    try cx.fail("battery parse accepted a short payload")
                } catch {}
            } else {
                let status = try BatteryFeature.parseInfo(params: params)
                try cx.assert(status.level == Int(params[0]))
                try cx.assert(status.chargingStatus == (BatteryFeature.ChargingStatus(rawValue: params[2]) ?? .discharging))
            }

            if params.count < 2 {
                do {
                    _ = try SmartShiftFeature.parseStatus(params: params)
                    try cx.fail("smart shift parse accepted a short payload")
                } catch {}
            } else {
                let status = try SmartShiftFeature.parseStatus(params: params)
                try cx.assert(status.autoDisengage == Int(params[1]))
                try cx.assert(status.wheelMode == .ratchet || status.wheelMode == .freeSpin)
            }

            let info = BacklightFeature.parseInfoEvent(params: params)
            if params.count < 4 {
                try cx.assert(info == nil)
            } else {
                try cx.assert(info?.levelCount == Int(params[0]))
                try cx.assert(info?.level == Int(params[1]))
            }

            let movement = HiResScrollFeature.parseWheelMovement(params: params)
            if params.count < 3 {
                try cx.assert(movement == nil)
            } else {
                let expected = Int16(bitPattern: (UInt16(params[1]) << 8) | UInt16(params[2]))
                try cx.assert(movement?.deltaV == expected)
            }

            let ratchet = HiResScrollFeature.parseRatchetSwitch(params: params)
            if params.isEmpty {
                try cx.assert(ratchet == nil)
            } else {
                try cx.assert(ratchet == (params[0] == 1))
            }

            let cids = SpecialKeysFeature.parseDivertedButtonsEvent(params: params)
            try cx.assert(cids.count <= params.count / 2)

            let xy = SpecialKeysFeature.parseRawXYEvent(params: params)
            if params.count < 4 {
                try cx.assert(xy.deltaX == 0 && xy.deltaY == 0)
            } else {
                let dx = Int16(bitPattern: (UInt16(params[0]) << 8) | UInt16(params[1]))
                let dy = Int16(bitPattern: (UInt16(params[2]) << 8) | UInt16(params[3]))
                try cx.assert(xy.deltaX == dx && xy.deltaY == dy)
            }
        }
    }
}
