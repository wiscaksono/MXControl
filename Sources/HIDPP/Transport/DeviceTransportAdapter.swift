import Foundation

/// A thin adapter that routes HIDTransport calls to a specific device on the shared IOKit transport.
///
/// Each LogiDevice holds an `HIDTransport` reference. For USB receiver sub-devices, the adapter
/// routes to the receiver's IOHIDDevice. For BLE direct devices, it routes to that device's
/// specific IOHIDDevice — all going through the same underlying `USBTransport` (IOHIDManager).
public final class DeviceTransportAdapter: HIDTransport, @unchecked Sendable {

    private let transport: any DiscoveryTransport
    public let targetDeviceUID: String

    public init(transport: any DiscoveryTransport, targetDeviceUID: String) {
        self.transport = transport
        self.targetDeviceUID = targetDeviceUID
    }

    public func open() async throws {
        // No-op — the shared USBTransport is already open
    }

    public func close() {
        // No-op — the shared USBTransport manages device lifecycle
    }

    public func send(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        params: [UInt8]
    ) async throws -> HIDPPResponse {
        // Every device request must time out. A device that leaves its host
        // mid-request never answers; without a timeout the task and its
        // response waiter hang forever.
        try await transport.sendWithTimeout(
            targetDeviceUID: targetDeviceUID,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: softwareId,
            params: params,
            timeout: nil
        )
    }

    /// Send with timeout, delegating to the shared transport.
    public func sendWithTimeout(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        params: [UInt8] = [],
        timeout: TimeInterval? = nil
    ) async throws -> HIDPPResponse {
        try await transport.sendWithTimeout(
            targetDeviceUID: targetDeviceUID,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: 0x01,
            params: params,
            timeout: timeout
        )
    }
}
