# Changelog

All notable changes to MXControl. Format follows Keep a Changelog.

## [0.5.1] - 2026-12-30

### Fixed

- Bluetooth-only Logitech devices no longer appear twice when CoreBluetooth
  reports a longer GAP or GATT name than HID++ (for example, "MX Vertical"
  and "MX Vertical Advanced Ergonomic Mouse"). Duplicate CoreBluetooth entries
  are skipped or removed, including after reconnect.
- Timing-sensitive tests use isolated settings scopes and a wider scan display
  window, so CI passes under scheduling delays.

## [0.5.0] - 2026-12-30

### Added

- Receiver connection notifications (HID++ 1.0) restore thumb-button divert,
  hi-res scroll target, and SmartShift state after a host switch, with no
  manual refresh.
- Powered-off devices leave the list immediately from receiver link-down
  events. The device object is retained briefly for a fast reconnect, then
  cleaned up.
- System wake triggers a forced rescan so devices recover after Mac sleep.
- Tear model and property tests, `make model-test`, and CI coverage.

### Fixed

- Thumb button and smooth scrolling no longer stay broken after wireless sleep
  or an Easy-Switch host change until a manual refresh.
- Rejected setting edits roll back the optimistic UI value.
- Edits made just before navigating away are no longer dropped by the
  debounce.
- Opening a device detail for a missing device no longer creates a dangling
  route.
- Quitting and SIGTERM no longer hang in AppKit's termination wait loop; scroll
  cleanup finishes before exit.

## [0.4.3] - 2026-12-11

### Fixed

- "Scan again" now reprobes when the device list is empty. Scan used to call
  `startDiscovery()`, which no-ops while a transport exists, so an empty first
  probe could never recover without restarting the app.
- Scan waits for the receiver probe to finish instead of a fixed 3-second
  deadline, and reprobing no longer wipes known devices. Opening the popover
  no longer flickers the device list empty.
- A device switched from Bolt to Bluetooth now appears without a rescan or
  restart: the stale USB entry is evicted when it stops answering instead of
  dedup-blocking BLE forever. The first BLE open retry also fires after 0.75s
  instead of 5s.
- Switching a device back from Bluetooth to the Bolt receiver also updates
  the app without a restart: BLE removal reprobes the receiver. The refresh
  button likewise forces a non-destructive reprobe.

## [0.4.2] - 2026-11-03

### Added

- `make status` prints the permission gate, onboarding flag, and the settings
  that decide whether scroll and F9 can work.

### Changed

- Popover uses a solid white/dark background instead of the system vibrancy
  material.
- The selected segmented control has a clear white pill, hairline border, and
  shadow.

### Fixed

- Microphone unmute now writes the input volume and clears the hardware mute,
  so the built-in mic produces audio without touching the System Settings
  slider.
- The mic pill follows mute and volume changes made outside the app.
- Launch scans silently once permissions are granted, so scroll and F9 work
  immediately and a wheel left in HID++ divert mode is reset.

## [0.4.1] - 2026-10-30

### Added

- General → Menu Bar → Hide menu bar icon. The icon comes back when MXControl
  is opened again.

## [0.4.0] - 2026-10-29

### Changed

- Rewrote the app from scratch as a SwiftPM-only codebase:
  `HIDPP`, `DeviceCore`, `AppCore`, `AppRuntime`, `MenuBarUI`, `MXControl`,
  and an offscreen `Snapshot` renderer.
- New first-run wizard for Accessibility, Input Monitoring, and Bluetooth,
  including a Relaunch step when macOS defers a grant to the next process.
- Smooth scroll now uses true nanosecond timing, preserves the wheel's
  firmware extension bytes on reconnect, and applies direction once.
- Quitting (or `make stop`) hands the wheel back to macOS instead of leaving
  it diverted.
- Settings are scoped to `mxcontrol.{descriptor}.{unit}.{setting}` and
  survive reconnects.
- Snapshot fixtures mirror the real MX Master 3S and MX Keys Mini screens.

### Added

- Battery alerts with a configurable threshold in General.
- Relaunch button when a TCC grant needs a new process.
- Capability handler tests for SmartShift thresholds, hi-res extension bytes,
  and the 12-byte backlight write.

### Removed

- Placeholder update-check rows; there is no updater yet.
- Gesture tuning sliders; thresholds are fixed.

### Fixed

- Scroll acceleration window on Apple Silicon.
- Wheel target left in HID++ divert mode after quit.
- Stale warning loop and invalid device route after a rescan.
- USB/BLE retry state races.

## [0.3.1] - 2026-09-09

### Fixed

- Mic-mute pill no longer drifts or jumps on external monitors in dual-display
  setups (parked fully onscreen; screens resolved from geometry).
- Mic-mute pill slide in/out stays on its own screen and no longer strolls onto
  the neighboring monitor.
- Rapid F9 presses no longer restart the pill animation.

## [0.3.0] - 2026-09-08

### Added

- SmartShift section on BLE (original 0x2110 variant the mouse speaks
  wirelessly).
- Easy-Switch host list with per-slot bus and pairing status.
- Thumb-wheel inversion toggle (was hidden by a misread capability byte).
- Live battery updates pushed by the device (no more waiting for the 5-minute
  poll).
- Mic-mute overlay slides in from off-screen right, out to the right; no border
  on the docked edge.

### Fixed

- Thumbwheel, SmartShift v2, hosts-info, battery-level, and hi-res capability
  wire formats aligned with the HID++ reference.
- Fn-inversion state byte correctly labeled (wire behavior unchanged).
- F9 fallback is strictly opt-in for CoreBluetooth-only keyboards.

## [0.2.0] - 2026-09-08

### Added

- F9 mic mute for MX Keys Mini: system-wide microphone mute with a persistent
  Liquid Glass pill at the top-right screen edge.
- HID++ divert of the mic-mute key (CID 0x011C) with event-tap fallback.
- CoreAudio mute across all input devices with prior-state restore.
- Smooth scroll from HID++ hi-res wheel data with wheel-mode-aware tuning.
- Global side-button fallback for Back/Forward navigation.
- Low battery notifications at 20% and 10%.
- Natural scrolling toggle, per-device settings reset, General settings screen.

### Fixed

- BLE retry with divert re-arm for reliable HID++ over BLE.
- Scroll hot-path performance and memory growth from event sources.

## [0.1.1] - 2026-03-10

### Added

- In-popover General settings screen for app-level controls.
- Launch at Login and hide-until-reopened controls.

## [0.1.0] - 2026-03-09

Initial release: menu bar control for MX Master 3S and MX Keys Mini over
USB Bolt receiver and BLE (DPI, SmartShift, backlight, Fn inversion, battery,
Easy-Switch info, thumb-button gestures).
