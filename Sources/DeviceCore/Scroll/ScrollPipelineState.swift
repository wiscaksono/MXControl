import Foundation

/// Pure scroll-pipeline ownership and hi-res fallback state. All decisions
/// that used to live behind ScrollInterceptor's lock are testable here.
struct ScrollPipelineState: Equatable, Sendable {
    static let hiResActivityWindow: UInt64 = 1_500_000_000
    static let syntheticMarker: Int64 = 0x4D58534D4F4F5448

    enum NativeScrollDecision: Equatable, Sendable {
        /// Not in hi-res mode, or horizontal-only (thumb wheel): feed the smoother.
        case passThrough
        /// Vertical event while fresh HID++ data is flowing: HID++ owns it.
        case suppress
        /// Vertical event arrived after HID++ went quiet: detach hi-res and rearm.
        case fallback(owner: UUID?)
    }

    var isEnabled = false
    var owner: UUID?
    var hiResActive = false
    var lastHiResEventAt: UInt64 = 0
    var naturalScroll = true
    var hiResPixelsPerTick: Double = 1.0

    static func isRecentHiResEvent(lastEventAt: UInt64, now: UInt64) -> Bool {
        now &- lastEventAt < hiResActivityWindow
    }

    func hasRecentHiResActivity(now: UInt64) -> Bool {
        owner != nil && hiResActive && Self.isRecentHiResEvent(lastEventAt: lastHiResEventAt, now: now)
    }

    func isOwned(by owner: UUID) -> Bool {
        self.owner == owner
    }

    /// Returns the previous owner. Changing owners drops hi-res ownership.
    @discardableResult
    mutating func claim(owner: UUID) -> UUID? {
        let previous = self.owner
        if previous != owner {
            hiResActive = false
        }
        self.owner = owner
        return previous
    }

    mutating func setHiResActive(_ active: Bool, owner: UUID, now: UInt64) -> Bool {
        guard self.owner == owner else { return false }
        let changed = hiResActive != active
        hiResActive = active
        if active {
            lastHiResEventAt = now
        }
        return changed
    }

    mutating func detachHiRes(owner: UUID) -> Bool {
        guard self.owner == owner else { return false }
        let changed = hiResActive
        hiResActive = false
        return changed
    }

    @discardableResult
    mutating func detachHiRes() -> Bool {
        let wasActive = hiResActive
        hiResActive = false
        return wasActive
    }

    mutating func transferOwnership(from old: UUID, to new: UUID) -> Bool {
        guard owner == old else { return false }
        owner = new
        return true
    }

    mutating func releaseAll(owner: UUID?) -> Bool {
        if let owner, self.owner != owner { return false }
        self.owner = nil
        isEnabled = false
        hiResActive = false
        return true
    }

    /// Record a HID++ wheel notification. Nil means owner missing/mismatched.
    mutating func recordHiResEvent(owner: UUID?, now: UInt64) -> (ppt: Double, natural: Bool)? {
        guard let active = self.owner else { return nil }
        if let owner, owner != active { return nil }
        lastHiResEventAt = now
        if isEnabled, !hiResActive {
            hiResActive = true
        }
        return (hiResPixelsPerTick, naturalScroll)
    }

    mutating func nativeScrollDecision(lineY: Double, now: UInt64) -> NativeScrollDecision {
        guard hiResActive else { return .passThrough }
        guard lineY != 0 else { return .passThrough }
        if hasRecentHiResActivity(now: now) {
            return .suppress
        }
        hiResActive = false
        return .fallback(owner: owner)
    }

    static func isSyntheticEvent(userData: Int64) -> Bool {
        userData == syntheticMarker
    }
}
