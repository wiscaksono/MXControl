import HIDPP
import CoreGraphics
import os

/// Scroll wheel mode hint — affects smoothing and momentum parameters.
/// Ratchet mode uses snappier settings; free-spin mode uses glidier, longer-coast settings.
enum ScrollWheelMode: Sendable {
    case ratchet
    case freeSpin
}

/// Smooth scroll engine using a high-frequency timer for interpolation.
///
/// Receives raw scroll deltas from ScrollInterceptor and produces smooth,
/// pixel-based scroll events using exponential decay at ~120Hz.
///
/// Thread safety: accumulate() is called from the CGEventTap thread,
/// the timer fires on a dedicated serial queue. Shared state is protected
/// by os_unfair_lock.
///
/// Design notes (v2 — simplified from CVDisplayLink + phase state machine):
///   - DispatchSourceTimer replaces CVDisplayLink (no deprecation warnings)
///   - Phase simulation removed — apps handle non-phase pixel scroll fine
///   - Events posted directly from timer thread (no postQueue indirection)
///   - Relative delta model: buffer resets to 0 after animation completes
final class ScrollSmoother: @unchecked Sendable {

    // MARK: - Configuration (lock-protected)

    /// Smoothing state lives in a pure struct so frame math is testable.
    private var core = ScrollSmootherCore()

    var speedMultiplier: Double {
        get { withLock { core.speedMultiplier } }
        set { withLock { core.speedMultiplier = newValue } }
    }

    var momentumDecay: Double {
        get { withLock { core.momentumDecay } }
        set { withLock { core.momentumDecay = newValue } }
    }

    var thumbSpeedMultiplier: Double {
        get { withLock { core.thumbSpeedMultiplier } }
        set { withLock { core.thumbSpeedMultiplier = newValue } }
    }

    var wheelMode: ScrollWheelMode {
        get { withLock { core.wheelMode } }
        set { withLock { core.wheelMode = newValue } }
    }

    private let lock = OSAllocatedUnfairLock()

    // MARK: - Timer

    private var timer: DispatchSourceTimer?

    /// Whether the high-frequency timer is currently running.
    /// The timer starts on-demand when scroll input arrives and stops
    /// automatically when the animation completes — zero wakeups while idle.
    private var timerRunning: Bool = false

    /// Dedicated serial queue for the scroll timer (userInteractive for low latency).
    private let timerQueue = DispatchQueue(
        label: "com.mxcontrol.scroll.timer",
        qos: .userInteractive
    )

    /// Current timer interval in nanoseconds, derived from display refresh rate.
    private var timerIntervalNs: UInt64 = 8_333_333  // default ~120Hz

    /// Fallback interval when display refresh rate can't be determined.
    private static let fallbackIntervalNs: UInt64 = 8_333_333  // 120Hz

    /// Cached CGEventSource — reused across all frames to avoid creating kernel-side
    /// resources (Mach ports, private event state tables) at 120Hz. Creating a new
    /// CGEventSource per frame caused gradual memory growth as kernel cleanup lagged
    /// behind allocation rate.
    private var eventSource: CGEventSource?

    // MARK: - Lock Helper

    @inline(__always)
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Lifecycle

    deinit {
        // Unregister the display reconfiguration callback: it holds a raw
        // Unmanaged pointer to self. A deinit cannot race a frame because the
        // timer handler only upgrades a weak reference, so the last strong
        // reference is gone exactly when no frame can be running.
        CGDisplayRemoveReconfigurationCallback(
            Self.displayReconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        timer?.cancel()
        eventSource = nil
    }

    // MARK: - Display Refresh Rate

    /// Query the main display's refresh rate and compute timer interval.
    private func updateTimerInterval() {
        let displayID = CGMainDisplayID()
        var refreshRate: Double = 0

        if let mode = CGDisplayCopyDisplayMode(displayID) {
            refreshRate = mode.refreshRate
        }

        // refreshRate == 0 means "unknown" (e.g. some external displays)
        if refreshRate < 30 {
            refreshRate = 120  // safe fallback
        }

        let interval = UInt64(1_000_000_000.0 / refreshRate)
        // Scale inputStopFrames so the time window is always ~50ms
        // e.g. 60Hz → 3 frames, 120Hz → 6 frames, 240Hz → 12 frames
        let stopFrames = max(3, Int((refreshRate * 0.05).rounded()))

        withLock {
            timerIntervalNs = interval
            core.inputStopFrames = stopFrames
        }

        MXLog.scroll.info("[ScrollSmoother] Display refresh rate: \(Int(refreshRate))Hz, timer interval: \(interval / 1_000_000)ms, stopFrames: \(stopFrames)")
    }

    /// Callback registered for display reconfiguration events.
    /// Updates timer interval when display config changes (e.g. monitor switch,
    /// ProMotion rate change, external display connected).
    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard flags.contains(.setModeFlag) || flags.contains(.addFlag) else { return }
        guard let userInfo else { return }
        let smoother = Unmanaged<ScrollSmoother>.fromOpaque(userInfo).takeUnretainedValue()
        smoother.rescheduleTimer()
    }

    /// Re-query refresh rate and reschedule the timer with the new interval.
    /// Only reschedules if the timer is currently running (on-demand model).
    private func rescheduleTimer() {
        updateTimerInterval()
        lock.lock()
        guard timerRunning, let source = timer else {
            lock.unlock()
            return
        }
        // Schedule while holding the lock so a concurrent stop cannot cancel
        // the source between the check and the reschedule.
        source.schedule(
            deadline: .now(),
            repeating: .nanoseconds(Int(timerIntervalNs)),
            leeway: .nanoseconds(500_000)
        )
        lock.unlock()
        debugLog("[ScrollSmoother] Timer rescheduled for new refresh rate")
    }

    // MARK: - Start / Stop

    func start() {
        updateTimerInterval()

        // Register for display reconfiguration events (updates timer interval on monitor change).
        // The timer itself is NOT started here — it starts on-demand when scroll input arrives.
        CGDisplayRegisterReconfigurationCallback(
            Self.displayReconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        debugLog("[ScrollSmoother] Ready (on-demand timer, \(1_000_000_000 / timerIntervalNs)Hz)")
    }

    func stop() {
        MXLog.scroll.info("[Scroll] smoother.stop")
        // Unregister display reconfiguration callback
        CGDisplayRemoveReconfigurationCallback(
            Self.displayReconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        stopTimer()

        // Release the cached event source on the queue that owns it.
        timerQueue.sync { eventSource = nil }

        withLock {
            core.reset()
        }

        debugLog("[ScrollSmoother] Stopped")
    }

    // MARK: - On-Demand Timer Lifecycle

    /// Start the high-frequency timer. Called when scroll input arrives and no timer is running.
    private func startTimer() {
        lock.lock()
        guard !timerRunning else { lock.unlock(); return }
        timerRunning = true
        let interval = timerIntervalNs
        lock.unlock()
        DiagnosticCounters.incrementScrollTimerStart()

        let source = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        source.schedule(
            deadline: .now(),
            repeating: .nanoseconds(Int(interval)),
            leeway: .nanoseconds(500_000)  // 0.5ms leeway
        )
        source.setEventHandler { [weak self] in
            self?.processFrame()
        }
        source.resume()

        lock.lock()
        if timerRunning {
            timer = source
            lock.unlock()
        } else {
            // A frame already stopped it (or stop() ran) before we could
            // publish the source.
            lock.unlock()
            source.cancel()
        }

        debugLog("[ScrollSmoother] Timer started on-demand (\(1_000_000_000 / interval)Hz)")
    }

    /// Stop the high-frequency timer. Called when animation completes (no more scroll to process).
    private func stopTimer() {
        lock.lock()
        let source = takeTimerLocked()
        lock.unlock()
        guard let source else { return }
        source.cancel()

        debugLog("[ScrollSmoother] Timer stopped (idle)")
    }

    /// Clear the timer state and hand the source back for cancellation.
    /// Must be called with `lock` held so `accumulate()` cannot observe
    /// `timerRunning == true` after the timer has already been killed.
    private func takeTimerLocked() -> DispatchSourceTimer? {
        guard timerRunning else { return nil }
        timerRunning = false
        let source = timer
        timer = nil
        return source
    }

    // MARK: - Accumulate (called from CGEventTap thread)

    func accumulate(deltaY: Double, deltaX: Double) {
        lock.lock()
        core.accumulate(deltaY: deltaY, deltaX: deltaX)
        let needsTimer = !timerRunning
        lock.unlock()

        if needsTimer {
            startTimer()
        }
    }

    // MARK: - Process Frame (called from timer queue at ~120Hz)

    private func processFrame() {
        lock.lock()
        let step = core.stepFrame()
        if step.stopped {
            let source = takeTimerLocked()
            lock.unlock()
            source?.cancel()
            debugLog("[ScrollSmoother] Timer stopped (idle)")
            return
        }
        lock.unlock()

        if step.emitY == 0 && step.emitX == 0 { return }
        postScrollEvent(
            intY: Int32(step.emitY),
            intX: Int32(step.emitX),
            preciseY: step.preciseY,
            preciseX: step.preciseX
        )
    }

    // MARK: - Scroll Event Dispatch

    private func postScrollEvent(intY: Int32, intX: Int32, preciseY: Double, preciseX: Double) {
        // Lazily create and cache the event source to avoid allocating kernel resources
        // (Mach ports, private event state tables) on every frame at 120Hz.
        if eventSource == nil {
            eventSource = CGEventSource(stateID: .privateState)
            MXLog.scroll.info("[ScrollSmoother] CGEventSource created (cached, reused for all future frames)")
        }
        guard let source = eventSource else { return }

        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: intY,
            wheel2: intX,
            wheel3: 0
        ) else { return }

        // Apply current modifier flags so Cmd+Scroll = smooth zoom, etc.
        event.flags = CGEventSource.flagsState(.combinedSessionState)

        // Set sub-pixel precision for apps that support it (e.g. Safari, native AppKit).
        // Set both PointDelta and FixedPtDelta for maximum app compatibility —
        // some apps read PointDelta, others read FixedPtDelta.
        event.setDoubleValueField(CGEventField.scrollWheelEventPointDeltaAxis1, value: preciseY)
        event.setDoubleValueField(CGEventField.scrollWheelEventPointDeltaAxis2, value: preciseX)
        event.setDoubleValueField(CGEventField.scrollWheelEventFixedPtDeltaAxis1, value: preciseY)
        event.setDoubleValueField(CGEventField.scrollWheelEventFixedPtDeltaAxis2, value: preciseX)

        // Mark as continuous (pixel-based) so apps treat it like trackpad input
        event.setDoubleValueField(CGEventField.scrollWheelEventIsContinuous, value: 1.0)

        // Mark as synthetic to prevent re-entry in our event tap
        event.setIntegerValueField(CGEventField.eventSourceUserData, value: ScrollInterceptor.syntheticMarker)

        event.post(tap: CGEventTapLocation.cgSessionEventTap)
    }
}
