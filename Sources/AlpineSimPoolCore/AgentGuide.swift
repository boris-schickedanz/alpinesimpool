import Foundation

/// How an agent uses the pool. `docs/agent-instructions.md` is the same text; a
/// test keeps the two equal. It is compiled in, so that the MCP server and the
/// command line always explain their own version.
public enum AgentGuide {
    /// The headings of the guide.
    public static var topics: [String] { sections.map(\.title) }

    /// The guide for a person who reads it in the app: what the user needs first,
    /// then what agents are told.
    public static var chapters: [(title: String, text: String)] {
        let own = sections.filter { $0.title == forUser }, others = sections.filter { $0.title != forUser }
        return own.map { ("For you", $0.text) } + [("How agents use it", String(text.prefix(upTo: text.range(of: "\n## ")?.lowerBound ?? text.endIndex)))] + others
    }

    private static let forUser = "For the user"

    /// One section, or everything when there is none of that name.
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

    /// What holds for the pool that answers, in a few lines.
    static func now(_ fleet: Fleet) -> String {
        // A slot can ask for the newest iOS; its simulators know which that was.
        let slots = (fleet.slots ?? []).map { slot in
            let made = fleet.sessions.first { $0.slot == slot.id && !$0.runtime.isEmpty }?.runtime
            return "\(slot.id) (\(slot.deviceName), \(made ?? (slot.runtime == newestRuntime ? "newest iOS" : slot.runtime)))"
        }
        var lines = [
            "This pool: \(fleet.fleetId), version \(fleet.version). \(fleet.ready) simulators free, \(fleet.busy) in use, at most \(fleet.capacity).",
            slots.isEmpty ? "" : "Slots: \(slots.joined(separator: ", ")).",
            fleet.leaseMinutes.map { "A lease without a pool command for \($0) minutes ends by itself." } ?? "Leases do not end by themselves here: release yours.",
        ]
        if fleet.version.compare("0.3.0", options: .numeric) == .orderedAscending {
            lines.append("It is older than these instructions: pass a slot to every checkout; sim_reset does not work.")
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static let text = #"""
# AlpineSimPool: instructions for coding agents

AlpineSimPool keeps slim iOS simulators running on this Mac and lends them to agents. Borrow one, use it, give it back. Do not create, boot, shut down, erase or delete simulators with `xcrun simctl` yourself: the pool does that, and others use it too.

There are two ways in, to the same pool. Use the MCP tools (`pool_...`, `sim_...`) when you have them, else the command `alpinesimpool`.

## MCP tools

1. `pool_checkout` with `owner`, a name that is yours alone, such as the project and task. It returns when the simulator is usable. Keep `id` (the session), `udid` and `lease` from the answer: every other tool for a simulator takes the session and the lease, and refuses once the lease has ended.
2. `sim_install_app` with the path of a `.app` built for the simulator, then `sim_launch_app` with its bundle id.
3. `sim_screenshot` to see the screen; `sim_open_url` for links. There is also orientation, biometrics, display info and memory warnings. There is no tool to tap, swipe or type.
4. `pool_release` with `session` and `lease` when you are done, also after a failure.

`pool_help` returns this text, and what this pool offers right now.

## Several pools

This Mac can run more than one pool, each with simulators, slots, limits and leases of its own. `pool_list` (`alpinesimpool pools`) shows them, on or off. Usually you need none of this: without a name you use the pool you are connected to.

- To use another one, pass its name as `pool` to `pool_checkout`, and the same name to every later tool for that simulator, also to `pool_release`. On the command line it is `--pool <name>`.
- `pool_start` (`alpinesimpool start <name>`) switches one on. Pools that run already are not disturbed, and all share one port. `create` (`--new`) makes a new one with one iPhone.
- `pool_stop` (`alpinesimpool stop <name>`) switches one off: its simulators shut down and all leases on them end. The other pools go on.

Start, stop or make a pool only when the user asks for it.

## Command line

```bash
alpinesimpool pool checkout --owner my-task   # JSON with id, udid and lease
xcrun simctl install <udid> path/to/My.app
xcrun simctl launch <udid> com.example.my
xcrun simctl io <udid> screenshot screen.png
alpinesimpool pool release --session <id> --lease <lease>
```

Build and test on that simulator with `-destination "platform=iOS Simulator,id=<udid>"`. Add `-parallel-testing-enabled NO`, or Xcode may test on clones of its own instead.

Commands use the pool of a `pool.json` in the current folder, else the one started with the app or `alpinesimpool start`. For another one, add `--pool <name>` to every command, or `--daemon <url>` with its address. In scripts, release in a `trap`, so a failed run gives its simulator back as well.

## Slots

A slot is a kind of simulator the pool offers: a device, an iOS version and a set of services. `pool_status` (`alpinesimpool pool status`) lists them under `slots`. Pass one as `slot` (`--slot`); without it you get the first one, or the simulator you already hold. The user adds and changes slots in the app.

## Leases

- One owner holds one simulator. For two at once, use two owner names.
- Checking out again with the same owner returns the same lease, also when you have lost it: the status does not show leases. To change the slot, release first.
- If `pool_status` has `leaseMinutes`, a lease without a pool command for that long ends by itself. The pool does not see `xcrun` or Xcode. During long work with those, check out again with the same owner from time to time.
- When a lease has ended, stop using that simulator and check out a new one. Somebody else may have it.

## Clean state

A released simulator keeps its apps and data, so the one you get may have been used before. If that matters, reset it: `sim_reset`, or `alpinesimpool pool reset --session <id> --lease <lease>`. That erases all apps, data and settings and takes about as long as a first boot. Your lease stays. Without the lease it only works on a simulator that nobody is using.

## Slim simulators

Most background services of iOS are switched off to save memory, such as Siri, Spotlight, iCloud or Maps, depending on the slot. If something in an app does not work, this can be the reason. `alpinesimpool pool services --session <id>` shows what runs, what waits until it is needed, and what is off. `sim_list_profiles` (`alpinesimpool slim list`) explains the categories. Ask the user to allow a category in the slot, or change it for your lease only with `alpinesimpool slim on --session <id> --lease <lease> --except <category>`. That replaces the `except` and `keep` lists of the simulator (see `pool_status`), so name everything that must stay allowed, separated by commas. It restarts the simulator and is undone by the release.

Widgets work when the slot allows them. `sim_install_widget` installs and starts the app that contains one, but cannot put it on the Home Screen.

## Leave the pool alone

These act on every simulator, also those other agents are using. Run them only when the user asks for exactly that:

- `pool_shutdown`, `alpinesimpool pool shutdown`: shuts all down and ends all leases.
- `pool_down`, `alpinesimpool pool down`: deletes all, with their apps and data.
- `pool_prune`, `alpinesimpool prune`: deletes those that are stopped and free.
- `pool_stop`, `alpinesimpool stop`: shuts all down and switches the pool off.

`pool_up` is harmless: it starts what should be running. You do not need it before a checkout.

## Problems

- "the pool is not running" or "the pool ... is off": ask the user whether to start it. If so, call `pool_start` or run `alpinesimpool start <name>`; the user can also press Start Pool in the AlpineSimPool app.
- "session not found": it may belong to another pool. Pass the `pool` you named at the checkout.
- "pool is exhausted": as many simulators run as are allowed, and none of your slot is free. `pool_status` shows them. If one of another slot is ready and fits, check out that slot. Otherwise try again later, or ask the user to raise "Simulators at once" in Setup or to shut down a slot nobody uses. Never release or reset one that is not yours.
- "unknown slot": take one from `pool_status`.
- "owner ... already holds a lease": you have a simulator of another slot. Release it first.
- "simulator is not booted": check out again with the same owner; that starts it.
- "lease ... has already ended", "changed meanwhile" or "is in use by": it is not yours, or no longer. Check out again.
- "the pool is shutting simulators down": the user is stopping it. Wait, or ask.
- "this pool only answers the user who started it": it was started by another user of this Mac, or with another `ALPINESIMPOOL_STATE_DIR`.
- Simulators do not start at all: `alpinesimpool doctor` checks Xcode, its license and the iOS simulator.

## For the user

- App: Start Pool and Stop Pool switch the pool in the window on and off. All pools are under Pools on the left: click one to see it, or New for another one.
- Setup in the app has the limits, the agents and the terminal command.
- Release in the app takes a simulator back from an agent, Reset erases it.
- The version is at the top of the app, next to its name. If the pool runs another one, that is there too. Help shows this guide.
- Terminal: `alpinesimpool pools`, `start`, `stop`, `connect claude`, `connect cursor`. `alpinesimpool help` lists everything.
- Pools run in the background without the app and start again at login, until they are stopped. They share one process and one port.
- The configuration of the first one is `~/Library/Application Support/alpinesimpool/config/pool.json`, those of new ones are in the folder `pools` next to it. The log is `~/Library/Logs/alpinesimpool.log`.
- After connecting an agent, restart it. Disconnect is in Setup, or `alpinesimpool disconnect claude`.

"""#
}
