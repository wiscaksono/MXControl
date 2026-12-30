import Testing
@testable import HIDPP

@Suite("USBTransport softwareId allocation")
struct SoftwareIdAllocationTests {
    @Test func skipsIdsAlreadyInFlight() {
        var cursor: UInt8 = 1
        #expect(USBTransport.nextAvailableSoftwareId(used: [], cursor: &cursor) == 1)
        #expect(cursor == 2)
        #expect(USBTransport.nextAvailableSoftwareId(used: [2, 3], cursor: &cursor) == 4)
        #expect(cursor == 5)
    }

    @Test func wrapsAfterFifteen() {
        var cursor: UInt8 = 15
        #expect(USBTransport.nextAvailableSoftwareId(used: [], cursor: &cursor) == 15)
        #expect(cursor == 1)
        #expect(USBTransport.nextAvailableSoftwareId(used: [1], cursor: &cursor) == 2)
    }

    @Test func repairsOutOfRangeCursor() {
        var cursor: UInt8 = 0
        #expect(USBTransport.nextAvailableSoftwareId(used: [], cursor: &cursor) == 1)
        #expect(cursor == 2)
    }

    @Test func returnsNilWhenAllIdsInFlight() {
        var cursor: UInt8 = 1
        let all = Set<UInt8>(1...15)
        #expect(USBTransport.nextAvailableSoftwareId(used: all, cursor: &cursor) == nil)
    }
}
