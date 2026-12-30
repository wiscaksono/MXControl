import Foundation
@testable import HIDPP
import XCTest

final class HIDPPReplayFixtureTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Frame: Decodable {
            let name: String
            let hex: String
            let deviceIndex: UInt8
            let featureIndex: UInt8
            let functionId: UInt8
            let softwareId: UInt8
            let paramsPrefix: [UInt8]?
            let isError: Bool?
            let isHidpp10Error: Bool?
            let errorFeatureIndex: UInt8?
            let errorCode: UInt8?
        }

        struct Replay: Decodable {
            let name: String
            let deviceIndex: UInt8
            let featureIndex: UInt8
            let functionId: UInt8
            let hex: String
        }

        let frames: [Frame]
        let replay: [Replay]
    }

    private func loadFixture() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/hidpp-captures.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(Fixture.self, from: data)
    }

    func testCapturedFramesParse() throws {
        let fixture = try loadFixture()
        XCTAssertFalse(fixture.frames.isEmpty)
        for frame in fixture.frames {
            let bytes = try XCTUnwrap(Self.bytes(fromHex: frame.hex), frame.name)
            let response = try XCTUnwrap(HIDPPResponse.parse(bytes), frame.name)
            XCTAssertEqual(response.deviceIndex, frame.deviceIndex, frame.name)
            XCTAssertEqual(response.featureIndex, frame.featureIndex, frame.name)
            XCTAssertEqual(response.functionId, frame.functionId, frame.name)
            XCTAssertEqual(response.softwareId, frame.softwareId, frame.name)
            if let prefix = frame.paramsPrefix {
                XCTAssertEqual(Array(response.params.prefix(prefix.count)), prefix, frame.name)
            }
            if frame.isError == true {
                XCTAssertTrue(response.isError, frame.name)
                XCTAssertEqual(response.errorFeatureIndex, frame.errorFeatureIndex, frame.name)
                XCTAssertEqual(response.errorCode, frame.errorCode, frame.name)
            }
            if frame.isHidpp10Error == true {
                XCTAssertTrue(response.isHidpp10Error, frame.name)
                XCTAssertTrue(response.isAnyError, frame.name)
                XCTAssertEqual(response.errorFeatureIndex, frame.errorFeatureIndex, frame.name)
                XCTAssertEqual(response.errorCode, frame.errorCode, frame.name)
            }
        }
    }

    func testReplayFramesDriveFeatureParsers() async throws {
        let fixture = try loadFixture()
        let transport = ReplayTransport()
        for entry in fixture.replay {
            let bytes = try XCTUnwrap(Self.bytes(fromHex: entry.hex), entry.name)
            let response = try XCTUnwrap(HIDPPResponse.parse(bytes), entry.name)
            transport.add(
                deviceIndex: entry.deviceIndex,
                featureIndex: entry.featureIndex,
                functionId: entry.functionId,
                response: response
            )
        }

        let battery = try await BatteryFeature.getStatus(
            transport: transport,
            deviceIndex: 2,
            featureIndex: 3
        )
        XCTAssertEqual(battery.level, 75)
        XCTAssertEqual(battery.batteryLevel, .good)

        let mode = try await HiResScrollFeature.getWheelMode(
            transport: transport,
            deviceIndex: 2,
            featureIndex: 5
        )
        XCTAssertTrue(mode.hiRes)
        XCTAssertFalse(mode.target)
        XCTAssertEqual(mode.extensionBytes, [0xAA, 0xBB])

        let shift = try await SmartShiftFeature.getStatus(
            transport: transport,
            deviceIndex: 2,
            featureIndex: 4
        )
        XCTAssertEqual(shift.wheelMode, .ratchet)
        XCTAssertEqual(shift.autoDisengage, 50)
        XCTAssertEqual(shift.torque, 50)
        XCTAssertEqual(transport.unmatchedCalls, 0)
    }

    private static func bytes(fromHex hex: String) -> [UInt8]? {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            let pair = String(chars[index ... index + 1])
            guard let value = UInt8(pair, radix: 16) else { return nil }
            bytes.append(value)
            index += 2
        }
        return bytes
    }

    private final class ReplayTransport: HIDTransport, @unchecked Sendable {
        private struct Key: Hashable {
            let deviceIndex: UInt8
            let featureIndex: UInt8
            let functionId: UInt8
        }

        private let lock = NSLock()
        private var responses: [Key: HIDPPResponse] = [:]
        private var unmatched = 0

        var unmatchedCalls: Int {
            lock.withLock { unmatched }
        }

        func add(
            deviceIndex: UInt8,
            featureIndex: UInt8,
            functionId: UInt8,
            response: HIDPPResponse
        ) {
            lock.withLock {
                responses[Key(
                    deviceIndex: deviceIndex,
                    featureIndex: featureIndex,
                    functionId: functionId
                )] = response
            }
        }

        func send(
            deviceIndex: UInt8,
            featureIndex: UInt8,
            functionId: UInt8,
            softwareId: UInt8,
            params: [UInt8]
        ) async throws -> HIDPPResponse {
            let key = Key(deviceIndex: deviceIndex, featureIndex: featureIndex, functionId: functionId)
            return try lock.withLock {
                guard let response = responses[key] else {
                    unmatched += 1
                    throw HIDPPError.invalidResponse
                }
                return response
            }
        }

        func open() async throws {}
        func close() {}
    }
}
