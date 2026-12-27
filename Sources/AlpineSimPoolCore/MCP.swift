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
                let now = (try? quick(api(for: named)).status(source: sourceMCP)).map(AgentGuide.now) ?? "The pool does not answer now. If the user wants it on, call pool_start. They can also press Start Pool in the AlpineSimPool app or run: alpinesimpool start"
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
        alpinesimpool lends slim iOS simulators on this Mac to coding agents. Call pool_checkout with an owner name of your own; it returns a usable simulator. Use the sim_ tools or its UDID, and end with pool_release, passing the session and lease from the checkout. \
        One owner holds one simulator. If pool_status has leaseMinutes, a lease without a pool command for that long ends by itself; checking out again with the same owner keeps it. \
        This Mac can run several pools: pool_list shows them, and the other tools take one as pool. Without it they use the pool this server is connected to. \
        pool_start switches a pool on, pool_stop off. pool_stop, pool_down, pool_shutdown and pool_prune also affect other agents: call all of these only when the user asks for that. Do not boot, shut down, erase or delete simulators with simctl, and do not open Simulator.app. \
        For anything else about using, setting up or fixing the pool, also questions of the user, call pool_help.
        """,
    ]
}

private var leaseInput: [String: Any] { str("The lease value from pool_checkout. It is refused once that lease has ended.") }

/// Every tool that works on one pool takes its name.
func toolDefs() -> [[String: Any]] {
    let pool = str("Optional: the pool to use, from pool_list. Without it, the pool this server is connected to. A session belongs to one pool: pass the same here as at its checkout.")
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
        tool("pool_help", "How to use, set up and fix the pool, and what this pool offers now: its slots, how many simulators are free, when leases end. Works while the pool is off. Call it when you are unsure, when a pool command fails, or when the user asks how something about the pool works.", [
            "topic": ["type": "string", "enum": AgentGuide.topics, "description": "Optional: only this section."],
        ], []),
        tool("pool_list", "Every pool of this Mac, on or off, with its name and address. A pool has simulators, slots and limits of its own. Works while all are off.", [:], []),
        tool("pool_start", "Switch a pool on, also while others run: they share one process and one port, and are not disturbed. It comes back after a login until it is stopped. Returns once the pool answers; its simulators boot after that, and pool_checkout waits for them. Harmless when it is on already. Only when the user asks for it: a pool that is off was switched off on purpose.", [
            "pool": str("The name of the pool, from pool_list. Without it, the pool this server is connected to."),
            "create": ["type": "boolean", "description": "Make a new pool of this name, with one iPhone. Only when the user wants a new one."],
        ], []),
        tool("pool_stop", "Switch a pool off: its simulators shut down and every lease on them ends, also those of other agents. Apps and data are kept, and other pools go on. Only when the user asks for exactly this.", [
            "pool": str("The name of the pool, from pool_list."),
        ], ["pool"]),
        tool("pool_up", "Start every simulator that should be running. Harmless to repeat, and not needed before a checkout. Returns when they are usable, which can take minutes the first time. Xcode 27 shows them in Device Hub.", [:], []),
        tool("pool_checkout", "Borrow a simulator. Returns when it is usable, with its session id, udid and lease. An owner that already has one gets the same lease again, which keeps it alive.", [
            "owner": str("A name that is yours alone, such as the project and task."),
            "slot": str("Optional: a slot id from pool_status. Without it you get the one you already hold, or one of the first slot."),
        ], ["owner"]),
        tool("pool_release", "Give your simulator back. It stays booted and keeps its installed apps; it restarts only if its profile was changed during the lease.", [
            "session": str("Session id or UDID."),
            "lease": str("The lease value from pool_checkout. A retry after the lease has ended then cannot end somebody else's."),
        ], ["session", "lease"]),
        tool("sim_reset", "Erase your leased simulator: apps, data and settings are gone, as on a new one. It keeps the lease. If it was running, it is booted again when this returns, which takes about as long as a first boot; if not, check out again to start it.", [
            "session": str("Session id or UDID."),
            "lease": str("The lease value from pool_checkout."),
        ], ["session", "lease"]),
        tool("pool_status", "The slots, limits and every simulator with its state, owner and largest processes. state is ready (free), busy (in use), creating, stopped or failed. leaseMinutes is there when unused leases end. Memory is measured when ramMeasured is true, otherwise estimated.", [:], []),
        tool("pool_down", "Delete ALL simulators of the pool with their apps and data, also those other agents are using. Only when the user asks for exactly this.", [:], []),
        tool("pool_shutdown", "Shut down ALL simulators of the pool and end every lease, also those of other agents. Their apps and data are kept. Only when the user asks for exactly this.", [:], []),
        tool("pool_prune", "Delete the simulators that are stopped and free, with their apps and data, to get disk space back. Only when the user asks for it.", [:], []),
        tool("sim_install_app", "xcrun simctl install <udid> <appPath> on a booted lease.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "appPath": str("Path to the .app bundle."),
        ], ["session", "lease", "appPath"]),
        tool("sim_launch_app", "xcrun simctl launch <udid> <bundleID> on a booted lease.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "bundleID": str("Bundle identifier."),
        ], ["session", "lease", "bundleID"]),
        tool("sim_screenshot", "The current screen as a PNG.", ["session": str("Session id or UDID."), "lease": leaseInput], ["session", "lease"]),
        tool("sim_open_url", "xcrun simctl openurl <udid> <url> on a booted lease.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "url": str("Absolute URL, including the scheme."),
        ], ["session", "lease", "url"]),
        tool("sim_list_profiles", "The categories of iOS services a slot can allow or switch off, with what stops working without them. Megabyte figures are not additive.", [:], []),
        tool("sim_install_widget", "Install and launch a WidgetKit host app. Fails when the profile of the simulator switches widgets off (mode on without widgets in except or com.apple.chronod in keep). Home Screen placement stays unverified; the result lists disabled.plist, chronod, and SpringBoard checks.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "appPath": str("Path to the host .app."),
            "bundleID": str("Bundle id of the containing app."),
        ], ["session", "lease", "appPath", "bundleID"]),
        tool("sim_set_orientation", "xcrun devicectl device orientation set --device <udid> <portrait|portraitUpsideDown|landscapeLeft|landscapeRight>.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "orientation": str("portrait, portraitUpsideDown, landscapeLeft, or landscapeRight."),
        ], ["session", "lease", "orientation"]),
        tool("sim_display_info", "xcrun devicectl device info displays --device <udid> --json-output -.", ["session": str("Session id or UDID."), "lease": leaseInput], ["session", "lease"]),
        tool("sim_biometrics", "xcrun devicectl device simulate biometrics --success|--failure, on whichever sensor the device has. Biometrics must be enrolled on the simulator.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "kind": str("Optional: faceID or touchID. The device decides which sensor it has."),
            "match": ["type": "boolean", "description": "Whether the biometric attempt matches."],
        ], ["session", "lease", "match"]),
        tool("sim_memory_warning", "xcrun devicectl device process sendMemoryWarning --device <udid> --pid <pid> --json-output -.", [
            "session": str("Session id or UDID."),
            "lease": leaseInput,
            "pid": ["type": "integer", "description": "Process id of the app. pool_status lists only the largest processes."],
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
