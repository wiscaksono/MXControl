# AGENTS.md

Menubar app: SwiftPM, macOS 15+, `NSStatusItem` + `NSPopover` shell hosting
SwiftUI. The popover renders the real runtime; fixtures exist only for
snapshots and tests.

## Verify

Run `make verify` (build + test + selfcheck + snapshot + lint) and
`make model-test` (TearHost models). CI runs `swift test` and
`make model-test`.

- `make model-test` needs the `tear` CLI 0.4.0. It runs with `--jobs 1`
  because model hosts share UserDefaults across processes.
- Do not use `osascript`, `screencapture`, `cliclick`, or any GUI automation.
- Do not launch the app unless the user asks. `make run` is for the human.
- `make dev` rebuilds and relaunches on save. It is a human workflow; agents
  must not run it.
- For UI changes, run `make snapshot` and read the PNGs in `build/snapshots/`.
  Snapshots verify drawing only, not interaction or focus behavior.
- When something needs a real click, write the manual steps for the user
  instead of doing them.
- `make status` prints permission, onboarding, and key-setting JSON. Use it
  before guessing why scroll or F9 is inactive.
- README screenshots come from `make screenshots`, which renders the snapshot
  fixtures into `docs/images/`. Do not hand-edit those PNGs.

## Boundaries

- Hardware on hand: **MX Master 3S** and **MX Keys Mini** only. Do not claim
  support for other Logitech devices without a real device to verify against,
  and do not add descriptors for hardware nobody can test.
- `AppCore` has no SwiftUI/AppKit imports. Models, `DeviceService`, and fixture
  data live there.
- `AppRuntime` owns `AppModel`. It takes a `DeviceService` in its initializer,
  so tests drive it with a stub instead of hardware.
- Device identity is `DeviceID` (transport + unit id + serial), never a random
  UUID. The serial is the transport UID (receiver or IOKit), never the device
  name, so identity survives a rename and stays unique across receivers.
- Hardware code lands behind `DeviceService`. Views must never import HID++.
- Permissions: Accessibility gates Input Monitoring, and a TCC grant only
  applies to the process that starts after it. The onboarding wizard owns
  prompts; no device load or background service may request AX on its own.
- Discovery runs at launch only when every required permission is granted and
  onboarding is finished. Otherwise it waits for the popover, onboarding
  finish, or an explicit rescan. A launch scan must never prompt.
- `DeviceHealthMonitor` owns sleep/wake/reconnect state. Battery failure starts
  the wake watcher; `scrollDeviceNeedsRearm` and receiver reconnect trigger
  reload. Reload is coalesced. Do not add separate rearm timers elsewhere.
- Volatile HID++ state (diverts, hi-res target, SmartShift mode) resets on
  sleep, host switch, and power cycle. Restore it with
  `loadCapabilities(createStates: false)`, not a partial rearm.
- Receiver HID++ 1.0: discovery must write the NOTIFICATIONS register flags
  `WIRELESS | SOFTWARE_PRESENT` through `writeRawReport`. Handle receiver
  notification `0x41`: link up reloads or reprobes; link down hides the device
  from snapshots immediately, keeps the object for
  `disconnectedRetentionDelay`, then removes it. Offline devices get no
  pings and no notification routing.
- Test seams: `DiscoveryTransport` + `DeviceTimings` for `DeviceManager`;
  `RequestRegistry` for waiters; `ScrollPipelineState`,
  `ScrollSmootherCore`, and `ScrollTapPolicy` for scroll logic. Tests must
  not touch real IOKit, CoreBluetooth, or CGEventTap.
- Tests that mutate the `ScrollInterceptor` singleton must use the
  `.scrollSerialized` trait.
- `HIDPP` and `DeviceCore` are ported from MXControl and excluded from
  `swiftformat`/`swiftlint`. Keep edits there minimal and mechanical.
- Hardware writes go through `DeviceService.apply(_:)`; never mutate a live
  device from the UI layer.
- Settings keys are `mxcontrol.{descriptor}.{unit}.{setting}`. Never key by
  device name or a random UUID.
- Views take `AppState` and emit `UIAction`. No view reads a service or device.
- `MXControl` owns process-level code: status item, popover, alerts, and
  opening system settings.
- New screen or state: add a fixture in `Sources/Snapshot/main.swift`.
- Scroll viewport height is measured from content and capped by screen height.
  Keep the `viewport ok` guard in the snapshot target; it catches the
  zero-height collapse.
- Controls must be custom-drawn SwiftUI shapes. AppKit-backed controls
  (`Toggle`, `Slider`, `Picker`, `.borderedProminent`) do not render in
  `ImageRenderer`, so snapshots would not match the real UI.
- `MenuBarUI`, `MXControl`, and `Snapshot` compile with
  `.defaultIsolation(MainActor.self)`. Do not add it to `AppCore`; models stay
  nonisolated and `Sendable`. Popover sizing rules live in
  `AppCore/PopoverSizing.swift` and are unit tested.
- Termination uses `.terminateCancel`, then async cleanup, then a second
  `NSApp.terminate`. Do not use `.terminateLater`: AppKit's nested
  termination loop does not service the main-actor cleanup task.

## Testing with tear

Tear has two parts in this repo:

- **TearPBT** runs property tests inside `swift test`. No CLI needed.
- **TearHost** runs model tests in `Tests/ModelHost`. The CLI `tear` drives a
  host binary through seeded action sequences, shrinks failures, and prints a
  replay token.

Model tests live in `Tests/ModelHost` and are served from `main.swift`
(`serveTests([...])`): `app-model`, `device-health`, `device-lifecycle`,
`hidpp-transport`, `capability-lifecycle`. Every new hardware event or race
needs an action and an invariant in the matching model.

Commands:

```sh
make model-test
swift build --product ModelHost
tear test --host "$(swift build --show-bin-path)/ModelHost" --jobs 1 --runs 50
tear test --host "$(swift build --show-bin-path)/ModelHost" --test device-lifecycle --runs 50
tear test --host "$(swift build --show-bin-path)/ModelHost" --test device-lifecycle --replay <token>
swift test --filter CapabilityPropertyTests
```

Add a property test:

```swift
@Test(.tearProperty(maxRuns: 100))
func myRule() throws {
    try checkProperty(Gen.int(in: 0 ... 10)) { cx, value in
        try cx.assert(value >= 0)
    }
}
```

Add a model test with an action struct, a host implementing `TearHostApp`
(or a box), a `TearTest` (`hosts`, `choices`, `act`, `check`), and register
it in `main.swift`. Host hooks are synchronous; pump the run loop to let
MainActor tasks run (see `AppModelHost.settlePendingWork`).

Rules:

- Property assertions must throw (`try cx.assert`). `#expect` does not throw,
  so tear cannot shrink it.
- `cx.fail` returns `Never`. In a `Void` closure write `try cx.fail(...)`,
  not `return try cx.fail(...)`.
- Given model actions should not share UserDefaults scopes. Use a unique
  `deviceIndex` per seed or isolate scopes, and keep `--jobs 1`.
- Assert invariants from the live app/transport log, not a shadow copy of the
  logic under test.
- Replay tokens (`tpbt1_…`, `tpbt2_…`) must reproduce exactly; add them to the
  test or a fixture when fixing the bug.
- Captured HID++ frames live in `Tests/HIDPPTests/Fixtures/` and must stay
  declared as test resources.
- `.tear-failures/` is ignored. Never commit it.
- Tear fits pure parsing, state machines, async ordering, and action
  sequences. It does not replace hardware QA for IOKit, Bluetooth, TCC,
  CGEventTap, CoreAudio, or real firmware.

## Style

Existing conventions: one type per file, `@Observable` + `@MainActor` for app
state, value types for screens, semantic fonts and shared metrics in
`DesignTokens.swift`, `swiftformat` before commit. `Tests/ModelHost` is
excluded from swiftlint but still formatted by swiftformat.

Version bumps touch `scripts/Info.plist`, the fallback in
`Sources/AppCore/AppVersion.swift`, and `DummyData.version`. Keep them in sync;
the release checklist in `CONTRIBUTING.md` is the source of truth.
