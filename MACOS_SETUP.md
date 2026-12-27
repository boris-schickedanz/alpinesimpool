# macOS setup

Target: macOS 27 / Xcode 27 / Device Hub / iOS 18.5 or newer. The package deployment target is `.macOS(.v26)`. If an older SwiftPM has no `.v26`, change that one case in `Package.swift` to `.v15`. Linux CI never compiles the SwiftUI target.

## Toolchain

1. Install Xcode 27 and open it once so the license and an iOS simulator runtime are downloaded.
2. `xcode-select -p` should point at Xcode 27. `xcrun simctl list runtimes` should show it as available.
3. `swift --version` comes with that Xcode. No Homebrew Swift and no extra packages are required.

## Build

```bash
git clone https://github.com/boris-schickedanz/alpinesimpool.git
cd alpinesimpool
swift test
swift build
```

The CLI is `.build/debug/alpinesimpool`. The app is `.build/debug/AlpineSimPoolApp`.

`alpinesimpool doctor` checks Xcode, its license and the runtime.

## Real simulators

`alpinesimpool start` runs a pool in the background; see Get started in the README. With a configuration of your own, in this terminal:

```bash
cp pool.example.json pool.json
# optional: set tools.xcrun if xcrun is not on PATH
alpinesimpool serve --config pool.json
```

The background job of all pools is `~/Library/LaunchAgents/local.alpinesimpool.pool.plist`. It runs `alpinesimpool serve --all` and logs to `~/Library/Logs/alpinesimpool.log`.

`pool.json` is gitignored. `serve` creates a template per slot, clones it with `xcrun simctl clone`, writes `disabled.plist` for the clone, boots it, and reads it back. The template is never booted: a simulator that has run holds absolute paths to itself, which a clone would inherit. The first warm-up takes minutes; `pool status` shows progress.

Do not `open -a Simulator`. Xcode 27 presents simulators in Device Hub. Confirm a boot with `xcrun simctl list devices`.

### devicectl

These are the argv strings the Xcode backend uses. If Xcode 27 renames a flag, `devicectl help` wins and the call returns the tool's stderr.

```text
xcrun devicectl device orientation set --device UDID portrait --json-output -
xcrun devicectl device info displays --device UDID --json-output -
xcrun devicectl device simulate biometrics --device UDID --success --json-output -
xcrun devicectl device process sendMemoryWarning --device UDID --pid PID --json-output -
```

Orientation names: `portrait`, `portraitUpsideDown`, `landscapeLeft`, `landscapeRight`. Biometrics use `--success` or `--failure` on whichever sensor the device has, and must be enrolled on the simulator.

### Widgets

`sim_install_widget` installs and launches the host app only when the profile is `auto`, `off`, `on --except widgets`, or keeps `com.apple.chronod`. Otherwise it returns the failure and does not call `simctl install`.

Home Screen placement stays unverified. The result lists:

- the plist path `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`
- `xcrun simctl spawn <UDID> launchctl print system/com.apple.chronod`
- the SpringBoard directory `~/Library/Developer/CoreSimulator/Devices/<UDID>/data/Library/SpringBoard/`
- a reminder that `simctl clone` drops the plist, so the pool re-applies it before boot

### Dashboard against a real daemon

```bash
.build/debug/AlpineSimPoolApp --daemon http://127.0.0.1:8765
```

Category toggles call `slim` on that session, which restarts the simulator: launchd applies the overrides only at boot. The preview surface polls `simctl io screenshot` PNGs. `IOSurfacePreviewView` stays unattached unless a future `SimulatorFrameSource` is attached; this app does not link private CoreSimulator.

## Linux check

The non-UI stack is what CI runs. A Swift 6.2 toolchain on Ubuntu 24.04 is enough:

```bash
swift test
scripts/smoke.sh
```

`smoke.sh` builds `alpinesimpool`, checks `slim profiles`, checks out a mock iPhone 17, starts `serve --mock` on port 0, curls health and checkout, and runs one MCP stdio round trip.
