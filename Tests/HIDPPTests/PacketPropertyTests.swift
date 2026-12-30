@testable import HIDPP
import TearPBT
import TearPBTXCTest
import XCTest

final class PacketPropertyTests: XCTestCase {
    private struct PacketFixture: Sendable {
        let deviceIndex: UInt8
        let featureIndex: UInt8
        let functionId: UInt8
        let softwareId: UInt8
        let params: [UInt8]
    }

    private static let packetGen: Gen<PacketFixture> = Gen.tuple(
        Gen.uint8(),
        // 0xFF is the HID++ 2.0 error marker and 0x8F the HID++ 1.0 error marker.
        Gen.uint8(in: 0 ... 0xFE).map { $0 == 0x8F ? 0xFE : $0 },
        Gen.uint8(in: 0 ... 0x0F),
        Gen.uint8(in: 0 ... 0x0F),
        Gen.array(Gen.uint8(), maxLength: 60)
    ).map { deviceIndex, featureIndex, functionId, softwareId, params in
        PacketFixture(
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            functionId: functionId,
            softwareId: softwareId,
            params: params
        )
    }

    func testSerializeParseRoundTrip() {
        assertProperty(Self.packetGen, in: self, maxRuns: 200) { cx, input in
            let request = HIDPPRequest(
                deviceIndex: input.deviceIndex,
                featureIndex: input.featureIndex,
                functionId: input.functionId,
                softwareId: input.softwareId,
                params: input.params
            )

            let expectedReport = ReportID.select(forParamCount: input.params.count)
            let serialized = request.serialize()

            try cx.assert(serialized.count == expectedReport.reportLength)
            try cx.assert(serialized[0] == expectedReport.rawValue)
            try cx.assert(serialized[1] == input.deviceIndex)
            try cx.assert(serialized[2] == input.featureIndex)
            try cx.assert(serialized[3] == (input.functionId << 4) | (input.softwareId & 0x0F))

            guard let response = HIDPPResponse.parse(serialized) else {
                try cx.fail("parse returned nil for a valid request packet")
            }
            try cx.assert(response.reportId == expectedReport)
            try cx.assert(response.deviceIndex == input.deviceIndex)
            try cx.assert(response.featureIndex == input.featureIndex)
            try cx.assert(response.functionId == input.functionId)
            try cx.assert(response.softwareId == input.softwareId)
            try cx.assert(!response.isAnyError)
            try cx.assert(response.params.count == expectedReport.maxParams)
            try cx.assert(Array(response.params.prefix(input.params.count)) == input.params)
            try cx.assert(response.params.dropFirst(input.params.count).allSatisfy { $0 == 0 })

            if serialized.count > 1 {
                let truncated = Array(serialized.dropLast())
                try cx.assert(HIDPPResponse.parse(truncated) == nil, "truncated report must not parse")
            }
        }
    }

    func testErrorResponseNormalization() {
        let errorGen = Gen.tuple(
            Gen.uint8(),
            Gen.uint8(in: 0 ... 0xFE),
            Gen.uint8(in: 0 ... 0x0F),
            Gen.uint8(in: 0 ... 0x0F),
            Gen.uint8()
        )
        assertProperty(errorGen, in: self, maxRuns: 200) { cx, input in
            let deviceIndex = input.0
            let requestedFeature = input.1
            let functionId = input.2
            let softwareId = input.3
            let errorCode = input.4

            var raw = [UInt8](repeating: 0, count: ReportID.long.reportLength)
            raw[0] = ReportID.long.rawValue
            raw[1] = deviceIndex
            raw[2] = 0xFF
            raw[3] = requestedFeature
            raw[4] = (functionId << 4) | (softwareId & 0x0F)
            raw[5] = errorCode

            guard let response = HIDPPResponse.parse(raw) else {
                try cx.fail("parse returned nil for an error packet")
            }
            try cx.assert(response.isError)
            try cx.assert(response.isAnyError)
            try cx.assert(response.deviceIndex == deviceIndex)
            try cx.assert(response.functionId == functionId)
            try cx.assert(response.softwareId == softwareId)
            try cx.assert(response.errorFeatureIndex == requestedFeature)
            try cx.assert(response.errorCode == errorCode)
            try cx.assert(response.params.first == requestedFeature)
            try cx.assert(response.params.dropFirst().first == errorCode)
        }
    }

    func testReportSelectionBoundaries() {
        assertProperty(Gen.int(in: 0 ... 80), in: self, maxRuns: 200) { cx, count in
            let selected = ReportID.select(forParamCount: count)
            let expected: ReportID = switch count {
            case ...3: .short
            case 4 ... 16: .long
            default: .veryLong
            }
            try cx.assert(selected == expected)
            try cx.assert(selected.maxParams >= min(count, selected.maxParams))
            try cx.assert(selected.reportLength == selected.maxParams + 4)
        }
    }
}
