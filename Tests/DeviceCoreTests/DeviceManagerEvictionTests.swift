import Foundation
import Testing
@testable import DeviceCore
@testable import HIDPP

/// Mode-switch eviction: a device that leaves the Bolt receiver for BLE
/// must not be dedup-blocked by its stale USB entry.
@Suite("DeviceManager BLE Eviction", .serialized, .scrollSerialized)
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
        defer { ScrollInterceptor.shared.detachHiRes() }
        let (manager, fixture) = makeManager(failing: true)
        ScrollInterceptor.shared.hiResActive = true

        let evicted = await manager.evictStaleUSBDeviceIfDead(name: "MX Keys Mini")

        #expect(evicted == true)
        #expect(manager.devices.isEmpty)
        #expect(manager.deviceTransportType[fixture.device.id] == nil)
        // A stale host's hi-res state must not keep suppressing native scroll.
        #expect(ScrollInterceptor.shared.hiResActive == false)
    }

    @Test func aliveUSBDeviceKeepsPreference() async {
        defer { ScrollInterceptor.shared.detachHiRes() }
        let (manager, fixture) = makeManager(failing: false)
        ScrollInterceptor.shared.hiResActive = true

        let evicted = await manager.evictStaleUSBDeviceIfDead(name: "MX Keys Mini")

        #expect(evicted == false)
        #expect(manager.devices.count == 1)
        #expect(manager.devices.first?.id == fixture.device.id)
        #expect(ScrollInterceptor.shared.hiResActive == true)
    }

    @Test func unknownNameLetsBLEProceed() async {
        let (manager, _) = makeManager(failing: true)

        let evicted = await manager.evictStaleUSBDeviceIfDead(name: "MX Master 3S")

        #expect(evicted == true)
    }

    @Test func staleOwnerCannotOverrideNewOwner() {
        defer { ScrollInterceptor.shared.releaseAll() }
        ScrollInterceptor.shared.releaseAll()
        let oldOwner = UUID()
        let newOwner = UUID()

        ScrollInterceptor.shared.claim(owner: oldOwner)
        ScrollInterceptor.shared.setHiResActive(true, owner: oldOwner)
        #expect(ScrollInterceptor.shared.hiResActive)

        ScrollInterceptor.shared.claim(owner: newOwner)
        #expect(!ScrollInterceptor.shared.hiResActive)

        // A late callback from the previous device is ignored.
        ScrollInterceptor.shared.setHiResActive(true, owner: oldOwner)
        #expect(!ScrollInterceptor.shared.hiResActive)

        ScrollInterceptor.shared.setHiResActive(true, owner: newOwner)
        #expect(ScrollInterceptor.shared.hiResActive)
    }

    @Test func pingWaitsForKeyboardsSlowWake() async {
        let (manager, fixture) = makeManager(failing: false)
        fixture.transport.responseDelay = .milliseconds(700)

        let alive = await manager.pingDevice(fixture.device)

        #expect(alive)
    }

    @Test func scrollOwnerSettingsStayIsolated() {
        defer { ScrollInterceptor.shared.releaseAll() }
        ScrollInterceptor.shared.releaseAll()
        let oldOwner = UUID()
        let newOwner = UUID()

        ScrollInterceptor.shared.claim(owner: newOwner)
        ScrollInterceptor.shared.setWheelMode(.freeSpin, owner: oldOwner)
        #expect(ScrollInterceptor.shared.wheelMode == .ratchet)

        ScrollInterceptor.shared.setWheelMode(.freeSpin, owner: newOwner)
        #expect(ScrollInterceptor.shared.wheelMode == .freeSpin)
        ScrollInterceptor.shared.releaseAll()
        #expect(ScrollInterceptor.shared.ownerID == nil)
    }

    @Test func hiResActivityExpiresWithoutWheelData() {
        defer { ScrollInterceptor.shared.releaseAll() }
        ScrollInterceptor.shared.releaseAll()
        let owner = UUID()
        ScrollInterceptor.shared.claim(owner: owner)
        ScrollInterceptor.shared.setHiResActive(true, owner: owner)

        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        #expect(ScrollInterceptor.shared.hasRecentHiResActivity(now: now))
        #expect(!ScrollInterceptor.shared.hasRecentHiResActivity(now: now + 2_000_000_000))

        ScrollInterceptor.shared.detachHiRes(owner: owner)
        #expect(!ScrollInterceptor.shared.hasRecentHiResActivity(now: now))
    }

    @Test func resetHiResTargetStillWritesForInactiveSession() async {
        let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S)
        let device = fixture.device
        device.hiResScrollFeatureIndex = 0x0A
        device.isSessionActive = false

        await device.resetHiResTarget()

        let write = fixture.transport.sent.first {
            $0.featureIndex == 0x0A && $0.functionId == 0x02
        }
        #expect(write != nil)
    }

    @Test func hiResLoadFailureClearsStaleInterceptorState() async {
        defer { ScrollInterceptor.shared.detachHiRes() }
        ScrollInterceptor.shared.hiResActive = true

        let fixture = DeviceFixture.make(descriptor: DeviceDescriptors.mxMaster3S)
        let device = fixture.device
        device.features = [
            FeatureSetFeature.FeatureEntry(
                featureId: HiResScrollFeature.featureId,
                index: 0x0A,
                type: 0
            ),
        ]
        await device.featureIndexCache.set(HiResScrollFeature.featureId, index: 0x0A)
        fixture.transport.shouldFail = true

        await device.scrollBehavior?.load()

        #expect(ScrollInterceptor.shared.hiResActive == false)
        #expect(device.loadErrors.contains { $0.hasPrefix("HiResScroll:") })
    }
}
