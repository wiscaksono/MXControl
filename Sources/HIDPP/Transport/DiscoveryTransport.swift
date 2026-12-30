import Foundation

/// Discovery-facing surface of the shared IOKit transport. DeviceManager owns
/// discovery and talks to this surface; tests substitute a fake transport.
public protocol DiscoveryTransport: AnyObject, Sendable {
    var onReceiverMatched: (@Sendable (IOKitDeviceInfo) -> Void)? { get set }
    var onBLEDeviceMatched: (@Sendable (IOKitDeviceInfo) -> Void)? { get set }
    var onDeviceRemoved: (@Sendable (IOKitDeviceInfo) -> Void)? { get set }
    var onBLEDeviceOpened: (@Sendable (IOKitDeviceInfo) -> Void)? { get set }
    var onBLEDeviceReconnected: (@Sendable (String) -> Void)? { get set }
    var onBLEDeviceLost: (@Sendable (IOKitDeviceInfo) -> Void)? { get set }
    var notificationHandler: (@Sendable (String, UInt8, UInt8, UInt8, [UInt8]) -> Void)? { get set }

    func open() async throws
    func close()
    func resetNotifiedBLEDevices()
    func isOpen(uid: String) -> Bool
    func deviceInfo(uid: String) -> IOKitDeviceInfo?
    func cancelWaiters(targetDeviceUID: String, deviceIndex: UInt8?)
    /// Write a raw HID++ report to one device (HID++ 1.0 receiver registers).
    func writeRawReport(targetDeviceUID: String, bytes: [UInt8]) async throws
    func sendWithTimeout(
        targetDeviceUID: String?,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        params: [UInt8],
        timeout: TimeInterval?
    ) async throws -> HIDPPResponse
}

extension USBTransport: DiscoveryTransport {}
