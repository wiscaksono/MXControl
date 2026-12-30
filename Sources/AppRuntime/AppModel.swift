import AppCore
import DeviceCore
import Foundation
import Observation
import os

private let logger = Logger(subsystem: "com.wiscaksono.mxcontrol", category: "app")

/// Coordinates app state. It owns the screen state and talks to a
/// `DeviceService`; it never touches HID++ or AppKit.
@Observable
public final class AppModel {
    public private(set) var state: AppState

    private let service: any DeviceService
    private let permissions: any PermissionsService
    private let scanDelay: Duration
    private let refreshInterval: Duration
    private let editDelay: Duration
    private var scanTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var pendingChange: Task<Void, Never>?
    private var changeGeneration = 0
    private var lastChangeAt = Date.distantPast
    private var isUIActive = false
    private var deviceObserver: NSObjectProtocol?

    private let onboarding: any OnboardingStore

    public init(
        state: AppState = DummyData.initialState(),
        service: any DeviceService = DummyDeviceService(),
        permissions: any PermissionsService = DummyPermissionsService(),
        onboarding: any OnboardingStore = InMemoryOnboardingStore(),
        scanDelay: Duration = .milliseconds(600),
        refreshInterval: Duration = .milliseconds(500),
        editDelay: Duration = .milliseconds(80)
    ) {
        self.state = state
        self.service = service
        self.permissions = permissions
        self.onboarding = onboarding
        self.scanDelay = scanDelay
        self.refreshInterval = refreshInterval
        self.editDelay = editDelay
        observeDeviceChanges()
        startRefreshLoop()
    }

    isolated deinit {
        // Tests create short-lived models; leaking an observer and a sleeping
        // poll task into NotificationCenter would outlive them.
        if let deviceObserver {
            NotificationCenter.default.removeObserver(deviceObserver)
        }
        scanTask?.cancel()
        refreshTask?.cancel()
        pendingChange?.cancel()
    }

    /// Launch path: read permissions first. Once every required grant is in
    /// place and onboarding is done, scan silently so scroll and F9 work
    /// without opening the popover. The permission gate means this scan cannot
    /// raise a prompt; it also resets a wheel left in HID++ divert mode by a
    /// previous crash.
    public func start() async {
        await refreshPermissions()
        state.setGeneralToggle("general.batteryAlerts", to: GeneralSettings.batteryAlertsEnabled)
        state.setGeneralPicker(
            "general.batteryThreshold",
            index: GeneralSettings.batteryThresholdIndex
        )

        let permissionSummary = "accessibility=\(state.permissions.accessibility.label) "
            + "input=\(state.permissions.inputMonitoring.label) "
            + "bluetooth=\(state.permissions.bluetooth.label) "
            + "onboarding=\(onboarding.isFinished)"
        let version = state.version
        logger.notice(
            "[App] launch version=\(version, privacy: .public) \(permissionSummary, privacy: .public)"
        )

        guard state.permissions.requiredGranted, onboarding.isFinished else {
            logger.info("[App] scan.skip reason=permissions-or-onboarding")
            return
        }
        refresh(source: "launch")
    }

    /// System wake: devices lose volatile HID++ state (diverts, hi-res wheel
    /// target, SmartShift mode). Reprobe and reload capabilities, the same
    /// path as the manual refresh button.
    public func handleWake() {
        logger.notice("[App] wake")
        Task { @MainActor in
            await refreshPermissions()
            guard state.permissions.requiredGranted, onboarding.isFinished else { return }
            refresh(force: true, source: "wake")
        }
    }

    /// Permissions are the single source of truth: if a required grant is
    /// missing, onboarding stays up and discovery stays off.
    public func refreshPermissions() async {
        let previous = state.permissions
        let next = await permissions.status()
        state.permissions = next
        state.showsOnboarding = !state.permissions.requiredGranted || !onboarding.isFinished
        if previous != next {
            logger.info(
                "[App] permissions accessibility=\(next.accessibility.label, privacy: .public) input=\(next.inputMonitoring.label, privacy: .public) bluetooth=\(next.bluetooth.label, privacy: .public) required=\(next.requiredGranted, privacy: .public)"
            )
        }
    }

    private func finishOnboarding() {
        guard state.permissions.requiredGranted else {
            state.showsOnboarding = true
            return
        }
        onboarding.markFinished()
        state.showsOnboarding = false
        logger.notice("[App] action=finishOnboarding")
        refresh(source: "onboarding")
    }

    public func handle(_ action: UIAction) {
        switch action {
        case .openDevice, .openGeneral, .back, .toggle, .setSlider, .selectOption,
             .activate, .resetAll:
            handleEdit(action)
        case .openPermissionSettings, .openPermissionPane, .relaunchApp, .requestPermission,
             .refreshPermissions, .finishOnboarding, .refresh, .quit:
            handleLifecycle(action)
        }
    }

    private func openDevice(_ id: DeviceID) {
        guard state.details[id] != nil else { return }
        state.route = .device(id)
        logger.notice("[App] action=openDevice device=\(id.description, privacy: .public)")
    }

    private func handleEdit(_ action: UIAction) {
        switch action {
        case let .openDevice(id):
            openDevice(id)
        case .openGeneral:
            state.route = .general
            logger.notice("[App] action=openGeneral")
        case .back:
            state.route = .root
            logger.info("[App] action=back")
        case let .toggle(itemID):
            state.toggleItem(itemID)
            logger.notice("[App] action=toggle item=\(itemID, privacy: .public)")
            pushChange(itemID)
        case let .setSlider(itemID, value):
            state.setSlider(itemID, to: value)
            pushChange(itemID)
        case let .selectOption(itemID, index):
            state.selectOption(itemID, index: index)
            logger
                .notice(
                    "[App] action=selectOption item=\(itemID, privacy: .public) index=\(index, privacy: .public)"
                )
            pushChange(itemID)
        case let .activate(itemID):
            activate(itemID)
        case .resetAll:
            // General preferences belong to the app, not the device. Resetting
            // them here would flip Launch at login in the UI without touching
            // SMAppService.
            state.warning = nil
            logger.notice("[App] action=resetAll requested")
            Task { @MainActor in
                let startedAt = ContinuousClock.now
                guard let snapshot = await service.clearSettings() else {
                    logger.warning("[App] resetAll rejected")
                    return
                }
                let ms = startedAt.duration(to: .now).components.seconds * 1000
                    + startedAt.duration(to: .now).components.attoseconds / 1_000_000_000_000_000
                logger
                    .notice(
                        "[App] action=resetAll done durationMs=\(ms, privacy: .public) devices=\(snapshot.devices.count, privacy: .public)"
                    )
                adopt(snapshot)
            }
        default:
            break
        }
    }

    private func handleLifecycle(_ action: UIAction) {
        switch action {
        case .openPermissionSettings, .openPermissionPane, .relaunchApp:
            break // handled in the app layer, which owns NSWorkspace
        case let .requestPermission(kind):
            logger.notice("[App] action=requestPermission kind=\(kind.rawValue, privacy: .public)")
            Task { @MainActor in
                await permissions.request(kind)
                await refreshPermissions()
            }
        case .refreshPermissions:
            logger.info("[App] action=refreshPermissions")
            Task { @MainActor in
                await refreshPermissions()
            }
        case .finishOnboarding:
            finishOnboarding()
        case .refresh:
            refresh(force: true, source: "manual")
        case .quit:
            break // handled in the app layer, which owns NSApp
        default:
            break
        }
    }

    private func refresh(force: Bool = false, source: String = "auto") {
        guard state.permissions.requiredGranted else {
            state.showsOnboarding = true
            logger.info("[App] scan.skip source=\(source, privacy: .public) reason=permissions")
            return
        }
        guard !state.isScanning else {
            logger.info("[App] scan.skip source=\(source, privacy: .public) reason=alreadyScanning")
            return
        }
        state.beginScan()
        logger
            .info(
                "[App] scan.begin source=\(source, privacy: .public) force=\(force, privacy: .public)"
            )

        scanTask?.cancel()
        scanTask = Task { @MainActor in
            // Start discovery immediately; keep the scanning state visible for
            // the minimum display window only if the service was faster.
            let startedAt = ContinuousClock.now
            let snapshot = await service.scan(force: force)
            guard !Task.isCancelled else {
                logger.info("[App] scan.cancelled source=\(source, privacy: .public)")
                return
            }

            let elapsed = startedAt.duration(to: .now)
            if elapsed < scanDelay {
                try? await Task.sleep(for: scanDelay - elapsed)
            }
            guard !Task.isCancelled else {
                logger.info("[App] scan.cancelled source=\(source, privacy: .public)")
                return
            }
            let duration = startedAt.duration(to: .now)
            let ms = duration.components.seconds * 1000
                + duration.components.attoseconds / 1_000_000_000_000_000
            logger.info(
                "[App] scan.finish source=\(source, privacy: .public) devices=\(snapshot.devices.count, privacy: .public) details=\(snapshot.details.count, privacy: .public) warning=\(snapshot.warning ?? "none", privacy: .public) durationMs=\(ms, privacy: .public)"
            )
            state.finishScan(
                devices: snapshot.devices,
                details: snapshot.details,
                warning: snapshot.warning
            )
        }
    }

    /// Push the real system value into the general screen at launch.
    public func syncGeneralToggle(_ itemID: String, to value: Bool) {
        state.setGeneralToggle(itemID, to: value)
    }

    /// Action rows are confirmed by the controller (reset) or forwarded to the
    /// device (restore default).
    private func activate(_ itemID: String) {
        guard itemID != "general.reset", case let .device(deviceID) = state.route else { return }

        let change = DeviceChange(deviceID: deviceID, itemID: itemID, value: .bool(true))
        Task { @MainActor in
            logger.notice("[App] action=activate item=\(itemID, privacy: .public)")
            guard let snapshot = await service.apply(change) else {
                logger.warning("[App] activate.rejected item=\(itemID, privacy: .public)")
                return
            }
            adopt(snapshot)
        }
    }

    /// Optimistic UI: the local state already changed, so forward the same
    /// value to the device and adopt whatever the service reports back.
    ///
    /// Slider drags fire dozens of changes; commit the latest one after a short
    /// debounce and ignore snapshots from older requests, otherwise a slow
    /// response overwrites the value the user is still dragging.
    private func pushChange(_ itemID: String) {
        switch state.route {
        case .device:
            pushDeviceChange(itemID)
        case .general:
            persistGeneralChange(itemID)
        case .root:
            break
        }
    }

    /// General rows are app preferences, not device capabilities. Persist the
    /// ones that have a real consumer instead of dropping the edit.
    private func persistGeneralChange(_ itemID: String) {
        switch itemID {
        case "general.batteryAlerts":
            if case let .bool(enabled) = state.settingValue(itemID) {
                GeneralSettings.batteryAlertsEnabled = enabled
                logger
                    .notice(
                        "[App] preference item=\(itemID, privacy: .public) value=\(enabled, privacy: .public)"
                    )
            }
        case "general.batteryThreshold":
            if case let .picker(index) = state.settingValue(itemID),
               GeneralSettings.batteryThresholdOptions.indices.contains(index)
            {
                GeneralSettings.batteryThreshold = GeneralSettings.batteryThresholdOptions[index]
                logger
                    .notice(
                        "[App] preference item=\(itemID, privacy: .public) value=\(GeneralSettings.batteryThreshold, privacy: .public)"
                    )
            }
        case "general.hideMenuBarIcon":
            // Session-only: the controller owns the status item and clears
            // this on reopen. Never persist a hidden-forever state.
            break
        default:
            break
        }
    }

    private func pushDeviceChange(_ itemID: String) {
        // Capture the target device and value when the edit happens. Reading
        // the route after the debounce dropped the write whenever the user
        // navigated away within the delay.
        guard case let .device(deviceID) = state.route,
              let value = state.settingValue(itemID) else { return }

        changeGeneration &+= 1
        let generation = changeGeneration
        lastChangeAt = Date()
        let change = DeviceChange(deviceID: deviceID, itemID: itemID, value: value)

        pendingChange?.cancel()
        pendingChange = Task { @MainActor in
            try? await Task.sleep(for: editDelay)
            guard !Task.isCancelled, generation == changeGeneration else { return }

            logger.notice(
                "[App] edit.apply device=\(deviceID.description, privacy: .public) item=\(itemID, privacy: .public) value=\(String(describing: value), privacy: .public)"
            )
            let snapshot = await service.apply(change)
            guard generation == changeGeneration else { return }
            guard let snapshot else {
                logger.warning(
                    "[App] edit.rejected device=\(deviceID.description, privacy: .public) item=\(itemID, privacy: .public)"
                )
                // Revert the optimistic UI value to what the device really holds.
                if let current = await service.refresh(), generation == changeGeneration {
                    adoptIfChanged(current)
                }
                return
            }
            adopt(snapshot)
        }
    }
}

extension AppModel {
    /// A physical control (mode-shift button, battery event) can change device
    /// state without our involvement. Adopt it immediately instead of waiting
    /// for the next poll.
    private func observeDeviceChanges() {
        deviceObserver = NotificationCenter.default.addObserver(
            forName: .deviceStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let snapshot = await self.service.refresh() else { return }
                self.adoptIfChanged(snapshot)
            }
        }
    }

    private func adopt(_ snapshot: DeviceSnapshot) {
        state.devices = snapshot.devices
        state.details = snapshot.details
        // Assign unconditionally: keeping a stale warning made adoptIfChanged
        // see a difference on every poll and mutate state forever.
        state.warning = snapshot.warning
        // The device we were looking at may have disconnected.
        if case let .device(id) = state.route, snapshot.details[id] == nil {
            state.route = .root
        }
    }

    /// Polling only matters while the popover is visible; paused polling keeps
    /// the device quiet when the app sits in the menu bar.
    public func setUIActive(_ active: Bool) {
        isUIActive = active
        logger.info("[App] popover active=\(active, privacy: .public)")
        guard active else { return }

        Task { @MainActor in
            await refreshPermissions()
            guard !state.showsOnboarding else { return }

            // Discovery is a user action: the popover is open right now.
            if state.devices.isEmpty, !state.isScanning {
                refresh(source: "popover")
                return
            }

            guard let snapshot = await service.refresh() else { return }
            adoptIfChanged(snapshot)
        }
    }

    /// Battery and connection state drift while the popover is closed, and
    /// devices finish initializing after the first snapshot.
    private func startRefreshLoop() {
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.refreshInterval else { return }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                guard isUIActive else { continue }
                // Status can change while the onboarding screen is open (the
                // user is in System Settings right now), so poll the cheap
                // permission checks instead of the device.
                if state.showsOnboarding {
                    await refreshPermissions()
                    continue
                }
                // A drag is still settling; a poll would fight the local value.
                guard Date().timeIntervalSince(lastChangeAt) > 0.6,
                      let snapshot = await service.refresh() else { continue }
                adoptIfChanged(snapshot)
            }
        }
    }

    private func adoptIfChanged(_ snapshot: DeviceSnapshot) {
        let current = DeviceSnapshot(
            devices: state.devices,
            details: state.details,
            warning: state.warning
        )
        guard snapshot != current else { return }
        logger.info(
            "[App] snapshot.update devices=\(snapshot.devices.count, privacy: .public) details=\(snapshot.details.count, privacy: .public) warning=\(snapshot.warning ?? "none", privacy: .public)"
        )
        adopt(snapshot)
    }
}

public extension AppModel {
    static let shared = AppModel(
        state: AppState(general: DummyData.generalSettings, version: AppVersion.current),
        service: HIDPPDeviceService(),
        permissions: SystemPermissions(),
        onboarding: UserDefaultsOnboardingStore()
    )
}
