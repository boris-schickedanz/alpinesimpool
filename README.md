# alpinesimpool

A local warm pool of slimmed iOS simulators for coding agents and parallel test suites. One zero-dependency Swift package with a native macOS SwiftUI app, an SSH-friendly terminal UI, a CLI, and a JSON-RPC 2.0 MCP server — no third-party libraries and no external `simslim` binary.

```
https://github.com/boris-schickedanz/alpinesimpool
```

## Why it exists & measured results

Built to speed up tests for [Evenly](https://alpineintelligence.ch/Evenly), an iOS health, recovery, and nutrition app. Running suites serially on a single stock simulator left most of the Mac idle, while spinning up more standard simulators consumed ~2.5 GB each and collided across scripts and coding agents.

Measured on an M5 Max (64 GB RAM):

| Workload / Metric | Before | After | Result |
|---|---:|---:|---|
| 1,739 Evenly app tests (1,491 Swift Testing + 248 XCTest) | 317 s serial | 68 s (10 simulators) | **4.7× faster** |
| 26 Evenly UI tests | 203 s serial | 64 s (5 simulators) | **3.2× faster** |
| 13 UI scenario tests (median of 3 runs) | 88.7 s serial | 38.4 s (5 simulators; 55.3 s on 2) | **2.3× faster** |
| Verification gate (`verify.sh`, with parallel checks) | 157 s | 89 s | **1.8× faster** |
| Memory per simulator, fully slimmed | 2,533 MB | 607 MB | **76% less RAM** |
| Memory per Evenly simulator (Apple Health enabled) | ~1.6 GB | ~760 MB | 10 warm iPhone 17s in <10 GB |

Read the [case study](https://alpineintelligence.ch/en/alpinesimpool/) or the full origin story — including how two coding agents debugged the Apple Health slim profile together — on [alpineintelligence.ch](https://alpineintelligence.ch/en/blog/alpinesimpool/).

![AlpineSimPool macOS dashboard](docs/screenshots/dashboard.png)

## Highlights

- **Warm, lease-isolated fleet:** Simulators stay booted and ready. Checkouts return once `simctl bootstatus` reports usable, guarded by per-lease tokens and optional inactivity timeouts so crashed agents never block a slot.
- **Built-in `disabled.plist` slimming:** Manages 173 iOS daemons directly in Swift with `PropertyListSerialization`, atomic `rename`, clone re-slimming, and `launchctl` read-back. No external `simslim` binary required.
- **Multi-pool launchd daemon:** Run several independent pools side by side in one background process sharing a single loopback port, authenticated with a per-user key.
- **Four ways in:** Native SwiftUI dashboard (`AlpineSimPoolApp`), live terminal UI (`alpinesimpool ui`, works over SSH), scriptable CLI (`alpinesimpool`), and MCP server for Claude Code and Cursor.
- **Zero external dependencies:** Pure Swift 5 language mode package; `AlpineSimPoolCore` and the CLI compile on both macOS and Linux (mock backend for CI).

The daemon allowlist, service descriptions, and `disabled.plist` merge come from [MobAI-App/simslim](https://github.com/MobAI-App/simslim) tag `v0.18.0` (MIT, Copyright 2026 Interlap). See `NOTICE`.

## Get started

You need a Mac with macOS 26 or newer, Xcode, and an iOS simulator (Xcode, Settings, Components).

**With the app.** `scripts/install-app.sh` builds it and puts it into `~/Applications`. Open AlpineSimPool and press Start Pool, then Connect Agent. It checks this Mac first and says how to get what is missing.

**In a terminal.** The same pool, without the app:

```bash
alpinesimpool start            # checks this Mac, then runs the pool in the background
alpinesimpool connect claude   # or: connect cursor
alpinesimpool guide             # how an agent uses the pool
alpinesimpool pool checkout --owner me
alpinesimpool stop             # shuts its simulators down and ends it
```

`alpinesimpool ui` shows the pools in the terminal: who has which simulator, its memory, and what happens, live. `s` starts and `x` shuts down the slot of the selected simulator, `r` takes it back from its agent, `e` erases it, and Tab goes to the next pool. The panel on the right has the details of the app: lease, services, processes. `→` goes into it, where Space allows a group of services or switches it off; in a window narrower than 100 columns it also opens it. It asks before anything that somebody would lose, and works over SSH. `alpinesimpool ui --mock` tries it without simulators.

![AlpineSimPool terminal UI](docs/screenshots/tui.png)

More pools can run beside it, on the same port:

```bash
alpinesimpool start work --new             # makes a pool named work
alpinesimpool start --config my-pool.json  # one that a project describes
alpinesimpool pools                        # all of them, on or off
alpinesimpool pool checkout --owner me --pool work
alpinesimpool stop work                    # the others go on
```

The app, the command and connected agents use the same pools. The first start writes a configuration with one iPhone to `~/Library/Application Support/alpinesimpool/config/pool.json`. Pools run under launchd: they do not need the app to be open, come back after a crash and at login, and stay off once you stop them. The app contains the command line tool; Setup, Terminal links it into `~/.local/bin`.

## For coding agents

[docs/agent-instructions.md](docs/agent-instructions.md) tells an agent how to borrow, use and return a simulator, with the MCP tools or the command line. A connected agent gets it from the tool `pool_help`, which also answers questions about setup and problems. For one that works in the terminal, put it into `CLAUDE.md` or `AGENTS.md`: `alpinesimpool guide` prints it, and Setup has a button that copies it. The text lives in `AgentGuide.swift`; after a change, write it to the file with `alpinesimpool guide > docs/agent-instructions.md`.

## Several pools

Each pool has its own configuration, simulators, limits and leases. All that are started with the app, `alpinesimpool start` or the MCP tool `pool_start` run in one background process and share its port.

- The first pool answers at the plain address, such as `http://127.0.0.1:8765`, every other one below it, at `http://127.0.0.1:8765/pool/work`. Both work for `--daemon` and `ALPINESIMPOOL_URL`. The `listen` of the first one counts; that of the others is ignored.
- When a pool is off, its address answers with an error, never with another pool.
- Starting or stopping one leaves the others alone. The process is only started again to take over a new version, or a configuration file that was edited by hand; simulators and leases stay.
- Which pools are on is in `~/Library/Application Support/alpinesimpool/config/registry.json`. They come back at login. One that cannot be opened then does not keep the others off.
- `alpinesimpool serve --config <file>` still runs a single pool in a process and on a port of its own. The app shows it, and `alpinesimpool stop <name>` ends it, but other pools cannot join it. While it has the port of the background process, that one cannot start.

## What it runs

- `AlpineSimPoolCore` — profiles, `DisabledStore`, mock and Xcode backends, warm pool, activity log, MCP JSON-RPC 2.0, loopback HTTP/SSE. Builds on Linux and macOS.
- `alpinesimpool` — the CLI. Builds on Linux and macOS.
- `AlpineSimPoolApp` — a SwiftUI dashboard. The target is compiled only on macOS (`#if os(macOS)` in `Package.swift`).

`Package.swift` has zero `.package` dependencies. Language mode is Swift 5 so the same sources build on the Linux toolchain and on macOS. On Linux, `URLSession` lives in the toolchain module `FoundationNetworking` (the split-out half of Foundation), not in a downloaded package.

## Slimming without simslim

`launchd_sim` reads `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist` at start. alpinesimpool writes that file with `PropertyListSerialization`:

- missing file means nothing is disabled
- merges set `true` to disable and `false` to enable, and keep every other key, including an explicit `false`
- the directory is `0700`, the file is `0644`, and the replace is a temp file plus `rename` in the same directory
- a raw `xcrun simctl clone` does not copy the file, so every clone is re-slimmed before boot
- after the boot the simulator is read back with `launchctl print-disabled`; overrides that did not take are set with `launchctl disable system/<label>` and need a second boot
- launchd applies overrides only at boot, so a profile change on a running simulator restarts it
- overrides survive a reboot on iOS 18.5 and newer; an older runtime is reported as an error

`mode: auto` is `on` with widgets kept (chronod, PosterBoard, Live Activities, and the shared `navd` / `linkd` labels). It is not simslim's `auto`, which starts services on demand. `mode: on` disables every category except the ones you pass. `mode: off` disables nothing.

Memory on real simulators is measured: the summed `phys_footprint` of the simulator's process tree (`ramMeasured` is true). Savings are relative to simslim's published stock figure for iOS 27.3, 2646 MB (`comparisonStock` in the config). The mock shows estimates based on the published medians. Category megabytes are not additive. An excepted category keeps a label even when another slimmed category lists it. `assistantd`, `gamed`, and `sharingd` are never disabled; a legacy disable of those labels is cleared.

## The fleet

- A checkout returns when the simulator is usable (`simctl bootstatus`), not when the boot starts. If one is already on its way, the checkout waits for it.
- A checkout returns a `lease` value. Pass it to `pool release --lease` (MCP requires it), so a late retry cannot end somebody else's lease.
- `pool release` waits for commands still running on the simulator and keeps it booted, with the apps installed on it. A profile changed during the lease is undone, which restarts it.
- The fleet is remembered in `~/Library/Application Support/alpinesimpool/<fleet id>.json` (`ALPINESIMPOOL_STATE_DIR` overrides the directory). Simulators stay booted when `serve` stops and are picked up again at the next start. Only simulators recorded there are ever adopted or deleted.
- One process manages a fleet at a time. A running one leaves its address in `<fleet id>.lock`, so the app finds it, and so do commands that use the same configuration. `--daemon` names any other one.
- With `leaseMinutes` in `fleet`, a lease that gets no command through the pool for that long ends by itself: an agent that crashed never gives its simulator back. The time goes on while the pool is restarted. Looking at it in the app does not count as use; another checkout by the same owner does. Without the key, leases never end by themselves. The first configuration has 120.
- `pool reset` erases a simulator (`simctl erase`) and, if it was running, boots it again with its profile. The lease stays. Without `--lease` it only works on one that nobody is using.
- `pool status` shows who has a simulator, but not the lease: only its checkout returns it.
- Commands that name a lease are refused once it has ended, so an agent that comes too late cannot act on the next one's simulator. The MCP tools always name it.
- While simulators are shut down or deleted, nothing is handed out or started.
- The state remembers its configuration file. Another file with the same fleet id and other slots is refused, so that it cannot take over or delete those simulators. Give it an id of its own, or pass `--take-over` to `serve`.
- `pool services` asks the simulator's launchd which of the 173 managed services run, which are allowed and wait until something needs them, and which are off. The `daemons` in `pool status` only repeat what the profile asks for.
- `"runtime": "iOS"` means the newest iOS installed when a simulator is made. Existing ones keep theirs; after installing a newer iOS, `pool down` and `pool up` make new ones.
- `pool down` deletes all simulators, also those in use, and keeps the templates, which are never booted.

Disk clean is not implemented. `prune` deletes simulators that are stopped and free.

Xcode 27 uses Device Hub. This tool never opens `Simulator.app`. Lifecycle, install, launch, screenshots, and URLs go through `xcrun simctl`. Orientation, displays, biometrics, and memory warnings go through `xcrun devicectl ... --json-output -`.

## Commands

`alpinesimpool --help` lists them all. Some for scripts and development:

```bash
alpinesimpool serve --mock --config pool.example.json --listen 127.0.0.1:0 --no-warm
alpinesimpool pool checkout --mock --config pool.example.json --owner smoke --slot phone-17
alpinesimpool pool status --daemon http://127.0.0.1:8765
alpinesimpool pool up --daemon http://127.0.0.1:8765 --slot phone-17
alpinesimpool pool services --session pool-main-iphone
alpinesimpool pool reset --session pool-main-iphone
alpinesimpool pool shutdown --daemon http://127.0.0.1:8765 --slot phone-17
alpinesimpool slim profiles --mock
alpinesimpool slim on --daemon http://127.0.0.1:8765 --session pool-w10-17 --except widgets
alpinesimpool mcp --daemon http://127.0.0.1:8765
alpinesimpool prune --mock
```

Without `--config`, commands use `pool.json` in the current folder, else the configuration `start` wrote. `start`, `stop` and `connect` always mean the latter. `--pool` names any pool that runs. A `pool.json` that was only found in the folder may not name a program in `tools.xcrun`; pass it with `--config` if you trust it. `--mock` is an in-memory fleet (Linux CI and the preview UI). Without it, the same commands call `xcrun`. `--daemon` (or `ALPINESIMPOOL_URL`) sends CLI and MCP calls to a running `serve`. The server binds to loopback only, refuses requests that come from a web page, and answers only the user who started it: except for `/api/health`, requests need the header `X-AlpineSimPool-Key` with the key that `serve` leaves in `<fleet id>.lock`. The command, MCP and the app read it there. The mock has no key. `serve` prints `listening on http://…` to stderr, then warms the fleet in the background.

The example fleet is iPhone 17 / 17 Pro / 17 Pro Max / iPhone Air / iPad Pro 13-inch (M5). `"runtime": "iOS"` picks the newest installed iOS that runs the device; name one, such as `"iOS 27.2"`, to pin it (`runtimeName` is only the label the mock shows). `phone-17` is `on` except widgets. The Pro, Pro Max, and iPad slots are `auto`. `phone-air` is fully `on`.

## The app

```bash
.build/debug/AlpineSimPoolApp                                  # the pools of this Mac
.build/debug/AlpineSimPoolApp --daemon http://127.0.0.1:8765   # only this one
.build/debug/AlpineSimPoolApp --preview                        # made-up simulators
```

- **Setup** has everything that is done once: the checks of this Mac, the switch of the pool, how many simulators may run, when a forgotten one is freed, the coding agents, and the terminal command. Connect adds the pool to the MCP servers of Claude Code (`claude mcp add --scope user`) or Cursor (`~/.cursor/mcp.json`) for every project. Restart the agent afterwards.
- **Configurations** lists the slots. Start and Shut Down act on one, Start All and Shut Down All on all of them, and Delete Stopped frees the disk space of those that are off. Add and Edit change the device, iOS version, warm count, and services; they are saved to the configuration file. Idle simulators follow at once, one in use when it is released. To remove a slot, edit the file.
- **Screen** shows one simulator, or all running ones at once.
- **Simulator** shows who has it, for how long, and what really runs on it. Release takes it back from its agent, Reset erases it. Both ask first, as does everything else that ends a lease or deletes something.
- **Activity** logs what agents, the command line, and the app did.
- **Help** (⌘?) shows the guide that `alpinesimpool guide` prints and `pool_help` returns. The version is next to the name of the app at the top, also that of the pool if it differs.

A pool started elsewhere, with `alpinesimpool serve` or by another project, is shown too. All pools are under Pools on the left, also those that are off: click one to see it, or New for another one. Start Pool and Stop Pool act on the one in the window. The window follows the light or dark mode of macOS; its colors, fonts and controls are in `App/AlpineTheme.swift`.

## Tests

```bash
swift test
scripts/smoke.sh
```

`swift test` runs `AlpineSimPoolCoreTests` against the mock and a fake `simctl`: profiles, slimming and its fallback, the pool and its saved state, MCP stdio, and the loopback HTTP/SSE API. It never touches a simulator.
