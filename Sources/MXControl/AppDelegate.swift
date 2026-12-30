import AppKit
import AppRuntime
import DeviceCore
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBar: MenuBarController?
    private var signalSources: [DispatchSourceSignal] = []
    private var isCleaningUp = false
    private var didCleanUp = false
    private var terminationSource = "app"
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.notice("[Lifecycle] launch")
        // No dock icon, no main menu. The status item is the whole UI.
        NSApp.setActivationPolicy(.accessory)
        installTerminationHandlers()
        installWakeObserver()

        syncGeneralSettings()
        DeviceCoreRuntime.shared.start()
        MicMuteUI.presenter = MicMuteOverlay.shared
        // Reflect a mic that was already muted before we launched.
        MicMuteUI.presenter?.reflect(muted: DeviceCoreRuntime.shared.isMicMuted)
        menuBar = MenuBarController(model: AppModel.shared)

        Task { @MainActor in
            await AppModel.shared.start()
        }
    }

    /// The scroll wheel is diverted to HID++ while Smooth Scroll is on, so a
    /// hard exit leaves macOS without wheel input. Cleanup has to await the
    /// HID++ write before the process goes away.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if didCleanUp {
            logger.info("[Lifecycle] terminate alreadyCleaned")
            return .terminateNow
        }
        if isCleaningUp {
            logger.info("[Lifecycle] terminate alreadyInProgress")
            return .terminateCancel
        }
        isCleaningUp = true
        let source = terminationSource
        logger.notice("[Lifecycle] terminate.begin source=\(source, privacy: .public)")

        // Cancel this termination pass and run cleanup on the normal run loop.
        // AppKit's .terminateLater nested loop does not service the main actor,
        // so a MainActor cleanup Task never ran and the app hung on quit.
        Task { @MainActor in
            let startedAt = ContinuousClock.now
            let finished = await withTaskGroup(of: Bool.self) { group -> Bool in
                group.addTask {
                    await DeviceCoreRuntime.shared.shutdown()
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(1500))
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            let duration = startedAt.duration(to: .now)
            let ms = duration.components.seconds * 1000
                + duration.components.attoseconds / 1_000_000_000_000_000
            logger.notice(
                "[Lifecycle] terminate.cleanup finished=\(finished, privacy: .public) durationMs=\(ms, privacy: .public)"
            )
            didCleanUp = true
            isCleaningUp = false
            NSApp.terminate(nil)
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        logger.notice("[Lifecycle] terminate.willTerminate")
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        // Last resort when the async path timed out.
        MicMuteOverlay.shared.hideImmediately()
    }

    /// Devices drop HID++ diverts and the hi-res wheel target across system
    /// sleep. Wake has to reload them even when the popover stays closed.
    private func installWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                logger.notice("[Lifecycle] wake")
                DeviceCoreRuntime.shared.retryScrollIfNeeded()
                AppModel.shared.handleWake()
            }
        }
    }

    /// `make stop` and `kill` send SIGTERM. Turn those into the normal AppKit
    /// termination path so the scroll cleanup still runs.
    private func installTerminationHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.terminationSource = "signal(\(sig))"
                logger.notice("[Lifecycle] signal received signal=\(sig, privacy: .public)")
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Launching the app again while it runs (Finder, Spotlight, `open -a`)
    /// lands here. That is the way back from a hidden menu bar icon.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        logger.notice("[Lifecycle] reopen")
        menuBar?.revealMenuBarIcon()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        logger.info("[Lifecycle] didBecomeActive")
        // Covers the case where the app is already active when it is reopened.
        menuBar?.revealMenuBarIcon()
        DeviceCoreRuntime.shared.retryScrollIfNeeded()
        // Returning from System Settings should update the checkmarks at once.
        Task { @MainActor in
            await AppModel.shared.refreshPermissions()
        }
    }

    private func syncGeneralSettings() {
        AppModel.shared.syncGeneralToggle(
            "general.launchAtLogin",
            to: SMAppService.mainApp.status == .enabled
        )
    }
}
