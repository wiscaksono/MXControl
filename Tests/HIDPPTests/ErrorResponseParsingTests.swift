import Testing
@testable import HIDPP

@Suite("HIDPP error response parsing")
struct ErrorResponseParsingTests {
    @Test func parsesHidpp20ErrorLayout() {
        var data = [UInt8](repeating: 0, count: 20)
        data[0] = 0x11
        data[1] = 0x02
        data[2] = 0xFF
        data[3] = 0x7E // requested feature index
        data[4] = 0x0A // function 0, softwareId 0x0A
        data[5] = 0x06 // error code

        let response = HIDPPResponse.parse(data)
        #expect(response?.isError == true)
        #expect(response?.errorFeatureIndex == 0x7E)
        #expect(response?.errorCode == 0x06)
        #expect(response?.functionId == 0)
        #expect(response?.softwareId == 0x0A)
    }
}
