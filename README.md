# alpinesimpool

`alpinesimpool` keeps a local warm pool of slimmed iOS simulators running on macOS so parallel test suites and coding agents can check out ready devices without waiting for cold boots, exhausting RAM, or colliding on shared UDIDs.

It ships as a single Swift package with no third-party dependencies and includes a macOS SwiftUI dashboard, an interactive terminal UI, a CLI, and an MCP server.

## Benchmarks

Built to parallelize test runs for [Evenly](https://alpineintelligence.ch/Evenly), an iOS health, recovery, and nutrition app. Running suites serially on one stock simulator left most CPU cores idle, while booting multiple stock simulators took ~2.5 GB of RAM per device and caused contention across scripts and concurrent agents.

Measured on an Apple M5 Max (64 GB RAM):

| Workload / Metric | Stock / Serial | With `alpinesimpool` | Result |
|---|---:|---:|---|
| 1,739 Evenly app tests (1,491 Swift Testing + 248 XCTest) | 317 s serial | 68 s across 10 simulators | 4.7x faster |
| 26 Evenly UI tests | 203 s serial | 64 s across 5 simulators | 3.2x faster |
| 13 UI scenario tests (median of 3 runs) | 88.7 s serial | 38.4 s on 5 sims (55.3 s on 2) | 2.3x faster |
| Verification gate (`verify.sh` with parallel checks) | 157 s | 89 s | 1.8x faster |
| Memory per simulator (fully slimmed) | 2,533 MB | 607 MB | 76% less RAM |
| Memory per Evenly simulator (Apple Health enabled) | ~1.6 GB | ~760 MB | 10 warm iPhone 17s in <10 GB |

More background in the [case study](https://alpineintelligence.ch/en/alpinesimpool/) and [engineering write-up](https://alpineintelligence.ch/en/blog/alpinesimpool/).

![AlpineSimPool macOS dashboard](docs/screenshots/dashboard.png)

## Architecture overview

### 1. Native `disabled.plist` slimming

A stock iOS simulator starts ~260 processes. `alpinesimpool` disables up to 173 non-essential iOS system daemons (Siri, Spotlight, iCloud sync, Maps, Game Center helpers, etc.) before boot by writing `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist` directly in Swift via `PropertyListSerialization` and atomic file replacement.

After booting a device, the pool verifies applied overrides with `launchctl print-disabled` inside the simulator and falls back to `launchctl disable` + reboot if needed. No external `simslim` binary is required. Requires iOS 18.5 or newer so launchd overrides persist across reboots.

The 173-daemon allowlist, service descriptions, and plist merge rules are ported from [MobAI-App/simslim](https://github.com/MobAI-App/simslim) `v0.18.0` (MIT, Copyright 2026 Interlap; see [NOTICE](NOTICE)).

### 2. Template cloning and lease isolation

For each configured device slot, the pool creates an unbooted base simulator template and clones active sessions via `xcrun simctl clone`. Because `simctl clone` drops `disabled.plist`, every clone has its slimming profile written prior to first boot.

- **Readiness gating:** Checkouts block until `simctl bootstatus` confirms the simulator is ready, joining any in-flight boot rather than spawning duplicates.
- **Token-guarded leases:** Every checkout takes an `owner` identifier and returns a `session` ID, `udid`, and single-lease token. Mutating commands require that token so late retries from an expired or released task cannot disrupt the next tenant.
- **Automatic expiry and cleanup:** Optional `leaseMinutes` timeouts reclaim simulators abandoned by crashed agents. On release, the simulator stays booted with installed apps intact for fast reuse; if the tenant altered its slimming profile during the lease, the pool restores the slot default and reboots the device.
- **Xcode 27 / Device Hub compatible:** Lifecycle, app install/launch, URLs, and screenshots run via `xcrun simctl`. Orientation, display metadata, biometrics, and memory warnings run via `xcrun devicectl`. `Simulator.app` is never launched.

### 3. Single-port multi-pool `launchd` host

Pools run in the background under a `launchd` LaunchAgent (`local.alpinesimpool.pool`), survive app restarts and user logins, and persist fleet state in `~/Library/Application Support/alpinesimpool/`.

Multiple independent pools can run concurrently inside that single background process on one loopback port (`http://127.0.0.1:8765` for the primary pool, `http://127.0.0.1:8765/pool/<name>` for additional pools). The HTTP server binds strictly to loopback, rejects browser cross-origin requests, and authenticates local clients using a per-user secret stored in `<fleet-id>.lock` (`0600`).

### 4. Interfaces

All four interfaces talk to the same background daemon:

- **macOS app (`AlpineSimPoolApp`):** SwiftUI dashboard for environment preflight checks, MCP client setup, slot editing, live screen previews, process/RAM inspection, per-category daemon toggles, and activity logs.
- **Terminal UI (`alpinesimpool ui`):** Keyboard-driven live monitor and controller that works locally or over SSH.
- **CLI (`alpinesimpool`):** JSON-emitting commands for shell scripts, CI pipelines, and CLI-based coding agents.
- **MCP server (`alpinesimpool mcp`):** Stdio JSON-RPC 2.0 Model Context Protocol server for Claude Code, Cursor, and other MCP clients.

## Quick start

Requirements: macOS 26 or newer, Xcode (with license accepted), and at least one iOS Simulator runtime installed in **Xcode > Settings > Components** (iOS 18.5+).

### macOS app

Build and install `AlpineSimPool.app` into `~/Applications`:

```bash
scripts/install-app.sh
```

Open **AlpineSimPool**, run the preflight check if prompted, click **Start Pool**, and click **Connect Agent** to register the MCP server with Claude Code or Cursor. You can also symlink the `alpinesimpool` CLI into `~/.local/bin` from **Setup > Terminal**.

### Command line

```bash
alpinesimpool doctor                          # verify Xcode, license, and iOS runtimes
alpinesimpool start                           # start the default background pool via launchd
alpinesimpool connect claude                  # register MCP server (or: connect cursor)
alpinesimpool pool checkout --owner my-task   # lease a ready simulator (prints JSON)
alpinesimpool pool release --session <id> --lease <token>
alpinesimpool stop                            # shut down simulators and stop the pool
```

On first run, `alpinesimpool start` generates a default configuration with one slimmed iPhone at `~/Library/Application Support/alpinesimpool/config/pool.json`.

### Terminal UI

```bash
alpinesimpool ui          # attach to local pools
alpinesimpool ui --mock   # preview with an in-memory mock fleet
```

Use `↑`/`↓` to select a simulator, `s` to start its slot, `x` to shut down the slot, `r` to revoke an active lease, `e` to factory-reset (`simctl erase`), and `Tab` to switch pools. Press `→` (or `Enter`) to focus the inspector pane and `Space` to toggle service categories on or off. Destructive actions prompt for confirmation.

![AlpineSimPool terminal UI](docs/screenshots/tui.png)

## Multiple pools

You can isolate workloads (for example, parallel repos or separate test harnesses) into named pools that share the same background daemon and port:

```bash
alpinesimpool start work --new             # create and start a new pool named "work"
alpinesimpool start --config my-pool.json  # register and start a pool from a project file
alpinesimpool pools                        # list all known pools, statuses, and URLs
alpinesimpool pool checkout --owner test-1 --pool work
alpinesimpool stop work                    # stop "work" without disturbing other pools
```

For temporary foreground runs on an isolated port (such as integration tests), `alpinesimpool serve --config <file>` runs a single standalone pool until interrupted.

## Coding agent setup

Agents can use `alpinesimpool` either through MCP or through the CLI:

- **MCP clients:** Run `alpinesimpool connect claude` or `alpinesimpool connect cursor` (or use **Setup** in the app), then restart the agent. Connected agents can call `pool_checkout`, `sim_install_app`, `sim_launch_app`, `sim_screenshot`, `pool_release`, and `pool_help` directly.
- **CLI / shell agents:** Append the output of `alpinesimpool guide` (also stored in [docs/agent-instructions.md](docs/agent-instructions.md)) to your `CLAUDE.md` or `AGENTS.md`. The guide specifies lease handling, `xcodebuild` flags (`-parallel-testing-enabled NO`), keepalives during long builds, and daemon troubleshooting.

The guide text is compiled into `AgentGuide.swift` so `alpinesimpool guide`, `pool_help`, and the app's Help window (`⌘?`) always match the running binary. After editing `AgentGuide.swift`, sync the markdown file with:

```bash
alpinesimpool guide > docs/agent-instructions.md
```

## Configuration and slimming modes

See [pool.example.json](pool.example.json) for a multi-device fleet (iPhone 17, 17 Pro, 17 Pro Max, iPhone Air, and iPad Pro 13-inch). Key settings:

- **`fleet.maxSessions`**: Maximum concurrently booted simulators in the pool.
- **`fleet.leaseMinutes`**: Optional idle timeout in minutes before an inactive lease is reclaimed (default pool uses `120`; omit to disable expiry).
- **`slots[].runtime`**: Set `"iOS"` to pick the newest installed runtime compatible with the device type when creating templates, or pin a version like `"iOS 27.2"`.
- **`slots[].count`**: Number of simulators to keep pre-booted and warm for that slot.
- **`slots[].profile.mode`**:
  - `"on"`: Disables all 173 slimmable daemons except categories listed in `except` and launchd labels listed in `keep`.
  - `"auto"`: Equivalent to `"on"` with `"widgets"` preserved (`chronod`, `PosterBoard`, `liveactivitiesd`, `navd`, `linkd`).
  - `"off"`: Stock simulator with nothing disabled.

Run `alpinesimpool slim list` to inspect all daemon categories and what functionality depends on each. Real simulator memory figures sum `phys_footprint` across the simulator's `launchd_sim` process tree.

Without `--config` or `--pool`, CLI commands check for `./pool.json` in the current working directory before falling back to the default user pool. Untrusted workspace `./pool.json` files cannot override `tools.xcrun` unless passed explicitly via `--config`.

## Package structure and development

- `Sources/AlpineSimPoolCore`: Daemon catalog, `DisabledStore`, Xcode and mock backends, warm pool state machine, activity log, loopback HTTP/SSE server, and stdio MCP server. Compiles on macOS and Linux.
- `Sources/alpinesimpool`: CLI and TUI executable. Compiles on macOS and Linux.
- `App`: Native SwiftUI macOS dashboard (`AlpineSimPoolApp`, compiled on macOS only).

Run the unit test suite and mock smoke test (neither touches real Xcode simulators):

```bash
swift test
scripts/smoke.sh
```

For macOS toolchain details, `devicectl` invocations, and WidgetKit notes, see [MACOS_SETUP.md](MACOS_SETUP.md).
