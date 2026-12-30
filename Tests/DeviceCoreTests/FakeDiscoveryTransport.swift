import Foundation
@testable import HIDPP

/// Scripted discovery transport for DeviceManager integration tests.
final class FakeDiscoveryTransport: DiscoveryTransport, @unchecked Sendable {
    struct Request: Sendable {
        let targetDeviceUID: String?
        let deviceIndex: UInt8
        let featureIndex: UInt8
        let functionId: UInt8
        let softwareId: UInt8
        let params: [UInt8]
    }

    private let lock = NSLock()
    private var _opened = false
    private var _closed = false
    private var _requests: [Request] = []
    private var _rawReports: [(uid: String, bytes: [UInt8])] = []
    private var _devices: [String: IOKitDeviceInfo] = [:]

    var onReceiverMatched: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onBLEDeviceMatched: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onDeviceRemoved: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onBLEDeviceOpened: (@Sendable (IOKitDeviceInfo) -> Void)?
    var onBLEDeviceReconnected: (@Sendable (String) -> Void)?
    var onBLEDeviceLost: (@Sendable (IOKitDeviceInfo) -> Void)?
    var notificationHandler: (@Sendable (String, UInt8, UInt8, UInt8, [UInt8]) -> Void)?

    /// Return nil to throw timeout; default is a zero-padded long response.
    var responder: (@Sendable (Request) throws -> HIDPPResponse?)?

    var opened: Bool { lock.withLock { _opened } }
    var closed: Bool { lock.withLock { _closed } }
    var requests: [Request] { lock.withLock { _requests } }
    var rawReports: [(uid: String, bytes: [UInt8])] { lock.withLock { _rawReports } }

    func open() async throws {
        lock.withLock { _opened = true }
    }

    func close() {
        lock.withLock { _closed = true }
    }

    func resetNotifiedBLEDevices() {}

    func isOpen(uid: String) -> Bool {
        lock.withLock { _devices[uid] != nil }
    }

    func deviceInfo(uid: String) -> IOKitDeviceInfo? {
        lock.withLock { _devices[uid] }
    }

    func cancelWaiters(targetDeviceUID: String, deviceIndex: UInt8?) {}

    func writeRawReport(targetDeviceUID: String, bytes: [UInt8]) async throws {
        lock.withLock { _rawReports.append((targetDeviceUID, bytes)) }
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
            targetDeviceUID: targetDeviceUID,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: softwareId,
            params: params
        )
        lock.withLock { _requests.append(request) }
        if let responder, let response = try responder(request) {
            return response
        }
        if responder != nil {
            throw HIDPPError.timeout
        }
        return HIDPPResponse(
            reportId: .long,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: softwareId,
            params: [UInt8](repeating: 0, count: 16)
        )
    }

    func setDeviceInfo(_ info: IOKitDeviceInfo) {
        lock.withLock { _devices[info.uid] = info }
    }

    func emitReceiverMatched(_ info: IOKitDeviceInfo) {
        onReceiverMatched?(info)
    }

    func emitBLEDeviceReconnected(_ uid: String) {
        onBLEDeviceReconnected?(uid)
    }

    func emitBLEDeviceRemoved(_ info: IOKitDeviceInfo) {
        onDeviceRemoved?(info)
    }
}
