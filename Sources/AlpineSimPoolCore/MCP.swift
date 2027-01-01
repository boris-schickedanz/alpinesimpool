import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public final class MCPServer {
    public let api: ControlAPI
    /// Starts, stops and finds the pools of this Mac. Nil for a mock.
    private let pools: PoolSwitch?

    /// Far more than any request needs; answers may be larger.
    static let maxMessage = 8 * 1_048_576

    public init(api: ControlAPI, pools: PoolSwitch? = nil) {
        self.api = api
        self.pools = pools
    }

    /// Read JSON-RPC from `input` until EOF. Responses go only to `output`.
    public func serve(input: FileHandle, output: FileHandle) {
        var buffer = Data()
        while true {
            let chunk = readAvailable(input.fileDescriptor)
            if chunk.isEmpty {
                // The last line may lack its newline. A message with a declared
                // length is complete or it is not.
                if !hasLengthHeader(buffer) { buffer.append(10) }
            } else {
                buffer.append(chunk)
            }
            while let message = pop(&buffer) {
                if let response = dispatch(message.payload) {
                    write(output, framing: message.framing, payload: response)
                }
            }
            if chunk.isEmpty { break }
            if buffer.count > Self.maxMessage {
                if let response = encode(id: NSNull(), result: nil, error: (-32600, "message too large")) {
                    write(output, framing: "ndjson", payload: response)
                }
                break
            }
        }
        if output.fileDescriptor > 2 {
            try? output.close()
        }
    }

    private func dispatch(_ payload: Data) -> Data? {
        if let first = payload.first, first == UInt8(ascii: "[") {
            return encode(id: NSNull(), result: nil, error: (-32600, "batches are not supported"))
        }
        guard let object = try? JSONSerialization.jsonObject(with: payload), let request = object as? [String: Any] else {
            return encode(id: NSNull(), result: nil, error: (-32700, "parse error"))
        }
        let id = request["id"]
        let note = id == nil || id is NSNull
        let method = request["method"] as? String ?? ""
        switch method {
        case "initialize":
            return note ? nil : encode(id: id, result: initialize(request["params"]), error: nil)
        case "ping":
            return note ? nil : encode(id: id, result: [String: Any](), error: nil)
        case "notifications/initialized", "notifications/cancelled":
            return nil
        case "tools/list":
            return note ? nil : encode(id: id, result: ["tools": toolDefs()], error: nil)
        case "tools/call":
            if note { return nil }
            return encode(id: id, result: toolsCall(request["params"]), error: nil)
        default:
            if note { return nil }
            return encode(id: id, result: nil, error: (-32601, "method not found: \(method)"))
        }
    }

    private func toolsCall(_ params: Any?) -> Any {
        guard let params = params as? [String: Any] else {
            return toolError("invalid params")
        }
        let name = params["name"] as? String ?? ""
        if name.isEmpty { return toolError("tool name is required") }
        let arguments: [String: Any]
        if let object = params["arguments"] as? [String: Any] {
            arguments = object
        } else {
            arguments = [:]
        }
        return invoke(name, arguments)
    }

    /// Help must not wait for a pool that hangs, as a checkout does.
    private func quick(_ api: ControlAPI) -> ControlAPI {
        (api as? DaemonClient).map { DaemonClient(base: $0.base, timeout: 10) } ?? api
    }

    /// The pool this server is connected to, or the one a call names.
    private func api(for pool: String) throws -> ControlAPI {
        if pool.isEmpty { return api }
        return try switches().api(for: pool)
    }

    private func switches() throws -> PoolSwitch {
        guard let pools else { throw PoolError.failed("this server has a single pool, which cannot be started or stopped") }
        return pools
    }

    private func start(_ name: String, create: Bool) throws -> Any {
        let pools = try switches()
        let name = name.isEmpty ? pools.name(of: (api as? DaemonClient)?.base) : name
        if let own = (api as? PoolService)?.config.fleet.id, own == name ?? DefaultPool.fleetID {
            throw PoolError.failed("this MCP server runs the pool \(own) itself, so it is on. To share it, connect the agent with: alpinesimpool connect claude")
        }
        let pool = try pools.start(name: name, create: create)
        return toolObject(["pool": pool.fleetID, "on": true, "url": pool.url.absoluteString, "note": "Its simulators boot now; pool_checkout waits for them."])
    }

    private func stop(_ name: String) throws -> Any {
        if name.isEmpty { throw PoolError.invalid("pool is required: pool_list names those that run") }
        let stopped = try switches().stop(name: name, source: sourceMCP)
        return toolObject(["pool": name, "on": false, "note": stopped.isEmpty ? "It was off already." : "Its simulators are shut down and kept for the next start."])
    }

    private func invoke(_ name: String, _ arguments: [String: Any]) -> Any {
        // Without it a command would reach whoever has the simulator now.
        let lease = str(arguments, "lease")
        if lease.isEmpty, name == "pool_release" || name.hasPrefix("sim_") && name != "sim_list_profiles" {
            return toolError("lease is required: pass the value pool_checkout returned")
        }
        let named = str(arguments, "pool")
        do {
            switch name {
            case "pool_list":
                return toolText(try switches().pools())
            case "pool_start":
                return try start(named, create: flag(arguments, "create", default: false))
            case "pool_stop":
                return try stop(named)
            default:
                break
            }
            // The guide helps most when the pool does not answer.
            if name == "pool_help" {
                let now = (try? quick(api(for: named)).status(source: sourceMCP)).map(AgentGuide.now) ?? "The pool does not answer right now. Ask the user before calling pool_start (or running `alpinesimpool start` / clicking Start Pool in AlpineSimPool)."
                return ["content": [["type": "text", "text": now + "\n\n" + AgentGuide.text(topic: str(arguments, "topic"))]]]
            }
            let api = try api(for: named)
            switch name {
            case "pool_up":
                return toolText(try api.up(source: sourceMCP))
            case "pool_checkout":
                return toolText(try api.checkout(source: sourceMCP, owner: str(arguments, "owner"), slot: str(arguments, "slot")))
            case "pool_release":
                return toolText(try api.release(source: sourceMCP, id: str(arguments, "session"), lease: lease))
            case "sim_reset":
                return toolText(try api.reset(source: sourceMCP, id: str(arguments, "session"), lease: lease))
            case "pool_status":
                return toolText(try api.status(source: sourceMCP))
            case "pool_down":
                return toolText(try api.down(source: sourceMCP))
            case "pool_shutdown":
                return toolText(try api.shutdown(source: sourceMCP))
            case "pool_prune":
                return toolText(try api.prune(source: sourceMCP))
            case "sim_install_app":
                try api.install(source: sourceMCP, session: str(arguments, "session"), lease: lease, appPath: str(arguments, "appPath"))
                return toolObject(["session": str(arguments, "session"), "appPath": str(arguments, "appPath"), "installed": true])
            case "sim_launch_app":
                try api.launch(source: sourceMCP, session: str(arguments, "session"), lease: lease, bundleID: str(arguments, "bundleID"))
                return toolObject(["session": str(arguments, "session"), "bundleID": str(arguments, "bundleID"), "launched": true])
            case "sim_screenshot":
                let png = try api.screenshot(source: sourceMCP, session: str(arguments, "session"), lease: lease)
                return [
                    "content": [
                        ["type": "text", "text": "screenshot \(str(arguments, "session")) (\(png.count) bytes)"],
                        ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"],
                    ],
                ]
            case "sim_open_url":
                try api.openURL(source: sourceMCP, session: str(arguments, "session"), lease: lease, url: str(arguments, "url"))
                return toolObject(["session": str(arguments, "session"), "url": str(arguments, "url"), "opened": true])
            case "sim_list_profiles":
                return toolText(try api.profiles(source: sourceMCP))
            case "sim_install_widget":
                return toolText(try api.installWidget(source: sourceMCP, session: str(arguments, "session"), lease: lease, appPath: str(arguments, "appPath"), bundleID: str(arguments, "bundleID")))
            case "sim_set_orientation":
                try api.setOrientation(source: sourceMCP, session: str(arguments, "session"), lease: lease, orientation: str(arguments, "orientation"))
                return toolObject(["session": str(arguments, "session"), "orientation": str(arguments, "orientation"), "ok": true])
            case "sim_display_info":
                let info = try api.displayInfo(source: sourceMCP, session: str(arguments, "session"), lease: lease)
                let object = (try? JSONSerialization.jsonObject(with: info)) ?? [:]
                return toolObject(object)
            case "sim_biometrics":
                try api.biometrics(source: sourceMCP, session: str(arguments, "session"), lease: lease, kind: str(arguments, "kind"), match: flag(arguments, "match", default: true))
                return toolObject(["session": str(arguments, "session"), "kind": str(arguments, "kind"), "match": flag(arguments, "match", default: true), "ok": true])
            case "sim_memory_warning":
                try api.memoryWarning(source: sourceMCP, session: str(arguments, "session"), lease: lease, pid: integer(arguments, "pid"))
                return toolObject(["session": str(arguments, "session"), "pid": integer(arguments, "pid"), "ok": true])
            default:
                return toolError("unknown tool \(name)")
            }
        } catch PoolError.notFound where pools != nil {
            let place = named.isEmpty ? "the pool this server is connected to; if you named another pool at the checkout, pass it as pool here too" : "the pool \(named)"
            return toolError("session not found in \(place)")
        } catch let failure as WidgetFailure {
            return toolError(failure.message, result: try? JSON.object(failure.result))
        } catch {
            return toolError("\(error)")
        }
    }
}

private struct Frame {
    var framing: String
    var payload: Data
}

/// Returns as soon as any input is there; empty means end of input.
/// `FileHandle.readData(ofLength:)` waits for the full length on a pipe, and a
/// client that waits for an answer never sends that much.
private func readAvailable(_ fd: Int32) -> Data {
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        return count > 0 ? Data(buffer.prefix(count)) : Data()
    }
}

private let lengthHeader = "content-length:"

private func hasLengthHeader(_ buffer: Data) -> Bool {
    String(decoding: buffer.prefix(lengthHeader.utf8.count), as: UTF8.self).lowercased() == lengthHeader
}

/// Takes one message off the buffer, or nil when none is complete. MCP stdio is
/// one JSON message per line; Content-Length framing is accepted as well.
private func pop(_ buffer: inout Data) -> Frame? {
    // Rebased, so that offsets count from zero again.
    buffer = Data(buffer.drop(while: { $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }))
    if !hasLengthHeader(buffer) {
        guard let newline = buffer.firstIndex(of: 10) else { return nil }
        let payload = buffer.subdata(in: 0..<newline)
        buffer.removeSubrange(0...newline)
        return Frame(framing: "ndjson", payload: payload)
    }
    guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let header = String(decoding: buffer.subdata(in: lengthHeader.utf8.count..<headerEnd.lowerBound), as: UTF8.self)
    let digits = header.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
    guard let length = Int(digits), length >= 0 else {
        buffer.removeSubrange(0..<headerEnd.upperBound)
        return Frame(framing: "lsp", payload: Data())
    }
    let body = headerEnd.upperBound
    guard buffer.count - body >= length else { return nil }
    let payload = buffer.subdata(in: body..<(body + length))
    buffer.removeSubrange(0..<(body + length))
    return Frame(framing: "lsp", payload: payload)
}

private func write(_ output: FileHandle, framing: String, payload: Data) {
    if framing == "lsp" {
        output.write(Data("Content-Length: \(payload.count)\r\n\r\n".utf8) + payload)
        return
    }
    // One write, so that a reader never sees a message without its newline.
    output.write(payload + Data("\n".utf8))
}

private func encode(id: Any?, result: Any?, error: (Int, String)?) -> Data? {
    var object: [String: Any] = ["jsonrpc": "2.0"]
    object["id"] = id ?? NSNull()
    if let error {
        object["error"] = ["code": error.0, "message": error.1]
    } else {
        object["result"] = result ?? NSNull()
    }
    return try? JSONSerialization.data(withJSONObject: object)
}

private func initialize(_ params: Any?) -> [String: Any] {
    let requested = ((params as? [String: Any])?["protocolVersion"] as? String) ?? ""
    let known = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
    let version = known.contains(requested) ? requested : "2024-11-05"
    return [
        "protocolVersion": version,
        "capabilities": ["tools": ["listChanged": false]],
        "serverInfo": ["name": "alpinesimpool", "version": AlpineSimPool.version],
        "instructions": """
        alpinesimpool manages a local warm pool of daemon-slimmed iOS simulators. Call pool_checkout with a unique task-scoped owner string to lease a ready simulator; capture id (session), udid, and lease. Drive the device with sim_* tools or xcodebuild (-destination "platform=iOS Simulator,id=<udid>" -parallel-testing-enabled NO), and always call pool_release(session, lease) when done, including after errors. \
        Each owner holds at most one lease per pool. If pool_status reports leaseMinutes, leases without pool API calls expire after that window; re-call pool_checkout with the same owner as a keepalive during long xcodebuild runs. \
        Multiple pools may run on this host (pool_list); omit pool for the default connected pool, or pass the same pool name on checkout and every subsequent call for that session. \
        Never run simctl create/clone/boot/shutdown/erase/delete or open Simulator.app. Never call pool_start, pool_stop, pool_down, pool_shutdown, or pool_prune unless explicitly instructed by the user, as fleet-wide actions disrupt concurrent agents. \
        Call pool_help for full operational documentation, stripped-daemon diagnostics, and live pool state.
        """,
    ]
}

private var leaseInput: [String: Any] { str("Lease token returned by pool_checkout. Rejected once the lease expires or is released.") }

/// Every tool that works on one pool takes its name.
func toolDefs() -> [[String: Any]] {
    let pool = str("Optional pool name from pool_list. Defaults to the pool this MCP server is connected to. Must match the pool used at pool_checkout.")
    return allTools().map { definition in
        guard var schema = definition["inputSchema"] as? [String: Any], var properties = schema["properties"] as? [String: Any],
              properties["pool"] == nil, !["pool_list", "sim_list_profiles"].contains(definition["name"] as? String) else { return definition }
        var definition = definition
        properties["pool"] = pool
        schema["properties"] = properties
        definition["inputSchema"] = schema
        return definition
    }
}

private func allTools() -> [[String: Any]] {
    [
        tool("pool_help", "Return live pool status (slots, free/busy counts, lease timeout) and operational documentation for using, troubleshooting, and configuring alpinesimpool. Works even when the pool is offline.", [
            "topic": ["type": "string", "enum": AgentGuide.topics, "description": "Optional section heading to filter the guide."],
        ], []),
        tool("pool_list", "List all pools registered on this Mac, their on/off states, and loopback URLs. Works when all pools are stopped.", [:], []),
        tool("pool_start", "Start a background pool under launchd without disturbing other running pools. Returns once the HTTP daemon responds; warm simulators boot asynchronously and pool_checkout waits for readiness. Idempotent if already running. Call only when requested by the user.", [
            "pool": str("Pool name from pool_list. Defaults to the pool this server is connected to."),
            "create": ["type": "boolean", "description": "Create a new single-iPhone pool with this name. Use only when the user explicitly requests a new pool."],
        ], []),
        tool("pool_stop", "Shut down all simulators in the named pool, terminate all active leases (including other agents' leases), and disable the pool while preserving installed app data. Other pools continue running. Call only when explicitly requested by the user.", [
            "pool": str("Pool name from pool_list."),
        ], ["pool"]),
        tool("pool_up", "Boot warm simulators up to each slot's configured count. Idempotent and unnecessary before pool_checkout. Blocks until booted devices are ready (cold creation can take minutes). Xcode 27 displays simulators in Device Hub.", [:], []),
        tool("pool_checkout", "Lease a booted, ready simulator. Blocks until simctl bootstatus succeeds and returns session id, udid, and lease token. Calling again with an owner that already holds a lease returns the same lease and refreshes its idle timer.", [
            "owner": str("Unique identifier for your agent instance or task (e.g., '<repo>-<task>')."),
            "slot": str("Optional slot id from pool_status. Defaults to your existing lease if present, otherwise the pool's first slot."),
        ], ["owner"]),
        tool("pool_release", "Release a simulator lease. The simulator stays booted with installed apps intact unless its slimming profile was modified during the lease (which triggers a reboot back to the slot default).", [
            "session": str("Session id or simulator UDID."),
            "lease": str("Lease token from pool_checkout. Prevents late retries from releasing a subsequent tenant's lease."),
        ], ["session", "lease"]),
        tool("sim_reset", "Factory-reset your leased simulator via simctl erase, wiping all apps, data, and settings while retaining your lease. Re-applies disabled.plist and reboots if the device was running (cold-boot latency).", [
            "session": str("Session id or simulator UDID."),
            "lease": str("Lease token from pool_checkout."),
        ], ["session", "lease"]),
        tool("pool_status", "Inspect configured slots, capacity limits, optional leaseMinutes idle timeout, and per-session state (ready, busy, creating, stopped, failed), owner, RAM footprint (measured when ramMeasured is true), and top processes.", [:], []),
        tool("pool_down", "DESTRUCTIVE: Delete ALL cloned simulators and their data across the entire pool, terminating active leases held by other agents. Call only when explicitly requested by the user.", [:], []),
        tool("pool_shutdown", "Shut down ALL simulators in the pool and terminate every active lease (preserving disk state). Disrupts other agents. Call only when explicitly requested by the user.", [:], []),
        tool("pool_prune", "Delete stopped, unleased simulators and their data to reclaim disk space. Call only when requested by the user.", [:], []),
        tool("sim_install_app", "Install a simulator .app bundle (`xcrun simctl install <udid> <appPath>`) on your leased simulator.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "appPath": str("Filesystem path to the .app bundle built for iphonesimulator."),
        ], ["session", "lease", "appPath"]),
        tool("sim_launch_app", "Launch an installed app (`xcrun simctl launch <udid> <bundleID>`) on your leased simulator.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "bundleID": str("App bundle identifier."),
        ], ["session", "lease", "bundleID"]),
        tool("sim_screenshot", "Capture the current simulator display as a PNG image.", ["session": str("Session id or simulator UDID."), "lease": leaseInput], ["session", "lease"]),
        tool("sim_open_url", "Open a URL or deep link (`xcrun simctl openurl <udid> <url>`) on your leased simulator.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "url": str("Full URL including scheme."),
        ], ["session", "lease", "url"]),
        tool("sim_list_profiles", "List the daemon slimming categories, launchd labels, and subsystems affected when each category is disabled. Category memory estimates are not additive.", [:], []),
        tool("sim_install_widget", "Install and launch a WidgetKit host app after verifying that the session's slimming profile keeps widgets enabled (mode auto/off, widgets in except, or com.apple.chronod in keep). Home Screen placement remains unverified; returns disabled.plist, chronod, and SpringBoard verification commands.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "appPath": str("Filesystem path to the host .app bundle."),
            "bundleID": str("Bundle identifier of the host app."),
        ], ["session", "lease", "appPath", "bundleID"]),
        tool("sim_set_orientation", "Set device orientation via `xcrun devicectl device orientation set --device <udid> <orientation>`.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "orientation": str("portrait, portraitUpsideDown, landscapeLeft, or landscapeRight."),
        ], ["session", "lease", "orientation"]),
        tool("sim_display_info", "Query display metrics via `xcrun devicectl device info displays --device <udid> --json-output -`.", ["session": str("Session id or simulator UDID."), "lease": leaseInput], ["session", "lease"]),
        tool("sim_biometrics", "Simulate a Face ID or Touch ID match/mismatch via `xcrun devicectl device simulate biometrics --success|--failure`. Requires biometric enrollment on the simulator.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "kind": str("Optional sensor hint: faceID or touchID (hardware capability determines sensor used)."),
            "match": ["type": "boolean", "description": "True for biometric match (--success), false for mismatch (--failure)."],
        ], ["session", "lease", "match"]),
        tool("sim_memory_warning", "Send a simulated low-memory notification to a process via `xcrun devicectl device process sendMemoryWarning --device <udid> --pid <pid>`.", [
            "session": str("Session id or simulator UDID."),
            "lease": leaseInput,
            "pid": ["type": "integer", "description": "Target process PID inside the simulator (pool_status lists top processes by footprint)."],
        ], ["session", "lease", "pid"]),
    ]
}

private func tool(_ name: String, _ description: String, _ properties: [String: Any], _ required: [String]) -> [String: Any] {
    var schema: [String: Any] = [
        "type": "object",
        "properties": properties,
        "additionalProperties": false,
    ]
    if !required.isEmpty { schema["required"] = required }
    return ["name": name, "description": description, "inputSchema": schema]
}

private func str(_ description: String) -> [String: Any] {
    ["type": "string", "description": description]
}

private func str(_ arguments: [String: Any], _ key: String) -> String {
    arguments[key] as? String ?? ""
}

private func flag(_ arguments: [String: Any], _ key: String, default fallback: Bool) -> Bool {
    if let value = arguments[key] as? Bool { return value }
    if let value = arguments[key] as? NSNumber { return value.boolValue }
    return fallback
}

private func integer(_ arguments: [String: Any], _ key: String) -> Int {
    if let value = arguments[key] as? Int { return value }
    if let value = arguments[key] as? NSNumber { return value.intValue }
    return 0
}

private func toolText<T: Encodable>(_ value: T) -> Any {
    (try? JSON.object(value)).map { toolObject($0) } ?? toolError("encode failed")
}

private func toolObject(_ value: Any) -> Any {
    ["content": [["type": "text", "text": JSON.pretty(value)]]]
}

private func toolError(_ message: String, result: Any? = nil) -> Any {
    var body: [String: Any] = ["error": message]
    if let result { body["result"] = result }
    return [
        "content": [["type": "text", "text": JSON.pretty(body)]],
        "isError": true,
    ]
}
