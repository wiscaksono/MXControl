import AppCore
import Foundation
import HIDPP

/// Public test/host facade over DeviceManager so an out-of-module TearHost
/// process can drive discovery and inspect device state.
public struct DeviceLifecycleDevice: Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let transport: String?
    public let deviceIndex: UInt8
    public let isSessionActive: Bool
    public let isFeaturesLoaded: Bool

    public init(
        id: UUID,
        name: String,
        transport: String?,
        deviceIndex: UInt8,
        isSessionActive: Bool,
        isFeaturesLoaded: Bool
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.deviceIndex = deviceIndex
        self.isSessionActive = isSessionActive
        self.isFeaturesLoaded = isFeaturesLoaded
    }
}

@MainActor
public final class DeviceLifecycleHarness {
    private let manager: DeviceManager

    public init(
        timings: DeviceTimings,
        makeTransport: @escaping () -> any DiscoveryTransport
    ) {
        manager = DeviceManager(timings: timings, makeTransport: makeTransport)
        manager.useBluetooth = false
    }

    public var isScanning: Bool { manager.isScanning }
    public var hasTransport: Bool { manager.hasActiveTransport }
    public var totalDeviceCount: Int { manager.devices.count }
    public var coreBluetoothDeviceNames: [String] { manager.bleDevices.map(\.name) }
    public var statusMessage: String { manager.statusMessage }

    public var devices: [DeviceLifecycleDevice] {
        manager.devices.filter(\.isSessionActive).map { device in
            DeviceLifecycleDevice(
                id: device.id,
                name: device.name,
                transport: manager.transportType(for: device)?.rawValue.lowercased(),
                deviceIndex: device.deviceIndex,
                isSessionActive: device.isSessionActive,
                isFeaturesLoaded: device.isFeaturesLoaded
            )
        }
    }

    public func startDiscovery() {
        manager.startDiscovery()
    }

    public func stopDiscovery() {
        manager.stopDiscovery()
    }

    public func rescan() {
        manager.rescan()
    }

    public func refreshBatteries() async {
        await manager.refreshAllBatteriesOnce()
    }

    public func injectCoreBluetoothDevice(
        name: String,
        modelNumber: String? = nil,
        peripheralId: UUID = UUID()
    ) {
        manager.bleDevices.append(
            BLEPeripheralInfo(
                name: name,
                peripheralId: peripheralId,
                modelNumber: modelNumber
            )
        )
    }
}
