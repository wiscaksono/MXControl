import DeviceCore
import Foundation
import TearHost

struct HealthAction: Codable, Sendable, Equatable {
    var op: String
}

struct HealthReply: Codable, Sendable, Equatable {
    var ok: Bool
}

struct HealthSnapshot: Codable, Sendable, Equatable {
    var state: String
    var watching: Bool
    var reloads: Int
}

@MainActor
final class DeviceHealthHost {
    let deviceID = UUID()
    private let monitor: DeviceHealthMonitor
    private var online = true
    private var removed = false
    private var pingCount = 0
    private var reloads: [String] = []
    private var reloadInFlight = false
    private var overlapReload = false
    private var reloadAfterRemove = false
    private var lastOp = ""
    private var wasWatching = false
    private var reloadCountBeforeStep = 0

    init() {
        var timings = DeviceHealthTimings()
        timings.watchInterval = .milliseconds(5)
        var ping: (@MainActor (UUID) async -> Bool)!
        var reload: (@MainActor (UUID, String) async -> Void)!
        let box = Box()
        ping = { [box] _ in
            guard let host = box.host else { return false }
            return host.handlePing()
        }
        reload = { [box] id, reason in
            guard let host = box.host else { return }
            await host.handleReload(id: id, reason: reason)
        }
        monitor = DeviceHealthMonitor(timings: timings, ping: ping, reload: reload)
        box.host = self
    }

    private final class Box: @unchecked Sendable {
        weak var host: DeviceHealthHost?
    }

    private func handlePing() -> Bool {
        pingCount += 1
        return online && !removed
    }

    private func handleReload(id: UUID, reason: String) async {
        if removed {
            reloadAfterRemove = true
        }
        if reloadInFlight {
            overlapReload = true
        }
        reloadInFlight = true
        reloads.append(reason)
        try? await Task.sleep(for: .milliseconds(10))
        reloadInFlight = false
    }

    var state: DeviceHealthMonitor.State {
        monitor.state(for: deviceID)
    }

    var isWatching: Bool {
        monitor.isWatching(deviceID)
    }

    func act(_ action: HealthAction) throws {
        lastOp = action.op
        wasWatching = monitor.state(for: deviceID) == .watching
        reloadCountBeforeStep = reloads.count
        switch action.op {
        case "sleep":
            online = false
        case "wake":
            online = true
        case "poll":
            monitor.batteryPoll(deviceID: deviceID, reachable: online && !removed)
        case "scrollFallback":
            monitor.scrollFallback(deviceID: deviceID)
        case "rapidFallback":
            monitor.scrollFallback(deviceID: deviceID)
            monitor.scrollFallback(deviceID: deviceID)
        case "bleReconnect":
            monitor.reconnect(deviceID: deviceID)
        case "remove":
            removed = true
            monitor.remove(deviceID: deviceID)
        default:
            throw TestFailure.assert("unknown-action", "unknown action \(action.op)")
        }
        pump(50)
    }

    func observe() -> HealthSnapshot {
        HealthSnapshot(
            state: String(describing: state),
            watching: isWatching,
            reloads: reloads.count
        )
    }

    func checkInvariants() throws {
        try assert(!overlapReload, "reloads-do-not-overlap")
        try assert(!reloadAfterRemove, "no-reload-after-remove")
        if isWatching {
            try assert(state == .watching, "watch-state-consistent")
        }
        if removed {
            try assert(!isWatching, "remove-stops-watcher")
            return
        }
        if lastOp == "poll", !online {
            try assert(state == .watching, "failed-poll-watches")
        }
        if lastOp == "wake", wasWatching, online {
            try assert(state == .online, "wake-reload-completes")
            try assert(reloads.count == reloadCountBeforeStep + 1, "wake-reloads-once")
            try assert(reloads.last == "wakePing", "wake-reason")
        }
        if lastOp == "scrollFallback" || lastOp == "bleReconnect" {
            try assert(reloads.count == reloadCountBeforeStep + 1, "event-reloads-once")
            try assert(state == .online, "event-reload-completes")
        }
        if lastOp == "rapidFallback" {
            try assert(reloads.count == reloadCountBeforeStep + 1, "rapid-events-coalesce")
        }
    }

    private func pump(_ milliseconds: Int) {
        let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }
}

final class DeviceHealthHostBox: TearHostApp, @unchecked Sendable {
    typealias Action = HealthAction
    typealias Reply = HealthReply
    typealias Snap = HealthSnapshot

    private let app: DeviceHealthHost

    init(ctx: HostCtx) throws {
        app = try onMainActorSync { DeviceHealthHost() }
    }

    func act(_ action: HealthAction, ctx: HostCtx) throws -> HealthReply {
        try onMainActorSync { try app.act(action) }
        return HealthReply(ok: true)
    }

    func observe(ctx: HostCtx) -> HealthSnapshot? {
        try? onMainActorSync { app.observe() }
    }

    func checkInvariants() throws {
        try onMainActorSync { try app.checkInvariants() }
    }
}

struct DeviceHealthTest: TearTest {
    typealias State = Void
    typealias Action = HealthAction

    private static let actions = [
        "sleep", "wake", "poll", "scrollFallback", "rapidFallback", "bleReconnect", "remove",
    ]

    func info() -> TestInfo {
        TestInfo(
            id: "device-health",
            description: "wireless sleep/wake keeps one coalesced capability reload",
            maxSteps: 15
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["device-health": AnyTearHost(DeviceHealthHostBox.self)]
    }

    func choices(_ w: World<Void>) -> [Choice<HealthAction>] {
        Self.actions.map { .exact(HealthAction(op: $0), weight: 1) }
    }

    func act(_ w: inout World<Void>, _ action: HealthAction) throws {
        _ = w.send("device-health", action)
    }

    func check(_ w: World<Void>) throws {
        let host = w.app("device-health", DeviceHealthHostBox.self)
        try host.checkInvariants()
    }
}
