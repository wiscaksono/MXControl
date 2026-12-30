import HIDPP
import TearPBT
import TearPBTXCTest
import XCTest

final class RequestRegistryPropertyTests: XCTestCase {
    private struct Registration: Sendable {
        let targetUID: String?
        let deviceIndex: UInt8
        let featureIndex: UInt8
        let functionId: UInt8
    }

    func testConcurrentRegistrationsKeepSoftwareIdsUnique() {
        let regGen = Gen.tuple(
            Gen.int(in: 0 ... 4),
            Gen.uint8(),
            Gen.uint8(),
            Gen.uint8()
        )
        assertProperty(
            Gen.array(regGen, maxLength: 25),
            in: self,
            maxRuns: 150
        ) { cx, steps in
            let targets: [(String?, UInt8)] = [
                (nil, 1), ("receiver-1", 2), ("receiver-1", 3), ("ble-1", 1), ("ble-2", 1),
            ]
            var registry = RequestRegistry<Int>()
            var activeIDs = Set<UUID>()
            for (index, step) in steps.enumerated() {
                let target = targets[step.0]
                let key = registry.register(
                    targetDeviceUID: target.0,
                    deviceIndex: target.1,
                    featureIndex: step.1,
                    functionId: step.2 & 0x0F,
                    payload: index
                )
                guard let key else { continue }
                activeIDs.insert(key.id)
                try cx.assert((1...15).contains(key.softwareId))
                let group = registry.keys.filter {
                    $0.targetDeviceUID == target.0 && $0.deviceIndex == target.1
                }
                let softwareIDs = group.map(\.softwareId)
                try cx.assert(Set(softwareIDs).count == softwareIDs.count)
                try cx.assert(group.count <= 15)
                // Registering more than 15 in-flight on one target returns nil cleanly.
                let errIndex = registry.matchErrorIndex(
                    deviceIndex: key.deviceIndex,
                    featureIndex: key.featureIndex,
                    softwareId: key.softwareId,
                    senderUID: target.0
                )
                try cx.assert(errIndex != nil)
                let wrong = registry.matchNormalIndex(
                    deviceIndex: key.deviceIndex,
                    featureIndex: key.featureIndex,
                    functionId: key.functionId,
                    softwareId: key.softwareId == 15 ? 1 : key.softwareId + 1,
                    senderUID: target.0
                )
                try cx.assert(wrong == nil || wrong.map { registry.keys[$0].id } != key.id)
            }
            try cx.assert(activeIDs.count == registry.count)
        }
    }

    func testMatchingRespectsSenderAndFields() {
        let gen = Gen.tuple(
            Gen.int(in: 0 ... 3),
            Gen.uint8(),
            Gen.uint8(),
            Gen.bool()
        )
        assertProperty(gen, in: self, maxRuns: 150) { cx, input in
            let targets = ["receiver-1", "receiver-1", "ble-1", "ble-2"]
            let targetUID = targets[input.0]
            let deviceIndex: UInt8 = targetUID.hasPrefix("ble") ? 1 : UInt8(2 + input.0 % 2)
            let feature = input.1
            let function = input.2 & 0x0F
            var registry = RequestRegistry<String>()
            let key = registry.register(
                targetDeviceUID: targetUID,
                deviceIndex: deviceIndex,
                featureIndex: feature,
                functionId: function,
                payload: "request-1"
            )
            guard let key else {
                try cx.fail("first registration must succeed")
            }

            let goodSender = registry.matchNormalIndex(
                deviceIndex: deviceIndex,
                featureIndex: feature,
                functionId: function,
                softwareId: key.softwareId,
                senderUID: targetUID
            )
            try cx.assert(goodSender == 0)
            let wrongSender = registry.matchNormalIndex(
                deviceIndex: deviceIndex,
                featureIndex: feature,
                functionId: function,
                softwareId: key.softwareId,
                senderUID: "other-device"
            )
            try cx.assert(wrongSender == nil)
            let wrongFeature = registry.matchNormalIndex(
                deviceIndex: deviceIndex,
                featureIndex: feature &+ 1,
                functionId: function,
                softwareId: key.softwareId,
                senderUID: targetUID
            )
            try cx.assert(wrongFeature == nil)
            let err = registry.matchErrorIndex(
                deviceIndex: deviceIndex,
                featureIndex: feature,
                softwareId: input.3 ? nil : key.softwareId,
                senderUID: targetUID
            )
            try cx.assert(err == 0)
            let wrongErrFeature = registry.matchErrorIndex(
                deviceIndex: deviceIndex,
                featureIndex: feature &+ 1,
                softwareId: key.softwareId,
                senderUID: targetUID
            )
            try cx.assert(wrongErrFeature == nil)

            let removed = registry.remove(id: key.id)
            try cx.assert(removed?.payload == "request-1")
            try cx.assert(registry.count == 0)
            try cx.assert(registry.remove(id: key.id) == nil)
        }
    }
}
