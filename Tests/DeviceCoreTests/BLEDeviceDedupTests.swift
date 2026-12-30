import Foundation
import Testing
@testable import DeviceCore
@testable import HIDPP

@Suite("BLE Device Dedup")
struct BLEDeviceMatcherTests {
    private func info(name: String, model: String? = nil) -> BLEPeripheralInfo {
        BLEPeripheralInfo(
            name: name,
            peripheralId: UUID(),
            batteryLevel: nil,
            manufacturer: "Logitech",
            modelNumber: model,
            firmwareRevision: nil,
            serialNumber: nil
        )
    }

    @Test func exactNameNormalizesCaseAndPunctuation() {
        #expect(BLEDeviceMatcher.matches("MX Vertical", "  mx-vertical!  "))
    }

    @Test func matchesLongMarketingNameAgainstShortHIDName() {
        #expect(
            BLEDeviceMatcher.matches(
                "MX Vertical",
                "MX Vertical Advanced Ergonomic Mouse"
            )
        )
        #expect(
            BLEDeviceMatcher.matches(
                "MX Vertical Advanced Ergonomic Mouse",
                "MX Vertical"
            )
        )
    }

    @Test func matchesModelNumberWhenGapNameDiffers() {
        let ble = info(name: "Logitech Mouse", model: "MX Vertical")
        #expect(BLEDeviceMatcher.matches(hidName: "MX Vertical", bleInfo: ble))
    }

    @Test func matchesTrackballMarketingSuffix() {
        #expect(BLEDeviceMatcher.matches("MX Ergo", "MX Ergo Wireless Trackball Mouse"))
    }

    @Test func distinctModelsStaySeparate() {
        #expect(!BLEDeviceMatcher.matches("MX Keys", "MX Keys Mini"))
        #expect(!BLEDeviceMatcher.matches("MX Master 3S", "MX Master 3"))
        #expect(!BLEDeviceMatcher.matches("MX Anywhere 3", "MX Anywhere 3S"))
        #expect(!BLEDeviceMatcher.matches("MX Vertical", "MX Master 3S"))
        #expect(!BLEDeviceMatcher.matches("", "MX Vertical"))
    }
}

private final class FakeBLEInfoSession: BLEInfoSession, @unchecked Sendable {
    let info: BLEPeripheralInfo
    let error: (any Error)?
    var onUpdate: ((BLEPeripheralInfo) -> Void)?
    private let lock = NSLock()
    private var _openCount = 0
    private var _closeCount = 0

    init(info: BLEPeripheralInfo, error: (any Error)? = nil) {
        self.info = info
        self.error = error
    }

    var openCount: Int { lock.withLock { _openCount } }
    var closeCount: Int { lock.withLock { _closeCount } }

    func open() async throws -> BLEPeripheralInfo {
        lock.withLock { _openCount += 1 }
        if let error { throw error }
        return info
    }

    func close() {
        lock.withLock { _closeCount += 1 }
    }
}

@Suite("BLE Device Dedup Manager", .serialized, .scrollSerialized)
@MainActor
struct BLEDeviceDedupManagerTests {
    private func info(
        name: String,
        model: String? = nil,
        peripheralId: UUID = UUID()
    ) -> BLEPeripheralInfo {
        BLEPeripheralInfo(
            name: name,
            peripheralId: peripheralId,
            batteryLevel: nil,
            manufacturer: "Logitech",
            modelNumber: model,
            firmwareRevision: nil,
            serialNumber: nil
        )
    }

    @Test func coreBluetoothPreReadSkipsAliasedHIDName() async {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make()
        fixture.device.name = "MX Vertical"
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .ble
        let fake = FakeBLEInfoSession(info: info(name: "MX Vertical"))

        await manager.initializeBLEDeviceViaCB(
            peripheralId: UUID(),
            name: "MX Vertical Advanced Ergonomic Mouse",
            makeInfoSession: { fake }
        )

        #expect(fake.openCount == 0)
        #expect(manager.bleDevices.isEmpty)
    }

    @Test func coreBluetoothPostReadSkipsAliasedHIDInfo() async {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make()
        fixture.device.name = "MX Vertical"
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .ble
        let info = info(name: "MX Vertical Advanced Ergonomic Mouse", model: "MX Vertical")
        let fake = FakeBLEInfoSession(info: info)

        await manager.initializeBLEDeviceViaCB(
            peripheralId: UUID(),
            name: "Unknown GAP Name",
            makeInfoSession: { fake }
        )

        #expect(fake.openCount == 1)
        #expect(fake.closeCount == 1)
        #expect(manager.bleDevices.isEmpty)
    }

    @Test func coreBluetoothOnlyDeviceIsAddedWhenNoHIDMatch() async {
        let manager = DeviceManager()
        let peripheralId = UUID()
        let info = info(
            name: "MX Vertical Advanced Ergonomic Mouse",
            model: "MX Vertical",
            peripheralId: peripheralId
        )
        let fake = FakeBLEInfoSession(info: info)

        await manager.initializeBLEDeviceViaCB(
            peripheralId: peripheralId,
            name: info.name,
            makeInfoSession: { fake }
        )

        #expect(fake.openCount == 1)
        #expect(fake.closeCount == 0)
        #expect(manager.bleDevices.count == 1)
        #expect(manager.bleDevices.first?.peripheralId == peripheralId)
    }

    @Test func aliasedCBEntryIsPurgedForHIDDevice() {
        let manager = DeviceManager()
        manager.bleDevices = [
            info(name: "MX Vertical Advanced Ergonomic Mouse"),
            info(name: "MX Keys Mini"),
        ]

        manager.removeDuplicateBLEDevice(name: "MX Vertical")

        #expect(manager.bleDevices.map(\.name) == ["MX Keys Mini"])
    }

    @Test func aliasedBLEHIDDeviceIsRemovedWhenUSBWins() {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make()
        fixture.device.name = "MX Vertical"
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .ble

        manager.removeDuplicateBLEDevice(name: "MX Vertical Advanced Ergonomic Mouse")

        #expect(manager.devices.isEmpty)
        #expect(manager.deviceTransportType[fixture.device.id] == nil)
    }

    @Test func staleUSBAliasIsEvictedWhenBLEUsesLongName() async {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make()
        fixture.device.name = "MX Vertical"
        fixture.transport.shouldFail = true
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .usb
        defer { ScrollInterceptor.shared.detachHiRes() }

        let evicted = await manager.evictStaleUSBDeviceIfDead(
            name: "MX Vertical Advanced Ergonomic Mouse"
        )

        #expect(evicted)
        #expect(manager.devices.isEmpty)
    }

    @Test func similarNameDoesNotEvictDifferentModel() async {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make()
        fixture.device.name = "MX Keys Mini"
        fixture.transport.shouldFail = false
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .usb

        _ = await manager.evictStaleUSBDeviceIfDead(name: "MX Keys")

        #expect(manager.devices.count == 1)
        #expect(manager.devices.first?.id == fixture.device.id)
    }

    @Test func snapshotHidesAliasedCoreBluetoothGhost() {
        let manager = DeviceManager()
        let fixture = DeviceFixture.make()
        fixture.device.name = "MX Vertical"
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .ble
        manager.bleDevices = [
            info(name: "MX Vertical Advanced Ergonomic Mouse", model: "MX Vertical"),
        ]
        let runtime = DeviceCoreRuntime(manager: manager)

        let snapshot = runtime.snapshot()

        #expect(snapshot.devices.map(\.name) == ["MX Vertical"])
        #expect(snapshot.details.count == 1)
    }

    @Test func snapshotKeepsCoreBluetoothOnlyDeviceWithoutGapMatch() {
        let manager = DeviceManager()
        manager.bleDevices = [
            info(name: "MX Vertical Advanced Ergonomic Mouse", model: "MX Vertical"),
        ]
        let runtime = DeviceCoreRuntime(manager: manager)

        let snapshot = runtime.snapshot()

        #expect(snapshot.devices.map(\.name) == ["MX Vertical Advanced Ergonomic Mouse"])
    }
}
