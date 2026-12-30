import AppCore
import HIDPP
import CoreBluetooth
import Foundation
import IOKit.hid
import Observation
import os

/// Minimal GATT session surface used by `DeviceManager` and tests.
protocol BLEInfoSession: AnyObject {
    var onUpdate: ((BLEPeripheralInfo) -> Void)? { get set }
    func open() async throws -> BLEPeripheralInfo
    func close()
}

extension BLEInfoService: BLEInfoSession {}

/// Timing knobs for discovery, retry and sleep/wake recovery.
public struct DeviceTimings: Sendable {
    public var batteryRefreshInterval: TimeInterval
    public var receiverPingTimeout: TimeInterval
    public var blePingTimeout: TimeInterval
    public var dedupRetryDelay: Duration
    public var dedupMaxRetries: Int
    public var bleLostReprobeDelay: Duration
    public var discoverySettleDelay: Duration
    public var wakeWatchInterval: Duration
    public var wakePingTimeout: TimeInterval
    public var watchRearmDelay: TimeInterval
    /// How long a receiver-disconnected device is retained in memory for a
    /// fast reconnect before it is fully removed.
    public var disconnectedRetentionDelay: Duration

    public init(
        batteryRefreshInterval: TimeInterval = 300,
        receiverPingTimeout: TimeInterval = 1.5,
        blePingTimeout: TimeInterval = 5,
        dedupRetryDelay: Duration = .milliseconds(500),
        dedupMaxRetries: Int = 4,
        bleLostReprobeDelay: Duration = .milliseconds(4500),
        discoverySettleDelay: Duration = .seconds(2),
        wakeWatchInterval: Duration = .seconds(1),
        wakePingTimeout: TimeInterval = 0.5,
        watchRearmDelay: TimeInterval = 0.3,
        disconnectedRetentionDelay: Duration = .seconds(60)
    ) {
        self.batteryRefreshInterval = batteryRefreshInterval
        self.receiverPingTimeout = receiverPingTimeout
        self.blePingTimeout = blePingTimeout
        self.dedupRetryDelay = dedupRetryDelay
        self.dedupMaxRetries = dedupMaxRetries
        self.bleLostReprobeDelay = bleLostReprobeDelay
        self.discoverySettleDelay = discoverySettleDelay
        self.wakeWatchInterval = wakeWatchInterval
        self.wakePingTimeout = wakePingTimeout
        self.watchRearmDelay = watchRearmDelay
        self.disconnectedRetentionDelay = disconnectedRetentionDelay
    }
}

/// Manages discovery and lifecycle of Logitech HID++ devices.
///
/// Uses a single IOHIDManager (via USBTransport) that discovers BOTH:
///   - USB: Bolt/Unifying receivers (UsagePage=0xFF00, Usage=0x01) → probes indices 1-6
///   - BLE: Direct BLE devices (UsagePage=0xFF43, Usage=0x0202) → deviceIndex=0x01
///
/// When the same device is found on both USB and BLE, USB is preferred (lower latency).
/// Applies saved settings on reconnect and refreshes battery periodically.
@Observable
@MainActor
final class DeviceManager {

    // MARK: - Published State

    var devices: [LogiDevice] = []
    var isScanning: Bool = false
    var statusMessage: String = "Idle"
    /// Cleared when the user continues without Bluetooth; IOKit and USB still
    /// work, only the CoreBluetooth scanner is skipped.
    var useBluetooth: Bool = true

    // MARK: - Private

    private var transport: (any DiscoveryTransport)?
    private let timings: DeviceTimings
    private let makeTransport: () -> any DiscoveryTransport

    /// Bumped on every stop/start. In-flight probes capture it and refuse to
    /// publish into a newer session.
    private var discoveryGeneration = 0

    private var batteryRefreshTask: Task<Void, Never>?
    /// Cleanup tasks for receiver-disconnected devices kept briefly in memory.
    private var disconnectRetentionTasks: [UUID: Task<Void, Never>] = [:]
    /// Sleep/wake recovery state machine (ping loop + coalesced reload).
    private var healthMonitor: DeviceHealthMonitor!
    /// Guards against multiple probeReceiverDevices() from multiple HID interface matches.
    private var isProbing: Bool = false
    /// A BLE removal asked for a receiver reprobe while a probe was already running.
    private var pendingReceiverReprobe = false
    /// Discovery work still in flight. isScanning stays true until all of it
    /// finishes, so one flow's defer cannot end another flow's scan early.
    private var activeBLEInitializations = 0
    private var activeCBInitializations = 0
    private var discoverySettleTask: Task<Void, Never>?
    /// Device IDs that existed before a rescan. Kept visible while the scan
    /// runs, then pruned if the rescan did not rediscover them.
    private var preservedDeviceIDs: Set<UUID> = []

    /// Track transport type per device (by LogiDevice.id).
    var deviceTransportType: [UUID: TransportType] = [:]

    /// Map from IOKit device UID → LogiDevice.id, for removal routing.
    private var uidToDeviceId: [String: UUID] = [:]

    /// Map from LogiDevice.id → IOKit device UID, for send routing.
    private var deviceIdToUID: [UUID: String] = [:]

    /// Last Bolt receiver that was probed. Used to reprobe after a BLE device
    /// leaves, since it may have rejoined the receiver via host switch.
    private var lastReceiverUID: String?

    /// BLE device UIDs currently being initialized — prevents concurrent init from re-enumeration.
    private var initializingBLEUIDs: Set<String> = []

    /// BLE device UIDs that have been successfully initialized — prevents re-init on re-enumeration.
    private var initializedBLEUIDs: Set<String> = []

    // MARK: - CoreBluetooth BLE (read-only: battery + device info)

    /// CoreBluetooth scanner for BLE Logitech devices.
    private var bleScanner: BLEScanner?

    /// Active BLEInfoService instances, keyed by CBPeripheral UUID.
    private var bleInfoServices: [UUID: any BLEInfoSession] = [:]

    /// BLE-only devices discovered via CoreBluetooth (battery + device info only).
    /// These are NOT full LogiDevice instances — HID++ is inaccessible via BLE.
    var bleDevices: [BLEPeripheralInfo] = []

    /// CBPeripheral UUIDs currently being initialized — prevents concurrent init.
    private var initializingCBPeripherals: Set<UUID> = []

    /// CBPeripheral UUIDs that have been successfully initialized.
    private var initializedCBPeripherals: Set<UUID> = []

    /// Notification observer token for mic-mute config changes.
    /// Non-isolated so deinit (nonisolated) can remove it. Set once in init.
    @ObservationIgnored nonisolated(unsafe) private var micMuteObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var scrollRearmObserver: NSObjectProtocol?

    // MARK: - Init

    init(
        timings: DeviceTimings = DeviceTimings(),
        makeTransport: @escaping () -> any DiscoveryTransport = { USBTransport() }
    ) {
        self.timings = timings
        self.makeTransport = makeTransport
        // Refresh F9 fallback routing whenever mic-mute config changes (UI toggle,
        // divert armed/cleared). Coalesced on the main queue.
        micMuteObserver = NotificationCenter.default.addObserver(
            forName: .micMuteConfigChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMicMuteState()
            }
        }
        // Native scroll arrived while HID++ hi-res was active: the device woke
        // from sleep with its target/divert cleared. Reload it.
        scrollRearmObserver = NotificationCenter.default.addObserver(
            forName: .scrollDeviceNeedsRearm,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let owner = note.userInfo?["owner"] as? UUID else { return }
            Task { @MainActor [weak self] in
                self?.healthMonitor.scrollFallback(deviceID: owner)
            }
        }
        healthMonitor = DeviceHealthMonitor(
            timings: DeviceHealthTimings(watchInterval: timings.wakeWatchInterval),
            ping: { [weak self] id in
                guard let self,
                      let device = self.devices.first(where: { $0.id == id }),
                      device.isSessionActive
                else { return false }
                return await self.pingDevice(device, timeout: self.timings.wakePingTimeout)
            },
            reload: { [weak self] id, reason in
                await self?.reloadDeviceAfterWake(deviceID: id, reason: reason)
            }
        )
        // Discovery is started explicitly by the app layer: creating the
        // manager must never touch IOHID or CoreBluetooth on its own.
    }

    deinit {
        if let micMuteObserver {
            NotificationCenter.default.removeObserver(micMuteObserver)
        }
        if let scrollRearmObserver {
            NotificationCenter.default.removeObserver(scrollRearmObserver)
        }
    }

    // MARK: - Discovery

    /// Start discovery via IOHIDManager (handles both USB and BLE).
    func startDiscovery() {
        guard transport == nil else { return }
        discoveryGeneration &+= 1
        let generation = discoveryGeneration

        MXLog.discovery.info(
            "[Discovery] start generation=\(generation, privacy: .public) useBluetooth=\(self.useBluetooth, privacy: .public) knownDevices=\(self.devices.count, privacy: .public)"
        )
        statusMessage = "Starting discovery..."
        isScanning = true

        // If no transport matches, settle the scan instead of leaving
        // isScanning true until the caller's deadline expires.
        discoverySettleTask?.cancel()
        let settleDelay = timings.discoverySettleDelay
        discoverySettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled, let self,
                  self.discoveryGeneration == generation else { return }
            MXLog.discovery.info(
                "[Discovery] settle generation=\(generation, privacy: .public) probing=\(self.isProbing, privacy: .public) ble=\(self.activeBLEInitializations, privacy: .public) cb=\(self.activeCBInitializations, privacy: .public) scanning=\(self.isScanning, privacy: .public)"
            )
            self.finishScanIfIdle()
        }

        let t = makeTransport()
        self.transport = t

        // USB receiver matched — probe sub-devices 1-6
        t.onReceiverMatched = { [weak self] info in
            MXLog.discovery.info("[DeviceManager] USB receiver matched: \(info.name, privacy: .public) PID=\(String(format: "0x%04X", info.pid), privacy: .public)")
            Task { @MainActor [weak self] in
                guard let self, !self.isProbing else {
                    MXLog.discovery.info("[Discovery] receiver.probe.skip reason=alreadyProbing")
                    return
                }
                await self.probeReceiverDevices(receiverUID: info.uid)
            }
        }

        // BLE direct device matched — initialize as direct device
        t.onBLEDeviceMatched = { [weak self] info in
            MXLog.discovery.info("[DeviceManager] BLE device matched via IOKit: \(info.name, privacy: .public) PID=\(String(format: "0x%04X", info.pid), privacy: .public)")
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.initializeBLEDevice(info: info)
            }
        }

        // Device removed
        t.onDeviceRemoved = { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleDeviceRemoved(info: info)
            }
        }

        // BLE device successfully opened after retry (was previously in receive-only mode)
        t.onBLEDeviceOpened = { [weak self] info in
            MXLog.discovery.info("[DeviceManager] BLE device opened after retry: \(info.name, privacy: .public)")
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Allow re-initialization by clearing the previous state
                self.initializedBLEUIDs.remove(info.uid)
                await self.initializeBLEDevice(info: info)
            }
        }

        // BLE device re-acquired after IOKit re-enumeration — re-arm volatile state
        t.onBLEDeviceReconnected = { [weak self] uid in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleBLEDeviceReconnected(uid: uid)
            }
        }

        // BLE disappeared — check early whether it switched to the receiver.
        t.onBLEDeviceLost = { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleBLEDeviceLost(info: info)
            }
        }

        Task {
            do {
                try await t.open()
                MXLog.discovery.info("[DeviceManager] IOHIDManager opened, scanning for Logitech devices (USB + BLE)...")
            } catch HIDPPError.tccDenied {
                guard self.discoveryGeneration == generation, self.transport === t else { return }
                MXLog.discovery.error("[DeviceManager] TCC denied — Input Monitoring permission not granted")
                self.transport = nil
                self.isScanning = false
                self.statusMessage = "Input Monitoring permission required"
            } catch {
                // A rescan may have replaced this transport while open() was
                // failing; never tear down the new session.
                guard self.discoveryGeneration == generation, self.transport === t else { return }
                MXLog.discovery.error("[DeviceManager] Failed to open IOHIDManager: \(error.localizedDescription, privacy: .public)")
                // Reset state so startDiscovery() can be called again (e.g. via Rescan button)
                self.transport = nil
                self.isScanning = false
                self.statusMessage = "Failed to open HID manager"
            }
        }

        // Start CoreBluetooth scanner in parallel — handles BLE devices that IOKit can't access
        if useBluetooth {
            startBLEScanner()
        }

        // F9 fallback tap fires the same engine + overlay as the HID++ divert path.
        // Debounce inside the engine guards against double-fire when both trigger.
        F9KeyMonitor.shared.onF9Pressed = {
            Task { @MainActor in
                let muted = MicMuteEngine.shared.toggleFromKeypress()
                MicMuteUI.presenter?.reflect(muted: muted)
            }
        }
    }

    /// Stop all discovery and clean up.
    func stopDiscovery() {
        discoveryGeneration &+= 1
        MXLog.discovery.info(
            "[Discovery] stop generation=\(self.discoveryGeneration, privacy: .public) devices=\(self.devices.count, privacy: .public) probing=\(self.isProbing, privacy: .public) preserving=\(self.preservedDeviceIDs.count, privacy: .public)"
        )
        isProbing = false
        pendingReceiverReprobe = false
        activeBLEInitializations = 0
        activeCBInitializations = 0
        preservedDeviceIDs.removeAll()
        discoverySettleTask?.cancel()
        discoverySettleTask = nil
        lastReceiverUID = nil
        // The transport is going away; release the scroll pipeline so the
        // next session starts from a clean state.
        ScrollInterceptor.shared.releaseAll()
        stopBatteryRefresh()
        healthMonitor?.stop()
        for task in disconnectRetentionTasks.values { task.cancel() }
        disconnectRetentionTasks.removeAll()
        // Cached offline devices do not survive a discovery stop/rescan.
        devices.removeAll { !$0.isSessionActive }

        transport?.close()
        transport = nil

        // Stop CoreBluetooth scanner and close all BLE info services
        bleScanner?.stopScanning()
        bleScanner = nil
        for (_, svc) in bleInfoServices { svc.close() }
        bleInfoServices.removeAll()
        bleDevices.removeAll()
        initializingCBPeripherals.removeAll()
        initializedCBPeripherals.removeAll()

        deviceTransportType.removeAll()
        uidToDeviceId.removeAll()
        deviceIdToUID.removeAll()
        initializingBLEUIDs.removeAll()
        initializedBLEUIDs.removeAll()
        BatteryNotifier.reset()
        isScanning = false
        statusMessage = "Stopped"
        refreshMicMuteState()
    }

    /// Mark the scan finished once every discovery flow is idle.
    private func finishScanIfIdle() {
        guard !isProbing, activeBLEInitializations == 0, activeCBInitializations == 0 else { return }
        let wasScanning = isScanning
        isScanning = false
        if wasScanning {
            MXLog.discovery.info(
                "[Discovery] idle devices=\(self.devices.count, privacy: .public) preserved=\(self.preservedDeviceIDs.count, privacy: .public)"
            )
        }
        reconcilePreservedDevices()
    }

    /// Drop preserved pre-rescan devices that were not rediscovered. Keep
    /// them visible while the scan runs so the list does not flicker.
    private func reconcilePreservedDevices() {
        guard !preservedDeviceIDs.isEmpty else { return }
        let stale = devices.filter { preservedDeviceIDs.contains($0.id) }
        preservedDeviceIDs.removeAll()
        guard !stale.isEmpty else { return }
        MXLog.discovery.info(
            "[Discovery] preserved.prune count=\(stale.count, privacy: .public) names=\(stale.map(\.name).joined(separator: ","), privacy: .public)"
        )
        for device in stale {
            cancelStaleWaiters(for: device)
            removeTrackedDevice(id: device.id, resetTarget: false)
        }
        updateStatus()
        setupNotificationRouting()
        refreshMicMuteState()
        if devices.isEmpty {
            stopBatteryRefresh()
        }
        postDeviceStateChanged()
    }

    /// Drop shared scroll state when no scroll-capable device remains. The
    /// interceptor is global, so a removed device must not keep suppressing
    /// native wheel events from the transport that replaced it.
    private func releaseScrollStateIfUnused(removedIDs: [UUID] = []) {
        let scrollDevices = devices.filter { $0.scrollBehavior != nil && $0.isSessionActive }
        guard let active = scrollDevices.first else {
            ScrollInterceptor.shared.releaseAll()
            return
        }
        // Only hand ownership to a remaining scroll device if the removed
        // device owned the pipeline, ownership is empty, or the recorded owner
        // is no longer tracked. Otherwise keep the existing owner intact.
        let currentOwner = ScrollInterceptor.shared.ownerID
        let ownerStillTracked = currentOwner.map { owner in
            scrollDevices.contains { $0.id == owner }
        } ?? false
        if currentOwner == nil
            || !ownerStillTracked
            || removedIDs.contains(where: { $0 == currentOwner })
        {
            ScrollInterceptor.shared.claim(owner: active.id)
            active.scrollBehavior?.syncServices()
        }
    }

    private func hasUSBDevice(named name: String) -> Bool {
        devices.contains {
            $0.isSessionActive
                && deviceTransportType[$0.id] == .usb
                && BLEDeviceMatcher.matches($0.name, name)
        }
    }

    private func activeHIDDevice(matchingName name: String) -> LogiDevice? {
        devices.first {
            $0.isSessionActive && BLEDeviceMatcher.matches($0.name, name)
        }
    }

    private func activeHIDDevice(matchingBLE info: BLEPeripheralInfo) -> LogiDevice? {
        devices.first {
            $0.isSessionActive && BLEDeviceMatcher.matches(hidName: $0.name, bleInfo: info)
        }
    }

    /// Whether another active device already owns this transport UID + index.
    private func isSlotReused(by device: LogiDevice) -> Bool {
        let uid = (device.transport as? DeviceTransportAdapter)?.targetDeviceUID
        return devices.contains { current in
            current.id != device.id
                && current.isSessionActive
                && current.deviceIndex == device.deviceIndex
                && (current.transport as? DeviceTransportAdapter)?.targetDeviceUID == uid
        }
    }

    /// Fail pending requests for a device that just left the receiver.
    private func cancelStaleWaiters(for device: LogiDevice) {
        guard let uid = deviceIdToUID[device.id] else { return }
        transport?.cancelWaiters(
            targetDeviceUID: uid,
            deviceIndex: device.deviceIndex
        )
    }

    /// Replace an existing device in place, preserving its list position and
    /// last known battery values until the new instance finishes loading.
    private func replaceTrackedDevice(oldID: UUID, with device: LogiDevice) {
        guard let old = devices.first(where: { $0.id == oldID }) else {
            devices.append(device)
            return
        }
        device.battery.level = old.battery.level
        device.battery.charging = old.battery.charging
        device.battery.statusText = old.battery.statusText
        old.isSessionActive = false
        cancelStaleWaiters(for: old)
        ScrollInterceptor.shared.transferOwnership(from: oldID, to: device.id)
        deviceTransportType.removeValue(forKey: oldID)
        deviceIdToUID.removeValue(forKey: oldID)
        uidToDeviceId = uidToDeviceId.filter { $0.value != oldID }
        if let index = devices.firstIndex(where: { $0.id == oldID }) {
            devices[index] = device
        } else {
            devices.append(device)
        }
        MXLog.discovery.info(
            "[Discovery] device.replace name=\(device.name, privacy: .public) index=\(device.deviceIndex, privacy: .public) position=\(self.devices.firstIndex(where: { $0.id == device.id }) ?? -1, privacy: .public) battery=\(device.battery.level, privacy: .public)%"
        )
    }

    /// Remove one device from every manager map and release scroll if it was
    /// the last scroll-capable device.
    private func removeTrackedDevice(id: UUID, resetTarget: Bool = true) {
        let removed = devices.first(where: { $0.id == id })
        if resetTarget, let removed, removed.isSessionActive, removed.scrollBehavior != nil {
            // Best-effort hardware cleanup: return the wheel to HID mode even
            // if the device is being evicted mid-load. Skip when a newer
            // device already took over the same receiver slot/route.
            let removedUID = deviceIdToUID[removed.id]
            let removedIndex = removed.deviceIndex
            let removedID = removed.id
            Task { @MainActor [weak self] in
                guard let self else { return }
                let slotReused = self.devices.contains { current in
                    current.id != removedID
                        && current.deviceIndex == removedIndex
                        && self.deviceIdToUID[current.id] == removedUID
                }
                guard !slotReused else { return }
                await removed.resetHiResTarget()
            }
        }
        MXLog.discovery.info(
            "[Discovery] device.remove name=\(removed?.name ?? "?", privacy: .public) id=\(id.uuidString.prefix(8), privacy: .public) index=\(removed?.deviceIndex ?? 0, privacy: .public) resetTarget=\(resetTarget, privacy: .public)"
        )
        disconnectRetentionTasks.removeValue(forKey: id)?.cancel()
        healthMonitor?.remove(deviceID: id)
        removed?.isSessionActive = false
        devices.removeAll { $0.id == id }
        deviceTransportType.removeValue(forKey: id)
        deviceIdToUID.removeValue(forKey: id)
        uidToDeviceId = uidToDeviceId.filter { $0.value != id }
        releaseScrollStateIfUnused(removedIDs: [id])
        setupNotificationRouting()
        postDeviceStateChanged()
    }

    /// Push a discovery change to AppModel even while the popover is closed.
    private func postDeviceStateChanged() {
        NotificationCenter.default.post(name: .deviceStateChanged, object: nil)
    }

    // MARK: - Scroll Target Reset

    /// Reset HiResScroll target to HID mode on all scroll devices.
    /// Called during app termination to ensure the scroll wheel works via macOS after exit.
    func resetScrollTargetForAllDevices() async {
        for device in devices {
            await device.resetHiResTarget()
        }
    }

    // MARK: - USB Receiver Probe

    /// Probe device indices 1-6 on the receiver to find connected devices.
    ///
    /// Flow:
    /// 1. Ping each index (1-6) with timeout to find active devices.
    /// 2. For each responding device, run base initialization (name + features).
    /// 3. Match a descriptor by HID++ name and load its capabilities
    ///    (saved preferences are re-applied during capability load).
    /// HID++ 1.0 receiver register write enabling WIRELESS | SOFTWARE_PRESENT
    /// connection notifications (Flags = 0x000900, 3 bytes big-endian).
    static let receiverNotificationFlagsReport: [UInt8] = [0x10, 0xFF, 0x80, 0x00, 0x00, 0x09, 0x00]

    private func probeReceiverDevices(receiverUID: String) async {
        guard let transport else { return }
        lastReceiverUID = receiverUID
        guard !isProbing else {
            debugLog("[DeviceManager] probeReceiverDevices: already probing, skipping")
            return
        }
        let generation = discoveryGeneration
        isProbing = true
        isScanning = true
        do {
            try await transport.writeRawReport(
                targetDeviceUID: receiverUID,
                bytes: Self.receiverNotificationFlagsReport
            )
            MXLog.discovery.info("[Receiver] notifications.enabled uid=\(String(receiverUID.suffix(8)), privacy: .public)")
        } catch {
            MXLog.discovery.warning("[Receiver] notifications.enable.failed error=\(error.localizedDescription, privacy: .public)")
        }
        guard generation == discoveryGeneration, self.transport === transport else { return }
        defer {
            // A newer session owns the flags now; do not clear its markers.
            if generation == discoveryGeneration {
                isProbing = false
                finishScanIfIdle()
                if pendingReceiverReprobe, let uid = lastReceiverUID {
                    pendingReceiverReprobe = false
                    let generation = discoveryGeneration
                    Task { @MainActor [weak self] in
                        guard let self, self.discoveryGeneration == generation else { return }
                        await self.probeReceiverDevices(receiverUID: uid)
                    }
                }
            }
        }

        statusMessage = "Probing receiver for devices..."
        MXLog.discovery.info(
            "[Discovery] receiver.probe.start generation=\(generation, privacy: .public) receiver=\(String(receiverUID.suffix(8)), privacy: .public)"
        )
        var discovered: [LogiDevice] = []

        // Create an adapter targeting the receiver's IOHIDDevice
        let adapter = DeviceTransportAdapter(transport: transport, targetDeviceUID: receiverUID)

        var pendingLoads: [LogiDevice] = []

        // Ping, initialize, and publish each index independently as soon as it
        // answers. Fast devices appear immediately; a slow keyboard (up to
        // ~800ms wake latency) or absent indices never delay the others.
        let timeout = timings.receiverPingTimeout
        let probeTasks: [Task<LogiDevice?, Never>] = (UInt8(1)...UInt8(6)).map { index in
            Task { @MainActor in
                do {
                    _ = try await adapter.sendWithTimeout(
                        deviceIndex: index,
                        featureIndex: 0x00,
                        functionId: 0x01,
                        params: [0x00, 0x00, 0xAA],
                        timeout: timeout
                    )
                } catch {
                    return nil
                }
                guard generation == discoveryGeneration, self.transport === transport else { return nil }
                return await self.initializeReceiverDevice(
                    index: index,
                    adapter: adapter,
                    generation: generation,
                    transport: transport
                )
            }
        }
        await withTaskGroup(of: LogiDevice?.self) { group in
            for task in probeTasks {
                group.addTask { await task.value }
            }

            for await device in group {
                guard generation == discoveryGeneration, self.transport === transport else {
                    group.cancelAll()
                    break
                }
                guard let device else { continue }

                MXLog.discovery.info(
                    "[Discovery] publish name=\(device.name, privacy: .public) index=\(device.deviceIndex, privacy: .public)"
                )

                // Check if this device is already connected via BLE — if so, remove the BLE version
                removeDuplicateBLEDevice(name: device.name)

                prepareDiscovery(device)
                discovered.append(device)
                pendingLoads.append(device)

                // Swap this index in immediately, before capability loading.
                // The completion pass below evicts same-receiver devices this
                // probe did not rediscover.
                let key = "\(receiverUID):\(device.deviceIndex)"
                if let oldId = uidToDeviceId[key] {
                    replaceTrackedDevice(oldID: oldId, with: device)
                } else {
                    devices.append(device)
                }
                deviceTransportType[device.id] = .usb
                uidToDeviceId[key] = device.id
                deviceIdToUID[device.id] = receiverUID
                setupNotificationRouting()
                updateStatus()
                postDeviceStateChanged()
            }
        }

        // A rescan may have replaced this session while the last probe ran.
        guard generation == discoveryGeneration, self.transport === transport else { return }

        // Evict USB devices from this receiver that this probe did not
        // rediscover (switched off or moved to BLE). Done before capability
        // loading so the device list settles as soon as identities are known.
        let discoveredIds = Set(discovered.map(\.id))
        let staleDevices = devices.filter {
            deviceTransportType[$0.id] == .usb
                && deviceIdToUID[$0.id] == receiverUID
                && !discoveredIds.contains($0.id)
        }
        for device in staleDevices {
            cancelStaleWaiters(for: device)
            removeTrackedDevice(id: device.id)
        }
        setupNotificationRouting()
        updateStatus()

        // Load capabilities after every device on the receiver is visible.
        for device in pendingLoads {
            await device.loadCapabilities(createStates: false)
            guard generation == discoveryGeneration, self.transport === transport else {
                // A rescan owns the list now; hand the old target back only if
                // no newer device already took over its transport slot.
                if !isSlotReused(by: device) {
                    await device.resetHiResTarget()
                }
                return
            }
            guard device.isSessionActive, devices.contains(where: { $0.id == device.id }) else {
                // The device was evicted/replaced while loading (e.g. USB
                // duplicate won over BLE). Do not touch global scroll state
                // for a device that is no longer tracked.
                if !isSlotReused(by: device) {
                    await device.resetHiResTarget()
                }
                removeTrackedDevice(id: device.id)
                continue
            }
            // hiResScrollFeatureIndex is known now; refresh the fast-path map.
            setupNotificationRouting()
            refreshMicMuteState()
            postDeviceStateChanged()
        }

        MXLog.discovery.info("[DeviceManager] USB discovery complete: found \(discovered.count) device(s)")

        setupNotificationRouting()
        refreshMicMuteState()

        if !devices.isEmpty {
            startBatteryRefresh()
        } else {
            MXLog.discovery.warning("[DeviceManager] No devices found on receiver")
        }
    }

    /// Initialize one receiver sub-device (identity + feature enumeration).
    private func initializeReceiverDevice(
        index: UInt8,
        adapter: DeviceTransportAdapter,
        generation: Int,
        transport: any DiscoveryTransport
    ) async -> LogiDevice? {
        do {
            let startedAt = ContinuousClock.now
            MXLog.discovery.info("[Discovery] device.init.start index=\(index, privacy: .public)")
            let device = LogiDevice(deviceIndex: index, transport: adapter)
            try await device.initialize()
            guard generation == discoveryGeneration, self.transport === transport else { return nil }
            let duration = startedAt.duration(to: .now)
            let ms = duration.components.seconds * 1000
                + duration.components.attoseconds / 1_000_000_000_000_000
            MXLog.discovery.info(
                "[Discovery] device.init.done index=\(index, privacy: .public) name=\(device.name, privacy: .public) durationMs=\(ms, privacy: .public)"
            )
            return device
        } catch let error as HIDPPError {
            switch error {
            case .timeout:
                MXLog.discovery.debug("[DeviceManager] No device at index \(index) (timeout)")
            case .hidppError(let code, _):
                MXLog.discovery.debug("[DeviceManager] No device at index \(index) (HID++ error: \(code.name))")
            default:
                MXLog.discovery.warning("[DeviceManager] Error probing index \(index): \(error.localizedDescription, privacy: .public)")
            }
            return nil
        } catch {
            MXLog.discovery.warning("[DeviceManager] Error probing index \(index): \(error, privacy: .public)")
            return nil
        }
    }

    // MARK: - Typed Device Creation

    // MARK: - Descriptor Matching

    /// Match a descriptor, attach behaviors, and create local capability
    /// states without any HID++ I/O. Capability loading follows separately.
    private func prepareDiscovery(_ device: LogiDevice, pid: Int? = nil) {
        device.descriptor = DeviceDescriptors.match(pid: pid, name: device.name, kind: device.deviceKind)
        device.attachBehaviors()
        CapabilityHandlers.createStates(for: device.descriptor.capabilities, on: device)
        // Publish the hi-res feature index before setupNotificationRouting so
        // the fast path is ready as soon as ScrollBehavior writes target mode.
        if device.descriptor.scroll != nil,
           let hiRes = device.features.first(where: { $0.featureId == HiResScrollFeature.featureId })
        {
            device.hiResScrollFeatureIndex = hiRes.index
        }
        MXLog.discovery.info("[DeviceManager] \(device.name, privacy: .public) matched descriptor '\(device.descriptor.id, privacy: .public)'")
    }

    // MARK: - BLE Direct Device Initialization

    /// Initialize a BLE device discovered via IOKit.
    /// BLE direct devices use deviceIndex=0x01 (they are their own "receiver").
    private func initializeBLEDevice(info: IOKitDeviceInfo, dedupAttempt: Int = 0) async {
        guard let transport else { return }

        let deviceIndex: UInt8 = 0x01

        // Guard: skip if this UID is already being initialized, was already initialized, or permanently failed
        if initializingBLEUIDs.contains(info.uid) {
            debugLog("[DeviceManager] BLE IOKit skip \(info.name) — already initializing uid=\(info.uid)")
            purgeCoreBluetoothDuplicates(matching: info.name)
            return
        }
        if initializedBLEUIDs.contains(info.uid) {
            debugLog("[DeviceManager] BLE IOKit skip \(info.name) — already initialized uid=\(info.uid)")
            let existingName = uidToDeviceId[info.uid]
                .flatMap { id in devices.first(where: { $0.id == id })?.name }
            purgeCoreBluetoothDuplicates(matching: existingName ?? info.name)
            return
        }

        let generation = discoveryGeneration
        initializingBLEUIDs.insert(info.uid)
        activeBLEInitializations += 1
        isScanning = true
        defer {
            if generation == discoveryGeneration {
                initializingBLEUIDs.remove(info.uid)
                activeBLEInitializations -= 1
                finishScanIfIdle()
            }
        }

        // Dedup: prefer USB when the same device is really on the receiver.
        // A device switched to BLE never triggers a USB removal (the receiver
        // stays plugged in), so evict the stale USB incarnation when it no
        // longer answers instead of skipping BLE forever.
        if hasUSBDevice(named: info.name) {
            guard await evictStaleUSBDeviceIfDead(name: info.name) else {
                debugLog("[DeviceManager] BLE IOKit skip \(info.name) — already on USB")
                MXLog.discovery.info("[DeviceManager] Skipping BLE device \(info.name, privacy: .public) — already connected via USB")
                purgeCoreBluetoothDuplicates(matching: info.name)
                scheduleBLEDedupRetry(info: info, generation: generation, attempt: dedupAttempt)
                return
            }
            guard generation == discoveryGeneration, self.transport === transport else { return }
        }

        debugLog("[DeviceManager] BLE IOKit: initializing \(info.name) PID=\(String(format: "0x%04X", info.pid)) uid=\(info.uid)")
        MXLog.discovery.info(
            "[Discovery] ble.init.start name=\(info.name, privacy: .public) uid=\(String(info.uid.suffix(8)), privacy: .public) attempt=\(dedupAttempt, privacy: .public)"
        )
        statusMessage = "Connecting to \(info.name)..."

        // Create an adapter targeting this specific BLE device
        let adapter = DeviceTransportAdapter(transport: transport, targetDeviceUID: info.uid)

        do {
            // Ping to confirm device is responsive
            debugLog("[DeviceManager] BLE IOKit: pinging \(info.name) at deviceIndex=\(deviceIndex)...")
            let _ = try await adapter.sendWithTimeout(
                deviceIndex: deviceIndex,
                featureIndex: 0x00,
                functionId: 0x01,
                params: [0x00, 0x00, 0xBB],
                timeout: timings.blePingTimeout
            )
            guard generation == discoveryGeneration, self.transport === transport else { return }

            debugLog("[DeviceManager] BLE IOKit: ping succeeded for \(info.name)!")
            MXLog.discovery.info("[DeviceManager] BLE device \(info.name, privacy: .public) responded to ping")

            // Discover identity
            let device = LogiDevice(deviceIndex: deviceIndex, transport: adapter)
            try await device.initialize()
            guard generation == discoveryGeneration, self.transport === transport else { return }

            // Re-check dedup after initialization (name might differ from IOKit product name)
            if hasUSBDevice(named: device.name) {
                let evicted = await evictStaleUSBDeviceIfDead(name: device.name)
                guard generation == discoveryGeneration, self.transport === transport else { return }
                guard evicted else {
                    debugLog("[DeviceManager] BLE IOKit skip \(device.name) — already on USB (post-init dedup)")
                    purgeCoreBluetoothDuplicates(matching: device.name)
                    scheduleBLEDedupRetry(info: info, generation: generation, attempt: dedupAttempt)
                    return
                }
            }

            prepareDiscovery(device, pid: info.pid)
            guard generation == discoveryGeneration, self.transport === transport else {
                await device.resetHiResTarget()
                return
            }

            // A retry can finish after this UID was already initialized (flaky
            // BLE link). Replace the old instance instead of orphaning it.
            if let existingId = uidToDeviceId[info.uid] {
                if let existing = devices.first(where: { $0.id == existingId }) {
                    await existing.resetHiResTarget()
                }
                replaceTrackedDevice(oldID: existingId, with: device)
            } else {
                devices.append(device)
            }
            deviceTransportType[device.id] = .ble
            uidToDeviceId[info.uid] = device.id
            deviceIdToUID[device.id] = info.uid
            initializedBLEUIDs.insert(info.uid)
            MXLog.discovery.info(
                "[Discovery] ble.init.ready name=\(device.name, privacy: .public) uid=\(String(info.uid.suffix(8)), privacy: .public) index=\(device.deviceIndex, privacy: .public)"
            )
            purgeCoreBluetoothDuplicates(matching: device.name)
            setupNotificationRouting()
            updateStatus()
            postDeviceStateChanged()

            await device.loadCapabilities(createStates: false)
            guard generation == discoveryGeneration, self.transport === transport else {
                if !isSlotReused(by: device) {
                    await device.resetHiResTarget()
                }
                return
            }
            guard device.isSessionActive, devices.contains(where: { $0.id == device.id }) else {
                if !isSlotReused(by: device) {
                    await device.resetHiResTarget()
                }
                if uidToDeviceId[info.uid] == device.id {
                    initializedBLEUIDs.remove(info.uid)
                    removeTrackedDevice(id: device.id)
                }
                return
            }
            // Refresh the hi-res fast-path entry now that the feature index is known.
            setupNotificationRouting()
            postDeviceStateChanged()

            updateStatus()
            refreshMicMuteState()

            if !devices.isEmpty {
                startBatteryRefresh()
            }

        } catch HIDPPError.exclusiveAccess {
            debugLog("[DeviceManager] BLE IOKit exclusive access for \(info.name) — transport will retry in background")
            MXLog.discovery.warning("[DeviceManager] BLE device \(info.name, privacy: .public): exclusive access denied — retry in progress")
            statusMessage = "BLE access restricted. Retrying..."
        } catch {
            debugLog("[DeviceManager] BLE IOKit init failed for \(info.name): \(error)")
            MXLog.discovery.warning("[DeviceManager] Failed to initialize BLE device \(info.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A host switch can race the stale-USB ping: the receiver may still
    /// answer for a moment, which used to drop the BLE connection forever.
    /// Retry briefly before trusting USB as genuinely alive.
    private func scheduleBLEDedupRetry(info: IOKitDeviceInfo, generation: Int, attempt: Int) {
        guard attempt < timings.dedupMaxRetries else {
            MXLog.discovery.warning(
                "[Discovery] ble.dedup.retry.exhausted name=\(info.name, privacy: .public) generation=\(generation, privacy: .public)"
            )
            return
        }
        let next = attempt + 1
        let delay = timings.dedupRetryDelay
        MXLog.discovery.info(
            "[Discovery] ble.dedup.retry name=\(info.name, privacy: .public) nextAttempt=\(next, privacy: .public) delayMs=500"
        )
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.discoveryGeneration == generation,
                  let transport = self.transport,
                  transport.isOpen(uid: info.uid) else { return }
            await self.initializeBLEDevice(info: info, dedupAttempt: next)
        }
    }

    // MARK: - CoreBluetooth BLE Discovery

    /// Start the CoreBluetooth scanner for BLE HID++ devices.
    private func startBLEScanner() {
        guard bleScanner == nil else { return }

        let scanner = BLEScanner()
        self.bleScanner = scanner

        scanner.onPeripheralConnected = { [weak self] peripheral, name in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.initializeBLEDeviceViaCB(peripheral: peripheral, name: name)
            }
        }

        scanner.onPeripheralDisconnected = { [weak self] peripheralId, name in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleCBPeripheralDisconnected(peripheralId: peripheralId, name: name)
            }
        }

        scanner.startScanning()
        debugLog("[DeviceManager] CoreBluetooth BLE scanner started")
        MXLog.discovery.info("[DeviceManager] CoreBluetooth BLE scanner started")
    }

    /// Initialize a BLE device discovered via CoreBluetooth — read-only (battery + device info).
    ///
    /// HID++ is NOT accessible via BLE on macOS (kernel locks HOGP). This reads standard
    /// GATT services only: Battery Service (0x180F) and Device Information (0x180A).
    private func initializeBLEDeviceViaCB(peripheral: CBPeripheral, name: String) async {
        await initializeBLEDeviceViaCB(
            peripheralId: peripheral.identifier,
            name: name,
            makeInfoSession: {
                BLEInfoService(peripheral: peripheral, name: name)
            }
        )
    }

    func initializeBLEDeviceViaCB(
        peripheralId: UUID,
        name: String,
        makeInfoSession: @escaping () -> any BLEInfoSession
    ) async {
        let generation = discoveryGeneration

        // Guards
        if initializingCBPeripherals.contains(peripheralId) {
            debugLog("[DeviceManager] CB skip \(name) — already initializing")
            return
        }
        if initializedCBPeripherals.contains(peripheralId) {
            debugLog("[DeviceManager] CB skip \(name) — already initialized")
            return
        }
        if hasUSBDevice(named: name) {
            guard await evictStaleUSBDeviceIfDead(name: name) else {
                debugLog("[DeviceManager] CB skip \(name) — already on USB")
                return
            }
            guard generation == discoveryGeneration else { return }
        }
        // Dedup: skip if already initialized via IOKit BLE (full HID++).
        // GAP names can carry extra marketing tokens ("MX Vertical" vs
        // "MX Vertical Advanced Ergonomic Mouse"), so compare via matcher.
        if let existing = activeHIDDevice(matchingName: name) {
            debugLog("[DeviceManager] CB skip \(name) — matches active device \(existing.name)")
            MXLog.discovery.info(
                "[Discovery] cb.dedup.skip cb=\(name, privacy: .public) existing=\(existing.name, privacy: .public)"
            )
            return
        }

        initializingCBPeripherals.insert(peripheralId)
        activeCBInitializations += 1
        isScanning = true
        defer {
            if generation == discoveryGeneration {
                initializingCBPeripherals.remove(peripheralId)
                activeCBInitializations -= 1
                finishScanIfIdle()
            }
        }

        debugLog("[DeviceManager] CB: reading battery + info for \(name) via GATT...")
        statusMessage = "Reading \(name) via BLE..."

        let infoService = makeInfoSession()

        do {
            let info = try await infoService.open()
            guard generation == discoveryGeneration else {
                infoService.close()
                return
            }

            // Dedup: skip if same device really is on USB (see BLE IOKit path)
            if hasUSBDevice(named: info.name) {
                let evicted = await evictStaleUSBDeviceIfDead(name: info.name)
                guard generation == discoveryGeneration else {
                    infoService.close()
                    return
                }
                guard evicted else {
                    debugLog("[DeviceManager] CB skip \(info.name) — already on USB (post-read dedup)")
                    infoService.close()
                    return
                }
            }

            if let existing = activeHIDDevice(matchingBLE: info) {
                debugLog("[DeviceManager] CB skip \(info.name) — matches active device \(existing.name) (post-read dedup)")
                MXLog.discovery.info(
                    "[Discovery] cb.dedup.skip cb=\(info.name, privacy: .public) model=\(info.modelNumber ?? "?", privacy: .public) existing=\(existing.name, privacy: .public) stage=post-read"
                )
                infoService.close()
                return
            }

            // Also check if already in BLE device list
            if bleDevices.contains(where: { $0.peripheralId == peripheralId }) {
                debugLog("[DeviceManager] CB skip \(info.name) — already in BLE list")
                infoService.close()
                return
            }

            debugLog("[DeviceManager] CB: \(info.name) battery=\(info.batteryLevel.map(String.init) ?? "?")% model=\(info.modelNumber ?? "?")")
            MXLog.discovery.info("[DeviceManager] CB: BLE device \(info.name, privacy: .public) — battery=\(info.batteryLevel.map(String.init) ?? "?", privacy: .public)%")

            // Subscribe to battery updates
            infoService.onUpdate = { [weak self] updatedInfo in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let idx = self.bleDevices.firstIndex(where: { $0.peripheralId == peripheralId }) {
                        self.bleDevices[idx] = updatedInfo
                        debugLog("[DeviceManager] CB: battery update for \(updatedInfo.name): \(updatedInfo.batteryLevel.map(String.init) ?? "?")%")
                        if let level = updatedInfo.batteryLevel {
                            BatteryNotifier.checkAndNotify(
                                scope: peripheralId.uuidString,
                                deviceName: updatedInfo.name,
                                level: level,
                                isCharging: false
                            )
                        }
                    }
                }
            }

            bleDevices.append(info)
            bleInfoServices[peripheralId] = infoService
            initializedCBPeripherals.insert(peripheralId)

            updateStatus()
            refreshMicMuteState()
            postDeviceStateChanged()

        } catch {
            debugLog("[DeviceManager] CB info read failed for \(name): \(error)")
            MXLog.discovery.warning("[DeviceManager] CB: Failed to read \(name, privacy: .public) via GATT: \(error.localizedDescription, privacy: .public)")
            infoService.close()
        }
    }

    /// Handle CoreBluetooth peripheral disconnection.
    private func handleCBPeripheralDisconnected(peripheralId: UUID, name: String) {
        debugLog("[DeviceManager] CB: peripheral disconnected: \(name) id=\(peripheralId)")
        MXLog.discovery.info("[DeviceManager] CB: BLE device disconnected: \(name, privacy: .public)")

        // Clean up info service
        if let svc = bleInfoServices.removeValue(forKey: peripheralId) {
            svc.close()
        }

        // Remove from BLE device list
        let wasListed = bleDevices.contains { $0.peripheralId == peripheralId }
        bleDevices.removeAll { $0.peripheralId == peripheralId }
        initializedCBPeripherals.remove(peripheralId)

        updateStatus()
        refreshMicMuteState()
        postDeviceStateChanged()

        if wasListed {
            reprobeReceiverAfterBLERemoval()
        }
    }

    // MARK: - Device Removal

    /// A device that just left BLE may have rejoined the Bolt receiver (host
    /// switch on the device). The receiver never re-matches, so reprobe it
    /// explicitly or the device stays invisible until restart/rescan.
    private func reprobeReceiverAfterBLERemoval() {
        guard let receiverUID = lastReceiverUID else {
            MXLog.discovery.info("[Discovery] receiver.reprobe.skip reason=noReceiver")
            return
        }
        guard !isProbing else {
            pendingReceiverReprobe = true
            MXLog.discovery.info("[Discovery] receiver.reprobe.queued reason=alreadyProbing")
            return
        }
        MXLog.discovery.info("[Discovery] receiver.reprobe.start receiver=\(String(receiverUID.suffix(8)), privacy: .public)")
        Task { @MainActor [weak self] in
            await self?.probeReceiverDevices(receiverUID: receiverUID)
        }
    }

    /// IOKit reports BLE disconnects before the removal debounce decides
    /// whether the device is really gone. A host switch to Bolt usually shows
    /// up on the receiver within a second; check early while a BLE
    /// re-enumeration reopens the handle and cancels this check.
    private func handleBLEDeviceLost(info: IOKitDeviceInfo) {
        let generation = discoveryGeneration
        let delay = timings.bleLostReprobeDelay
        MXLog.discovery.info(
            "[Discovery] ble.lost name=\(info.name, privacy: .public) uid=\(String(info.uid.suffix(8)), privacy: .public) delayMs=4500"
        )
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.discoveryGeneration == generation else { return }
            guard let transport = self.transport, transport.isOpen(uid: info.uid) == false else {
                MXLog.discovery.info(
                    "[Discovery] ble.lost.recovered name=\(info.name, privacy: .public) uid=\(String(info.uid.suffix(8)), privacy: .public)"
                )
                return
            }
            self.reprobeReceiverAfterBLERemoval()
        }
    }

    private func handleDeviceRemoved(info: IOKitDeviceInfo) {
        debugLog("[DeviceManager] Device removed: \(info.name) uid=\(info.uid) type=\(info.transport.rawValue)")
        MXLog.discovery.info(
            "[Discovery] device.removed name=\(info.name, privacy: .public) [\(info.transport.rawValue, privacy: .public)] uid=\(String(info.uid.suffix(8)), privacy: .public)"
        )

        var removedIDs: [UUID] = []
        switch info.transport {
        case .usb:
            // USB receiver removed — remove all USB-discovered devices
            let usbDeviceIds = deviceTransportType.filter { $0.value == .usb }.map(\.key)
            removedIDs = usbDeviceIds
            for id in usbDeviceIds {
                if let device = devices.first(where: { $0.id == id }) {
                    device.isSessionActive = false
                    cancelStaleWaiters(for: device)
                }
            }
            devices.removeAll { usbDeviceIds.contains($0.id) }
            for id in usbDeviceIds {
                deviceTransportType.removeValue(forKey: id)
                deviceIdToUID.removeValue(forKey: id)
            }
            // USB entries are keyed "<receiverUID>:<index>" while the reverse
            // map holds only the receiver UID. Drop by value so none leak.
            uidToDeviceId = uidToDeviceId.filter { !usbDeviceIds.contains($0.value) }
            isProbing = false
            lastReceiverUID = nil

            // Clear BLE dedup guards so BLE can take over for devices
            // previously skipped because they were on USB.
            initializedBLEUIDs.removeAll()
            initializedCBPeripherals.removeAll()

            // Reset BLE notification state in transport so onBLEDeviceMatched fires again
            // on the next IOKit re-enumeration cycle.
            transport?.resetNotifiedBLEDevices()

        case .ble:
            // BLE device removed — remove just that device, then reprobe the
            // receiver: the device may have rejoined it via host switch.
            var wasTracked = false
            if let deviceId = uidToDeviceId[info.uid] {
                wasTracked = true
                removedIDs = [deviceId]
                devices.first(where: { $0.id == deviceId })?.isSessionActive = false
                devices.removeAll { $0.id == deviceId }
                deviceTransportType.removeValue(forKey: deviceId)
                deviceIdToUID.removeValue(forKey: deviceId)
            }
            uidToDeviceId.removeValue(forKey: info.uid)
            initializedBLEUIDs.remove(info.uid)
            if wasTracked {
                reprobeReceiverAfterBLERemoval()
            }
        }
        for id in removedIDs {
            disconnectRetentionTasks.removeValue(forKey: id)?.cancel()
            healthMonitor?.remove(deviceID: id)
        }
        releaseScrollStateIfUnused(removedIDs: removedIDs)

        if devices.isEmpty {
            statusMessage = "Device disconnected"
            stopBatteryRefresh()
        } else {
            updateStatus()
        }
        // Rebuild routing so removed devices stop receiving notifications
        // (the handler captures device maps by value and would otherwise go stale).
        setupNotificationRouting()
        refreshMicMuteState()
        postDeviceStateChanged()
    }

    // MARK: - BLE Reconnection

    /// Handle BLE device re-acquisition after IOKit re-enumeration.
    /// Re-arms volatile state like thumb button divert that may be lost when the
    /// BLE connection cycles. This is called when the device was already fully
    /// initialized but the IOHIDDevice pointer changed.
    private func handleBLEDeviceReconnected(uid: String) {
        guard let deviceId = uidToDeviceId[uid],
              let device = devices.first(where: { $0.id == deviceId })
        else {
            // Re-enumeration for a UID whose first HID++ init failed after the
            // transport marked it notified. Retry init instead of stranding it
            // until a full removal or manual rescan.
            if let info = transport?.deviceInfo(uid: uid) {
                MXLog.discovery.info(
                    "[Discovery] ble.reconnect.retry name=\(info.name, privacy: .public) uid=\(String(uid.suffix(8)), privacy: .public)"
                )
                initializedBLEUIDs.remove(uid)
                Task { @MainActor [weak self] in
                    await self?.initializeBLEDevice(info: info)
                }
            } else {
                MXLog.discovery.info("[Discovery] ble.reconnect.unknown uid=\(String(uid.suffix(8)), privacy: .public)")
            }
            return
        }

        debugLog("[DeviceManager] BLE reconnected for \(device.name) — reloading capabilities")
        MXLog.discovery.info("[DeviceManager] BLE device \(device.name, privacy: .public) reconnected — reloading capabilities")
        purgeCoreBluetoothDuplicates(matching: device.name)

        healthMonitor.reconnect(deviceID: device.id)
    }

    // MARK: - Dedup

    /// Remove a BLE-discovered device if USB found the same device (by name).
    /// USB is preferred due to lower latency.
    /// Evict the stale USB incarnation of a device that no longer answers on
    /// the receiver, so its BLE connection can proceed. Returns true when BLE
    /// may proceed (device dead on USB, or no USB entry exists), false when
    /// the device is genuinely dual-connected and USB keeps preference.
    func evictStaleUSBDeviceIfDead(name: String) async -> Bool {
        guard let stale = devices.first(where: {
            $0.isSessionActive
                && deviceTransportType[$0.id] == .usb
                && BLEDeviceMatcher.matches($0.name, name)
        }) else {
            return true
        }
        let pingAlive = await pingDevice(stale)
        MXLog.discovery.info(
            "[Discovery] dedup.usb.check name=\(name, privacy: .public) index=\(stale.deviceIndex, privacy: .public) alive=\(pingAlive, privacy: .public)"
        )
        guard pingAlive == false else { return false }

        MXLog.discovery.info("[DeviceManager] \(name, privacy: .public) no longer answers on USB — evicting stale entry")
        cancelStaleWaiters(for: stale)
        removeTrackedDevice(id: stale.id)
        return true
    }

    /// Root ping (feature 0, function 1) raced against a timeout. Must clear
    /// keyboard wake latency (~819ms) or a live USB keyboard is evicted.
    func pingDevice(_ device: LogiDevice, timeout: TimeInterval = 1.5) async -> Bool {
        do {
            _ = try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = try await device.transport.send(
                        deviceIndex: device.deviceIndex,
                        featureIndex: 0x00,
                        functionId: 0x01,
                        softwareId: 0x01,
                        params: [0x00, 0x00, 0xAA]
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw HIDPPError.timeout
                }
                try await group.next()
                group.cancelAll()
            }
            return true
        } catch {
            return false
        }
    }

    func removeDuplicateBLEDevice(name: String) {
        // Remove from IOKit BLE devices
        let bleDuplicates = devices.filter {
            $0.isSessionActive
                && deviceTransportType[$0.id] == .ble
                && BLEDeviceMatcher.matches($0.name, name)
        }
        for bleDevice in bleDuplicates {
            debugLog("[DeviceManager] Removing BLE (IOKit) duplicate: \(bleDevice.name) matched \(name) (USB preferred)")
            MXLog.discovery.info(
                "[Discovery] dedup.hid.remove hid=\(bleDevice.name, privacy: .public) candidate=\(name, privacy: .public) uid=\(String((self.deviceIdToUID[bleDevice.id] ?? "").suffix(8)), privacy: .public)"
            )
            if let uid = deviceIdToUID[bleDevice.id] {
                transport?.cancelWaiters(targetDeviceUID: uid, deviceIndex: nil)
            }
            removeTrackedDevice(id: bleDevice.id)
        }

        purgeCoreBluetoothDuplicates(matching: name)
    }

    private func purgeCoreBluetoothDuplicates(matching name: String) {
        while let idx = bleDevices.firstIndex(where: {
            BLEDeviceMatcher.matches(hidName: name, bleInfo: $0)
        }) {
            let info = bleDevices.remove(at: idx)
            let peripheralId = info.peripheralId
            debugLog("[DeviceManager] Removing BLE (CB) duplicate: \(info.name) matched \(name) — HID++ preferred")
            MXLog.discovery.info(
                "[Discovery] dedup.cb.remove hid=\(name, privacy: .public) cb=\(info.name, privacy: .public) model=\(info.modelNumber ?? "?", privacy: .public) peripheral=\(String(peripheralId.uuidString.suffix(8)), privacy: .public)"
            )
            if let svc = bleInfoServices.removeValue(forKey: peripheralId) {
                svc.close()
            }
            initializedCBPeripherals.remove(peripheralId)
        }
    }

    // MARK: - Notification Routing

    /// Set up notification routing from transports to the correct device.
    /// Unsolicited HID++ packets (diverted button events, rawXY, battery status changes)
    /// are forwarded to the appropriate device based on the device index in the packet.
    /// Composite key for notification routing — avoids string allocation per packet.
    private struct NotificationKey: Hashable {
        let uid: String
        let deviceIndex: UInt8
    }

    private func setupNotificationRouting() {
        guard let transport else { return }

        // Build a map from (senderUID, deviceIndex) → device for routing.
        var deviceMap: [NotificationKey: LogiDevice] = [:]

        for device in devices where device.isSessionActive {
            if let uid = deviceIdToUID[device.id] {
                deviceMap[NotificationKey(uid: uid, deviceIndex: device.deviceIndex)] = device
                if deviceTransportType[device.id] == .ble {
                    // BLE notifications arrive with deviceIndex=0xFF (broadcast/self-address)
                    deviceMap[NotificationKey(uid: uid, deviceIndex: 255)] = device
                }
            }
        }

        // Snapshot hi-res scroll routes (feature index + owning device ID) for
        // fast-path routing on the transport thread. Read-only after setup.
        struct HiResRoute: Sendable {
            let featureIndex: UInt8
            let owner: UUID
        }
        var hiResRoutes: [NotificationKey: HiResRoute] = [:]
        for (key, device) in deviceMap {
            if let hrIdx = device.hiResScrollFeatureIndex {
                hiResRoutes[key] = HiResRoute(featureIndex: hrIdx, owner: device.id)
            }
        }

        transport.notificationHandler = { [weak self, deviceMap, hiResRoutes] senderUID, deviceIndex, featureIndex, functionId, params in
            // HID++ 1.0 receiver connection notification (sub-id 0x41).
            // Link established is bit 0x40 clear in the first payload byte.
            if featureIndex == 0x41 {
                let connected = ((params.first ?? 0) & 0x40) == 0
                Task { @MainActor [weak self] in
                    self?.handleReceiverConnection(
                        senderUID: senderUID,
                        deviceIndex: deviceIndex,
                        connected: connected
                    )
                }
                return
            }
            let key = NotificationKey(uid: senderUID, deviceIndex: deviceIndex)

            // Fast path: hi-res scroll data → process directly on transport thread.
            // Avoids @MainActor scheduling latency which causes heavy/sluggish scroll feel.
            // smoother.accumulate() is lock-protected and safe to call from any thread.
            if let route = hiResRoutes[key], featureIndex == route.featureIndex, functionId == 0x00 {
                if let movement = HiResScrollFeature.parseWheelMovement(params: params) {
                    ScrollInterceptor.shared.handleHiResScroll(
                        deltaV: movement.deltaV,
                        deltaX: movement.deltaHorizontal,
                        hiRes: movement.hiRes,
                        owner: route.owner
                    )
                }
                return
            }

            // Regular path for non-scroll notifications (buttons, ratchet switch, mic-mute).
            if let device = deviceMap[key] {
                Task { @MainActor [device] in
                    device.handleNotification(featureIndex: featureIndex, functionId: functionId, params: params)
                }
            }
        }

        let totalDevices = self.devices.count
        debugLog("[DeviceManager] Notification routing configured: \(deviceMap.count) route(s)")
        MXLog.discovery.info("[DeviceManager] Notification routing configured for \(totalDevices) device(s)")
    }

    /// Receiver reported a device link up/down. Host switches arrive here with
    /// no IOKit event, so reload known devices or reprobe an unknown slot.
    private func handleReceiverConnection(
        senderUID: String,
        deviceIndex: UInt8,
        connected: Bool
    ) {
        MXLog.discovery.info(
            "[Receiver] connection deviceIndex=\(deviceIndex, privacy: .public) connected=\(connected, privacy: .public) uid=\(String(senderUID.suffix(8)), privacy: .public)"
        )
        if let device = devices.first(where: {
            deviceIdToUID[$0.id] == senderUID && $0.deviceIndex == deviceIndex
        }) {
            if connected {
                disconnectRetentionTasks.removeValue(forKey: device.id)?.cancel()
                if !device.isSessionActive {
                    reactivateDisconnectedDevice(device)
                }
                healthMonitor.receiverConnection(deviceID: device.id, connected: true)
            } else if device.isSessionActive {
                takeDeviceOffline(device)
            }
            return
        }
        guard connected else { return }
        if lastReceiverUID == nil {
            lastReceiverUID = senderUID
        }
        reprobeReceiverAfterBLERemoval()
    }

    /// Hide a powered-off device from snapshots immediately, keep the object
    /// briefly for a fast reconnect, then prune it if it never returns.
    private func takeDeviceOffline(_ device: LogiDevice) {
        let id = device.id
        MXLog.discovery.info(
            "[Discovery] device.offline name=\(device.name, privacy: .public) id=\(id.uuidString.prefix(8), privacy: .public)"
        )
        healthMonitor.suspend(deviceID: id)
        device.isSessionActive = false
        releaseScrollStateIfUnused(removedIDs: [id])
        setupNotificationRouting()
        updateStatus()
        refreshMicMuteState()
        postDeviceStateChanged()

        let delay = timings.disconnectedRetentionDelay
        disconnectRetentionTasks[id]?.cancel()
        disconnectRetentionTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.disconnectRetentionTasks.removeValue(forKey: id)
            guard let current = self.devices.first(where: { $0.id == id }),
                  !current.isSessionActive
            else { return }
            self.removeTrackedDevice(id: id, resetTarget: false)
        }
    }

    private func reactivateDisconnectedDevice(_ device: LogiDevice) {
        MXLog.discovery.info(
            "[Discovery] device.reactivate name=\(device.name, privacy: .public) id=\(device.id.uuidString.prefix(8), privacy: .public)"
        )
        device.isSessionActive = true
        setupNotificationRouting()
        updateStatus()
    }

    // MARK: - Mic Mute Routing

    /// Decide whether the F9KeyMonitor fallback tap should run.
    ///
    /// Enabled when at least one keyboard wants mic mute but has no active
    /// HID++ divert (divert unavailable or CID unidentified).
    ///
    /// The HID++ divert path is safe (only the Logitech key is swallowed) and
    /// defaults on. The global event-tap fallback swallows F9 system-wide, so
    /// for CoreBluetooth-only keyboards (no HID++ at all) it is strictly
    /// opt-in: the user must have explicitly enabled mic mute in the UI
    /// (which persists `micmute.enabled=true`). A missing pref means OFF.
    func refreshMicMuteState() {
        var wantMonitor = false

        for device in devices {
            if device.micMuteWantsFallback {
                wantMonitor = true
                break
            }
        }

        // CoreBluetooth-only devices are read-only: they have no HID++ state to
        // persist `micmute.enabled`, and the old name-keyed lookup was never
        // written anywhere. The fallback stays for initialized devices only.

        if F9KeyMonitor.shared.isEnabled != wantMonitor {
            debugLog("[DeviceManager] F9KeyMonitor enabled=\(wantMonitor)")
            MXLog.discovery.info("[DeviceManager] F9 fallback monitor \(wantMonitor ? "enabled" : "disabled", privacy: .public)")
        }
        // Assign unconditionally: if a previous start failed (e.g. Accessibility
        // denied), re-setting true retries the start.
        F9KeyMonitor.shared.isEnabled = wantMonitor
    }

    // MARK: - Status

    private func updateStatus() {
        let usbCount = deviceTransportType.values.filter { $0 == .usb }.count
        let bleIOKitCount = deviceTransportType.values.filter { $0 == .ble }.count
        let bleCBCount = bleDevices.count
        let totalBLE = bleIOKitCount + bleCBCount
        let total = devices.count + bleCBCount

        if total == 0 {
            statusMessage = "No devices found"
        } else {
            var parts: [String] = []
            if usbCount > 0 { parts.append("\(usbCount) USB") }
            if totalBLE > 0 { parts.append("\(totalBLE) BLE") }
            statusMessage = "Found \(total) device(s) (\(parts.joined(separator: ", ")))"
        }
    }

    // MARK: - Battery Refresh

    /// Start periodic battery refresh for all connected devices.
    private func startBatteryRefresh() {
        stopBatteryRefresh()

        batteryRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self?.timings.batteryRefreshInterval ?? 300))
                guard !Task.isCancelled else { break }

                guard let self else { break }
                await self.refreshAllBatteriesOnce()
                MXLog.discovery.debug("[DeviceManager] Battery refresh complete")
            }
        }
    }

    /// One battery poll across every live device. Also feeds the sleep/wake
    /// monitor: a timeout means the wireless device is asleep.
    func refreshAllBatteriesOnce() async {
        for device in devices where device.isSessionActive {
            let reachable = await device.refreshBattery()
            guard device.isSessionActive else { continue }
            healthMonitor.batteryPoll(deviceID: device.id, reachable: reachable)
            if reachable {
                BatteryNotifier.checkAndNotify(
                    scope: device.settingScope,
                    deviceName: device.name,
                    level: device.battery.level,
                    isCharging: device.battery.charging
                )
            }
        }
    }

    /// Stop periodic battery refresh.
    private func stopBatteryRefresh() {
        batteryRefreshTask?.cancel()
        batteryRefreshTask = nil
        healthMonitor?.stop()
    }

    // MARK: - Sleep/Wake Recovery

    /// Reload every capability after the device lost volatile HID++ state
    /// (diverts, hi-res target, SmartShift mode) across sleep or reconnect.
    func reloadDeviceAfterWake(deviceID: UUID, reason: String) async {
        guard let device = devices.first(where: { $0.id == deviceID }),
              device.isSessionActive
        else { return }
        MXLog.device.info(
            "[Device] wake.reload.begin scope=\(device.settingScope, privacy: .public) reason=\(reason, privacy: .public)"
        )
        await device.loadCapabilities(createStates: false)
        guard device.isSessionActive else { return }
        setupNotificationRouting()
        updateStatus()
        refreshMicMuteState()
        postDeviceStateChanged()
        MXLog.device.info(
            "[Device] wake.reload.done scope=\(device.settingScope, privacy: .public) errors=\(device.loadErrors.count, privacy: .public)"
        )
    }

    // MARK: - Public Helpers

    /// Whether a discovery transport session is open.
    var hasActiveTransport: Bool {
        transport != nil
    }

    /// Full rescan: stop discovery, drop all state, start over.
    func rescan() {
        // Keep current devices (and their identity maps) visible while
        // reprobing: the probe swaps each index in as it loads and evicts
        // same-receiver devices it did not rediscover. Clearing here made
        // the list flicker empty for the whole probe duration.
        let savedTransportType = deviceTransportType
        let savedUIDToDeviceId = uidToDeviceId
        let savedDeviceIdToUID = deviceIdToUID
        stopDiscovery()
        preservedDeviceIDs = Set(devices.map(\.id))
        deviceTransportType = savedTransportType
        uidToDeviceId = savedUIDToDeviceId
        deviceIdToUID = savedDeviceIdToUID
        startDiscovery()
    }

    /// Get the transport type for a device.
    func transportType(for device: LogiDevice) -> TransportType? {
        deviceTransportType[device.id]
    }

    /// Stable transport-side identifier (receiver UID for USB, IOKit UID for
    /// BLE). Used as the `DeviceID` serial so identity never depends on the
    /// user-visible device name.
    func transportUID(for device: LogiDevice) -> String? {
        deviceIdToUID[device.id]
    }

}
