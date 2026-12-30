import Foundation
import IOKit
import IOKit.hid
import os

// MARK: - Async Send Gate

/// Serializes IOHIDDeviceSetReport without blocking cooperative threads or
/// the stateQueue used for input-report parsing.
private final class AsyncSendGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var busy = false
    private var waiters: [Waiter] = []

    func acquire() async throws {
        let id = UUID()
        let acquired: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                    return
                }
                if busy {
                    waiters.append(Waiter(id: id, continuation: continuation))
                    lock.unlock()
                } else {
                    busy = true
                    lock.unlock()
                    continuation.resume(returning: true)
                }
            }
        } onCancel: {
            lock.lock()
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                lock.unlock()
                waiter.continuation.resume(returning: false)
            } else {
                lock.unlock()
            }
        }
        guard acquired else { throw CancellationError() }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.continuation.resume(returning: true)
        }
    }
}

// MARK: - IOKit Device Info

/// Metadata about a matched IOKit HID++ device.
public struct IOKitDeviceInfo: Sendable {
    public let uid: String
    public let pid: Int
    public let name: String
    public let transport: TransportType  // .usb or .ble
    public let usagePage: Int
    public let usage: Int

    public init(
        uid: String,
        pid: Int,
        name: String,
        transport: TransportType,
        usagePage: Int,
        usage: Int
    ) {
        self.uid = uid
        self.pid = pid
        self.name = name
        self.transport = transport
        self.usagePage = usagePage
        self.usage = usage
    }
}

// MARK: - IOKit Transport

/// HID++ transport over IOKit HIDManager — supports both USB receivers and BLE direct devices.
///
/// Architecture:
///   - **USB Bolt/Unifying receivers** present a HID++ control interface at UsagePage=0xFF00, Usage=0x01.
///     The receiver multiplexes up to 6 sub-devices via deviceIndex 1-6.
///   - **BLE direct devices** appear as IOHIDDevice with UsagePage=0xFF43, Usage=0x0202.
///     Each BLE device is its own IOHIDDevice with deviceIndex=0x01.
///
/// This class uses a SINGLE IOHIDManager with vendor-only matching (Logitech 0x046D)
/// and post-filters for HID++ interfaces. It maintains a map of all matched HID++ devices
/// so it can route sends to the correct IOHIDDevice and dispatch received reports accordingly.
public final class USBTransport: HIDTransport, @unchecked Sendable {

    // MARK: - Constants

    public static let logitechVendorId: Int = 0x046D

    /// USB receiver HID++ interface
    public static let hidppUsagePage: Int = 0xFF00
    public static let hidppUsage: Int = 0x0001

    /// BLE direct device HID++ interface
    public static let bleHidppUsagePage: Int = 0xFF43
    public static let bleHidppUsage: Int = 0x0202

    private let responseTimeout: TimeInterval = 3.0

    // MARK: - State

    private var manager: IOHIDManager?

    /// All matched HID++ devices, keyed by UID.
    /// For USB receivers: typically one entry (the receiver's HID++ interface).
    /// For BLE: one entry per BLE device.
    private var openDevices: [String: IOHIDDevice] = [:]

    /// Metadata for each open device, keyed by UID.
    private var deviceInfoMap: [String: IOKitDeviceInfo] = [:]

    /// Queue protecting mutable state (waiters, device refs).
    private let stateQueue = DispatchQueue(label: "com.mxcontrol.usbtransport.state")
    private let stateQueueKey = DispatchSpecificKey<UInt8>()
    /// Serializes IOHIDDeviceSetReport without blocking input-report parsing.
    private let sendGate = AsyncSendGate()

    /// Pending response waiters keyed by device/feature/function/softwareId.
    private var registry = RequestRegistry<CheckedContinuation<HIDPPResponse, any Error>>()

    /// Map from IOHIDDevice pointer (as Int) → UID, for routing input reports to the correct device.
    private var devicePtrToUID: [Int: String] = [:]



    // MARK: - Callbacks

    /// Called when a USB Bolt/Unifying receiver is discovered.
    /// The DeviceManager should probe indices 1-6 on this device.
    public var onReceiverMatched: (@Sendable (IOKitDeviceInfo) -> Void)?

    /// Called when a BLE direct HID++ device is discovered via IOKit.
    /// The DeviceManager should initialize this as a direct device (deviceIndex=0x01).
    public var onBLEDeviceMatched: (@Sendable (IOKitDeviceInfo) -> Void)?

    /// Called when a device is physically removed. Provides the UID and info of the removed device.
    public var onDeviceRemoved: (@Sendable (IOKitDeviceInfo) -> Void)?

    /// Callback for unsolicited HID++ notifications (diverted button events, rawXY, battery events, etc.).
    /// Called when an incoming packet does NOT match any pending waiter.
    /// Parameters: (senderUID, deviceIndex, featureIndex, functionId, params)
    public var notificationHandler: (@Sendable (String, UInt8, UInt8, UInt8, [UInt8]) -> Void)?

    /// Whether we have any devices open and ready.
    public var isOpen: Bool {
        stateQueue.sync { !openDevices.isEmpty }
    }

    /// UIDs of devices that have already fired their matched callback (dedup).
    private var notifiedDeviceUIDs: Set<String> = []

    /// BLE devices that failed IOHIDDeviceOpen but are registered for receive-only.
    /// Maps UID → (IOHIDDevice, IOKitDeviceInfo, retryCount). The device pointer is
    /// stored in `devicePtrToUID` so input report callbacks can still route to the
    /// correct device, even though we can't send HID++ commands yet.
    private var pendingBLEDevices: [String: (device: IOHIDDevice, info: IOKitDeviceInfo, retries: Int)] = [:]

    /// Background retry timers for BLE devices that failed to open, keyed by UID.
    private var bleRetryTimers: [String: DispatchSourceTimer] = [:]

    /// Maximum retry attempts for IOHIDDeviceOpen on BLE (5s interval × 60 = 5 minutes).
    private let bleRetryMaxAttempts = 60
    private let bleRetryInterval: TimeInterval = 5.0

    /// Called when a BLE device that was pending (receive-only) is successfully opened.
    /// DeviceManager should run full HID++ initialization on this device.
    public var onBLEDeviceOpened: (@Sendable (IOKitDeviceInfo) -> Void)?

    /// Called when a BLE device is re-acquired after an IOKit re-enumeration cycle.
    /// DeviceManager should re-arm any volatile state (e.g., thumb button divert).
    public var onBLEDeviceReconnected: (@Sendable (String) -> Void)?

    /// Called as soon as a BLE device disappears, before the removal debounce.
    /// DeviceManager uses it to check whether the device switched to a receiver.
    public var onBLEDeviceLost: (@Sendable (IOKitDeviceInfo) -> Void)?

    /// Debounce timers for device removal, keyed by UID.
    private var removalDebounceTasks: [String: DispatchWorkItem] = [:]
    private let removalDebounceDelay: TimeInterval = 2.0
    /// Longer debounce for BLE — IOKit re-enumerates BLE devices with gaps of 2-4 seconds.
    private let bleRemovalDebounceDelay: TimeInterval = 8.0

    // MARK: - Lifecycle

    public init() {
        stateQueue.setSpecific(key: stateQueueKey, value: 1)
    }

    deinit {
        // Safety net: ensure all IOKit resources (IOHIDManager, open devices, timers,
        // pending waiters) are released if close() was never called explicitly.
        close()
    }

    /// Run `body` on `stateQueue`, or inline when already on it (deinit can
    /// drop the last reference from a queue callback).
    private func onStateQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: stateQueueKey) != nil {
            return try body()
        }
        return try stateQueue.sync(execute: body)
    }

    // MARK: - HIDTransport Protocol

    public func open() async throws {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager

        // Use multiple matching dictionaries:
        // 1. USB receiver HID++ interface: VendorID=0x046D, UsagePage=0xFF00, Usage=0x01
        // 2. BLE direct HID++ interface: VendorID=0x046D (match all Logitech BLE devices)
        //    We post-filter for HID++ usage in DeviceUsagePairs.
        let usbMatch: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.logitechVendorId,
            kIOHIDPrimaryUsagePageKey as String: Self.hidppUsagePage,
            kIOHIDPrimaryUsageKey as String: Self.hidppUsage,
        ]
        let bleMatch: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.logitechVendorId,
            kIOHIDTransportKey as String: "Bluetooth Low Energy",
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, [usbMatch, bleMatch] as CFArray)

        // Register device lifecycle callbacks
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            let transport = Unmanaged<USBTransport>.fromOpaque(ctx).takeUnretainedValue()
            transport.handleDeviceMatched(device)
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            let transport = Unmanaged<USBTransport>.fromOpaque(ctx).takeUnretainedValue()
            transport.handleDeviceRemoved(device)
        }, ctx)

        // Manager-level input report callback — receives reports from ALL matched & opened devices.
        // The `sender` parameter tells us which IOHIDDevice sent the report.
        IOHIDManagerRegisterInputReportCallback(
            manager,
            { ctx, _, sender, _, reportId, reportPtr, reportLength in
                guard let ctx else { return }
                let transport = Unmanaged<USBTransport>.fromOpaque(ctx).takeUnretainedValue()
                // sender is the raw IOHIDDevice pointer — use it directly
                let senderPtr = sender.map { Int(bitPattern: $0) } ?? 0
                transport.handleInputReport(senderPtr: senderPtr, reportId: reportId, report: reportPtr, length: reportLength)
            },
            ctx
        )

        IOHIDManagerScheduleWithRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess {
            // kIOReturnExclusiveAccess (0xE00002E2) — common on macOS 15+ for BLE HID devices.
            // The manager callbacks (matching, removal, input reports) still fire even when
            // IOHIDManagerOpen fails with this code, so we can continue.
            if result == IOReturn(bitPattern: 0xE000_02E2) {
                debugLog("[USBTransport] IOHIDManagerOpen returned kIOReturnExclusiveAccess — continuing with callbacks only")
                return
            }

            // Fatal errors — cleanup and throw
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.defaultMode.rawValue
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil

            // kIOReturnNotPermitted = 0xE00002C1 — TCC denied (Input Monitoring not granted)
            if result == IOReturn(bitPattern: 0xE000_02C1) {
                throw HIDPPError.tccDenied
            }
            throw HIDPPError.transportError(String(format: "IOHIDManagerOpen failed: 0x%08X", result))
        }
    }

    public func close() {
        let counts = stateQueue.sync { (openDevices.count, pendingBLEDevices.count) }
        MXLog.transport.info(
            "[Transport] close open=\(counts.0, privacy: .public) pendingBLE=\(counts.1, privacy: .public)"
        )
        stateQueue.sync {
            for (_, device) in openDevices {
                IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            openDevices.removeAll()
            deviceInfoMap.removeAll()
            devicePtrToUID.removeAll()
        }

        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.defaultMode.rawValue
            )
            self.manager = nil
        }

        // Cancel all pending waiters
        onStateQueue {
            for entry in registry.removeAll() {
                entry.payload.resume(throwing: HIDPPError.transportNotOpen)
            }
        }

        // Debounce items are main-confined; cancel them where they run.
        for (_, task) in removalDebounceTasks {
            task.cancel()
        }
        removalDebounceTasks.removeAll()

        // Retry timers fire on stateQueue, so their state is mutated there.
        onStateQueue {
            for (_, timer) in bleRetryTimers {
                timer.cancel()
            }
            bleRetryTimers.removeAll()
            pendingBLEDevices.removeAll()
            notifiedDeviceUIDs.removeAll()
        }
    }

    /// Reset BLE device notification state so that `onBLEDeviceMatched` fires again
    /// on the next IOKit re-enumeration. Call this when USB is unplugged and BLE
    /// should take over for devices that were previously on USB.
    public func resetNotifiedBLEDevices() {
        onStateQueue {
            let bleUIDs = notifiedDeviceUIDs.filter { uid in
                deviceInfoMap[uid]?.transport == .ble
            }
            for uid in bleUIDs {
                notifiedDeviceUIDs.remove(uid)
            }
            if !bleUIDs.isEmpty {
                debugLog("[USBTransport] Reset notified BLE UIDs for re-init: \(bleUIDs)")
            }

            // Retry timers fire on this queue, so cancel them here.
            for (_, timer) in bleRetryTimers {
                timer.cancel()
            }
            bleRetryTimers.removeAll()
            pendingBLEDevices.removeAll()
        }
    }

    /// Send a HID++ request to the specified device (by UID).
    /// If targetDeviceUID is nil, falls back to the first available device (legacy behavior).
    public func sendTo(
        targetDeviceUID: String?,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        params: [UInt8]
    ) async throws -> HIDPPResponse {
        let device = try stateQueue.sync { () throws -> IOHIDDevice in
            if let uid = targetDeviceUID {
                // A targeted request must never fall back to another device:
                // a stale receiver sub-device or a pending BLE handle would
                // silently send its request to an unrelated device.
                guard let dev = openDevices[uid] else {
                    MXLog.transport.warning(
                        "[Transport] request.failed reason=deviceNotFound uid=\(String(uid.suffix(8)), privacy: .public) index=\(deviceIndex, privacy: .public) feature=\(String(format: "0x%02X", featureIndex), privacy: .public) function=\(functionId, privacy: .public)"
                    )
                    throw HIDPPError.deviceNotFound
                }
                return dev
            }
            guard let dev = openDevices.values.first else {
                throw HIDPPError.transportNotOpen
            }
            return dev
        }

        // Check if target is a BLE device — BLE only supports ReportID 0x11 (long, 20 bytes)
        let isBLE = stateQueue.sync { deviceInfoMap[targetDeviceUID ?? ""]?.transport == .ble }
        let waiterID = UUID()

        try await sendGate.acquire()
        if Task.isCancelled {
            sendGate.release()
            throw CancellationError()
        }

        let response: HIDPPResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Allocate the softwareId, build the packet, and append the
                // waiter in one stateQueue transaction so two concurrent
                // requests can never reserve the same softwareId.
                let prepared: (bytes: [UInt8], reportId: ReportID, softwareId: UInt8)? = stateQueue.sync {
                    guard let key = registry.register(
                        id: waiterID,
                        targetDeviceUID: targetDeviceUID,
                        deviceIndex: deviceIndex,
                        featureIndex: featureIndex,
                        functionId: functionId,
                        payload: continuation
                    ) else { return nil }
                    let assigned = key.softwareId

                    let bytes: [UInt8]
                    let reportId: ReportID
                    if isBLE {
                        // BLE: always use long report (0x11, 20 bytes) — the HID descriptor only has ReportID 0x11
                        reportId = .long
                        var longBytes = [UInt8](repeating: 0, count: ReportID.long.reportLength)
                        longBytes[0] = ReportID.long.rawValue
                        longBytes[1] = deviceIndex
                        longBytes[2] = featureIndex
                        longBytes[3] = (functionId << 4) | (assigned & 0x0F)
                        for (i, byte) in params.prefix(ReportID.long.maxParams).enumerated() {
                            longBytes[4 + i] = byte
                        }
                        bytes = longBytes
                    } else {
                        // USB: auto-select report type based on param length
                        let request = HIDPPRequest(
                            deviceIndex: deviceIndex,
                            featureIndex: featureIndex,
                            functionId: functionId,
                            softwareId: assigned,
                            params: params
                        )
                        bytes = request.serialize()
                        reportId = request.reportId
                    }

                    return (bytes, reportId, assigned)
                }
                guard let prepared else {
                    sendGate.release()
                    continuation.resume(throwing: HIDPPError.transportError("Too many concurrent HID++ requests"))
                    return
                }

                let outHex = prepared.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                debugLog("[USBTransport] OUT (\(outHex)) -> \(targetDeviceUID ?? "any")")

                // Guard against pre-cancelled task: onCancel may have already
                // fired (before the waiter was added) and was a no-op. Clean up
                // the orphaned waiter manually to prevent a continuation leak.
                if Task.isCancelled {
                    let removed = self.stateQueue.sync { () -> Bool in
                        self.registry.remove(id: waiterID) != nil
                    }
                    sendGate.release()
                    if removed {
                        continuation.resume(throwing: CancellationError())
                    }
                    // If not removed, a concurrent onCancel or handleInputReport
                    // already consumed it — they resumed, so we must not double-resume.
                    return
                }

                // A cancellation can race between the check above and the send;
                // re-check that the waiter is still alive before writing.
                let stillWaiting = self.stateQueue.sync {
                    self.registry.entry(id: waiterID) != nil
                }
                if Task.isCancelled || !stillWaiting {
                    let removed = self.stateQueue.sync { () -> Bool in
                        self.registry.remove(id: waiterID) != nil
                    }
                    sendGate.release()
                    if removed {
                        continuation.resume(throwing: CancellationError())
                    }
                    return
                }

                // Send the report. The async gate serializes SetReport without
                // blocking cooperative threads or input-report parsing.
                let data = Data(prepared.bytes)
                let result: IOReturn = data.withUnsafeBytes { rawBuf -> IOReturn in
                    guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return kIOReturnBadArgument
                    }
                    return IOHIDDeviceSetReport(
                        device,
                        kIOHIDReportTypeOutput,
                        CFIndex(prepared.reportId.rawValue),
                        ptr,
                        data.count
                    )
                }
                sendGate.release()

                if result != kIOReturnSuccess {
                    // Remove waiter and fail — but only if it hasn't been consumed by a response already
                    let removed = self.stateQueue.sync { () -> Bool in
                        self.registry.remove(id: waiterID) != nil
                    }

                    if removed {
                        MXLog.transport.error(
                            "[Transport] setReport.failed result=0x\(String(format: "%08X", result), privacy: .public) uid=\(targetDeviceUID ?? "any", privacy: .public) index=\(deviceIndex, privacy: .public) feature=\(String(format: "0x%02X", featureIndex), privacy: .public) function=\(functionId, privacy: .public) swId=\(prepared.softwareId, privacy: .public)"
                        )
                        debugLog("[USBTransport] SetReport failed: 0x\(String(format: "%08X", result)) for uid=\(targetDeviceUID ?? "any")")
                        let error: HIDPPError
                        if result == IOReturn(bitPattern: 0xE000_02CD) || result == IOReturn(bitPattern: 0xE000_02E2) {
                            error = .exclusiveAccess
                        } else {
                            error = .transportError(String(format: "IOHIDDeviceSetReport failed: 0x%08X", result))
                        }
                        continuation.resume(throwing: error)
                    }
                    // If not removed, it was already consumed by a response handler — don't double-resume
                }
            }
        } onCancel: {
            // Task was cancelled (typically by sendWithTimeout). Clean up the zombie waiter
            // to prevent it from stealing future responses with matching keys.
            let cancelled: RequestRegistry<CheckedContinuation<HIDPPResponse, any Error>>.Entry? =
                self.stateQueue.sync {
                    self.registry.remove(id: waiterID)
                }
            if let cancelled {
                let key = cancelled.key
                let isRootPing = key.featureIndex == 0x00 && key.functionId == 0x01
                if isRootPing {
                    MXLog.transport.debug(
                        "[Transport] req.cancel uid=\(targetDeviceUID ?? "any", privacy: .public) index=\(deviceIndex, privacy: .public) reason=pingTimeout"
                    )
                } else {
                    MXLog.transport.warning(
                        "[Transport] req.cancel uid=\(targetDeviceUID ?? "any", privacy: .public) index=\(deviceIndex, privacy: .public) feature=\(String(format: "0x%02X", key.featureIndex), privacy: .public) function=\(key.functionId, privacy: .public) swId=\(key.softwareId, privacy: .public)"
                    )
                }
                cancelled.payload.resume(throwing: CancellationError())
            }
        }

        return response
    }

    /// HIDTransport protocol conformance — sends to the first available device (for backward compatibility).
    public func send(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        params: [UInt8]
    ) async throws -> HIDPPResponse {
        try await sendWithTimeout(
            targetDeviceUID: nil,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: softwareId,
            params: params
        )
    }

    /// Pick the next unused HID++ softwareId (1-15) for a device.
    static func nextAvailableSoftwareId(used: Set<UInt8>, cursor: inout UInt8) -> UInt8? {
        RequestRegistry<Never>.nextAvailableSoftwareId(used: used, cursor: &cursor)
    }

    /// Write a raw HID report to one open device. Used for HID++ 1.0 receiver
    /// register writes, which carry no feature/softwareId header.
    public func writeRawReport(targetDeviceUID: String, bytes: [UInt8]) async throws {
        guard let reportID = bytes.first else {
            throw HIDPPError.transportError("Empty raw report")
        }
        let device = try onStateQueue { () throws -> IOHIDDevice in
            guard let dev = openDevices[targetDeviceUID] else {
                throw HIDPPError.deviceNotFound
            }
            return dev
        }
        try await sendGate.acquire()
        defer { sendGate.release() }
        let data = Data(bytes)
        let result: IOReturn = data.withUnsafeBytes { rawBuf -> IOReturn in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return kIOReturnBadArgument
            }
            return IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                CFIndex(reportID),
                ptr,
                data.count
            )
        }
        guard result == kIOReturnSuccess else {
            throw HIDPPError.transportError(
                String(format: "IOHIDDeviceSetReport raw failed: 0x%08X", result)
            )
        }
    }

    /// Whether the transport currently holds an open IOHIDDevice for a UID.
    public func isOpen(uid: String) -> Bool {
        stateQueue.sync { openDevices[uid] != nil }
    }

    /// Fail pending requests for a device that just left. Used when evicting a
    /// stale receiver sub-device so its waiters cannot steal responses later.
    public func cancelWaiters(targetDeviceUID: String, deviceIndex: UInt8? = nil) {
        let cancelledCount = onStateQueue { () -> Int in
            let cancelled = registry.cancel(
                targetDeviceUID: targetDeviceUID,
                deviceIndex: deviceIndex
            )
            for entry in cancelled {
                entry.payload.resume(throwing: HIDPPError.deviceNotFound)
            }
            return cancelled.count
        }
        if cancelledCount > 0 {
            MXLog.transport.info(
                "[Transport] cancelWaiters uid=\(String(targetDeviceUID.suffix(8)), privacy: .public) index=\(deviceIndex.map(String.init) ?? "all", privacy: .public) count=\(cancelledCount, privacy: .public)"
            )
        }
    }

    // MARK: - IOKit Callbacks

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        // Debug: log ALL Logitech devices matched by IOHIDManager (before filtering)
        let rawPid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
        let rawName = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Unknown"
        let rawUsagePage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        let rawUsage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
        let rawTransport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? "?"
        let usagePairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString)
        let maxInputSize = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 0
        let maxOutputSize = IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? Int ?? 0
        debugLog("[USBTransport] RAW match: \(rawName) PID=\(String(format: "0x%04X", rawPid)) UsagePage=\(String(format: "0x%04X", rawUsagePage)) Usage=\(String(format: "0x%04X", rawUsage)) Transport=\(rawTransport) MaxIn=\(maxInputSize) MaxOut=\(maxOutputSize)")
        if let pairs = usagePairs as? [[String: Any]] {
            for pair in pairs {
                let up = pair[kIOHIDDeviceUsagePageKey as String] as? Int ?? 0
                let u = pair[kIOHIDDeviceUsageKey as String] as? Int ?? 0
                debugLog("[USBTransport]   UsagePair: UsagePage=\(String(format: "0x%04X", up)) Usage=\(String(format: "0x%04X", u))")
            }
        }

        let interfaceType = classifyInterface(device)
        guard let interfaceType else { return }

        // If this BLE device is already pending (receive-only with retry in progress),
        // attempt to open it again immediately instead of skipping.
        let rawUID = deviceUID(device)
        if interfaceType == .ble {
            let isPending = stateQueue.sync { pendingBLEDevices[rawUID] != nil }
            if isPending {
                attemptBLEDeviceOpen(device, uid: rawUID, interfaceType: interfaceType)
                return
            }
        }

        let pid = rawPid
        let name = rawName
        let uid = deviceUID(device)
        let usagePage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        let usage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0

        let info = IOKitDeviceInfo(
            uid: uid,
            pid: pid,
            name: name,
            transport: interfaceType,
            usagePage: usagePage,
            usage: usage
        )

        let (alreadyOpen, wasNotified) = stateQueue.sync {
            (openDevices[uid] != nil, notifiedDeviceUIDs.contains(uid))
        }

        debugLog("[USBTransport] HID++ match: \(name) PID=\(String(format: "0x%04X", pid)) uid=\(uid) type=\(interfaceType.rawValue) alreadyOpen=\(alreadyOpen) wasNotified=\(wasNotified)")

        // Check if this is a re-enumeration (device coming back after removal debounce)
        let isReEnumeration = stateQueue.sync { removalDebounceTasks[uid] != nil }
        if isReEnumeration {
            removalDebounceTasks[uid]?.cancel()
            removalDebounceTasks.removeValue(forKey: uid)
            DiagnosticCounters.incrementBLEReEnumeration()
            debugLog("[USBTransport] Re-enumeration detected for uid=\(uid) — re-acquiring silently (cycle #\(DiagnosticCounters.bleReEnumerationCount))")

            // Clean up stale pointer mapping from the old IOHIDDevice instance
            stateQueue.sync {
                // Remove old pointer → UID mapping (the old IOHIDDevice pointer is now invalid)
                devicePtrToUID = devicePtrToUID.filter { $0.value != uid }
                // Also clean up pending BLE state if it was in receive-only mode
                pendingBLEDevices.removeValue(forKey: uid)
            }
        }

        // Skip if already open and not re-enumeration
        if alreadyOpen && !isReEnumeration {
            debugLog("[USBTransport] Ignoring duplicate match for uid=\(uid)")
            return
        }

        // Open device for sending — both USB and BLE.
        // BLE HID devices on macOS are virtual devices created by BTLEServer via
        // IOHIDResourceDeviceUserClient. The vendor-specific HID++ collection (0xFF43)
        // is NOT seized by the system event driver, so non-exclusive open should work.
        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult != kIOReturnSuccess {
            if interfaceType == .ble {
                // BLE: register for receive-only and start background retry
                registerPendingBLEDevice(device, uid: uid, info: info, openResult: openResult)
            } else {
                if openResult == IOReturn(bitPattern: 0xE000_02CD) {
                    debugLog("[USBTransport] IOHIDDeviceOpen not ready for uid=\(uid)")
                } else {
                    debugLog("[USBTransport] IOHIDDeviceOpen failed: 0x\(String(format: "%08X", openResult)) uid=\(uid)")
                }
            }
            return
        }

        // Store the raw CFTypeRef pointer — must match the sender pointer in input report callbacks.
        // IOHIDDevice is a CFTypeRef; unsafeBitCast gives us the same pointer value that IOKit
        // passes as the `sender` parameter in IOHIDManagerRegisterInputReportCallback.
        let devicePtr = unsafeBitCast(device, to: Int.self)

        stateQueue.sync {
            openDevices[uid] = device
            deviceInfoMap[uid] = info
            devicePtrToUID[devicePtr] = uid
        }

        debugLog("[USBTransport] Device opened: \(name) (PID: \(String(format: "0x%04X", pid))) uid=\(uid) type=\(interfaceType.rawValue) ptr=\(String(format: "0x%lX", devicePtr))")
        MXLog.transport.info("[USBTransport] Device matched: \(name, privacy: .public) (PID: \(String(format: "0x%04X", pid), privacy: .public)) [\(interfaceType.rawValue, privacy: .public)]")

        // Fire callback only once per device UID (unless it was truly removed and came back)
        if !wasNotified {
            stateQueue.sync { _ = notifiedDeviceUIDs.insert(uid) }

            switch interfaceType {
            case .usb:
                onReceiverMatched?(info)
            case .ble:
                onBLEDeviceMatched?(info)
            }
        } else if isReEnumeration && interfaceType == .ble {
            // BLE re-enumeration with successful open — re-arm volatile state (e.g., thumb divert)
            debugLog("[USBTransport] BLE re-enumeration successful for uid=\(uid) — firing reconnected callback")
            onBLEDeviceReconnected?(uid)
        }
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        let uid = deviceUID(device)
        let devicePtr = unsafeBitCast(device, to: Int.self)

        let (isOpen, isPending, info) = stateQueue.sync {
            let isOpen = openDevices[uid] != nil
            let isPending = pendingBLEDevices[uid] != nil
            let info = deviceInfoMap[uid]
            return (isOpen, isPending, info)
        }

        debugLog("[USBTransport] Device removed: uid=\(uid) isOpen=\(isOpen) isPending=\(isPending) name=\(info?.name ?? "?")")

        // Handle pending BLE device removal (receive-only, retry in progress)
        if isPending {
            stateQueue.sync {
                pendingBLEDevices.removeValue(forKey: uid)
                devicePtrToUID.removeValue(forKey: devicePtr)
                // Keep deviceInfoMap — device will likely reappear
            }
            // Don't cancel retry timer yet — let the debounce decide if truly removed
            removalDebounceTasks[uid]?.cancel()
            let debounceItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                debugLog("[USBTransport] BLE pending debounce expired for uid=\(uid) — truly removed")
                self.cancelBLERetry(uid: uid)
                self.stateQueue.sync {
                    self.deviceInfoMap.removeValue(forKey: uid)
                    self.notifiedDeviceUIDs.remove(uid)
                }
                self.removalDebounceTasks.removeValue(forKey: uid)
            }
            removalDebounceTasks[uid] = debounceItem
            DispatchQueue.main.asyncAfter(deadline: .now() + bleRemovalDebounceDelay, execute: debounceItem)
            return
        }

        guard isOpen, let info else { return }

        if info.transport == .ble {
            // BLE devices: IOKit re-enumerates them every few seconds.
            // DON'T cancel waiters or clear the device immediately — just remove the stale
            // pointer mapping and let the debounce handle true removal. When the device
            // re-appears (handleDeviceMatched), it will silently swap the IOHIDDevice reference.
            stateQueue.sync {
                if let oldDevice = openDevices.removeValue(forKey: uid) {
                    IOHIDDeviceClose(oldDevice, IOOptionBits(kIOHIDOptionsTypeNone))
                }
                devicePtrToUID.removeValue(forKey: devicePtr)
                // Keep deviceInfoMap and notifiedDeviceUIDs — device will likely reappear
            }

            // Cancel any existing debounce for this UID
            removalDebounceTasks[uid]?.cancel()
            onBLEDeviceLost?(info)

            debugLog("[USBTransport] BLE device removed — debouncing \(bleRemovalDebounceDelay)s for uid=\(uid)")
            let debounceItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                debugLog("[USBTransport] BLE debounce expired for uid=\(uid) — device truly removed")

                // Now cancel any pending waiters for this device
                self.stateQueue.sync {
                    let cancelled = self.registry.cancel(
                        where: { $0.targetDeviceUID == uid }
                    )
                    for waiter in cancelled {
                        waiter.payload.resume(throwing: HIDPPError.deviceNotFound)
                    }
                    self.notifiedDeviceUIDs.remove(uid)
                    self.deviceInfoMap.removeValue(forKey: uid)
                }
                self.removalDebounceTasks.removeValue(forKey: uid)
                self.onDeviceRemoved?(info)
            }
            removalDebounceTasks[uid] = debounceItem
            DispatchQueue.main.asyncAfter(deadline: .now() + bleRemovalDebounceDelay, execute: debounceItem)
        } else {
            // USB receiver: clear immediately and cancel all waiters
            stateQueue.sync {
                if let oldDevice = openDevices.removeValue(forKey: uid) {
                    IOHIDDeviceClose(oldDevice, IOOptionBits(kIOHIDOptionsTypeNone))
                }
                devicePtrToUID.removeValue(forKey: devicePtr)
            }

            stateQueue.sync {
                let cancelled = registry.cancel(
                    where: { $0.targetDeviceUID == uid || $0.targetDeviceUID == nil }
                )
                for waiter in cancelled {
                    waiter.payload.resume(throwing: HIDPPError.deviceNotFound)
                }
            }

            // Cancel any existing debounce for this UID
            removalDebounceTasks[uid]?.cancel()

            debugLog("[USBTransport] USB device removed — debouncing \(removalDebounceDelay)s for uid=\(uid)")
            let debounceItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                debugLog("[USBTransport] USB debounce expired for uid=\(uid) — device truly removed")
                self.stateQueue.sync {
                    self.notifiedDeviceUIDs.remove(uid)
                    self.deviceInfoMap.removeValue(forKey: uid)
                }
                self.removalDebounceTasks.removeValue(forKey: uid)
                self.onDeviceRemoved?(info)
            }
            removalDebounceTasks[uid] = debounceItem
            DispatchQueue.main.asyncAfter(deadline: .now() + removalDebounceDelay, execute: debounceItem)
        }
    }

    private func handleInputReport(senderPtr: Int, reportId: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        // Determine which device sent this report
        let senderUID = stateQueue.sync { devicePtrToUID[senderPtr] }

        // IOKit input report callback: check if report[0] already contains the report ID.
        var packet: [UInt8]
        if length > 0, let _ = ReportID(rawValue: report[0]) {
            // Report buffer already includes report ID — use as-is
            packet = [UInt8](repeating: 0, count: length)
            for i in 0..<length {
                packet[i] = report[i]
            }
        } else {
            // Report buffer does NOT include report ID — prepend it
            packet = [UInt8](repeating: 0, count: length + 1)
            packet[0] = UInt8(reportId & 0xFF)
            for i in 0..<length {
                packet[i + 1] = report[i]
            }
        }

        // Filter: only process HID++ packets (report IDs 0x10, 0x11, 0x20)
        guard packet.count >= 3, let _ = ReportID(rawValue: packet[0]) else { return }

        let hex = packet.prefix(min(packet.count, 20)).map { String(format: "%02X", $0) }.joined(separator: " ")
        debugLog("[USBTransport] IN  (\(hex)) from=\(senderUID ?? "unknown")")

        guard let response = HIDPPResponse.parse(packet) else {
            debugLog("[USBTransport] PARSE FAIL reportId=\(String(format: "0x%02X", reportId))")
            return
        }

        debugLog("[USBTransport] PARSED dev=\(response.deviceIndex) feat=\(String(format: "0x%02X", response.featureIndex)) func=\(response.functionId) sw=\(response.softwareId) isErr=\(response.isError)")

        // Match response to a waiter.
        // For BLE devices, we also match on targetDeviceUID to prevent cross-talk between
        // two BLE devices that both use deviceIndex=0x01.
        stateQueue.sync {
            debugLog("[USBTransport] WAITERS(\(registry.count)): \(registry.keys.map { "uid=\($0.targetDeviceUID ?? "any") dev=\($0.deviceIndex) feat=\(String(format: "0x%02X", $0.featureIndex)) func=\($0.functionId) sw=\($0.softwareId)" }.joined(separator: ", "))")

            // Check for error responses (featureIndex 0xFF for HID++ 2.0, 0x8F for HID++ 1.0)
            if response.isAnyError {
                let errorFeatureIndex: UInt8?
                let errorSoftwareId: UInt8?
                let errorCodeValue: UInt8?
                if response.isError {
                    // HID++ 2.0 error payload layout:
                    // [reportId, deviceIndex, 0xFF, requestedFeatureIndex,
                    //  requestedFunctionId|softwareId, errorCode]
                    errorFeatureIndex = packet.count > 3 ? packet[3] : response.errorFeatureIndex
                    let funcAndSoftware: UInt8? = packet.count > 4 ? packet[4] : nil
                    errorSoftwareId = funcAndSoftware.map { $0 & 0x0F }
                    errorCodeValue = packet.count > 5 ? packet[5] : response.errorCode
                } else {
                    errorFeatureIndex = response.errorFeatureIndex
                    errorSoftwareId = nil
                    errorCodeValue = response.errorCode
                }
                if let errorFeatureIndex,
                   let idx = registry.matchErrorIndex(
                       deviceIndex: response.deviceIndex,
                       featureIndex: errorFeatureIndex,
                       softwareId: errorSoftwareId,
                       senderUID: senderUID
                   )
                {
                    let waiter = registry.remove(at: idx)
                    let key = waiter.key
                    let errorCode = HIDPPErrorCode(rawValue: errorCodeValue ?? 0) ?? .unknown
                    debugLog("[USBTransport] ERROR MATCH -> waiter uid=\(key.targetDeviceUID ?? "any") dev=\(key.deviceIndex) feat=\(String(format: "0x%02X", key.featureIndex)) errFeat=\(String(format: "0x%02X", errorFeatureIndex)) errCode=\(errorCode.name)")
                    // Raw packet triage (release-visible): pins down whether the
                    // error belongs to this waiter or is misattributed.
                    // Error packets carry no user data (feature/function/code only).
                    let rawHex = packet.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
                    MXLog.transport.warning(
                        "[Transport] hidpp.error raw=[\(rawHex, privacy: .public)] index=\(key.deviceIndex, privacy: .public) feature=0x\(String(format: "%02X", key.featureIndex), privacy: .public) function=\(key.functionId, privacy: .public) swId=\(key.softwareId, privacy: .public) errorFeature=0x\(String(format: "%02X", errorFeatureIndex), privacy: .public) errorSw=\(errorSoftwareId.map(String.init) ?? "nil", privacy: .public) code=\(errorCode.name, privacy: .public)"
                    )
                    waiter.payload.resume(throwing: HIDPPError.hidppError(
                        code: errorCode,
                        featureIndex: errorFeatureIndex
                    ))
                    return
                }

                let rawHex = packet.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
                let code = HIDPPErrorCode(rawValue: errorCodeValue ?? 0)?.name ?? "unknown"
                if response.isError {
                    MXLog.transport.warning(
                        "[Transport] hidpp.error.unmatched raw=[\(rawHex, privacy: .public)] index=\(response.deviceIndex, privacy: .public) errorFeature=0x\(String(format: "%02X", errorFeatureIndex ?? 0), privacy: .public) errorSw=\(errorSoftwareId.map(String.init) ?? "nil", privacy: .public) code=\(code, privacy: .public) waiters=\(self.registry.count, privacy: .public)"
                    )
                } else {
                    MXLog.transport.debug(
                        "[Transport] hidpp10.error.unmatched raw=[\(rawHex, privacy: .public)] index=\(response.deviceIndex, privacy: .public) code=\(code, privacy: .public)"
                    )
                }
                return
            }

            // Normal response matching — match by deviceIndex + featureIndex + functionId + softwareId + senderUID
            if let idx = registry.matchNormalIndex(
                deviceIndex: response.deviceIndex,
                featureIndex: response.featureIndex,
                functionId: response.functionId,
                softwareId: response.softwareId,
                senderUID: senderUID
            ) {
                let waiter = registry.remove(at: idx)
                debugLog("[USBTransport] MATCH -> waiter uid=\(waiter.key.targetDeviceUID ?? "any") dev=\(waiter.key.deviceIndex)")
                waiter.payload.resume(returning: response)
            } else {
                // Forward unmatched packets to notification handler.
                // This callback fires on the main RunLoop (CFRunLoopGetMain),
                // so we invoke the handler directly — no need to hop threads.
                // The handler itself dispatches to @MainActor via Task if needed.
                if let handler = self.notificationHandler {
                    var uid = senderUID ?? "unknown"
                    // Fallback: if senderUID is unknown (pointer not mapped during BLE re-enumeration),
                    // try to infer the device from deviceInfoMap — BLE devices use deviceIndex=0x01.
                    if uid == "unknown" {
                        if let fallbackUID = self.deviceInfoMap.first(where: { $0.value.transport == .ble })?.key {
                            debugLog("[USBTransport] Using fallback BLE UID \(fallbackUID) for unknown sender")
                            uid = fallbackUID
                        }
                    }
                    handler(uid, response.deviceIndex, response.featureIndex, response.functionId, response.params)
                }
            }
        }
    }

    // MARK: - BLE Retry Logic

    /// Register a BLE device for receive-only mode and start background retry.
    /// Called when `IOHIDDeviceOpen` fails — the device pointer is still registered
    /// in `devicePtrToUID` so input report callbacks can route to it.
    private func registerPendingBLEDevice(_ device: IOHIDDevice, uid: String, info: IOKitDeviceInfo, openResult: IOReturn) {
        let devicePtr = unsafeBitCast(device, to: Int.self)

        let errorName: String
        if openResult == IOReturn(bitPattern: 0xE000_02E2) {
            errorName = "kIOReturnNotPermitted"
        } else if openResult == IOReturn(bitPattern: 0xE000_02C5) {
            errorName = "kIOReturnExclusiveAccess"
        } else if openResult == IOReturn(bitPattern: 0xE000_02CD) {
            errorName = "kIOReturnNotOpen"
        } else {
            errorName = String(format: "0x%08X", openResult)
        }

        debugLog("[USBTransport] BLE device open failed (\(errorName)) for uid=\(uid) — registering for receive-only + retry")
        MXLog.transport.warning("[USBTransport] BLE device \(info.name, privacy: .public) open failed (\(errorName, privacy: .public)) — retrying in background")

        stateQueue.sync {
            pendingBLEDevices[uid] = (device: device, info: info, retries: 0)
            deviceInfoMap[uid] = info
            devicePtrToUID[devicePtr] = uid
        }

        startBLERetryTimer(uid: uid)
    }

    /// Attempt to open a BLE device that was previously pending.
    /// Called on re-enumeration (new IOHIDDevice pointer for same UID) or by retry timer.
    private func attemptBLEDeviceOpen(_ device: IOHIDDevice, uid: String, interfaceType: TransportType?) {
        let devicePtr = unsafeBitCast(device, to: Int.self)

        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult == kIOReturnSuccess {
            debugLog("[USBTransport] BLE retry: device opened successfully for uid=\(uid)!")
            MXLog.transport.info("[USBTransport] BLE device opened after retry for uid=\(uid)")

            // Promote from pending to fully open
            let info = stateQueue.sync { () -> IOKitDeviceInfo? in
                let entry = pendingBLEDevices.removeValue(forKey: uid)
                openDevices[uid] = device
                // Update pointer mapping (old pointer may be stale)
                devicePtrToUID = devicePtrToUID.filter { $0.value != uid }
                devicePtrToUID[devicePtr] = uid
                return entry?.info ?? deviceInfoMap[uid]
            }

            cancelBLERetry(uid: uid)

            if let info {
                // Cancel any removal debounce
                removalDebounceTasks[uid]?.cancel()
                removalDebounceTasks.removeValue(forKey: uid)

                let wasNotified = stateQueue.sync { notifiedDeviceUIDs.contains(uid) }
                if !wasNotified {
                    stateQueue.sync { _ = notifiedDeviceUIDs.insert(uid) }
                    onBLEDeviceMatched?(info)
                } else {
                    // Device was already initialized once — fire the "opened" callback
                    // so DeviceManager can re-initialize HID++ features
                    onBLEDeviceOpened?(info)
                }
            }
        } else {
            // Still failing — update the device pointer (may have changed on re-enumeration)
            stateQueue.sync {
                devicePtrToUID = devicePtrToUID.filter { $0.value != uid }
                devicePtrToUID[devicePtr] = uid
                if var entry = pendingBLEDevices[uid] {
                    entry.device = device
                    pendingBLEDevices[uid] = entry
                }
            }
            debugLog("[USBTransport] BLE retry: still failing for uid=\(uid) (0x\(String(format: "%08X", openResult)))")
        }
    }

    /// Start a background timer that periodically retries IOHIDDeviceOpen for a BLE device.
    private func startBLERetryTimer(uid: String) {
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        // First attempt soon (connection setup usually settles within a
        // second); then fall back to the steady retry cadence.
        timer.schedule(deadline: .now() + 0.75, repeating: bleRetryInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard let entry = self.pendingBLEDevices[uid] else {
                self.cancelBLERetryLocked(uid: uid)
                return
            }

            let retryCount = entry.retries + 1
            if retryCount > self.bleRetryMaxAttempts {
                debugLog("[USBTransport] BLE retry exhausted (\(self.bleRetryMaxAttempts) attempts) for uid=\(uid)")
                MXLog.transport.warning("[USBTransport] BLE device \(entry.info.name, privacy: .public) retry exhausted after \(self.bleRetryMaxAttempts) attempts")
                self.cancelBLERetryLocked(uid: uid)
                return
            }

            self.pendingBLEDevices[uid]?.retries = retryCount
            debugLog("[USBTransport] BLE retry attempt \(retryCount)/\(self.bleRetryMaxAttempts) for uid=\(uid)")

            let device = entry.device
            let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            if openResult == kIOReturnSuccess {
                debugLog("[USBTransport] BLE retry SUCCESS on attempt \(retryCount) for uid=\(uid)!")
                MXLog.transport.info("[USBTransport] BLE device \(entry.info.name, privacy: .public) opened on retry attempt \(retryCount)")

                // Promote from pending to fully open
                let devicePtr = unsafeBitCast(device, to: Int.self)
                let info = entry.info
                self.pendingBLEDevices.removeValue(forKey: uid)
                self.openDevices[uid] = device
                self.devicePtrToUID[devicePtr] = uid

                // Cancel retry timer (must dispatch off stateQueue since cancelBLERetry may use it)
                DispatchQueue.main.async { [weak self] in
                    self?.cancelBLERetry(uid: uid)

                    let wasNotified = self?.stateQueue.sync { self?.notifiedDeviceUIDs.contains(uid) } ?? false
                    if !wasNotified {
                        self?.stateQueue.sync { _ = self?.notifiedDeviceUIDs.insert(uid) }
                        self?.onBLEDeviceMatched?(info)
                    } else {
                        self?.onBLEDeviceOpened?(info)
                    }
                }
            }
        }
        onStateQueue {
            cancelBLERetryLocked(uid: uid)
            bleRetryTimers[uid] = timer
        }
        timer.resume()
        debugLog("[USBTransport] BLE retry timer started for uid=\(uid) (every \(bleRetryInterval)s, max \(bleRetryMaxAttempts) attempts)")
    }

    /// Cancel the retry timer for a BLE device from any thread.
    private func cancelBLERetry(uid: String) {
        onStateQueue {
            cancelBLERetryLocked(uid: uid)
        }
    }

    /// Cancel the retry timer. Assumes the caller is already on `stateQueue`.
    private func cancelBLERetryLocked(uid: String) {
        if let timer = bleRetryTimers.removeValue(forKey: uid) {
            timer.cancel()
            debugLog("[USBTransport] BLE retry timer cancelled for uid=\(uid)")
        }
    }

    // MARK: - Helpers

    /// Classify a device as USB HID++ or BLE HID++, or nil if neither.
    ///
    /// USB receivers expose a dedicated IOHIDDevice with PrimaryUsagePage=0xFF00, Usage=0x01.
    /// BLE direct devices expose a single IOHIDDevice with PrimaryUsage=mouse/keyboard,
    /// but include UsagePage=0xFF43, Usage=0x0202 in their DeviceUsagePairs.
    private func classifyInterface(_ device: IOHIDDevice) -> TransportType? {
        let primaryUsagePage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        let primaryUsage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0

        // USB receiver HID++ interface — dedicated device with primary usage 0xFF00/0x01
        if primaryUsagePage == Self.hidppUsagePage && primaryUsage == Self.hidppUsage {
            return .usb
        }

        // BLE direct device — check Transport property AND look for HID++ in DeviceUsagePairs
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
        if transport == "Bluetooth Low Energy" {
            if let pairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] {
                let hasHIDPP = pairs.contains { pair in
                    let up = pair[kIOHIDDeviceUsagePageKey as String] as? Int ?? 0
                    let u = pair[kIOHIDDeviceUsageKey as String] as? Int ?? 0
                    return up == Self.bleHidppUsagePage && u == Self.bleHidppUsage
                }
                if hasHIDPP {
                    return .ble
                }
            }
        }

        return nil
    }

    /// Check if a device is any HID++ interface (USB or BLE). Legacy compatibility.
    private func isHIDPPInterface(_ device: IOHIDDevice) -> Bool {
        classifyInterface(device) != nil
    }

    /// Generate a unique identifier for a device (for dedup).
    private func deviceUID(_ device: IOHIDDevice) -> String {
        // For BLE devices, use PhysicalDeviceUniqueID if available (stable across reconnects)
        if let physUID = IOHIDDeviceGetProperty(device, "PhysicalDeviceUniqueID" as CFString) as? String {
            let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
            let usage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
            return "phy-\(physUID)-\(pid)-\(usage)"
        }
        // Fallback: location-based UID (USB devices)
        let locationID = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int ?? 0
        let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
        let usage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
        return "\(pid)-\(locationID)-\(usage)"
    }

    /// Get the product ID from a matched device.
    public static func productId(of device: IOHIDDevice) -> Int {
        IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
    }

    /// Get the product name from a matched device.
    public static func productName(of device: IOHIDDevice) -> String {
        IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Unknown"
    }

    // MARK: - Device Lookup

    /// Get info for all currently connected devices.
    public func connectedDevices() -> [IOKitDeviceInfo] {
        stateQueue.sync { Array(deviceInfoMap.values) }
    }

    /// Get info for a specific device by UID.
    public func deviceInfo(uid: String) -> IOKitDeviceInfo? {
        stateQueue.sync { deviceInfoMap[uid] }
    }

    /// Find the UID of a USB receiver device (first matched USB device).
    public func receiverUID() -> String? {
        stateQueue.sync {
            deviceInfoMap.first(where: { $0.value.transport == .usb })?.key
        }
    }

    // MARK: - Timeout Support

    /// Send with timeout, targeting a specific device by UID.
    public func sendWithTimeout(
        targetDeviceUID: String? = nil,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8 = 0x01,
        params: [UInt8] = [],
        timeout: TimeInterval? = nil
    ) async throws -> HIDPPResponse {
        let effectiveTimeout = timeout ?? responseTimeout

        return try await withThrowingTaskGroup(of: HIDPPResponse.self) { group in
            group.addTask {
                try await self.sendTo(
                    targetDeviceUID: targetDeviceUID,
                    deviceIndex: deviceIndex,
                    featureIndex: featureIndex,
                    functionId: functionId,
                    softwareId: softwareId,
                    params: params
                )
            }

            group.addTask {
                try await Task.sleep(for: .seconds(effectiveTimeout))
                throw HIDPPError.timeout
            }

            guard let result = try await group.next() else { throw HIDPPError.timeout }
            group.cancelAll()
            return result
        }
    }
}
