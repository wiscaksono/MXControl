@testable import HIDPP
import TearPBT
import TearPBTXCTest
import XCTest

final class WireFormatPropertyTests: XCTestCase {
    func testSmartShiftSetStatusRequestBytes() async {
        let gen = Gen.tuple(
            Gen.int(in: 0 ... 2),
            Gen.int(in: -5 ... 300),
            Gen.int(in: -10 ... 300),
            Gen.bool(),
            Gen.bool()
        )
        await assertPropertyAsync(gen, in: self, maxRuns: 120) { cx, input in
            let mock = MockHIDTransport()
            let mode: SmartShiftFeature.WheelMode? = switch input.0 {
            case 1: .freeSpin
            case 2: .ratchet
            default: nil
            }
            let autoDisengage = input.3 ? input.1 : nil
            let torque = input.4 ? input.2 : nil
            _ = try await SmartShiftFeature.setStatus(
                transport: mock,
                deviceIndex: 0x02,
                featureIndex: 0x07,
                wheelMode: mode,
                autoDisengage: autoDisengage,
                torque: torque
            )
            guard let sent = mock.sentRequests.last else {
                try cx.fail("expected a request")
            }
            try cx.assert(sent.deviceIndex == 0x02)
            try cx.assert(sent.featureIndex == 0x07)
            try cx.assert(sent.functionId == 0x02)
            try cx.assert(sent.params.count == 3)
            try cx.assert(sent.params[0] == (mode?.rawValue ?? 0))
            try cx.assert(sent.params[1] == (autoDisengage.map { UInt8(clamping: $0) } ?? 0))
            try cx.assert(sent.params[2] == (torque.map { UInt8(clamping: $0) } ?? 0))
        }
    }

    func testBacklightV2RequestBytes() async {
        let gen = Gen.tuple(
            Gen.bool(),
            Gen.int(in: 0 ... 3),
            Gen.int(in: -20 ... 300),
            Gen.uint8(),
            Gen.uint16(),
            Gen.uint16(),
            Gen.uint16(),
            Gen.uint16()
        )
        await assertPropertyAsync(gen, in: self, maxRuns: 120) { cx, input in
            let mock = MockHIDTransport()
            let enabled = input.0
            let mode = BacklightFeature.BacklightMode(rawValue: input.1) ?? .off
            let level = input.2
            let options = input.3
            let dho = input.4
            let dhi = input.5
            let dpow = input.6
            let dnot = input.7
            try await BacklightFeature.setBacklightConfig(
                transport: mock,
                deviceIndex: 0x01,
                featureIndex: 0x08,
                featureId: BacklightFeature.featureIdV2,
                enabled: enabled,
                mode: mode,
                level: level,
                currentOptions: options,
                dho: dho,
                dhi: dhi,
                dpow: dpow,
                dnot: dnot
            )
            guard let sent = mock.sentRequests.last else {
                try cx.fail("expected a request")
            }
            let expectedOptions = (options & 0x07) | (UInt8(mode.rawValue) << 3)
            let expectedLevel = mode == .manual ? UInt8(clamping: level) : 0
            let expected: [UInt8] = [
                enabled ? 0x01 : 0x00,
                expectedOptions,
                0xFF,
                expectedLevel,
                UInt8(dho & 0xFF), UInt8((dho >> 8) & 0xFF),
                UInt8(dhi & 0xFF), UInt8((dhi >> 8) & 0xFF),
                UInt8(dpow & 0xFF), UInt8((dpow >> 8) & 0xFF),
                UInt8(dnot & 0xFF), UInt8((dnot >> 8) & 0xFF),
            ]
            try cx.assert(sent.params == expected)
        }
    }

    private final class FlakyTransport: HIDTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let failures: [HIDPPError]
        let response: HIDPPResponse

        init(failures: [HIDPPError], response: HIDPPResponse) {
            self.failures = failures
            self.response = response
        }

        var callCount: Int {
            lock.withLock { calls }
        }

        func send(
            deviceIndex: UInt8,
            featureIndex: UInt8,
            functionId: UInt8,
            softwareId: UInt8,
            params: [UInt8]
        ) async throws -> HIDPPResponse {
            let index: Int = lock.withLock {
                defer { calls += 1 }
                return calls
            }
            if index < failures.count {
                throw failures[index]
            }
            return response
        }

        func open() async throws {}
        func close() {}
    }

    func testSendWithRetryAttemptsAndErrors() async {
        let gen = Gen.tuple(
            Gen.int(in: 0 ... 5),
            Gen.int(in: 0 ... 3),
            Gen.int(in: 0 ... 4)
        )
        await assertPropertyAsync(gen, in: self, maxRuns: 80) { cx, input in
            let failureCount = input.0
            let kind = input.1
            let maxAttempts = max(1, input.2)
            let response = HIDPPResponse(
                reportId: .long,
                deviceIndex: 1,
                featureIndex: 0x10,
                functionId: 1,
                softwareId: 1,
                params: [1, 2, 3] + [UInt8](repeating: 0, count: 13)
            )
            let error: HIDPPError = switch kind {
            case 0: .timeout
            case 1: .hidppError(code: .busy, featureIndex: 0x10)
            case 2: .hidppError(code: .hardwareError, featureIndex: 0x10)
            default: .invalidResponse
            }
            let transport = FlakyTransport(
                failures: Array(repeating: error, count: failureCount),
                response: response
            )
            do {
                let result = try await transport.sendWithRetry(
                    deviceIndex: 1,
                    featureIndex: 0x10,
                    functionId: 1,
                    softwareId: 1,
                    maxAttempts: maxAttempts,
                    retryDelay: .zero
                )
                try cx.assert(result.params.prefix(3) == [1, 2, 3])
                if error.isTransient {
                    try cx.assert(transport.callCount == min(failureCount, maxAttempts) + 1)
                } else {
                    try cx.assert(transport.callCount == 1)
                }
            } catch {
                let captured = error as? HIDPPError
                if captured?.isTransient == true {
                    try cx.assert(failureCount >= maxAttempts)
                    try cx.assert(transport.callCount == maxAttempts)
                } else {
                    try cx.assert(failureCount >= 1)
                    try cx.assert(transport.callCount == 1)
                }
            }
        }
    }
}
