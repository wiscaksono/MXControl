import Foundation
import HIDPP

public enum CapabilityHarnessError: Error {
    case unknownDescriptor(String)
}

public struct CapabilityFeatureFixture: Sendable {
    public let featureId: UInt16
    public let index: UInt8

    public init(featureId: UInt16, index: UInt8) {
        self.featureId = featureId
        self.index = index
    }
}

/// Public host-facing facade over LogiDevice + CapabilityHandlers so a TearHost
/// process can drive load/commit flows for a descriptor.
@MainActor
public final class CapabilityLifecycleHarness {
    private let device: LogiDevice
    private var prepared = false

    public let scope: String

    public init(descriptorID: String, deviceIndex: UInt8 = 0x02, transport: HIDTransport) throws {
        guard let descriptor = DeviceDescriptors.all.first(where: { $0.id == descriptorID }) else {
            throw CapabilityHarnessError.unknownDescriptor(descriptorID)
        }
        device = LogiDevice(deviceIndex: deviceIndex, transport: transport, descriptor: descriptor)
        scope = device.settingScope
    }

    public func configure(features: [CapabilityFeatureFixture]) async {
        device.features = features.map {
            FeatureSetFeature.FeatureEntry(featureId: $0.featureId, index: $0.index, type: 0)
        }
        for feature in features {
            await device.featureIndexCache.set(feature.featureId, index: feature.index)
        }
        if !prepared {
            device.attachBehaviors()
            CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
            prepared = true
        }
    }

    public func loadAll() async {
        await device.loadCapabilities(createStates: false)
    }

    public func load(_ capability: String) async {
        guard let id = CapabilityID(rawValue: capability) else { return }
        await CapabilityHandlers.load(id, on: device)
    }

    public func commit(_ capability: String) async {
        guard let id = CapabilityID(rawValue: capability) else { return }
        await CapabilityHandlers.commit(id, on: device)
    }

    public func setToggle(_ id: String, _ value: Bool) {
        guard let cap = CapabilityID(rawValue: id) else { return }
        device.toggles[cap]?.value = value
    }

    public func setInt(_ id: String, _ value: Int) {
        guard let cap = CapabilityID(rawValue: id) else { return }
        device.ints[cap]?.value = value
    }

    public func setDouble(_ id: String, _ value: Double) {
        guard let cap = CapabilityID(rawValue: id) else { return }
        device.doubles[cap]?.value = value
    }

    public func setSelected(_ id: String, _ value: Int) {
        guard let cap = CapabilityID(rawValue: id) else { return }
        device.segmented[cap]?.selected = value
    }

    public func toggle(_ id: String) -> Bool? {
        guard let cap = CapabilityID(rawValue: id) else { return nil }
        return device.toggles[cap]?.value
    }

    public func intValue(_ id: String) -> Int? {
        guard let cap = CapabilityID(rawValue: id) else { return nil }
        return device.ints[cap]?.value
    }

    public func doubleValue(_ id: String) -> Double? {
        guard let cap = CapabilityID(rawValue: id) else { return nil }
        return device.doubles[cap]?.value
    }

    public func selectedIndex(_ id: String) -> Int? {
        guard let cap = CapabilityID(rawValue: id) else { return nil }
        guard let state = device.segmented[cap] else { return nil }
        return state.options.firstIndex { $0.rawValue == state.selected }
    }

    public var isFeaturesLoaded: Bool {
        device.isFeaturesLoaded
    }

    public var loadErrors: [String] {
        device.loadErrors
    }

    public var hostEntries: [String] {
        device.hosts.hosts.map { "\($0.index):\($0.name):\($0.busType)" }
    }

    public var hostCount: Int {
        device.hosts.hostCount
    }

    public var currentHostIndex: Int {
        device.hosts.currentHostIndex
    }

    public var fnDefaultState: UInt8 {
        device.fnDefaultState
    }

    public func clearSettings() {
        SettingsStore.clearSettings(for: scope)
    }

    public func saveBoolPref(_ setting: String, _ value: Bool) {
        SettingsStore.saveValue(value, setting, scope: scope)
    }

    public func saveIntPref(_ setting: String, _ value: Int) {
        SettingsStore.saveValue(value, setting, scope: scope)
    }

    public func saveDoublePref(_ setting: String, _ value: Double) {
        SettingsStore.saveValue(value, setting, scope: scope)
    }

    public func savedBoolPref(_ setting: String) -> Bool? {
        SettingsStore.savedValue(setting, scope: scope)
    }

    public func savedIntPref(_ setting: String) -> Int? {
        SettingsStore.savedValue(setting, scope: scope)
    }

    public func savedDoublePref(_ setting: String) -> Double? {
        SettingsStore.savedValue(setting, scope: scope)
    }
}
