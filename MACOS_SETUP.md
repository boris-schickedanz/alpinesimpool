# macOS & Development Setup

## Requirements

- **OS & Xcode:** Tested against macOS 27 / Xcode 27 (Device Hub), with package deployment set to `.macOS(.v26)` in `Package.swift`. (If building with an older SwiftPM that lacks `.v26`, change `.macOS(.v26)` to `.macOS(.v15)`.)
- **Simulator runtime:** iOS 18.5 or newer (`launchd_sim` `disabled.plist` overrides do not persist across reboots on older iOS runtimes).
- **Dependencies:** None. Standard Swift toolchain bundled with Xcode is sufficient.

## Toolchain verification

1. Install Xcode and launch it once to accept the license agreement and install system components.
2. Ensure `xcode-select -p` points to `Xcode.app/Contents/Developer` (not Command Line Tools) and `xcrun simctl list runtimes` lists at least one available iOS runtime.
3. Run `alpinesimpool doctor` after building to verify Xcode selection, license status, and installed simulator runtimes.

## Build from source

```bash
git clone https://github.com/boris-schickedanz/alpinesimpool.git
cd alpinesimpool
swift build
swift test
```

Debug binaries are placed at `.build/debug/alpinesimpool` (CLI/TUI/MCP/daemon) and `.build/debug/AlpineSimPoolApp` (SwiftUI dashboard).

To build a release bundle (`AlpineSimPool.app` with the embedded `alpinesimpool` helper binary, ad-hoc signed) into `~/Applications`:

```bash
scripts/install-app.sh
```

## Running with real simulators

### Background LaunchAgent (recommended)

`alpinesimpool start` installs and loads `~/Library/LaunchAgents/local.alpinesimpool.pool.plist`, which runs `alpinesimpool serve --all` and logs to `~/Library/Logs/alpinesimpool.log`. Active pools are tracked in `~/Library/Application Support/alpinesimpool/config/registry.json` and resume automatically on login.

### Standalone foreground daemon

To run a custom configuration file in the foreground without registering it in the background host:

```bash
cp pool.example.json pool.json
alpinesimpool serve --config pool.json
```

`pool.json` is gitignored. On startup, `serve` creates one unbooted base template per slot (`template-<fleet>-<slug>`), clones working simulators with `xcrun simctl clone`, writes `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`, boots each clone, and verifies disabled labels with `launchctl print-disabled`.

Base templates are intentionally never booted: booting a simulator writes absolute container paths into its data volume, which `simctl clone` would copy into clones. Initial warm-up takes a couple of minutes; inspect progress with `alpinesimpool pool status` or `alpinesimpool ui`.

Do not run `open -a Simulator`. Xcode 27 manages simulator windows through Device Hub. Verify booted devices with `xcrun simctl list devices`.

## `devicectl` commands

Hardware and sensor actions not covered by `simctl` are executed via `xcrun devicectl`:

```text
xcrun devicectl device orientation set --device <UDID> <orientation> --json-output -
xcrun devicectl device info displays --device <UDID> --json-output -
xcrun devicectl device simulate biometrics --device <UDID> --success|--failure --json-output -
xcrun devicectl device process sendMemoryWarning --device <UDID> --pid <PID> --json-output -
```

- Valid orientations: `portrait`, `portraitUpsideDown`, `landscapeLeft`, `landscapeRight`.
- Biometric simulation targets whichever sensor the device supports (Face ID or Touch ID) and requires biometric enrollment on the simulator first.

## WidgetKit notes

`sim_install_widget` checks that the target session's slimming profile permits WidgetKit (`mode` is `auto` or `off`, `except` contains `widgets`, or `keep` contains `com.apple.chronod`) before calling `simctl install` and `simctl launch`. If widgets are stripped by the profile, it fails immediately without installing.

CoreSimulator provides no supported public API to place a widget onto SpringBoard's Home Screen automatically, so `homeScreenPlacement` is reported as `unverified` along with diagnostic commands for `disabled.plist`, `system/com.apple.chronod`, and the device's `SpringBoard` container directory.

## Running the dashboard during development

```bash
.build/debug/AlpineSimPoolApp                                  # attach to local pools
.build/debug/AlpineSimPoolApp --daemon http://127.0.0.1:8765   # attach to one specific daemon
.build/debug/AlpineSimPoolApp --preview                        # run with built-in mock fleet
```

Toggling a service category in the inspector updates `disabled.plist` and reboots that simulator so `launchd_sim` applies the change. Screen previews poll `simctl io screenshot` PNGs without linking private `CoreSimulator` frameworks.

## Linux CI

`AlpineSimPoolCore` and `alpinesimpool` compile in Swift 5 language mode on Linux (tested with Swift 6.2 on Ubuntu 24.04, using `FoundationNetworking` for `URLSession`; the SwiftUI app target is gated behind `#if os(macOS)`):

```bash
swift test
scripts/smoke.sh
```

`scripts/smoke.sh` builds the CLI, validates flag guards and untrusted `pool.json` protections, boots `serve --mock` on an ephemeral loopback port, exercises HTTP checkout/activity endpoints, and runs a full MCP stdio round trip.
