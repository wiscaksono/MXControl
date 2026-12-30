import DeviceCore
import Foundation
import HIDPP
import TearHost

struct LifecycleAction: Codable, Sendable, Equatable {
    var op: String
}

struct LifecycleReply: Codable, Sendable, Equatable {
    var ok: Bool
}

struct LifecycleSnapshot: Codable, Sendable, Equatable {
    var devices: Int
    var scanning: Bool
}

/// Scripted Bolt/Unifying receiver + one MX Master 3S on receiver index 2 and
/// the same device directly over BLE. Supports sleep, delays and callbacks.
final class ScriptedTransport: DiscoveryTransport, @unchecked Sendable {
    struct Request: Sendable {
        let targetUID: String?
        let deviceIndex: UInt8
        let featureIndex: UInt8
        let functionId: UInt8
        let params: [UInt8]
    }

    let receiverUID = "receiver-1"
    let bleUID = "ble-1"

    var onReceiverMatched: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onBLEDeviceMatched: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onDeviceRemoved: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onBLEDeviceOpened: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onBLEDeviceReconnected: (@Sendable (String) -> Void)?
    var onBLEDeviceLost: (@Sendable (IOKitDeviceInfo) -> Void)?
    var notificationHandler: (@Sendable (String, UInt8, UInt8, UInt8, [UInt8]) -> Void)?

    private let lock = NSLock()
    private var usbAwake = true
    private var bleAwake = true
    private var usbAttached = false
    private var bleAttached = false
    private var delayMs = 0
    private var requests: [Request] = []
    private var rawReports: [(uid: String, bytes: [UInt8])] = []
    private var open = false
    private var keyboardAttached = false
    private(set) var hasMatchedBLE = false

    let receiverInfo = IOKitDeviceInfo(
        uid: "receiver-1",
        pid: 0xC548,
        name: "USB Receiver",
        transport: .usb,
        usagePage: 0xFF00,
        usage: 0x01
    )
    let bleInfo = IOKitDeviceInfo(
        uid: "ble-1",
        pid: 0xB034,
        name: "MX Master 3S",
        transport: .ble,
        usagePage: 0xFF43,
        usage: 0x0202
    )

    func open() async throws {
        lock.withLock { open = true }
    }

    func close() {
        lock.withLock { open = false }
    }

    func resetNotifiedBLEDevices() {}

    func isOpen(uid: String) -> Bool {
        lock.withLock {
            if uid == bleUID {
                return bleAttached && bleAwake
            }
            return usbAttached && usbAwake
        }
    }

    func deviceInfo(uid: String) -> IOKitDeviceInfo? {
        if uid == receiverUID {
            return receiverInfo
        }
        if uid == bleUID {
            return bleInfo
        }
        return nil
    }

    func cancelWaiters(targetDeviceUID: String, deviceIndex: UInt8?) {}

    func writeRawReport(targetDeviceUID: String, bytes: [UInt8]) async throws {
        lock.withLock { rawReports.append((targetDeviceUID, bytes)) }
    }

    func rawReportsSnapshot() -> [(uid: String, bytes: [UInt8])] {
        lock.withLock { rawReports }
    }

    func emitReceiverConnection(index: UInt8, connected: Bool) {
        notificationHandler?(
            receiverUID,
            index,
            0x41,
            1,
            [connected ? 0x00 : 0x40] + [UInt8](repeating: 0, count: 15)
        )
    }

    func setUSBAwake(_ awake: Bool) {
        lock.withLock { usbAwake = awake }
    }

    func setBLEAwake(_ awake: Bool) {
        lock.withLock { bleAwake = awake }
    }

    func setDelay(_ milliseconds: Int) {
        lock.withLock { delayMs = milliseconds }
    }

    func setKeyboardAttached(_ attached: Bool) {
        lock.withLock { keyboardAttached = attached }
    }

    func emitReceiverMatched() {
        lock.withLock { usbAttached = true }
        onReceiverMatched?(receiverInfo)
    }

    func emitBLEDeviceMatched() {
        lock.withLock {
            bleAttached = true
            hasMatchedBLE = true
        }
        onBLEDeviceMatched?(bleInfo)
    }

    func emitBLEDeviceReconnected() {
        lock.withLock { bleAttached = true }
        onBLEDeviceReconnected?(bleUID)
    }

    func emitBLEDeviceLost() {
        onBLEDeviceLost?(bleInfo)
    }

    func emitDeviceRemoved(_ info: IOKitDeviceInfo) {
        if info.uid == bleUID {
            lock.withLock { bleAttached = false }
        } else {
            lock.withLock { usbAttached = false }
        }
        onDeviceRemoved?(info)
    }

    func sendWithTimeout(
        targetDeviceUID: String?,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        params: [UInt8],
        timeout: TimeInterval?
    ) async throws -> HIDPPResponse {
        let request = Request(
            targetUID: targetDeviceUID,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            params: params
        )
        let delay = lock.withLock { () -> Int in
            requests.append(request)
            return delayMs
        }
        if delay > 0 {
            try? await Task.sleep(for: .milliseconds(delay))
        }
        let (usbLive, bleLive, keyboard) = lock.withLock {
            (usbAwake && usbAttached, bleAwake && bleAttached, keyboardAttached)
        }
        if targetDeviceUID == receiverUID {
            let allowed = deviceIndex == 2 || (deviceIndex == 1 && keyboard)
            guard allowed, usbLive else { throw HIDPPError.timeout }
        } else if targetDeviceUID == bleUID {
            guard deviceIndex == 1, bleLive else { throw HIDPPError.timeout }
        } else {
            throw HIDPPError.timeout
        }
        return scripted(
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            params: params,
            keyboard: targetDeviceUID == receiverUID && deviceIndex == 1
        )
    }

    func requestsSnapshot() -> [Request] {
        lock.withLock { requests }
    }

    func reloadWriteCount() -> Int {
        requestsSnapshot().filter { request in
            guard request.featureIndex == 5, request.functionId == 0x02 else { return false }
            return (request.params.first ?? 0) & 0x01 == 1
        }.count
    }

    func divertWriteCount() -> Int {
        requestsSnapshot().filter {
            $0.featureIndex == 6 && $0.functionId == 0x03
        }.count
    }

    private func scripted(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        params: [UInt8],
        keyboard: Bool
    ) -> HIDPPResponse {
        let pad = { (bytes: [UInt8]) -> [UInt8] in
            var result = bytes
            if result.count < 16 {
                result += [UInt8](repeating: 0, count: 16 - result.count)
            }
            return Array(result.prefix(16))
        }
        let name = keyboard ? "MX Keys Mini" : "MX Master 3S"
        let kind: UInt8 = keyboard ? 0 : 3
        let featureOrder: [UInt16] = keyboard
            ? [0x0000, 0x0001, 0x0005, 0x1004]
            : [0x0000, 0x0001, 0x0005, 0x1004, 0x2111, 0x2121, 0x1B04]
        let indexForFeature: (UInt16) -> UInt8 = { featureId in
            featureOrder.firstIndex(of: featureId).map { UInt8($0) } ?? 0
        }
        var body: [UInt8]
        switch (featureIndex, functionId) {
        case (0x00, 0x00):
            let featureId = params.count >= 2 ? (UInt16(params[0]) << 8) | UInt16(params[1]) : 0
            body = pad([indexForFeature(featureId), 0, 0])
        case (0x00, 0x01):
            body = pad([4, 5, 0xAA])
        case (0x01, 0x00):
            body = pad([UInt8(featureOrder.count)])
        case (0x01, 0x01):
            let index = Int(params.first ?? 0)
            let featureId = index < featureOrder.count ? featureOrder[index] : 0
            body = pad([UInt8(featureId >> 8), UInt8(featureId & 0xFF), 0])
        case (0x02, 0x00):
            body = pad([UInt8(name.utf8.count)])
        case (0x02, 0x01):
            body = pad(Array(name.utf8))
        case (0x02, 0x02):
            body = pad([kind])
        case (0x03, 0x01):
            body = pad(keyboard ? [65, 4, 1] : [75, 4, 0])
        case (0x04, 0x00):
            body = pad([0x01, 50, 50, 100])
        case (0x04, 0x01), (0x04, 0x02):
            body = pad([2, 50, 50])
        case (0x05, 0x00):
            body = pad([15, 0x0C, 0, 0])
        case (0x05, 0x01):
            body = pad([0x02, 0xAA, 0xBB])
        case (0x06, 0x00):
            body = pad([1])
        case (0x06, 0x01):
            body = pad([0x00, 0xC3, 0x00, 0x00, 0x60, 0, 0, 0, 0x01])
        case (0x06, 0x02):
            body = pad([0x00, 0xC3])
        default:
            body = pad([])
        }
        let raw: [UInt8] = [0x11, deviceIndex, featureIndex, (functionId << 4) | 0x01] + body
        return HIDPPResponse.parse(raw)!
    }
}

@MainActor
final class DeviceLifecycleHost {
    let fake = ScriptedTransport()
    let harness: DeviceLifecycleHarness
    private var started = false
    private var lastOp = ""
    private var writesBeforeStep = 0
    private var divertsBeforeStep = 0
    private var reloadBeforeStep = 0

    init() {
        var timings = DeviceTimings()
        timings.discoverySettleDelay = .milliseconds(25)
        timings.receiverPingTimeout = 0.08
        timings.blePingTimeout = 0.08
        timings.dedupRetryDelay = .milliseconds(10)
        timings.dedupMaxRetries = 1
        timings.bleLostReprobeDelay = .milliseconds(20)
        timings.batteryRefreshInterval = 3600
        timings.wakeWatchInterval = .milliseconds(10)
        timings.wakePingTimeout = 0.05
        timings.disconnectedRetentionDelay = .milliseconds(120)
        let fake = fake
        harness = DeviceLifecycleHarness(timings: timings, makeTransport: { fake })
    }

    func act(_ action: LifecycleAction) throws {
        lastOp = action.op
        writesBeforeStep = fake.reloadWriteCount()
        divertsBeforeStep = fake.divertWriteCount()
        reloadBeforeStep = fake.requestsSnapshot().count
        switch action.op {
        case "start":
            start()
        case "stop":
            harness.stopDiscovery()
        case "rescan":
            start()
            harness.rescan()
            pump(20)
            fake.emitReceiverMatched()
            pumpUntilIdle(300)
        case "receiverMatch":
            start()
            fake.emitReceiverMatched()
            pump(40)
        case "receiverHostSwitch":
            discoverUSB()
            writesBeforeStep = fake.reloadWriteCount()
            divertsBeforeStep = fake.divertWriteCount()
            fake.setUSBAwake(false)
            fake.emitReceiverConnection(index: 2, connected: false)
            pump(30)
            fake.setUSBAwake(true)
            fake.emitReceiverConnection(index: 2, connected: true)
            pump(260)
        case "receiverPowerOff":
            discoverUSB()
            fake.setUSBAwake(false)
            fake.emitReceiverConnection(index: 2, connected: false)
            pump(20)
        case "receiverRetention":
            pump(220)
        case "receiverPowerCycle":
            discoverUSB()
            writesBeforeStep = fake.reloadWriteCount()
            divertsBeforeStep = fake.divertWriteCount()
            fake.setUSBAwake(false)
            fake.emitReceiverConnection(index: 2, connected: false)
            pump(20)
            fake.setUSBAwake(true)
            fake.emitReceiverConnection(index: 2, connected: true)
            pump(260)
        case "keysPowerOff":
            start()
            fake.setKeyboardAttached(true)
            fake.setUSBAwake(true)
            fake.setDelay(0)
            fake.emitReceiverMatched()
            pumpUntilIdle(500)
            fake.emitReceiverConnection(index: 1, connected: false)
            pump(20)
        case "receiverAppears":
            start()
            fake.setKeyboardAttached(false)
            fake.setDelay(0)
            fake.setUSBAwake(false)
            fake.emitReceiverMatched()
            pumpUntilIdle(400)
            fake.setUSBAwake(true)
            fake.emitReceiverConnection(index: 2, connected: true)
            pump(30)
            pumpUntilIdle(500)
        case "bleMatch":
            start()
            fake.emitBLEDeviceMatched()
            pumpUntilIdle(300)
        case "bleMatchWithCBDuplicate":
            start()
            harness.injectCoreBluetoothDevice(
                name: "MX Master 3S Advanced Ergonomic Mouse",
                modelNumber: "MX Master 3S"
            )
            fake.emitBLEDeviceMatched()
            pumpUntilIdle(300)
        case "wait":
            pump(180)
        case "removeReceiver":
            start()
            fake.emitDeviceRemoved(fake.receiverInfo)
            pump(60)
        case "discoverBoth":
            start()
            fake.setKeyboardAttached(true)
            fake.setUSBAwake(true)
            fake.setDelay(0)
            fake.emitReceiverMatched()
            pumpUntilIdle(500)
        case "doubleReceiverMatch":
            start()
            fake.setKeyboardAttached(false)
            fake.setUSBAwake(true)
            fake.setDelay(0)
            fake.emitReceiverMatched()
            fake.emitReceiverMatched()
            pumpUntilIdle(400)
        case "stopDuringProbe":
            start()
            fake.setKeyboardAttached(false)
            fake.setUSBAwake(true)
            fake.setDelay(40)
            fake.emitReceiverMatched()
            pump(10)
            harness.stopDiscovery()
            fake.setDelay(0)
            pump(120)
        case "rescanDuringLoad", "removalDuringLoad":
            start()
            fake.setKeyboardAttached(false)
            fake.setUSBAwake(true)
            fake.setDelay(4)
            fake.emitReceiverMatched()
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline {
                pump(5)
                if let device = harness.devices.first,
                   device.isSessionActive,
                   !device.isFeaturesLoaded
                {
                    break
                }
            }
            if action.op == "rescanDuringLoad" {
                harness.rescan()
                fake.setDelay(0)
                pump(15)
                fake.emitReceiverMatched()
                pumpUntilIdle(500)
            } else {
                fake.emitDeviceRemoved(fake.receiverInfo)
                fake.setDelay(0)
                pump(200)
            }
        case "slowProbeRescan":
            start()
            fake.setKeyboardAttached(false)
            fake.setUSBAwake(true)
            fake.setBLEAwake(true)
            fake.setDelay(60)
            fake.emitReceiverMatched()
            pump(5)
            harness.rescan()
            fake.setDelay(0)
            pump(5)
            fake.emitReceiverMatched()
            pumpUntilIdle(400)
        case "hostSwitchToBLE":
            discoverUSB()
            fake.setUSBAwake(false)
            matchBLE()
            pumpUntilIdle(400)
        case "hostSwitchToUSB":
            discoverUSB()
            fake.setUSBAwake(false)
            matchBLE()
            pumpUntilIdle(400)
            fake.setUSBAwake(true)
            fake.emitDeviceRemoved(fake.bleInfo)
            pump(20)
            pumpUntilIdle(400)
        case "bleLostReprobe":
            discoverUSB()
            fake.setUSBAwake(false)
            matchBLE()
            pumpUntilIdle(400)
            fake.setUSBAwake(true)
            fake.setBLEAwake(false)
            fake.emitBLEDeviceLost()
            pump(20)
            pumpUntilIdle(400)
        case "bleReconnectReload":
            discoverUSB()
            fake.setUSBAwake(false)
            matchBLE()
            pumpUntilIdle(400)
            writesBeforeStep = fake.reloadWriteCount()
            divertsBeforeStep = fake.divertWriteCount()
            fake.emitBLEDeviceReconnected()
            pumpUntilIdle(400)
        case "sleepUSB":
            fake.setUSBAwake(false)
        case "wakeUSB":
            fake.setUSBAwake(true)
            pump(40)
        case "sleepBLE":
            fake.setBLEAwake(false)
        case "wakeBLE":
            fake.setBLEAwake(true)
        default:
            throw TestFailure.assert("unknown-action", "unknown action \(action.op)")
        }
    }

    private func start() {
        guard !harness.hasTransport else { return }
        started = true
        if harness.devices.isEmpty {
            harness.startDiscovery()
        } else {
            // Restarting after stop uses the rescan path so stale devices prune.
            harness.rescan()
        }
        pump(25)
    }

    private func matchBLE() {
        fake.setBLEAwake(true)
        if fake.hasMatchedBLE {
            fake.emitBLEDeviceReconnected()
        } else {
            fake.emitBLEDeviceMatched()
        }
    }

    private func discoverUSB() {
        start()
        fake.setKeyboardAttached(false)
        fake.setDelay(0)
        fake.setUSBAwake(true)
        fake.emitReceiverMatched()
        pumpUntilIdle(400)
    }

    private func pumpUntilIdle(_ timeoutMs: Int) {
        pump(35)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while harness.isScanning, Date() < deadline {
            pump(10)
        }
        pump(30)
    }

    func observe() -> LifecycleSnapshot {
        LifecycleSnapshot(devices: harness.devices.count, scanning: harness.isScanning)
    }

    func close() {
        harness.stopDiscovery()
    }

    func checkInvariants() throws {
        let devices = harness.devices
        let names = devices.map(\.name)
        try assert(Set(names).count == names.count, "no-duplicate-device-names", "\(names)")
        try assert(Set(devices.map(\.id)).count == devices.count, "no-duplicate-device-ids")

        switch lastOp {
        case "discoverBoth":
            try assert(devices.count == 2, "multidevice-count", "\(devices.count)")
            try assert(
                Set(devices.map(\.name)) == ["MX Master 3S", "MX Keys Mini"],
                "multidevice-names",
                "\(names)"
            )
            try assert(devices.allSatisfy { $0.transport == "usb" }, "multidevice-usb")
            try assert(devices.allSatisfy(\.isFeaturesLoaded), "multidevice-loaded")
        case "doubleReceiverMatch":
            try assert(devices.count == 1, "double-match-one-device", "\(devices.count)")
        case "stopDuringProbe":
            try assert(!harness.isScanning, "stop-during-probe-idle")
        case "rescanDuringLoad":
            try assert(devices.count == 1, "rescan-during-load-one", "\(devices.count)")
            try assert(devices.first?.isFeaturesLoaded == true, "rescan-during-load-ready")
        case "removalDuringLoad":
            try assert(devices.isEmpty, "removal-during-load-empty", "\(devices.count)")
        case "receiverPowerOff":
            try assert(devices.isEmpty, "power-off-hidden-realtime", "\(devices.count)")
            try assert(harness.totalDeviceCount == 1, "power-off-retains-object")
        case "receiverRetention":
            try assert(
                harness.totalDeviceCount == devices.count,
                "retention-cleans-up",
                "total=\(harness.totalDeviceCount) active=\(devices.count)"
            )
        case "receiverPowerCycle":
            try assert(devices.count == 1, "power-cycle-one-device", "\(devices.count)")
            try assert(devices.first?.transport == "usb", "power-cycle-usb")
            try assert(devices.first?.isFeaturesLoaded == true, "power-cycle-loaded")
            try assert(
                fake.reloadWriteCount() > writesBeforeStep,
                "power-cycle-reloads-target"
            )
            try assert(
                fake.divertWriteCount() > divertsBeforeStep,
                "power-cycle-rediverts-thumb"
            )
        case "keysPowerOff":
            try assert(
                devices.map(\.name) == ["MX Master 3S"],
                "keys-power-off-hides-keys",
                "\(devices.map(\.name))"
            )
            try assert(harness.totalDeviceCount == 2, "keys-power-off-retains-keys")
        case "receiverHostSwitch":
            try assert(devices.count == 1, "host-switch-one-device", "\(devices.count)")
            try assert(devices.first?.transport == "usb", "host-switch-usb")
            try assert(devices.first?.isFeaturesLoaded == true, "host-switch-loaded")
            try assert(
                fake.reloadWriteCount() > writesBeforeStep,
                "host-switch-reloads-target"
            )
            try assert(
                fake.divertWriteCount() > divertsBeforeStep,
                "host-switch-rediverts-thumb"
            )
        case "receiverAppears":
            try assert(devices.count == 1, "receiver-appears-one-device", "\(devices.count)")
            try assert(devices.first?.name == "MX Master 3S", "receiver-appears-name")
            try assert(devices.first?.transport == "usb", "receiver-appears-usb")
            try assert(devices.first?.isFeaturesLoaded == true, "receiver-appears-loaded")
            try assert(
                fake.rawReportsSnapshot().contains {
                    $0.bytes == [0x10, 0xFF, 0x80, 0x00, 0x00, 0x09, 0x00]
                },
                "receiver-notifications-enabled"
            )
        case "slowProbeRescan":
            try assert(
                devices.count == 1,
                "rescan-leaves-one-device",
                "\(devices.count) status=\(harness.statusMessage) requests=\(fake.requestsSnapshot().count)"
            )
            try assert(devices.first?.transport == "usb", "rescan-keeps-usb")
            try assert(devices.first?.isFeaturesLoaded == true, "rescan-loads-capabilities")
        case "hostSwitchToBLE":
            try assert(devices.count == 1, "switch-ble-one-device", "\(devices.count)")
            try assert(devices.first?.transport == "ble", "switch-ble-transport")
        case "hostSwitchToUSB":
            try assert(devices.count == 1, "switch-usb-one-device", "\(devices.count)")
            try assert(devices.first?.transport == "usb", "switch-usb-transport")
        case "bleMatchWithCBDuplicate":
            let matchingMice = devices.filter { $0.name == "MX Master 3S" }
            try assert(
                matchingMice.count == 1,
                "ble-cb-dedup-one-device",
                "\(devices.map(\.name))"
            )
            try assert(
                !devices.contains { $0.name.contains("Advanced Ergonomic") },
                "ble-cb-dedup-hid-name",
                "\(devices.map(\.name))"
            )
            try assert(
                harness.coreBluetoothDeviceNames.isEmpty,
                "ble-cb-dedup-purges-ghost",
                "\(harness.coreBluetoothDeviceNames)"
            )
        case "bleLostReprobe":
            try assert(devices.count == 1, "lost-reprobe-one-device", "\(devices.count)")
            try assert(devices.first?.transport == "usb", "lost-reprobe-usb")
        case "bleReconnectReload":
            try assert(
                fake.reloadWriteCount() > writesBeforeStep,
                "ble-reconnect-reloads-target",
                "before=\(writesBeforeStep) after=\(fake.reloadWriteCount())"
            )
            try assert(
                fake.divertWriteCount() > divertsBeforeStep,
                "ble-reconnect-rediverts-thumb",
                "before=\(divertsBeforeStep) after=\(fake.divertWriteCount())"
            )
        case "removeReceiver":
            try assert(!devices.contains { $0.transport == "usb" }, "receiver-removed-usb")
        default:
            break
        }
        _ = reloadBeforeStep
    }

    private func pump(_ milliseconds: Int) {
        let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }
}

final class DeviceLifecycleHostBox: TearHostApp, @unchecked Sendable {
    typealias Action = LifecycleAction
    typealias Reply = LifecycleReply
    typealias Snap = LifecycleSnapshot

    private let app: DeviceLifecycleHost

    init(ctx: HostCtx) throws {
        app = try onMainActorSync { DeviceLifecycleHost() }
    }

    func act(_ action: LifecycleAction, ctx: HostCtx) throws -> LifecycleReply {
        try onMainActorSync { try app.act(action) }
        return LifecycleReply(ok: true)
    }

    func observe(ctx: HostCtx) -> LifecycleSnapshot? {
        try? onMainActorSync { app.observe() }
    }

    func close(ctx: HostCtx) throws {
        try onMainActorSync { app.close() }
    }

    func checkInvariants() throws {
        try onMainActorSync { try app.checkInvariants() }
    }
}

struct DeviceLifecycleTest: TearTest {
    typealias State = Void
    typealias Action = LifecycleAction

    private static let actions = [
        "receiverMatch", "bleMatch", "bleMatchWithCBDuplicate", "wait", "rescan",
        "slowProbeRescan", "hostSwitchToBLE", "hostSwitchToUSB",
        "bleLostReprobe", "bleReconnectReload", "removeReceiver",
        "discoverBoth", "doubleReceiverMatch", "stopDuringProbe",
        "rescanDuringLoad", "removalDuringLoad",
        "receiverHostSwitch", "receiverAppears",
        "receiverPowerOff", "receiverRetention", "receiverPowerCycle", "keysPowerOff",
        "sleepUSB", "wakeUSB", "sleepBLE", "wakeBLE",
    ]

    func info() -> TestInfo {
        TestInfo(
            id: "device-lifecycle",
            description: "discovery, rescan, dedup, host switch and BLE reconnect",
            maxSteps: 12
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["device-lifecycle": AnyTearHost(DeviceLifecycleHostBox.self)]
    }

    func choices(_ w: World<Void>) -> [Choice<LifecycleAction>] {
        Self.actions.map { .exact(LifecycleAction(op: $0), weight: 1) }
    }

    func act(_ w: inout World<Void>, _ action: LifecycleAction) throws {
        _ = w.send("device-lifecycle", action)
    }

    func check(_ w: World<Void>) throws {
        let host = w.app("device-lifecycle", DeviceLifecycleHostBox.self)
        try host.checkInvariants()
    }
}
