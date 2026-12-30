import Foundation
import HIDPP
import TearHost

struct TransportAction: Codable, Sendable, Equatable {
    var op: String
}

struct TransportReply: Codable, Sendable, Equatable {
    var ok: Bool
}

struct TransportSnapshot: Codable, Sendable, Equatable {
    var active: Int
    var resolved: Int
}

@MainActor
final class TransportRegistryHost {
    private var registry = RequestRegistry<Int>()
    private var nextPayload = 0
    private var resolvedIDs = Set<UUID>()
    private var duplicateResolution = false
    private var wrongMatch = false
    private var lastOp = ""
    private var wrongSenderMatched = false
    private var wrongErrorMatched = false

    func act(_ action: TransportAction) throws {
        lastOp = action.op
        switch action.op {
        case "sendUSB":
            register(targetUID: "receiver-1", deviceIndex: 2, feature: 0x10, function: 1)
        case "sendUSB2":
            register(targetUID: "receiver-1", deviceIndex: 3, feature: 0x11, function: 2)
        case "sendBLE":
            register(targetUID: "ble-1", deviceIndex: 1, feature: 0x12, function: 3)
        case "sendBLE2":
            register(targetUID: "ble-2", deviceIndex: 1, feature: 0x13, function: 4)
        case "fillUSB":
            for _ in 0 ..< 16 {
                register(
                    targetUID: "fill-uid",
                    deviceIndex: 4,
                    feature: 0x20,
                    function: 5,
                    silent: true
                )
            }
        case "respondNormal":
            guard let entry = registry.all.first else { return }
            let key = entry.key
            guard let index = registry.matchNormalIndex(
                deviceIndex: key.deviceIndex,
                featureIndex: key.featureIndex,
                functionId: key.functionId,
                softwareId: key.softwareId,
                senderUID: key.targetDeviceUID
            ) else {
                wrongMatch = true
                return
            }
            let removed = registry.remove(at: index)
            resolve(removed.key.id)
        case "respondWrongSender":
            guard let entry = registry.all.first else { return }
            let key = entry.key
            if registry.matchNormalIndex(
                deviceIndex: key.deviceIndex,
                featureIndex: key.featureIndex,
                functionId: key.functionId,
                softwareId: key.softwareId,
                senderUID: "some-other-uid"
            ) != nil {
                wrongSenderMatched = true
            }
        case "respondError":
            guard let entry = registry.all.first else { return }
            let key = entry.key
            guard let index = registry.matchErrorIndex(
                deviceIndex: key.deviceIndex,
                featureIndex: key.featureIndex,
                softwareId: key.softwareId,
                senderUID: key.targetDeviceUID
            ) else {
                wrongMatch = true
                return
            }
            let removed = registry.remove(at: index)
            resolve(removed.key.id)
        case "respondBadError":
            guard let entry = registry.all.first else { return }
            let key = entry.key
            if registry.matchErrorIndex(
                deviceIndex: key.deviceIndex,
                featureIndex: key.featureIndex,
                softwareId: key.softwareId == 15 ? 1 : key.softwareId + 1,
                senderUID: "other-uid"
            ) != nil {
                wrongErrorMatched = true
            }
        case "cancelOldest":
            guard let entry = registry.all.first else { return }
            let removed = registry.remove(id: entry.key.id)
            if removed != nil {
                resolve(entry.key.id)
            }
        case "cancelBLE":
            let cancelled = registry.cancel(targetDeviceUID: "ble-1", deviceIndex: nil)
            for entry in cancelled {
                resolve(entry.key.id)
            }
        default:
            throw TestFailure.assert("unknown-action", "unknown action \(action.op)")
        }
    }

    private func register(
        targetUID: String?,
        deviceIndex: UInt8,
        feature: UInt8,
        function: UInt8,
        silent: Bool = false
    ) {
        let payload = nextPayload
        nextPayload += 1
        let key = registry.register(
            targetDeviceUID: targetUID,
            deviceIndex: deviceIndex,
            featureIndex: feature,
            functionId: function,
            payload: payload
        )
        if key == nil, !silent {
            wrongMatch = true
        }
    }

    private func resolve(_ id: UUID) {
        if !resolvedIDs.insert(id).inserted {
            duplicateResolution = true
        }
    }

    func observe() -> TransportSnapshot {
        TransportSnapshot(active: registry.count, resolved: resolvedIDs.count)
    }

    func checkInvariants() throws {
        try assert(!duplicateResolution, "no-double-resolution")
        try assert(!wrongMatch, "matches-expected-entry")
        try assert(!wrongSenderMatched, "sender-isolation")
        try assert(!wrongErrorMatched, "error-isolation")
        for entry in registry.all {
            try assert((1 ... 15).contains(entry.key.softwareId), "software-id-in-range")
        }
        let groups = Dictionary(
            grouping: registry.keys,
            by: { "\($0.targetDeviceUID ?? "any"):\($0.deviceIndex)" }
        )
        for (_, keys) in groups {
            try assert(
                keys.map(\.softwareId).count == Set(keys.map(\.softwareId)).count,
                "unique-software-id"
            )
            try assert(keys.count <= 15, "at-most-fifteen-in-flight")
        }
        if lastOp == "fillUSB" {
            let filled = groups["fill-uid:4"]?.count ?? 0
            try assert(filled == 15, "sixteenth-request-fails", "filled=\(filled)")
        }
    }
}

final class TransportRegistryHostBox: TearHostApp, @unchecked Sendable {
    typealias Action = TransportAction
    typealias Reply = TransportReply
    typealias Snap = TransportSnapshot

    private let app: TransportRegistryHost

    init(ctx: HostCtx) throws {
        app = try onMainActorSync { TransportRegistryHost() }
    }

    func act(_ action: TransportAction, ctx: HostCtx) throws -> TransportReply {
        try onMainActorSync { try app.act(action) }
        return TransportReply(ok: true)
    }

    func observe(ctx: HostCtx) -> TransportSnapshot? {
        try? onMainActorSync { app.observe() }
    }

    func checkInvariants() throws {
        try onMainActorSync { try app.checkInvariants() }
    }
}

struct TransportRegistryTest: TearTest {
    typealias State = Void
    typealias Action = TransportAction

    private static let actions = [
        "sendUSB", "sendUSB2", "sendBLE", "sendBLE2", "fillUSB",
        "respondNormal", "respondWrongSender", "respondError", "respondBadError",
        "cancelOldest", "cancelBLE",
    ]

    func info() -> TestInfo {
        TestInfo(
            id: "hidpp-transport",
            description: "waiter registry allocation, matching, errors and cancellation",
            maxSteps: 20
        )
    }

    func hosts() -> [String: AnyTearHost] {
        ["hidpp-transport": AnyTearHost(TransportRegistryHostBox.self)]
    }

    func choices(_ w: World<Void>) -> [Choice<TransportAction>] {
        Self.actions.map { .exact(TransportAction(op: $0), weight: 1) }
    }

    func act(_ w: inout World<Void>, _ action: TransportAction) throws {
        _ = w.send("hidpp-transport", action)
    }

    func check(_ w: World<Void>) throws {
        let host = w.app("hidpp-transport", TransportRegistryHostBox.self)
        try host.checkInvariants()
    }
}
