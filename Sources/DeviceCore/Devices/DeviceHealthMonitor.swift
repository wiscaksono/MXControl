import Foundation
import os

/// Timing knobs for wireless wake recovery. Tests shorten the watch interval.
public struct DeviceHealthTimings: Sendable {
    public var watchInterval: Duration

    public init(watchInterval: Duration = .seconds(1)) {
        self.watchInterval = watchInterval
    }
}

/// Per-device reachability state machine for wireless sleep/wake.
///
/// A wireless device behind a USB receiver never triggers IOKit removal or
/// re-match when it sleeps. The only signals are failed HID++ requests and
/// native input arriving after silence. This monitor turns those signals into
/// one coalesced capability reload per wake.
@MainActor
public final class DeviceHealthMonitor {
    public enum State: Equatable, Sendable {
        case online
        case watching
        case reloading
    }

    private let timings: DeviceHealthTimings
    private let ping: @MainActor (UUID) async -> Bool
    private let reload: @MainActor (UUID, String) async -> Void

    private var states: [UUID: State] = [:]
    private var removedDevices: Set<UUID> = []
    private var watchTasks: [UUID: Task<Void, Never>] = [:]
    private var watchTokens: [UUID: UUID] = [:]
    private var reloading: Set<UUID> = []

    public init(
        timings: DeviceHealthTimings = DeviceHealthTimings(),
        ping: @escaping @MainActor (UUID) async -> Bool,
        reload: @escaping @MainActor (UUID, String) async -> Void
    ) {
        self.timings = timings
        self.ping = ping
        self.reload = reload
    }

    public func state(for deviceID: UUID) -> State {
        states[deviceID] ?? .online
    }

    public func isWatching(_ deviceID: UUID) -> Bool {
        watchTasks[deviceID] != nil
    }

    /// Called after a periodic battery poll. A failed poll means the device is
    /// asleep; start pinging until it answers.
    public func batteryPoll(deviceID: UUID, reachable: Bool) {
        guard !removedDevices.contains(deviceID) else { return }
        if reachable {
            let wasWatching = states[deviceID] == .watching
            cancelWatch(deviceID)
            if wasWatching {
                scheduleReload(deviceID, reason: "batteryWake")
            } else if states[deviceID] != .reloading {
                states[deviceID] = .online
            }
            return
        }
        guard states[deviceID] != .reloading, watchTasks[deviceID] == nil else { return }
        states[deviceID] = .watching
        startWatch(deviceID)
    }

    /// Native scroll arrived while HID++ hi-res was active: the device woke
    /// with its target/divert cleared, so reload immediately.
    public func scrollFallback(deviceID: UUID) {
        guard !removedDevices.contains(deviceID) else { return }
        cancelWatch(deviceID)
        scheduleReload(deviceID, reason: "scrollFallback")
    }

    /// A BLE device re-enumerated after a sleep/reset and needs a full reload.
    public func reconnect(deviceID: UUID) {
        guard !removedDevices.contains(deviceID) else { return }
        cancelWatch(deviceID)
        scheduleReload(deviceID, reason: "bleReconnect")
    }

    /// Receiver link notification (HID++ 1.0 0x41). Easy-Switch host changes
    /// clear volatile HID++ state without any IOKit removal event.
    public func receiverConnection(deviceID: UUID, connected: Bool) {
        guard !removedDevices.contains(deviceID) else { return }
        if connected {
            cancelWatch(deviceID)
            scheduleReload(deviceID, reason: "receiverConnect")
        } else {
            // Offline devices are hidden and retained by DeviceManager; stop
            // waking them here so they are not pinged while powered off.
            suspend(deviceID: deviceID)
        }
    }

    /// Stop watching a device that was taken offline, without a removal
    /// tombstone so the same device can be reactivated on reconnect.
    public func suspend(deviceID: UUID) {
        cancelWatch(deviceID)
        if states[deviceID] != .reloading {
            states.removeValue(forKey: deviceID)
        }
    }

    public func remove(deviceID: UUID) {
        cancelWatch(deviceID)
        states.removeValue(forKey: deviceID)
        removedDevices.insert(deviceID)
    }

    public func stop() {
        for task in watchTasks.values {
            task.cancel()
        }
        watchTasks.removeAll()
        watchTokens.removeAll()
        states.removeAll()
        reloading.removeAll()
        removedDevices.removeAll()
    }

    isolated deinit {
        for task in watchTasks.values {
            task.cancel()
        }
    }

    private func startWatch(_ deviceID: UUID) {
        let token = UUID()
        let interval = timings.watchInterval
        watchTokens[deviceID] = token
        watchTasks[deviceID] = Task { @MainActor [weak self] in
            defer { self?.finishWatch(deviceID, token: token) }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let alive = await self.ping(deviceID)
                guard !Task.isCancelled else { return }
                guard alive else { continue }
                self.scheduleReload(deviceID, reason: "wakePing")
                return
            }
        }
    }

    private func finishWatch(_ deviceID: UUID, token: UUID) {
        guard watchTokens[deviceID] == token else { return }
        watchTokens.removeValue(forKey: deviceID)
        watchTasks.removeValue(forKey: deviceID)
    }

    private func cancelWatch(_ deviceID: UUID) {
        watchTasks.removeValue(forKey: deviceID)?.cancel()
        watchTokens.removeValue(forKey: deviceID)
    }

    private func scheduleReload(_ deviceID: UUID, reason: String) {
        guard !reloading.contains(deviceID) else { return }
        reloading.insert(deviceID)
        states[deviceID] = .reloading
        Task { @MainActor [weak self] in
            await self?.performReload(deviceID, reason: reason)
        }
    }

    private func performReload(_ deviceID: UUID, reason: String) async {
        await reload(deviceID, reason)
        reloading.remove(deviceID)
        if states[deviceID] != nil {
            states[deviceID] = .online
        }
    }
}
