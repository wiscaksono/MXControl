import HIDPP
import CoreBluetooth
import Foundation
import IOKit.hid
import Observation
import os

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

    private var transport: USBTransport?

    /// Bumped on every stop/start. In-flight probes capture it and refuse to
    /// publish into a newer session.
    private var discoveryGeneration = 0

    private var batteryRefreshTask: Task<Void, Never>?
    /// Guards against multiple probeReceiverDevices() from multiple HID interface matches.
    private var isProbing: Bool = false

    /// Battery refresh interval in seconds.
    private let batteryRefreshInterval: TimeInterval = 300  // 5 minutes

    /// Track which device names were discovered via USB (for dedup against BLE).
    private var usbDeviceNames: Set<String> = []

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
    private var bleInfoServices: [UUID: BLEInfoService] = [:]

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

    // MARK: - Init

    init() {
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
        // Discovery is started explicitly by the app layer: creating the
        // manager must never touch IOHID or CoreBluetooth on its own.
    }

    deinit {
        if let micMuteObserver {
            NotificationCenter.default.removeObserver(micMuteObserver)
        }
    }

    // MARK: - Discovery

    /// Start discovery via IOHIDManager (handles both USB and BLE).
    func startDiscovery() {
        guard transport == nil else { return }
        discoveryGeneration &+= 1
        let generation = discoveryGeneration

        logger.info("[DeviceManager] Starting discovery (USB + BLE via IOKit)...")
        statusMessage = "Starting discovery..."
        isScanning = true

        let t = USBTransport()
        self.transport = t

        // USB receiver matched — probe sub-devices 1-6
        t.onReceiverMatched = { [weak self] info in
            logger.info("[DeviceManager] USB receiver matched: \(info.name, privacy: .public) PID=\(String(format: "0x%04X", info.pid), privacy: .public)")
            Task { @MainActor [weak self] in
                guard let self, !self.isProbing else {
                    debugLog("[DeviceManager] Skipping duplicate probe (isProbing=\(self?.isProbing ?? false))")
                    return
                }
                await self.probeReceiverDevices(receiverUID: info.uid)
            }
        }

        // BLE direct device matched — initialize as direct device
        t.onBLEDeviceMatched = { [weak self] info in
            logger.info("[DeviceManager] BLE device matched via IOKit: \(info.name, privacy: .public) PID=\(String(format: "0x%04X", info.pid), privacy: .public)")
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
            logger.info("[DeviceManager] BLE device opened after retry: \(info.name, privacy: .public)")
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

        Task {
            do {
                try await t.open()
                logger.info("[DeviceManager] IOHIDManager opened, scanning for Logitech devices (USB + BLE)...")
            } catch HIDPPError.tccDenied {
                guard self.discoveryGeneration == generation, self.transport === t else { return }
                logger.error("[DeviceManager] TCC denied — Input Monitoring permission not granted")
                self.transport = nil
                self.isScanning = false
                self.statusMessage = "Input Monitoring permission required"
            } catch {
                // A rescan may have replaced this transport while open() was
                // failing; never tear down the new session.
                guard self.discoveryGeneration == generation, self.transport === t else { return }
                logger.error("[DeviceManager] Failed to open IOHIDManager: \(error.localizedDescription, privacy: .public)")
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
        isProbing = false
        stopBatteryRefresh()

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

        usbDeviceNames.removeAll()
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
    private func probeReceiverDevices(receiverUID: String) async {
        guard let transport else { return }
        lastReceiverUID = receiverUID
        guard !isProbing else {
            debugLog("[DeviceManager] probeReceiverDevices: already probing, skipping")
            return
        }
        let generation = discoveryGeneration
        isProbing = true
        defer {
            // A newer session owns the flags now; do not clear its markers.
            // A same-generation exit (including abort paths) must never strand
            // isScanning/isProbing true, which would block every later probe.
            if generation == discoveryGeneration {
                isProbing = false
                isScanning = false
            }
        }

        statusMessage = "Probing receiver for devices..."
        logger.info("[DeviceManager] Probing receiver indices 1-6...")
        var discovered: [LogiDevice] = []

        // Create an adapter targeting the receiver's IOHIDDevice
        let adapter = DeviceTransportAdapter(transport: transport, targetDeviceUID: receiverUID)

        // Probe indices 1 through 6
        for index in UInt8(1)...UInt8(6) {
            do {
                // Ping with timeout to check if device exists at this index
                let _ = try await adapter.sendWithTimeout(
                    deviceIndex: index,
                    featureIndex: 0x00,
                    functionId: 0x01,
                    params: [0x00, 0x00, 0xAA],
                    timeout: 1.5
                )
                guard generation == discoveryGeneration, self.transport === transport else { return }

                logger.info("[DeviceManager] Device found at index \(index), initializing...")

                // Discover identity, match a descriptor, load capabilities.
                let device = LogiDevice(deviceIndex: index, transport: adapter)
                try await device.initialize()
                guard generation == discoveryGeneration, self.transport === transport else { return }

                // Track USB device names for BLE dedup
                usbDeviceNames.insert(device.name)

                // Check if this device is already connected via BLE — if so, remove the BLE version
                removeDuplicateBLEDevice(name: device.name)

                await finishDiscovery(device)
                guard generation == discoveryGeneration, self.transport === transport else {
                    // Capability load may have diverted the wheel; hand it back
                    // before dropping this device.
                    await device.resetHiResTarget()
                    return
                }

                discovered.append(device)

                // Swap this index in immediately so the list shows the device
                // as soon as it loads instead of after every absent-index
                // timeout in the probe. The completion pass below evicts
                // same-receiver devices this probe did not rediscover.
                let key = "\(receiverUID):\(index)"
                if let oldId = uidToDeviceId[key] {
                    devices.removeAll { $0.id == oldId }
                    deviceTransportType.removeValue(forKey: oldId)
                    deviceIdToUID.removeValue(forKey: oldId)
                }
                devices.append(device)
                deviceTransportType[device.id] = .usb
                uidToDeviceId[key] = device.id
                deviceIdToUID[device.id] = receiverUID

            } catch let error as HIDPPError {
                switch error {
                case .timeout:
                    logger.debug("[DeviceManager] No device at index \(index) (timeout)")
                case .hidppError(let code, _):
                    logger.debug("[DeviceManager] No device at index \(index) (HID++ error: \(code.name))")
                default:
                    logger.warning("[DeviceManager] Error probing index \(index): \(error.localizedDescription, privacy: .public)")
                }
                continue
            } catch {
                logger.warning("[DeviceManager] Error probing index \(index): \(error, privacy: .public)")
                continue
            }
        }

        // A rescan may have replaced this session while the last probe ran.
        guard generation == discoveryGeneration, self.transport === transport else { return }

        // Evict USB devices from this receiver that this probe did not
        // rediscover (switched off or moved to BLE). Devices found by this
        // probe were already swapped in per index above.
        let discoveredIds = Set(discovered.map(\.id))
        let staleIds = devices.filter {
            deviceTransportType[$0.id] == .usb
                && deviceIdToUID[$0.id] == receiverUID
                && !discoveredIds.contains($0.id)
        }.map(\.id)
        for id in staleIds {
            deviceTransportType.removeValue(forKey: id)
            deviceIdToUID.removeValue(forKey: id)
        }
        uidToDeviceId = uidToDeviceId.filter { !staleIds.contains($0.value) }
        devices.removeAll { staleIds.contains($0.id) }

        isScanning = false
        updateStatus()
        logger.info("[DeviceManager] USB discovery complete: found \(discovered.count) device(s)")

        setupNotificationRouting()
        refreshMicMuteState()

        if !devices.isEmpty {
            startBatteryRefresh()
        } else {
            logger.warning("[DeviceManager] No devices found on receiver")
        }
    }

    // MARK: - Typed Device Creation

    // MARK: - Descriptor Matching

    /// Match a descriptor, attach behaviors, and load capabilities.
    /// Saved preferences are re-applied during capability load.
    private func finishDiscovery(_ device: LogiDevice, pid: Int? = nil) async {
        device.descriptor = DeviceDescriptors.match(pid: pid, name: device.name, kind: device.deviceKind)
        device.attachBehaviors()
        await device.loadCapabilities()
        logger.info("[DeviceManager] \(device.name, privacy: .public) matched descriptor '\(device.descriptor.id, privacy: .public)'")
    }

    // MARK: - BLE Direct Device Initialization

    /// Initialize a BLE device discovered via IOKit.
    /// BLE direct devices use deviceIndex=0x01 (they are their own "receiver").
    private func initializeBLEDevice(info: IOKitDeviceInfo) async {
        guard let transport else { return }

        let deviceIndex: UInt8 = 0x01

        // Guard: skip if this UID is already being initialized, was already initialized, or permanently failed
        if initializingBLEUIDs.contains(info.uid) {
            debugLog("[DeviceManager] BLE IOKit skip \(info.name) — already initializing uid=\(info.uid)")
            return
        }
        if initializedBLEUIDs.contains(info.uid) {
            debugLog("[DeviceManager] BLE IOKit skip \(info.name) — already initialized uid=\(info.uid)")
            return
        }

        let generation = discoveryGeneration
        initializingBLEUIDs.insert(info.uid)
        defer {
            if generation == discoveryGeneration {
                initializingBLEUIDs.remove(info.uid)
                // Same-generation aborts must not strand the scanning flag.
                isScanning = false
            }
        }

        // Dedup: prefer USB when the same device is really on the receiver.
        // A device switched to BLE never triggers a USB removal (the receiver
        // stays plugged in), so evict the stale USB incarnation when it no
        // longer answers instead of skipping BLE forever.
        if usbDeviceNames.contains(info.name) {
            guard await evictStaleUSBDeviceIfDead(name: info.name) else {
                debugLog("[DeviceManager] BLE IOKit skip \(info.name) — already on USB")
                logger.info("[DeviceManager] Skipping BLE device \(info.name, privacy: .public) — already connected via USB")
                return
            }
        }

        debugLog("[DeviceManager] BLE IOKit: initializing \(info.name) PID=\(String(format: "0x%04X", info.pid)) uid=\(info.uid)")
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
                timeout: 5.0
            )
            guard generation == discoveryGeneration, self.transport === transport else { return }

            debugLog("[DeviceManager] BLE IOKit: ping succeeded for \(info.name)!")
            logger.info("[DeviceManager] BLE device \(info.name, privacy: .public) responded to ping")

            // Discover identity
            let device = LogiDevice(deviceIndex: deviceIndex, transport: adapter)
            try await device.initialize()
            guard generation == discoveryGeneration, self.transport === transport else { return }

            // Re-check dedup after initialization (name might differ from IOKit product name)
            if usbDeviceNames.contains(device.name) {
                debugLog("[DeviceManager] BLE IOKit skip \(device.name) — already on USB (post-init dedup)")
                return
            }

            await finishDiscovery(device, pid: info.pid)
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
                devices.removeAll { $0.id == existingId }
                deviceTransportType.removeValue(forKey: existingId)
                deviceIdToUID.removeValue(forKey: existingId)
            }

            devices.append(device)
            deviceTransportType[device.id] = .ble
            uidToDeviceId[info.uid] = device.id
            deviceIdToUID[device.id] = info.uid
            initializedBLEUIDs.insert(info.uid)

            // Remove duplicate CB BLEPeripheralInfo (if CoreBluetooth scanner already read battery)
            if let idx = bleDevices.firstIndex(where: { $0.name == device.name }) {
                let peripheralId = bleDevices[idx].peripheralId
                debugLog("[DeviceManager] Removing CB duplicate for \(device.name) — IOKit HID++ preferred")
                bleDevices.remove(at: idx)
                if let svc = bleInfoServices.removeValue(forKey: peripheralId) {
                    svc.close()
                }
                initializedCBPeripherals.remove(peripheralId)
            }

            isScanning = false
            updateStatus()
            setupNotificationRouting()
            refreshMicMuteState()

            if !devices.isEmpty {
                startBatteryRefresh()
            }

        } catch HIDPPError.exclusiveAccess {
            debugLog("[DeviceManager] BLE IOKit exclusive access for \(info.name) — transport will retry in background")
            logger.warning("[DeviceManager] BLE device \(info.name, privacy: .public): exclusive access denied — retry in progress")
            isScanning = false
            statusMessage = "BLE access restricted. Retrying..."
        } catch {
            debugLog("[DeviceManager] BLE IOKit init failed for \(info.name): \(error)")
            logger.warning("[DeviceManager] Failed to initialize BLE device \(info.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            isScanning = false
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
        logger.info("[DeviceManager] CoreBluetooth BLE scanner started")
    }

    /// Initialize a BLE device discovered via CoreBluetooth — read-only (battery + device info).
    ///
    /// HID++ is NOT accessible via BLE on macOS (kernel locks HOGP). This reads standard
    /// GATT services only: Battery Service (0x180F) and Device Information (0x180A).
    private func initializeBLEDeviceViaCB(peripheral: CBPeripheral, name: String) async {
        let peripheralId = peripheral.identifier

        // Guards
        if initializingCBPeripherals.contains(peripheralId) {
            debugLog("[DeviceManager] CB skip \(name) — already initializing")
            return
        }
        if initializedCBPeripherals.contains(peripheralId) {
            debugLog("[DeviceManager] CB skip \(name) — already initialized")
            return
        }
        if usbDeviceNames.contains(name) {
            guard await evictStaleUSBDeviceIfDead(name: name) else {
                debugLog("[DeviceManager] CB skip \(name) — already on USB")
                return
            }
        }
        // Dedup: skip if already initialized via IOKit BLE (full HID++)
        if devices.contains(where: { $0.name == name }) {
            debugLog("[DeviceManager] CB skip \(name) — already initialized via IOKit (full HID++)")
            return
        }

        initializingCBPeripherals.insert(peripheralId)
        defer { initializingCBPeripherals.remove(peripheralId) }

        debugLog("[DeviceManager] CB: reading battery + info for \(name) via GATT...")
        statusMessage = "Reading \(name) via BLE..."

        let infoService = BLEInfoService(peripheral: peripheral, name: name)

        do {
            let info = try await infoService.open()

            // Dedup: skip if same device really is on USB (see BLE IOKit path)
            if usbDeviceNames.contains(info.name) {
                guard await evictStaleUSBDeviceIfDead(name: info.name) else {
                    debugLog("[DeviceManager] CB skip \(info.name) — already on USB (post-read dedup)")
                    infoService.close()
                    return
                }
            }

            // Also check if already in BLE device list
            if bleDevices.contains(where: { $0.peripheralId == peripheralId }) {
                debugLog("[DeviceManager] CB skip \(info.name) — already in BLE list")
                infoService.close()
                return
            }

            debugLog("[DeviceManager] CB: \(info.name) battery=\(info.batteryLevel.map(String.init) ?? "?")% model=\(info.modelNumber ?? "?")")
            logger.info("[DeviceManager] CB: BLE device \(info.name, privacy: .public) — battery=\(info.batteryLevel.map(String.init) ?? "?", privacy: .public)%")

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

            isScanning = false
            updateStatus()
            refreshMicMuteState()

        } catch {
            debugLog("[DeviceManager] CB info read failed for \(name): \(error)")
            logger.warning("[DeviceManager] CB: Failed to read \(name, privacy: .public) via GATT: \(error.localizedDescription, privacy: .public)")
            infoService.close()
        }
    }

    /// Handle CoreBluetooth peripheral disconnection.
    private func handleCBPeripheralDisconnected(peripheralId: UUID, name: String) {
        debugLog("[DeviceManager] CB: peripheral disconnected: \(name) id=\(peripheralId)")
        logger.info("[DeviceManager] CB: BLE device disconnected: \(name, privacy: .public)")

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

        if wasListed {
            reprobeReceiverAfterBLERemoval()
        }
    }

    // MARK: - Device Removal

    /// A device that just left BLE may have rejoined the Bolt receiver (host
    /// switch on the device). The receiver never re-matches, so reprobe it
    /// explicitly or the device stays invisible until restart/rescan.
    private func reprobeReceiverAfterBLERemoval() {
        guard let receiverUID = lastReceiverUID, !isProbing else { return }
        Task { @MainActor [weak self] in
            await self?.probeReceiverDevices(receiverUID: receiverUID)
        }
    }

    private func handleDeviceRemoved(info: IOKitDeviceInfo) {
        debugLog("[DeviceManager] Device removed: \(info.name) uid=\(info.uid) type=\(info.transport.rawValue)")
        logger.info("[DeviceManager] Device removed: \(info.name, privacy: .public) [\(info.transport.rawValue, privacy: .public)]")

        switch info.transport {
        case .usb:
            // USB receiver removed — remove all USB-discovered devices
            let usbDeviceIds = deviceTransportType.filter { $0.value == .usb }.map(\.key)
            devices.removeAll { usbDeviceIds.contains($0.id) }
            for id in usbDeviceIds {
                deviceTransportType.removeValue(forKey: id)
                deviceIdToUID.removeValue(forKey: id)
            }
            // USB entries are keyed "<receiverUID>:<index>" while the reverse
            // map holds only the receiver UID. Drop by value so none leak.
            uidToDeviceId = uidToDeviceId.filter { !usbDeviceIds.contains($0.value) }
            usbDeviceNames.removeAll()
            isProbing = false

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
    }

    // MARK: - BLE Reconnection

    /// Handle BLE device re-acquisition after IOKit re-enumeration.
    /// Re-arms volatile state like thumb button divert that may be lost when the
    /// BLE connection cycles. This is called when the device was already fully
    /// initialized but the IOHIDDevice pointer changed.
    private func handleBLEDeviceReconnected(uid: String) {
        guard let deviceId = uidToDeviceId[uid] else {
            debugLog("[DeviceManager] BLE reconnected for unknown uid=\(uid)")
            return
        }

        guard let device = devices.first(where: { $0.id == deviceId }) else {
            debugLog("[DeviceManager] BLE reconnected for uid=\(uid) but device is gone")
            return
        }

        debugLog("[DeviceManager] BLE reconnected for \(device.name) — re-arming volatile state")
        logger.info("[DeviceManager] BLE device \(device.name, privacy: .public) reconnected — re-arming volatile state")

        Task { [device] in
            await device.rearmVolatileState()
        }
    }

    // MARK: - Dedup

    /// Remove a BLE-discovered device if USB found the same device (by name).
    /// USB is preferred due to lower latency.
    /// Evict the stale USB incarnation of a device that no longer answers on
    /// the receiver, so its BLE connection can proceed. Returns true when BLE
    /// may proceed (device dead on USB, or no USB entry exists), false when
    /// the device is genuinely dual-connected and USB keeps preference.
    func evictStaleUSBDeviceIfDead(name: String) async -> Bool {
        guard let stale = devices.first(where: { $0.name == name && deviceTransportType[$0.id] == .usb }) else {
            usbDeviceNames.remove(name)
            return true
        }
        guard await pingDevice(stale) == false else { return false }

        logger.info("[DeviceManager] \(name, privacy: .public) no longer answers on USB — evicting stale entry")
        devices.removeAll { $0.id == stale.id }
        deviceTransportType.removeValue(forKey: stale.id)
        deviceIdToUID.removeValue(forKey: stale.id)
        uidToDeviceId = uidToDeviceId.filter { $0.value != stale.id }
        usbDeviceNames.remove(name)
        return true
    }

    /// Root ping (feature 0, function 1) raced against a short timeout.
    func pingDevice(_ device: LogiDevice, timeout: TimeInterval = 0.8) async -> Bool {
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

    private func removeDuplicateBLEDevice(name: String) {
        // Remove from IOKit BLE devices
        if let bleDevice = devices.first(where: {
            $0.name == name && deviceTransportType[$0.id] == .ble
        }) {
            debugLog("[DeviceManager] Removing BLE (IOKit) duplicate: \(name) (USB preferred)")
            devices.removeAll { $0.id == bleDevice.id }
            deviceTransportType.removeValue(forKey: bleDevice.id)
            if let uid = deviceIdToUID.removeValue(forKey: bleDevice.id) {
                uidToDeviceId.removeValue(forKey: uid)
            }
        }

        // Remove from CoreBluetooth BLE devices
        if let idx = bleDevices.firstIndex(where: { $0.name == name }) {
            let peripheralId = bleDevices[idx].peripheralId
            debugLog("[DeviceManager] Removing BLE (CB) duplicate: \(name) (USB preferred)")
            bleDevices.remove(at: idx)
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

        for device in devices {
            if let uid = deviceIdToUID[device.id] {
                deviceMap[NotificationKey(uid: uid, deviceIndex: device.deviceIndex)] = device
                if deviceTransportType[device.id] == .ble {
                    // BLE notifications arrive with deviceIndex=0xFF (broadcast/self-address)
                    deviceMap[NotificationKey(uid: uid, deviceIndex: 255)] = device
                }
            }
        }

        // Snapshot hi-res scroll feature indices for fast-path routing on the transport thread.
        // These are read-only after setup, so capturing by value is safe.
        var hiResScrollIndices: [NotificationKey: UInt8] = [:]
        for (key, device) in deviceMap {
            if let hrIdx = device.hiResScrollFeatureIndex {
                hiResScrollIndices[key] = hrIdx
            }
        }

        transport.notificationHandler = { [deviceMap, hiResScrollIndices] senderUID, deviceIndex, featureIndex, functionId, params in
            let key = NotificationKey(uid: senderUID, deviceIndex: deviceIndex)

            // Fast path: hi-res scroll data → process directly on transport thread.
            // Avoids @MainActor scheduling latency which causes heavy/sluggish scroll feel.
            // smoother.accumulate() is lock-protected and safe to call from any thread.
            if let hrIdx = hiResScrollIndices[key], featureIndex == hrIdx, functionId == 0x00 {
                if let movement = HiResScrollFeature.parseWheelMovement(params: params) {
                    ScrollInterceptor.shared.handleHiResScroll(
                        deltaV: movement.deltaV,
                        deltaX: movement.deltaHorizontal,
                        hiRes: movement.hiRes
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
        logger.info("[DeviceManager] Notification routing configured for \(totalDevices) device(s)")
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
            logger.info("[DeviceManager] F9 fallback monitor \(wantMonitor ? "enabled" : "disabled", privacy: .public)")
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
                try? await Task.sleep(for: .seconds(self?.batteryRefreshInterval ?? 300))
                guard !Task.isCancelled else { break }

                guard let self else { break }
                for device in self.devices {
                    await device.refreshBattery()
                    BatteryNotifier.checkAndNotify(
                        scope: device.settingScope,
                        deviceName: device.name,
                        level: device.battery.level,
                        isCharging: device.battery.charging
                    )
                }
                logger.debug("[DeviceManager] Battery refresh complete")
            }
        }
    }

    /// Stop periodic battery refresh.
    private func stopBatteryRefresh() {
        batteryRefreshTask?.cancel()
        batteryRefreshTask = nil
    }

    // MARK: - Public Helpers

    /// Full rescan: stop discovery, drop all state, start over.
    func rescan() {
        // Keep current devices (and their identity maps) visible while
        // reprobing: the probe swaps each index in as it loads and evicts
        // same-receiver devices it did not rediscover. Clearing here made
        // the list flicker empty for the whole probe duration.
        let savedTransportType = deviceTransportType
        let savedUIDToDeviceId = uidToDeviceId
        let savedDeviceIdToUID = deviceIdToUID
        let savedUSBNames = usbDeviceNames
        stopDiscovery()
        deviceTransportType = savedTransportType
        uidToDeviceId = savedUIDToDeviceId
        deviceIdToUID = savedDeviceIdToUID
        usbDeviceNames = savedUSBNames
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
