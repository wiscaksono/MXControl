import Foundation

/// Injectable lifecycle/generation gate for the CGEventTap. Tests drive start,
/// stop and stale-install races through this without creating a real tap.
final class ScrollTapLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var generation = 0

    var isRunning: Bool {
        lock.withLock { running }
    }

    var currentGeneration: Int {
        lock.withLock { generation }
    }

    func beginStart(permissionGranted: Bool) -> Int? {
        lock.withLock {
            guard permissionGranted, !running else { return nil }
            running = true
            generation &+= 1
            return generation
        }
    }

    /// Returns the new generation when a running tap was stopped, else nil.
    func beginStop() -> Int? {
        lock.withLock {
            guard running else { return nil }
            generation &+= 1
            running = false
            return generation
        }
    }

    /// A failed install only clears state if it belongs to the current start.
    func failStart(generation: Int) {
        lock.withLock {
            if self.generation == generation {
                running = false
            }
        }
    }

    func isCurrent(generation: Int) -> Bool {
        lock.withLock { running && self.generation == generation }
    }
}
