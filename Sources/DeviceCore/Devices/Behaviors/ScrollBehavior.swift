import Foundation
import HIDPP
import os

/// Smooth-scroll wiring for HiResScroll devices (MX Master 3S).
///
/// Owns the HID++ target flag (scroll data via notifications vs macOS
/// pipeline), the hi-res multiplier, and sync of capability states into the
/// shared `ScrollInterceptor`. Scalar settings (speed, momentum, toggles)
/// live in capability states; this behavior only moves values across.
@MainActor
final class ScrollBehavior: DeviceBehavior {
    unowned let device: LogiDevice

    init(device: LogiDevice) {
        self.device = device
    }

    var hiResScrollFeatureIndex: UInt8? { device.hiResScrollFeatureIndex }
    private var owner: UUID { device.id }

    // MARK: - Load

    func load() async {
        guard device.descriptor.scroll != nil, device.isSessionActive else { return }
        // Claim ownership first so late callbacks from a previous device are
        // ignored. Release stale hi-res state while this device loads.
        MXLog.scroll.info(
            "[ScrollBehavior] load.begin device=\(self.device.name, privacy: .public) active=\(self.device.isSessionActive, privacy: .public) owner=\(String(self.owner.uuidString.prefix(8)), privacy: .public)"
        )
        ScrollInterceptor.shared.claim(owner: owner)
        ScrollInterceptor.shared.detachHiRes()
        guard device.hasFeature(HiResScrollFeature.featureId) else {
            MXLog.scroll.info("[ScrollBehavior] load.skip reason=noHiResFeature")
            return
        }

        do {
            let idx = try await device.featureIndexCache.resolve(
                featureId: HiResScrollFeature.featureId,
                transport: device.transport,
                deviceIndex: device.deviceIndex
            )
            device.hiResScrollFeatureIndex = idx

            let caps = try await HiResScrollFeature.getWheelCapability(
                transport: device.transport,
                deviceIndex: device.deviceIndex,
                featureIndex: idx
            )
            device.hiResMultiplier = max(caps.multiplier, 1)
            ScrollInterceptor.shared.setHiResPixelsPerTick(
                15.0 / Double(device.hiResMultiplier),
                owner: owner
            )

            let mode = try await HiResScrollFeature.getWheelMode(
                transport: device.transport,
                deviceIndex: device.deviceIndex,
                featureIndex: idx
            )
            device.hiResExtensionBytes = mode.extensionBytes
            // Saved prefs win over hardware so reconnects restore settings.
            var hiRes = mode.hiRes
            var inverted = mode.inverted
            let savedHiRes: Bool? = SettingsStore.savedValue(CapabilityID.hiResEnabled, scope: device.settingScope)
            let savedInverted: Bool? = SettingsStore.savedValue(CapabilityID.hiResInverted, scope: device.settingScope)
            if let savedInverted {
                inverted = savedInverted
            } else if !mode.inverted {
                // First run: keep the macOS direction so the wheel does not
                // flip under the user. Once they touch the toggle, the saved
                // value wins.
                let key = "com.apple.swipescrolldirection"
                inverted = UserDefaults.standard.object(forKey: key) == nil
                    || UserDefaults.standard.bool(forKey: key)
            }
            guard device.isSessionActive else { return }
            if savedHiRes != nil || savedInverted != nil {
                hiRes = savedHiRes ?? hiRes
                try await HiResScrollFeature.setWheelMode(
                    transport: device.transport,
                    deviceIndex: device.deviceIndex,
                    featureIndex: idx,
                    target: false,
                    hiRes: hiRes,
                    // Inversion belongs to HID++ target mode; leave the normal
                    // HID path on the macOS preference.
                    inverted: false,
                    // Firmware-owned bytes. Dropping them on reconnect kept
                    // resetting the wheel tuning to zero.
                    extensionBytes: device.hiResExtensionBytes
                )
            }
            guard device.isSessionActive else { return }
            device.toggles[CapabilityID.hiResEnabled]?.value = hiRes
            device.toggles[CapabilityID.hiResInverted]?.value = inverted

            syncServices()

            // If smooth scroll is enabled, activate HID++ target mode.
            if device.toggles[CapabilityID.smoothScrollEnabled]?.value == true {
                await setTarget(true)
            }

            MXLog.scroll.info("[ScrollBehavior] HiRes: enabled=\(hiRes) inverted=\(inverted) multiplier=\(self.device.hiResMultiplier)")
        } catch {
            ScrollInterceptor.shared.detachHiRes(owner: owner)
            MXLog.scroll.warning(
                "[ScrollBehavior] load.failed device=\(self.device.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            device.loadErrors.append("HiResScroll: \(error.localizedDescription)")
            debugLog("[ScrollBehavior] Load failed: \(error)")
        }
    }

    // MARK: - Service Sync

    /// Push capability-state values into the shared interceptor. Ignored if
    /// another device has taken ownership of the scroll pipeline.
    func syncServices() {
        guard device.isSessionActive else { return }
        let t = device.toggles
        let d = device.doubles
        let mode = device.segmented[CapabilityID.smartShiftWheelMode]?.selected
        ScrollInterceptor.shared.configure(
            owner: owner,
            enabled: t[CapabilityID.smoothScrollEnabled]?.value ?? false,
            natural: t[CapabilityID.hiResInverted]?.value ?? true,
            speed: d[CapabilityID.smoothScrollSpeed]?.value ?? 3.0,
            momentum: d[CapabilityID.smoothScrollMomentum]?.value ?? 0.92,
            thumbSpeed: d[CapabilityID.smoothScrollThumbSpeed]?.value ?? 1.0,
            wheelMode: mode == Int(SmartShiftFeature.WheelMode.freeSpin.rawValue) ? .freeSpin : .ratchet
        )
    }

    /// Enable or disable HID++ target mode for hi-res scroll data.
    ///
    /// The hi-res flag is forced on whenever we divert the wheel: leaving it at
    /// the device's current value makes the wheel report low-resolution deltas,
    /// so the smoother receives coarse 30px ticks instead of hi-res data. This
    /// matches the behaviour that worked before the behavior refactor.
    func setTarget(_ enabled: Bool) async {
        // Disabling must still reach the hardware as cleanup even after the
        // session was marked inactive; enabling is only for live sessions.
        guard !enabled || device.isSessionActive else { return }
        guard let idx = device.hiResScrollFeatureIndex else {
            ScrollInterceptor.shared.detachHiRes(owner: owner)
            return
        }
        do {
            try await HiResScrollFeature.setWheelMode(
                transport: device.transport,
                deviceIndex: device.deviceIndex,
                featureIndex: idx,
                target: enabled,
                hiRes: true,
                // Direction is applied once in the interceptor for the diverted
                // path, and once by macOS on the HID path. The device bit must
                // stay neutral or the wheel flips twice.
                inverted: false,
                extensionBytes: device.hiResExtensionBytes
            )
            if enabled, !device.isSessionActive { return }
            ScrollInterceptor.shared.setHiResActive(enabled, owner: owner)
            MXLog.scroll.info("[ScrollBehavior] HiRes target set to \(enabled ? "HID++" : "HID")")
        } catch {
            // Force hiResActive off on failure so the CGEventTap does not
            // suppress scroll events while the device state is unknown.
            ScrollInterceptor.shared.detachHiRes(owner: owner)
            MXLog.scroll.warning("[ScrollBehavior] Failed to set HiRes target: \(error.localizedDescription)")
        }
    }

    // MARK: - Notifications

    /// Ratchet-switch events (SmartShift auto-switch). Wheel movement (event 0)
    /// bypasses this via the fast path in DeviceManager.
    func handleNotification(featureIndex: UInt8, functionId: UInt8, params: [UInt8]) {
        guard let hrIdx = device.hiResScrollFeatureIndex, featureIndex == hrIdx else { return }
        guard functionId == 0x01 else { return }
        if let isRatchet = HiResScrollFeature.parseRatchetSwitch(params: params) {
            let raw = Int(isRatchet ? SmartShiftFeature.WheelMode.ratchet.rawValue : SmartShiftFeature.WheelMode.freeSpin.rawValue)
            device.segmented[CapabilityID.smartShiftWheelMode]?.selected = raw
            ScrollInterceptor.shared.setWheelMode(isRatchet ? .ratchet : .freeSpin, owner: owner)
            debugLog("[ScrollBehavior] Ratchet switch: \(isRatchet ? "ratchet" : "freeSpin")")
        }
    }

    // MARK: - Rearm

    func rearm() async {
        if device.toggles[CapabilityID.smoothScrollEnabled]?.value == true {
            await setTarget(true)
        }
    }
}
