import AppKit
import CoreGraphics
import Testing
@testable import DeviceCore

@Suite("ScrollInterceptor Trackpad Bypass")
struct ScrollInterceptorTests {
    private func scrollEvent(units: CGScrollEventUnit) -> CGEvent {
        CGEvent(
            scrollWheelEvent2Source: nil,
            units: units,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        )!
    }

    @Test func continuousPixelScrollIsTrackpad() {
        let event = scrollEvent(units: .pixel)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        #expect(ScrollInterceptor.isTrackpadEvent(event))
    }

    @Test func phasedScrollIsTrackpad() {
        let event = scrollEvent(units: .line)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
        #expect(ScrollInterceptor.isTrackpadEvent(event))
    }

    @Test func momentumScrollIsTrackpad() {
        let event = scrollEvent(units: .line)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 1)
        #expect(ScrollInterceptor.isTrackpadEvent(event))
    }

    @Test func lineBasedWheelIsNotTrackpad() {
        let event = scrollEvent(units: .line)
        #expect(!ScrollInterceptor.isTrackpadEvent(event))
    }

    @Test func hiResFreshnessWindowExpires() {
        #expect(ScrollInterceptor.isRecentHiResEvent(lastEventAt: 100, now: 100 + 1_000_000_000))
        #expect(!ScrollInterceptor.isRecentHiResEvent(lastEventAt: 100, now: 100 + 2_000_000_000))
    }
}
