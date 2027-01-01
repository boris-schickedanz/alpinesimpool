import Foundation

/// Operational guide for coding agents and the app's Help window.
/// `docs/agent-instructions.md` holds the exact same text (enforced by tests).
/// Compiled into the binary so `alpinesimpool guide` and `pool_help` always match.
public enum AgentGuide {
    /// Section headings in order.
    public static var topics: [String] { sections.map(\.title) }

    /// Chapters for the macOS app Help window: user reference first, followed by
    /// the agent overview and each operational section.
    public static var chapters: [(title: String, text: String)] {
        let own = sections.filter { $0.title == forUser }, others = sections.filter { $0.title != forUser }
        return own.map { ("For you", $0.text) } + [("How agents use it", String(text.prefix(upTo: text.range(of: "\n## ")?.lowerBound ?? text.endIndex)))] + others
    }

    private static let forUser = "For the user"

    /// Matching section(s), or the full guide when `topic` is empty or unmatched.
    public static func text(topic: String = "") -> String {
        let wanted = topic.trimmingCharacters(in: .whitespaces).lowercased()
        let hits = wanted.isEmpty ? [] : sections.filter { $0.title.lowercased().contains(wanted) }
        return hits.isEmpty ? text : hits.map(\.text).joined(separator: "\n")
    }

    private static var sections: [(title: String, text: String)] {
        text.components(separatedBy: "\n## ").dropFirst().map { part in
            (String(part.prefix { !$0.isNewline }), "## " + part.trimmingCharacters(in: .newlines) + "\n")
        }
    }

    /// Live summary of the responding pool prepended to `pool_help`.
    static func now(_ fleet: Fleet) -> String {
        let slots = (fleet.slots ?? []).map { slot in
            let made = fleet.sessions.first { $0.slot == slot.id && !$0.runtime.isEmpty }?.runtime
            return "\(slot.id) (\(slot.deviceName), \(made ?? (slot.runtime == newestRuntime ? "newest iOS" : slot.runtime)))"
        }
        var lines = [
            "Active pool: \(fleet.fleetId) (v\(fleet.version)). \(fleet.ready) ready, \(fleet.busy) busy, capacity \(fleet.capacity).",
            slots.isEmpty ? "" : "Slots: \(slots.joined(separator: ", ")).",
            fleet.leaseMinutes.map { "Idle lease timeout: \($0) minutes without a pool command." } ?? "Leases do not expire automatically; always release yours.",
        ]
        if fleet.version.compare("0.3.0", options: .numeric) == .orderedAscending {
            lines.append("Daemon is older than 0.3.0: pass an explicit slot on every checkout; sim_reset is unavailable.")
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static let text = #"""
# AlpineSimPool: Agent Operational Reference

`alpinesimpool` manages a local warm pool of daemon-slimmed iOS simulators on this Mac. Check out a leased simulator, target its UDID for app installation and test execution, and release the lease when finished.

Never run `xcrun simctl create`, `clone`, `boot`, `shutdown`, `erase`, or `delete` directly, and never launch `Simulator.app` (Xcode 27 manages simulator displays via Device Hub). Out-of-band lifecycle mutations desynchronize pool state and disrupt concurrent agents sharing this host.

Prefer the MCP tools when registered in your environment; otherwise use the `alpinesimpool` CLI. Both interfaces talk to the same local daemon.

## MCP workflow

1. Call `pool_checkout` with a unique task-scoped `owner` string (for example `<repo>-<task>` or your subagent ID). The call blocks until `simctl bootstatus` reports the device ready. Record `id` (the session ID), `udid`, and `lease` from the response: every session-scoped tool validates `(session, lease)` and rejects stale tokens once a lease expires or is released.
2. Install simulator `.app` bundles via `sim_install_app` (`appPath`) and launch them via `sim_launch_app` (`bundleID`), or pass `udid` directly to `xcodebuild`.
3. Inspect and drive runtime state with `sim_screenshot`, `sim_open_url`, `sim_set_orientation`, `sim_display_info`, `sim_biometrics`, and `sim_memory_warning`. MCP does not synthesize touch or keyboard input (tap, swipe, type); drive UI interactions via XCUITest.
4. Always call `pool_release` with `session` and `lease` upon completion, including on build or test failure.

Call `pool_help` at any time (even when the pool is stopped) to query live capacity, configured slots, lease timeout settings, or specific sections of this reference.

## CLI and xcodebuild

Always release leases in an `EXIT` trap so failed commands or interrupted scripts do not leak busy slots:

```bash
checkout=$(alpinesimpool pool checkout --owner my-task)
# Extract id, udid, and lease from the JSON response, then register cleanup:
trap 'alpinesimpool pool release --session "$id" --lease "$lease"' EXIT

xcodebuild test \
  -scheme MyApp \
  -destination "platform=iOS Simulator,id=$udid" \
  -parallel-testing-enabled NO
```

- **Required `xcodebuild` flag:** Always pass `-parallel-testing-enabled NO`. Without it, `xcodebuild` ignores your leased device and spawns unmanaged stock simulator clones (~2.5 GB RAM each).
- **Direct `simctl` usage:** While holding a valid lease, non-lifecycle commands against `<udid>` (`xcrun simctl install`, `launch`, `terminate`, `openurl`, `io <udid> screenshot`, `get_app_container`, `spawn <udid> log`) are safe.
- **Target resolution:** Without flags, CLI commands use `./pool.json` in the current working directory if present, falling back to the default user pool (`~/Library/Application Support/alpinesimpool/config/pool.json`). Pass `--pool <name>` to target a named background pool, or `--daemon <url>` (`ALPINESIMPOOL_URL`) for a standalone `serve` instance.

## Slots

A slot defines a device type, iOS runtime, warm count, and daemon slimming profile. Call `pool_status` (`alpinesimpool pool status`) to inspect available slot definitions under `slots`.

Pass `slot` (`--slot <id>`) to `pool_checkout` when your task requires a specific device class (such as iPad or Pro Max) or slimming profile. Omitting `slot` returns your existing lease if `owner` already holds one, or allocates from the pool's first slot.

## Leases

- **One simulator per owner:** Each `owner` string can hold at most one lease per pool. To run parallel test shards or multi-device checks concurrently, check out each device under a distinct `owner` (such as `my-task-shard-0`, `my-task-shard-1`).
- **Idempotency and token recovery:** `pool_status` redacts lease tokens so agents cannot interfere with peers. Re-calling `pool_checkout` with the same `owner` returns your active `id`, `udid`, and `lease` token. To switch to a different `slot` under the same `owner`, call `pool_release` first.
- **Idle timeout (`leaseMinutes`):** If `leaseMinutes` is present in `pool_status`, the daemon automatically expires leases that receive no pool API calls within that window. Direct `xcodebuild` and `xcrun simctl` commands bypass the daemon and do not reset the idle timer. During long builds or test suites, re-call `pool_checkout` with the same `owner` periodically as a heartbeat.
- **Expiry handling:** Once a lease ends, stop using its `udid` immediately (another agent may already hold it) and issue a fresh `pool_checkout`.

## Clean state

`pool_release` leaves the simulator booted with installed apps, user defaults, and keychain state intact so the next checkout is instant.

When test isolation requires a factory-clean simulator, call `sim_reset` (`alpinesimpool pool reset --session <id> --lease <lease>`). This executes `simctl erase`, re-applies `disabled.plist`, and reboots the device while preserving your active lease (latency matches a cold boot). Without `--lease`, `pool reset` only operates on unleased simulators.

## Slimmed daemons

To reduce per-simulator memory from ~2.5 GB to ~600-760 MB, slots disable up to 173 background iOS system daemons via `launchd_sim`'s `disabled.plist` (`mode: "on"`, or `mode: "auto"` which equals `"on"` with `widgets` kept).

- **Recognizing stripped-service failures:** XPC connection invalidation, timeouts, or missing system behavior in subsystems such as HealthKit (`health`), CloudKit/iCloud (`icloud`), Siri/App Intents (`siri`), Spotlight (`search`), Push/APS (`push`), Location/Maps (`maps`), Photos (`photos`), Passkeys/Auth (`auth`), StoreKit (`commerce`), Audio/Media (`media`), Contacts (`contacts`), or WidgetKit/Live Activities (`widgets`).
- **Inspecting daemon state:** Run `alpinesimpool pool services --session <id>` to query `launchd_sim` for live job states (`running`, `waiting` on-demand, `off`, `absent`). Call `sim_list_profiles` (`alpinesimpool slim list`) for category IDs, daemon labels, and functional tradeoffs.
- **Per-lease profile override:** Temporarily enable categories for your lease with `alpinesimpool slim on --session <id> --lease <lease> --except <cat1,cat2>`. Note that `--except` and `--keep` replace (rather than append to) the session's active lists shown in `pool_status`, so pass the full comma-separated set of categories that must stay enabled. Changing a profile reboots the simulator; `pool_release` automatically restores the slot's default profile.
- **Widgets:** `sim_install_widget` verifies that the session's profile keeps WidgetKit daemons (`com.apple.chronod`) enabled before installing and launching the host app, though CoreSimulator cannot place widgets onto SpringBoard's Home Screen automatically.

## Multi-pool routing

This Mac can host multiple isolated pools inside one background daemon process, each with independent slots, capacity limits, and leases. Call `pool_list` (`alpinesimpool pools`) to inspect registered pools and their on/off states.

- Omit `pool` (`--pool`) to use the server's default connected pool.
- To use another pool, pass `pool: "<name>"` (`--pool <name>`) to `pool_checkout` and to every subsequent call for that session, including `pool_release`.
- `pool_start` (`alpinesimpool start <name>`) activates a stopped pool (or creates a single-iPhone pool with `create: true` / `--new`) without disturbing running pools.
- `pool_stop` (`alpinesimpool stop <name>`) shuts down that pool's simulators and terminates all leases in it while other pools continue running.

Never create, start, or stop pools unless the user explicitly asks.

## Fleet-wide operations

These commands affect every simulator in the target pool, including active leases held by other concurrent agents. Invoke them only on explicit user instruction:

- `pool_shutdown` (`alpinesimpool pool shutdown`): Shuts down all simulators (or one slot via `--slot`) and terminates their leases; retains installed apps and data on disk.
- `pool_down` (`alpinesimpool pool down`): Deletes all cloned simulators and their data (retains unbooted base templates).
- `pool_prune` (`alpinesimpool prune`): Deletes stopped, unleased simulators to free disk space.
- `pool_stop` (`alpinesimpool stop`): Shuts down all simulators in the pool and turns the pool off.

`pool_up` (`alpinesimpool pool up`) is non-destructive and idempotent (boots warm slots up to configured counts), though unnecessary before `pool_checkout`. Never release or reset a simulator leased by another owner.

## Problems

- `"the pool is not running"` or `"the pool ... is off"`: Ask the user whether to start it. If confirmed, call `pool_start` or run `alpinesimpool start [name]` (or click **Start Pool** in the app).
- `"session not found"`: The session likely belongs to a different named pool; pass the same `pool` (`--pool`) used at checkout.
- `"pool is exhausted"`: Active simulators have reached `maxSessions` and no idle device matches the requested slot. Check `pool_status`: if another compatible slot has a `ready` device, check out that slot; otherwise retry later or ask the user to raise **Max concurrent simulators** in Setup or shut down unused slots. Never release or reset another owner's lease.
- `"unknown slot"`: Query `pool_status` and pass a valid `slots[].id`.
- `"owner ... already holds a lease"`: Your `owner` holds a lease on another slot. Release it first, or use a second `owner` name if you need both devices simultaneously.
- `"simulator is not booted"`: Re-run `pool_checkout` with the same `owner` to boot and repair the session.
- `"lease ... has already ended"`, `"changed meanwhile"`, or `"is in use by"`: Your lease expired or was revoked. Stop using that UDID immediately and run `pool_checkout` for a new lease.
- `"the pool is shutting simulators down"`: A pool shutdown is in progress; wait or ask the user.
- `"this pool only answers the user who started it"`: Lockfile authentication failed because the daemon was started by another macOS user or with a different `ALPINESIMPOOL_STATE_DIR`.
- Simulator boot or `simctl` failures: Run `alpinesimpool doctor` to check Xcode selection, license acceptance, and installed iOS runtimes.

## For the user

- **macOS app:** Use **Start Pool** and **Stop Pool** to toggle the selected pool. Switch between pools or click **New** under **Pools** in the left sidebar.
- **Setup:** Configure max concurrent simulators, idle lease expiry, Claude Code / Cursor MCP registration, and `~/.local/bin/alpinesimpool` CLI installation. Restart coding agents after connecting or disconnecting MCP.
- **Lease controls:** Select any simulator to inspect its screen, RAM footprint, top processes, and launchd service states. **Release** revokes an agent's lease; **Reset** erases all apps and data on the device.
- **Terminal:** Run `alpinesimpool ui` for the interactive terminal dashboard, or `alpinesimpool pools`, `start`, `stop`, `connect claude`, `connect cursor`, and `help`.
- **Background service & files:** Pools run via `launchd` without needing the app open and resume at login until stopped. Default pool config lives at `~/Library/Application Support/alpinesimpool/config/pool.json` (additional pools in `pools/` beside it); daemon logs write to `~/Library/Logs/alpinesimpool.log`.

"""#
}
