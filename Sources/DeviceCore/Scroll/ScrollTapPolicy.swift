import Foundation

/// Pure decisions for starting/stopping the CGEventTap. Kept out of
/// ScrollInterceptor so permission/owner/lifecycle transitions are testable.
struct ScrollTapPolicy: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        case none
        case start
        case stop
    }

    static func decision(
        enabled: Bool,
        running: Bool,
        hasOwner: Bool,
        permissionGranted: Bool
    ) -> Decision {
        if !enabled {
            return running ? .stop : .none
        }
        guard !running, hasOwner, permissionGranted else { return .none }
        return .start
    }

    static func retryDecision(
        enabled: Bool,
        running: Bool,
        hasOwner: Bool,
        permissionGranted: Bool
    ) -> Decision {
        guard enabled, !running, hasOwner, permissionGranted else { return .none }
        return .start
    }
}
