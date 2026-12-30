@testable import DeviceCore
@testable import HIDPP
import Foundation
import Testing

@Suite("DeviceManager Integration", .serialized, .scrollSerialized)
@MainActor
struct DeviceManagerIntegrationTests {
    private func makeScrollDevice() async -> DeviceFixture {
        let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S)
        let device = fixture.device
        let transport = fixture.transport
        device.features = [
            FeatureSetFeature.FeatureEntry(
                featureId: BatteryFeature.featureId,
                index: 0x08,
                type: 0
            ),
            FeatureSetFeature.FeatureEntry(
                featureId: HiResScrollFeature.featureId,
                index: 0x0A,
                type: 0
            ),
        ]
        await device.featureIndexCache.set(BatteryFeature.featureId, index: 0x08)
        await device.featureIndexCache.set(HiResScrollFeature.featureId, index: 0x0A)
        device.hiResScrollFeatureIndex = 0x0A
        let pad13 = [UInt8](repeating: 0, count: 13)
        let pad12 = [UInt8](repeating: 0, count: 12)
        transport.respond(featureIndex: 0x08, functionId: 0x01, params: [75, 4, 0] + pad13)
        transport.respond(featureIndex: 0x0A, functionId: 0x00, params: [15, 0x0C, 0, 0] + pad12)
        transport.respond(featureIndex: 0x0A, functionId: 0x01, params: [0x02, 0xAA, 0xBB] + pad13)
        transport.respond(featureIndex: 0x0A, functionId: 0x02, params: [0x00] + pad13)
        CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
        return fixture
    }

    @Test func scrollFallbackReloadsOwningDevice() async throws {
        let fixture = await makeScrollDevice()
        let device = fixture.device
        let transport = fixture.transport
        let manager = DeviceManager()
        manager.devices = [device]
        defer {
            ScrollInterceptor.shared.releaseAll()
            SettingsStore.clearSettings(for: device.settingScope)
        }

        NotificationCenter.default.post(
            name: .scrollDeviceNeedsRearm,
            object: nil,
            userInfo: ["owner": device.id]
        )
        try await Task.sleep(for: .milliseconds(250))

        let write = transport.sent.last { $0.featureIndex == 0x0A && $0.functionId == 0x02 }
        #expect(write != nil)
        #expect(((write?.params.first ?? 0) & 0x01) == 1)
        #expect(device.isFeaturesLoaded)
    }

    @Test func batteryTimeoutThenWakeReloadsDevice() async throws {
        let fixture = await makeScrollDevice()
        let device = fixture.device
        let transport = fixture.transport
        var timings = DeviceTimings()
        timings.wakeWatchInterval = .milliseconds(10)
        timings.wakePingTimeout = 0.05
        let manager = DeviceManager(timings: timings, makeTransport: { FakeDiscoveryTransport() })
        manager.devices = [device]
        defer {
            ScrollInterceptor.shared.releaseAll()
            SettingsStore.clearSettings(for: device.settingScope)
        }

        transport.shouldFail = true
        await manager.refreshAllBatteriesOnce()
        try await Task.sleep(for: .milliseconds(40))
        #expect(!transport.sent.contains { $0.featureIndex == 0x0A && $0.functionId == 0x02 })

        transport.shouldFail = false
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if transport.sent.contains(where: { $0.featureIndex == 0x0A && $0.functionId == 0x02 }) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let write = transport.sent.last { $0.featureIndex == 0x0A && $0.functionId == 0x02 }
        #expect(write != nil)
        #expect(((write?.params.first ?? 0) & 0x01) == 1)
        #expect(device.isFeaturesLoaded)
    }

    @Test func discoveryUsesInjectedTransport() async throws {
        let fake = FakeDiscoveryTransport()
        var timings = DeviceTimings()
        timings.discoverySettleDelay = .milliseconds(20)
        timings.receiverPingTimeout = 0.05
        let manager = DeviceManager(timings: timings, makeTransport: { fake })
        fake.responder = { _ in nil }

        manager.startDiscovery()
        try await Task.sleep(for: .milliseconds(30))
        #expect(fake.opened)

        let receiver = IOKitDeviceInfo(
            uid: "receiver-1",
            pid: 0xC548,
            name: "USB Receiver",
            transport: .usb,
            usagePage: 0xFF00,
            usage: 0x01
        )
        fake.setDeviceInfo(receiver)
        fake.emitReceiverMatched(receiver)

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if fake.requests.filter({ $0.featureIndex == 0x00 && $0.functionId == 0x01 }).count >= 6 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let probed = Set(
            fake.requests
                .filter { $0.featureIndex == 0x00 && $0.functionId == 0x01 }
                .map(\.deviceIndex)
        )
        #expect(probed == Set(UInt8(1) ... UInt8(6)))
        #expect(
            fake.rawReports.contains {
                $0.uid == "receiver-1"
                    && $0.bytes == [0x10, 0xFF, 0x80, 0x00, 0x00, 0x09, 0x00]
            }
        )
        #expect(manager.devices.isEmpty)
        manager.stopDiscovery()
        #expect(fake.closed)
    }
}
