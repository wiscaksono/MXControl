@testable import DeviceCore
@testable import HIDPP
import Foundation
import Testing

@Suite("Device Wake Recovery", .scrollSerialized)
@MainActor
struct DeviceWakeTests {
    private final class Box: @unchecked Sendable {
        var owner: UUID?
    }

    @Test func batteryRefreshReportsReachability() async throws {
        let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxKeysMini)
        let device = fixture.device
        let transport = fixture.transport
        device.features = [
            FeatureSetFeature.FeatureEntry(
                featureId: BatteryFeature.featureId,
                index: 0x08,
                type: 0
            ),
        ]
        await device.featureIndexCache.set(BatteryFeature.featureId, index: 0x08)
        let pad = [UInt8](repeating: 0, count: 13)
        transport.respond(featureIndex: 0x08, functionId: 0x01, params: [75, 4, 1] + pad)

        let reachable = await device.refreshBattery()
        #expect(reachable)
        #expect(device.battery.level == 75)
        #expect(device.battery.charging)
        #expect(device.loadErrors.isEmpty)

        transport.shouldFail = true
        let asleep = await device.refreshBattery()
        #expect(!asleep)
        #expect(device.loadErrors.isEmpty)
    }

    @Test func reloadAfterWakeReloadsDeviceCapabilities() async throws {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxKeysMini)
        let device = fixture.device
        let transport = fixture.transport
        device.features = [
            FeatureSetFeature.FeatureEntry(
                featureId: BatteryFeature.featureId,
                index: 0x08,
                type: 0
            ),
        ]
        await device.featureIndexCache.set(BatteryFeature.featureId, index: 0x08)
        let pad = [UInt8](repeating: 0, count: 13)
        transport.respond(featureIndex: 0x08, functionId: 0x01, params: [85, 4, 0] + pad)
        manager.devices = [device]
        manager.deviceTransportType[device.id] = .usb

        await manager.reloadDeviceAfterWake(deviceID: device.id, reason: "test")

        #expect(device.isFeaturesLoaded)
        #expect(device.battery.level == 85)
    }

    @Test func scrollFallbackNotifiesOwningDevice() {
        let owner = UUID()
        let box = Box()
        let token = NotificationCenter.default.addObserver(
            forName: .scrollDeviceNeedsRearm,
            object: nil,
            queue: nil
        ) { note in
            box.owner = note.userInfo?["owner"] as? UUID
        }
        defer { NotificationCenter.default.removeObserver(token) }

        ScrollInterceptor.notifyNeedsRearm(owner: owner)
        #expect(box.owner == owner)
    }
}
