import Foundation

/// Identity of one in-flight HID++ request.
public struct HIDPPRequestKey: Sendable, Equatable {
    public let id: UUID
    public let targetDeviceUID: String?
    public let deviceIndex: UInt8
    public let featureIndex: UInt8
    public let functionId: UInt8
    public let softwareId: UInt8

    public init(
        id: UUID,
        targetDeviceUID: String?,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8
    ) {
        self.id = id
        self.targetDeviceUID = targetDeviceUID
        self.deviceIndex = deviceIndex
        self.featureIndex = featureIndex
        self.functionId = functionId
        self.softwareId = softwareId
    }
}

/// Pure request/waiter table used by USBTransport. Holds no IOKit objects, so
/// matching, softwareId allocation and cancellation can be modeled directly.
public struct RequestRegistry<Payload> {
    public struct Entry {
        public let key: HIDPPRequestKey
        public let payload: Payload
    }

    private var entries: [Entry] = []
    private var nextSoftwareId: UInt8 = 1

    public init() {}

    public var count: Int {
        entries.count
    }

    public var all: [Entry] {
        entries
    }

    public var keys: [HIDPPRequestKey] {
        entries.map(\.key)
    }

    public func entry(id: UUID) -> Entry? {
        entries.first { $0.key.id == id }
    }

    /// Allocate the next softwareId free on this (uid, deviceIndex), append the
    /// waiter, and return its key. Nil when all 15 ids are already in flight.
    public mutating func register(
        id: UUID = UUID(),
        targetDeviceUID: String?,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        payload: Payload
    ) -> HIDPPRequestKey? {
        let used = Set(
            entries
                .filter {
                    $0.key.targetDeviceUID == targetDeviceUID
                        && $0.key.deviceIndex == deviceIndex
                }
                .map(\.key.softwareId)
        )
        var cursor = nextSoftwareId
        guard let assigned = Self.nextAvailableSoftwareId(used: used, cursor: &cursor) else {
            return nil
        }
        nextSoftwareId = cursor
        let key = HIDPPRequestKey(
            id: id,
            targetDeviceUID: targetDeviceUID,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: assigned
        )
        entries.append(Entry(key: key, payload: payload))
        return key
    }

    public static func nextAvailableSoftwareId(
        used: Set<UInt8>,
        cursor: inout UInt8
    ) -> UInt8? {
        for _ in 0..<15 {
            let candidate: UInt8 = (1...15).contains(cursor) ? cursor : 1
            cursor = candidate == 15 ? 1 : candidate + 1
            if !used.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    public static func matchesSender(_ key: HIDPPRequestKey, senderUID: String?) -> Bool {
        guard let senderUID else { return true }
        guard let targetUID = key.targetDeviceUID else { return true }
        return targetUID == senderUID
    }

    public func matchNormalIndex(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        functionId: UInt8,
        softwareId: UInt8,
        senderUID: String?
    ) -> Int? {
        entries.firstIndex {
            $0.key.deviceIndex == deviceIndex
                && $0.key.featureIndex == featureIndex
                && $0.key.functionId == functionId
                && $0.key.softwareId == softwareId
                && Self.matchesSender($0.key, senderUID: senderUID)
        }
    }

    public func matchErrorIndex(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        softwareId: UInt8?,
        senderUID: String?
    ) -> Int? {
        entries.firstIndex {
            $0.key.deviceIndex == deviceIndex
                && $0.key.featureIndex == featureIndex
                && (softwareId == nil || $0.key.softwareId == softwareId)
                && Self.matchesSender($0.key, senderUID: senderUID)
        }
    }

    public mutating func remove(at index: Int) -> Entry {
        entries.remove(at: index)
    }

    public mutating func remove(id: UUID) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.key.id == id }) else {
            return nil
        }
        return entries.remove(at: index)
    }

    public mutating func cancel(
        targetDeviceUID: String,
        deviceIndex: UInt8?
    ) -> [Entry] {
        cancel {
            $0.targetDeviceUID == targetDeviceUID
                && (deviceIndex == nil || $0.deviceIndex == deviceIndex)
        }
    }

    public mutating func cancel(
        where predicate: (HIDPPRequestKey) -> Bool
    ) -> [Entry] {
        var removed: [Entry] = []
        entries.removeAll { entry in
            if predicate(entry.key) {
                removed.append(entry)
                return true
            }
            return false
        }
        return removed
    }

    public mutating func removeAll() -> [Entry] {
        let all = entries
        entries.removeAll()
        return all
    }
}
