@testable import DeviceCore
import ApplicationServices
import Foundation
import Testing

@Suite("ScrollInterceptor tap lifecycle", .scrollSerialized)
@MainActor
struct ScrollInterceptorTapLifecycleTests {
    private func reset(_ interceptor: ScrollInterceptor) {
        interceptor.permissionCheck = { AXIsProcessTrusted() }
        interceptor.tapInstallOverride = nil
        interceptor.releaseAll()
    }

    @Test func injectableStartStopAndPermissionRetry() {
        let interceptor = ScrollInterceptor.shared
        defer { reset(interceptor) }
        interceptor.releaseAll()

        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var _permissions = false
            private var _installs = 0
            var permissions: Bool {
                get { lock.withLock { _permissions } }
                set { lock.withLock { _permissions = newValue } }
            }

            var installs: Int {
                lock.withLock { _installs }
            }

            func recordInstall() {
                lock.withLock { _installs += 1 }
            }
        }
        let state = State()
        interceptor.permissionCheck = { state.permissions }
        interceptor.tapInstallOverride = { _ in
            state.recordInstall()
            return true
        }
        let owner = UUID()
        interceptor.claim(owner: owner)
        interceptor.isEnabled = true
        #expect(!interceptor.isRunning)
        #expect(state.installs == 0)

        state.permissions = true
        interceptor.retryIfNeeded()
        #expect(interceptor.isRunning)
        #expect(state.installs == 1)

        // Enabling again while running must not install a second tap.
        interceptor.isEnabled = true
        #expect(state.installs == 1)

        interceptor.isEnabled = false
        #expect(!interceptor.isRunning)

        // Permission revoked: start must fail closed.
        state.permissions = false
        interceptor.isEnabled = true
        #expect(!interceptor.isRunning)
        #expect(state.installs == 1)
    }

    @Test func failedInstallLeavesTapStopped() {
        let interceptor = ScrollInterceptor.shared
        defer { reset(interceptor) }
        interceptor.releaseAll()
        interceptor.permissionCheck = { true }
        interceptor.tapInstallOverride = { _ in false }
        interceptor.claim(owner: UUID())
        interceptor.isEnabled = true
        #expect(!interceptor.isRunning)
    }

    @Test func staleGenerationCannotClobberNewStart() {
        let lifecycle = ScrollTapLifecycle()
        let first = lifecycle.beginStart(permissionGranted: true)
        #expect(first != nil)
        #expect(lifecycle.isRunning)
        // Duplicate start is rejected while running.
        #expect(lifecycle.beginStart(permissionGranted: true) == nil)

        let stoppedGeneration = lifecycle.beginStop()
        #expect(stoppedGeneration != nil)
        #expect(!lifecycle.isRunning)
        let second = lifecycle.beginStart(permissionGranted: true)
        #expect(second != nil)

        // Late failure from the previous start must not stop the new one.
        lifecycle.failStart(generation: first!)
        #expect(lifecycle.isRunning)
        #expect(lifecycle.isCurrent(generation: second!))
        #expect(!lifecycle.isCurrent(generation: first!))
    }
}
