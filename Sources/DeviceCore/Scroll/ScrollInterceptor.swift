import HIDPP
import CoreGraphics
import AppKit
import Foundation
import os

extension Notification.Name {
    /// Scroll fell back from HID++ hi-res input to native HID input. The
    /// device layer reloads the owning device so sleep-reset state returns.
    static let scrollDeviceNeedsRearm = Notification.Name("com.mxcontrol.scrollDeviceNeedsRearm")
}

/// Intercepts macOS scroll wheel events via CGEventTap and applies smooth scrolling.
///
/// Architecture:
/// 1. CGEventTap captures all scroll wheel events at the session level
/// 2. Trackpad events are passed through untouched (detected via phase fields)
/// 3. Mouse scroll events are suppressed and forwarded to ScrollSmoother
/// 4. ScrollSmoother interpolates and dispatches smooth pixel-based events
///
/// Requires Accessibility permission (same as gesture engine).
final class ScrollInterceptor: @unchecked Sendable {

    // MARK: - Singleton

    static let shared = ScrollInterceptor()

    // MARK: - State

    /// Lock protecting pipeline ownership/state, written from @MainActor and
    /// read from the CGEventTap / transport background threads.
    private let pipelineLock = OSAllocatedUnfairLock(initialState: ScrollPipelineState())
    private let ringLock = NSLock()

    /// Guards the tap lifecycle (_isRunning, machPort, source, thread,
    /// runloop, generation). NSLock — not OSAllocatedUnfairLock — because
    /// withLock's @Sendable closure cannot capture non-Sendable CF types.
    private let lock = NSLock()

    private let tapLifecycle = ScrollTapLifecycle()
    var isRunning: Bool {
        tapLifecycle.isRunning
    }

    /// Test seam: permission probe and tap install hook.
    var permissionCheck: @Sendable () -> Bool = { AXIsProcessTrusted() }
    var tapInstallOverride: (@Sendable (Int) -> Bool)?

    fileprivate var machPort: CFMachPort? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _machPort
        }
        set {
            lock.lock()
            _machPort = newValue
            lock.unlock()
        }
    }
    private var _machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?

    /// The smoother that processes intercepted scroll deltas.
    let smoother = ScrollSmoother()

    /// Whether smooth scrolling is enabled. When false, events pass through unmodified.
    /// Setting true while a previous start failed (e.g. permission denied)
    /// retries the start, so granting Accessibility later recovers automatically.
    var isEnabled: Bool {
        get { pipelineLock.withLock { $0.isEnabled } }
        set {
            let ownerPresent = pipelineLock.withLock { state -> Bool in
                state.isEnabled = newValue
                return state.owner != nil
            }
            let action = ScrollTapPolicy.decision(
                enabled: newValue,
                running: isRunning,
                hasOwner: ownerPresent,
                permissionGranted: permissionCheck()
            )
            switch action {
            case .start:
                start()
            case .stop:
                stop()
            case .none:
                break
            }
        }
    }

    /// Retry a pending start (e.g. after the user grants Accessibility).
    /// No-op unless enabled but not running.
    func retryIfNeeded() {
        let action = ScrollTapPolicy.retryDecision(
            enabled: isEnabled,
            running: isRunning,
            hasOwner: pipelineLock.withLock { $0.owner != nil },
            permissionGranted: permissionCheck()
        )
        if action == .start {
            MXLog.scroll.info("[Scroll] tap.retry")
            start()
        }
    }

    /// Make one device the owner of the shared scroll pipeline. Late callbacks
    /// from a removed device are ignored once another device claims ownership.
    func claim(owner: UUID) {
        let previous = pipelineLock.withLock { $0.claim(owner: owner) }
        if previous != owner {
            MXLog.scroll.info(
                "[Scroll] owner.claim owner=\(Self.short(owner), privacy: .public) previous=\(Self.short(previous), privacy: .public)"
            )
        }
    }

    static func short(_ id: UUID?) -> String {
        id.map { String($0.uuidString.prefix(8)) } ?? "none"
    }

    func isOwned(by owner: UUID) -> Bool {
        pipelineLock.withLock { $0.isOwned(by: owner) }
    }

    var ownerID: UUID? {
        pipelineLock.withLock { $0.owner }
    }

    /// Push all scalar scroll preferences if `owner` still owns the pipeline.
    func configure(
        owner: UUID,
        enabled: Bool,
        natural: Bool,
        speed: Double,
        momentum: Double,
        thumbSpeed: Double,
        wheelMode: ScrollWheelMode
    ) {
        guard isOwned(by: owner) else { return }
        isEnabled = enabled
        naturalScroll = natural
        speedMultiplier = speed
        momentumDecay = momentum
        thumbSpeedMultiplier = thumbSpeed
        self.wheelMode = wheelMode
        MXLog.scroll.info(
            "[Scroll] configure owner=\(Self.short(owner), privacy: .public) enabled=\(enabled, privacy: .public) natural=\(natural, privacy: .public) speed=\(speed, privacy: .public) momentum=\(momentum, privacy: .public) thumbSpeed=\(thumbSpeed, privacy: .public) mode=\(String(describing: wheelMode), privacy: .public)"
        )
    }

    func setWheelMode(_ mode: ScrollWheelMode, owner: UUID) {
        guard isOwned(by: owner) else { return }
        let previous = wheelMode
        wheelMode = mode
        if previous != mode {
            MXLog.scroll.info(
                "[Scroll] wheelMode owner=\(Self.short(owner), privacy: .public) mode=\(String(describing: mode), privacy: .public)"
            )
        }
    }

    func setHiResPixelsPerTick(_ value: Double, owner: UUID) {
        let applied = pipelineLock.withLock { state -> Bool in
            guard state.isOwned(by: owner) else { return false }
            state.hiResPixelsPerTick = value
            return true
        }
        guard applied else { return }
        MXLog.scroll.info(
            "[Scroll] hires.ppt owner=\(Self.short(owner), privacy: .public) value=\(value, privacy: .public)"
        )
    }

    func setEnabled(_ enabled: Bool, owner: UUID) {
        guard isOwned(by: owner) else { return }
        isEnabled = enabled
    }

    func setHiResActive(_ active: Bool, owner: UUID) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let changed = pipelineLock.withLock {
            $0.setHiResActive(active, owner: owner, now: now)
        }
        if changed {
            MXLog.scroll.info(
                "[Scroll] hires.active owner=\(Self.short(owner), privacy: .public) active=\(active, privacy: .public)"
            )
        }
    }

    func detachHiRes(owner: UUID) {
        let changed = pipelineLock.withLock { $0.detachHiRes(owner: owner) }
        if changed {
            MXLog.scroll.info("[Scroll] hires.detach owner=\(Self.short(owner), privacy: .public) reason=owner")
        }
    }

    /// Release the pipeline. With `owner`, only releases when that device is
    /// still the active owner; without it, clears everything (rescan/shutdown).
    /// Hand ownership to a replacement LogiDevice instance without dropping
    /// the active hi-res state (used when a rescan replaces a device in place).
    func transferOwnership(from old: UUID, to new: UUID) {
        let transferred = pipelineLock.withLock { $0.transferOwnership(from: old, to: new) }
        if transferred {
            MXLog.scroll.info(
                "[Scroll] owner.transfer from=\(Self.short(old), privacy: .public) to=\(Self.short(new), privacy: .public) hiresActive=\(self.hiResActive, privacy: .public)"
            )
        }
    }

    func releaseAll(owner: UUID? = nil) {
        let released = pipelineLock.withLock { $0.releaseAll(owner: owner) }
        guard released else { return }
        MXLog.scroll.info(
            "[Scroll] owner.release owner=\(Self.short(owner), privacy: .public) running=\(self.isRunning, privacy: .public)"
        )
        if isRunning { stop() }
    }

    /// Scroll speed multiplier (0.5 = half speed, 3.0 = triple).
    var speedMultiplier: Double {
        get { smoother.speedMultiplier }
        set { smoother.speedMultiplier = newValue }
    }

    /// Momentum decay factor (0.80 = short coast, 0.98 = long trackpad-like glide).
    var momentumDecay: Double {
        get { smoother.momentumDecay }
        set { smoother.momentumDecay = newValue }
    }

    /// Thumb wheel (side scroll) speed multiplier. Applied to horizontal deltas only.
    /// Default 1.0, range 0.5–5.0.
    var thumbSpeedMultiplier: Double {
        get { smoother.thumbSpeedMultiplier }
        set { smoother.thumbSpeedMultiplier = newValue }
    }

    /// Scroll wheel mode — ratchet (snappy) vs free-spin (glidy).
    var wheelMode: ScrollWheelMode {
        get { smoother.wheelMode }
        set { smoother.wheelMode = newValue }
    }

    var hiResActive: Bool {
        get { pipelineLock.withLock { $0.hiResActive } }
        set {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            pipelineLock.withLock {
                $0.hiResActive = newValue
                if newValue {
                    $0.lastHiResEventAt = now
                }
            }
        }
    }

    /// Drop HID++ hi-res ownership. Called when the driving device leaves or
    /// before a newly connected device is armed, so the tap falls back to
    /// native scroll instead of suppressing wheel events with no HID++ source.
    func detachHiRes() {
        let wasActive = pipelineLock.withLock { $0.detachHiRes() }
        if wasActive {
            MXLog.scroll.info(
                "[Scroll] hires.detach owner=\(Self.short(self.ownerID), privacy: .public) reason=explicit"
            )
        }
    }

    /// Whether a HID++ wheel notification arrived inside the freshness window.
    static func isRecentHiResEvent(lastEventAt: UInt64, now: UInt64) -> Bool {
        ScrollPipelineState.isRecentHiResEvent(lastEventAt: lastEventAt, now: now)
    }

    /// True while HID++ wheel data is recent enough to trust that the device
    /// is still in HID++ target mode. If the device fell back to native HID
    /// (sleep, reset, reconnect), the tap must stop suppressing its events.
    func hasRecentHiResActivity(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Bool {
        pipelineLock.withLock { $0.hasRecentHiResActivity(now: now) }
    }

    /// Decide what to do with a native CGEvent scroll while hi-res may be active.
    func nativeScrollDecision(
        lineY: Double,
        now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    ) -> ScrollPipelineState.NativeScrollDecision {
        pipelineLock.withLock { $0.nativeScrollDecision(lineY: lineY, now: now) }
    }

    /// Hi-res pixels per tick, set by MouseDevice after loading device capabilities.
    /// Default: 15.0 / 15 = 1.0 (MX Master 3S multiplier = 15).
    var hiResPixelsPerTick: Double {
        get { pipelineLock.withLock { $0.hiResPixelsPerTick } }
        set { pipelineLock.withLock { $0.hiResPixelsPerTick = newValue } }
    }

    static func isSyntheticEvent(userData: Int64) -> Bool {
        ScrollPipelineState.isSyntheticEvent(userData: userData)
    }

    // MARK: - Hi-Res Scroll Acceleration

    /// Fixed-size ring buffer for tracking scroll event timestamps (acceleration calculation).
    /// Avoids per-event heap allocation from Array append/removeAll.
    private let ringCapacity = 64
    private var timestampRing = [UInt64](repeating: 0, count: 64)
    private var ringHead: Int = 0
    private var ringCount: Int = 0
    /// Acceleration window in nanoseconds (100ms). Events older than this are pruned.
    private let accelerationWindow: UInt64 = 100_000_000

    /// Direction for the HID++ smooth path. Set from the active device's
    /// Natural Scrolling toggle. The device's invert bit already flips the
    /// reported deltas, so applying the macOS preference here too inverted
    /// the wheel a second time.
    var naturalScroll: Bool {
        get { pipelineLock.withLock { $0.naturalScroll } }
        set { pipelineLock.withLock { $0.naturalScroll = newValue } }
    }

    /// Fast-path handler for hi-res scroll data. Called directly from the transport
    /// thread (IOKit input report callback) to avoid @MainActor scheduling latency.
    ///
    /// Applies scroll acceleration to compensate for missing macOS acceleration
    /// (which is bypassed in HID++ target mode). The acceleration curve uses
    /// input event rate as a proxy for scroll speed:
    ///   - Slow scroll (few events/100ms) → ~1x (no boost)
    ///   - Fast scroll (many events/100ms) → up to ~4x amplification
    func handleHiResScroll(deltaV: Int16, deltaX: Int16 = 0, hiRes: Bool, owner: UUID? = nil) {
        // True nanoseconds on every architecture. mach_absolute_time() is a
        // 24 MHz tick on Apple Silicon, which stretched this window to 4.2s.
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        // One lock transaction: verify owner and update freshness/ring.
        guard let tuning = pipelineLock.withLock({
            $0.recordHiResEvent(owner: owner, now: now)
        }) else { return }
        let eventRate: Double = ringLock.withLock {
            let writeIdx = (ringHead + ringCount) % ringCapacity
            timestampRing[writeIdx] = now
            if ringCount < ringCapacity {
                ringCount += 1
            } else {
                ringHead = (ringHead + 1) % ringCapacity
            }
            while ringCount > 0, (now &- timestampRing[ringHead]) > accelerationWindow {
                ringHead = (ringHead + 1) % ringCapacity
                ringCount -= 1
            }
            return Double(ringCount)
        }
        let snapshot = (eventRate: eventRate, ppt: tuning.ppt, natural: tuning.natural)

        // Acceleration curve: maps event rate to multiplier.
        // ~1-2 events/100ms (slow) → 1.2x, ~30+ events (fast) → 4.0x cap
        let acceleration = 1.0 + min(snapshot.eventRate / 10.0, 3.0)

        // hiRes=false → delta is in logical lines (ratchet mode, 1 per notch).
        //               Use line-based pixel conversion, don't divide by multiplier.
        // hiRes=true  → delta is in hi-res ticks (free-spin, many per notch).
        //               Use tick-based conversion (already divided by multiplier).
        let basePx = hiRes ? snapshot.ppt : 30.0
        let sign = snapshot.natural ? -1.0 : 1.0

        let scrollY = Double(deltaV) * basePx * acceleration * sign
        let scrollX = Double(deltaX) * basePx * acceleration * sign
        smoother.accumulate(deltaY: scrollY, deltaX: scrollX)
    }

    // MARK: - Marker to Identify Synthetic Events

    /// Magic value set on eventSourceUserData to prevent re-entry.
    /// "MXSMOOTH" in ASCII hex.
    static let syntheticMarker: Int64 = 0x4D58534D4F4F5448

    // MARK: - Init

    private init() {}

    // MARK: - Start / Stop

    func start() {
        guard !isRunning else { return }

        // Check accessibility permission. Onboarding owns the prompt; a device
        // load must never raise the system dialog on its own.
        guard permissionCheck() else {
            MXLog.scroll.warning("[ScrollInterceptor] Cannot start: Accessibility permission not granted")
            return
        }
        guard let generation = tapLifecycle.beginStart(permissionGranted: true) else { return }

        smoother.start()

        if let override = tapInstallOverride {
            if !override(generation) {
                tapLifecycle.failStart(generation: generation)
            }
            MXLog.scroll.info("[ScrollInterceptor] Started")
            return
        }

        // Create the event tap on a dedicated background thread
        let thread = Thread { [weak self] in
            guard let self else { return }
            // Only run the runloop if this generation's tap installed.
            if self.setupEventTap(generation: generation) {
                CFRunLoopRun()
            }
        }
        thread.name = "MXControl.ScrollInterceptor"
        thread.qualityOfService = .userInteractive
        thread.start()
        lock.lock()
        self.tapThread = thread
        lock.unlock()

        MXLog.scroll.info("[ScrollInterceptor] Started")
    }

    func stop() {
        guard tapLifecycle.beginStop() != nil else { return }
        lock.lock()
        let port = _machPort
        let source = runLoopSource
        let runLoop = tapRunLoop
        lock.unlock()

        smoother.stop()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
        }
        if let source {
            CFRunLoopSourceInvalidate(source)
        }
        if let port {
            CFMachPortInvalidate(port)
        }
        if let rl = runLoop {
            CFRunLoopStop(rl)
        }

        lock.lock()
        _machPort = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        lock.unlock()
        MXLog.scroll.info("[ScrollInterceptor] Stopped")
    }

    // MARK: - Event Tap Setup

    /// Install the tap for the given start generation. Returns false when this
    /// generation is already stale (stop raced start) or creation failed, in
    /// which case the caller must NOT run the runloop.
    private func setupEventTap(generation: Int) -> Bool {
        let eventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)

        // Store self in a raw pointer for the C callback
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let port = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: scrollEventCallback,
            userInfo: refcon
        ) else {
            MXLog.scroll.error("[ScrollInterceptor] Failed to create CGEventTap — check Accessibility permission")
            tapLifecycle.failStart(generation: generation)
            return false
        }

        guard tapLifecycle.isCurrent(generation: generation) else {
            // Stale: stop() already ran. Tear down immediately so nothing leaks.
            CFMachPortInvalidate(port)
            return false
        }
        lock.lock()
        _machPort = port
        lock.unlock()

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        guard tapLifecycle.isCurrent(generation: generation) else {
            CFMachPortInvalidate(port)
            return false
        }
        lock.lock()
        runLoopSource = source
        lock.unlock()

        lock.lock()
        tapRunLoop = CFRunLoopGetCurrent()
        lock.unlock()
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        CGEvent.tapEnable(tap: port, enable: true)

        debugLog("[ScrollInterceptor] Event tap installed")
        return true
    }
}

// MARK: - CGEventTap Callback (C function)

/// The callback must be a plain C function — no captures allowed.
/// We recover `self` from the userInfo pointer.
private func scrollEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {

    // Handle tap disabled by timeout — re-enable it
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let userInfo {
            let interceptor = Unmanaged<ScrollInterceptor>.fromOpaque(userInfo).takeUnretainedValue()
            if let port = interceptor.machPort {
                CGEvent.tapEnable(tap: port, enable: true)
                MXLog.scroll.warning("[Scroll] tap.reEnabled reason=timeout")
            }
        }
        return Unmanaged.passUnretained(event)
    }

    // Only process scroll wheel events
    guard type == .scrollWheel else {
        return Unmanaged.passUnretained(event)
    }

    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let interceptor = Unmanaged<ScrollInterceptor>.fromOpaque(userInfo).takeUnretainedValue()

    // Skip if smooth scrolling is disabled
    guard interceptor.isEnabled else {
        return Unmanaged.passUnretained(event)
    }

    // Skip our own synthetic events (prevent re-entry)
    let userData = event.getIntegerValueField(.eventSourceUserData)
    if ScrollInterceptor.isSyntheticEvent(userData: userData) {
        return Unmanaged.passUnretained(event)
    }

    // Skip trackpad events — they already have native smooth scrolling
    if ScrollInterceptor.isTrackpadEvent(event) {
        return Unmanaged.passUnretained(event)
    }

    // HID++ hi-res mode: vertical scroll data comes from device notifications, not CGEvent.
    // Suppress vertical scroll events, but pass through horizontal-only events (thumb wheel)
    // since the thumb wheel (0x2150) does not support HID++ target mode.
    let nativeLineY = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
    let decision = interceptor.nativeScrollDecision(lineY: nativeLineY)
    switch decision {
    case .suppress:
        return nil
    case let .fallback(owner):
        // No recent HID++ wheel data: the device is back on the native
        // HID path (sleep, reset, or reconnect cleared target mode).
        // Release suppression and let the fallback smoother handle it.
        MXLog.scroll.warning(
            "[Scroll] hires.fallback reason=noRecentHiRes owner=\(ScrollInterceptor.short(owner), privacy: .public)"
        )
        ScrollInterceptor.notifyNeedsRearm(owner: owner)
    case .passThrough:
        break
    }

    // Fallback: use integer line deltas when hi-res mode is not active.
    // Scale to pixels (1 line ≈ 10px matches macOS default scroll distance).
    let lineY = nativeLineY
    let lineX = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))

    let scrollY = lineY * 10.0
    let scrollX = lineX * 10.0

    // Nothing to smooth
    if scrollY == 0 && scrollX == 0 {
        return Unmanaged.passUnretained(event)
    }

    // Feed the delta into the smoother
    interceptor.smoother.accumulate(
        deltaY: scrollY,
        deltaX: scrollX
    )

    // Suppress the original event — the smoother will generate smooth replacements
    return nil
}

// MARK: - Trackpad Detection

extension ScrollInterceptor {
    /// A native wheel event arrived while HID++ hi-res was active: the device
    /// probably woke from sleep with its target/divert state cleared. Ask the
    /// device layer to reload its capabilities.
    static func notifyNeedsRearm(owner: UUID?) {
        guard let owner else { return }
        NotificationCenter.default.post(
            name: .scrollDeviceNeedsRearm,
            object: nil,
            userInfo: ["owner": owner]
        )
    }

    /// Detect whether a scroll event came from a trackpad (or another
    /// precise-scrolling device) so it always passes through untouched.
    ///
    /// Phase, momentum and continuous are integer fields; read them as
    /// integers. `hasPreciseScrollingDeltas` is the final safety net for
    /// devices that omit the phase fields.
    static func isTrackpadEvent(_ event: CGEvent) -> Bool {
        let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        if scrollPhase != 0 || momentumPhase != 0 {
            return true
        }
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
            return true
        }
        if let nsEvent = NSEvent(cgEvent: event), nsEvent.hasPreciseScrollingDeltas {
            return true
        }
        return false
    }
}
