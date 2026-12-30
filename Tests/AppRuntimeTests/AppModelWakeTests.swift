@testable import AppCore
import AppRuntime
import Foundation
import Testing

@MainActor
struct AppModelWakeTests {
    private actor WakeService: DeviceService {
        nonisolated let snapshot: DeviceSnapshot
        private var forces: [Bool] = []

        init(snapshot: DeviceSnapshot) {
            self.snapshot = snapshot
        }

        func scan() async -> DeviceSnapshot {
            forces.append(false)
            return snapshot
        }

        func scan(force: Bool) async -> DeviceSnapshot {
            forces.append(force)
            return snapshot
        }

        func recordedForces() -> [Bool] {
            forces
        }
    }

    private struct DeniedPermissions: PermissionsService {
        nonisolated func status() async -> PermissionState {
            PermissionState(
                inputMonitoring: .denied,
                accessibility: .denied,
                bluetooth: .denied
            )
        }

        func request(_ kind: PermissionKind) async {}
    }

    @Test func wakeReprobesWithForce() async throws {
        let snapshot = DeviceSnapshot(devices: DummyData.devices, details: DummyData.details)
        let service = WakeService(snapshot: snapshot)
        let model = AppModel(
            state: DummyData.initialState(),
            service: service,
            onboarding: InMemoryOnboardingStore(finished: true),
            scanDelay: .zero
        )

        model.handleWake()
        try await Task.sleep(for: .milliseconds(200))

        #expect(await service.recordedForces() == [true])
        #expect(model.state.devices.count == 3)
    }

    @Test func wakeRespectsPermissionGate() async throws {
        let snapshot = DeviceSnapshot(devices: DummyData.devices, details: DummyData.details)
        let service = WakeService(snapshot: snapshot)
        let model = AppModel(
            state: DummyData.initialState(),
            service: service,
            permissions: DeniedPermissions(),
            onboarding: InMemoryOnboardingStore(finished: true),
            scanDelay: .zero
        )

        model.handleWake()
        try await Task.sleep(for: .milliseconds(200))

        #expect(await service.recordedForces().isEmpty)
        #expect(model.state.showsOnboarding)
    }
}
