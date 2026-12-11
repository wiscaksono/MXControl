import Foundation
import Testing
@testable import DeviceCore
@testable import HIDPP

/// Mode-switch eviction: a device that leaves the Bolt receiver for BLE
/// must not be dedup-blocked by its stale USB entry.
@Suite("DeviceManager BLE Eviction")
@MainActor
struct DeviceManagerEvictionTests {

    private func makeManager(failing: Bool) -> (manager: DeviceManager, fixture: DeviceFixture) {
        let fixture = DeviceFixture.make() // MX Keys Mini, index 1
        fixture.device.name = "MX Keys Mini"
        fixture.transport.shouldFail = failing
        let manager = DeviceManager()
        manager.devices = [fixture.device]
        manager.deviceTransportType[fixture.device.id] = .usb
        return (manager, fixture)
    }

    @Test func deadUSBDeviceIsEvicted() async {
        let (manager, fixture) = makeManager(failing: true)

        let evicted = await manager.evictStaleUSBDeviceIfDead(name: "MX Keys Mini")

        #expect(evicted == true)
        #expect(manager.devices.isEmpty)
        #expect(manager.deviceTransportType[fixture.device.id] == nil)
    }

    @Test func aliveUSBDeviceKeepsPreference() async {
        let (manager, fixture) = makeManager(failing: false)

        let evicted = await manager.evictStaleUSBDeviceIfDead(name: "MX Keys Mini")

        #expect(evicted == false)
        #expect(manager.devices.count == 1)
        #expect(manager.devices.first?.id == fixture.device.id)
    }

    @Test func unknownNameLetsBLEProceed() async {
        let (manager, _) = makeManager(failing: true)

        let evicted = await manager.evictStaleUSBDeviceIfDead(name: "MX Master 3S")

        #expect(evicted == true)
    }
}
