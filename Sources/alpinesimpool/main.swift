import AlpineSimPoolCore
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

let usageText = """
alpinesimpool \(AlpineSimPool.version) — warm pool of slimmed iOS simulators

  alpinesimpool start
  alpinesimpool pool checkout --owner me
  alpinesimpool connect claude

Start here
  doctor                        check that this Mac can run simulators
  start [name]                  run a pool in the background, also after login. Others
                                that run go on: all share one port
                                (--new makes one, --config takes one from a file)
  stop [name]                   shut its simulators down and switch it off (--all)
  pools                         list the pools and their addresses
  ui                            watch the pools in this terminal, and start, shut down,
                                release and reset simulators with single keys (--pool)
  connect claude|cursor         let a coding agent use the pool
  disconnect claude|cursor      undo that

Use the pool
  pool up                       fill the warm fleet, or one slot (--slot)
  guide                         how an agent uses the pool, for CLAUDE.md or AGENTS.md
  pool checkout                 lease a simulator (--owner, --slot)
  pool release                  return a lease (--session, --lease)
  pool reset                    erase a simulator's apps and data (--session, --lease)
  pool status                   print the fleet
  pool services                 what really runs on a simulator (--session)
  pool down                     delete all simulators, also those in use
  pool shutdown                 shut all down and end their leases, or one slot's (--slot)
  slim on                       re-apply a profile (--session, --lease, --except, --keep)
  slim off                      clear slimming (--session, --lease)
  slim list                     list embedded categories
  slim profiles                 list embedded categories
  prune                         delete simulators that are stopped and free

Run it yourself
  serve                         the pool in this terminal, until you stop it
                                (--listen, --no-warm, --take-over)
  mcp                           JSON-RPC 2.0 MCP server on stdio
  version

With several pools, --pool <name> says which one a command or an agent uses.
Without --config, commands use pool.json in this folder, or else the pool that
start and the app use (~/Library/Application Support/alpinesimpool/config/pool.json).
start, stop and connect always mean the latter. If the pool of that configuration runs,
commands go to it; --daemon <url> names any other one.

--mock uses the in-memory backend. Without it, commands call xcrun simctl and
xcrun devicectl. Slimming writes disabled.plist itself; no simslim binary is required.
The fleet is remembered between runs, so simulators stay booted when a command or
serve exits; pool down deletes them. One process manages a fleet at a time.
The server binds to loopback only and answers only the user who started it. Xcode 27 uses Device Hub; this tool never opens Simulator.app.

"""

@main
enum AlpineSimPoolCLI {
    static func main() {
        let code = CLI.run(Array(CommandLine.arguments.dropFirst()))
        exit(Int32(code))
    }
}

enum CLI {
    static func run(_ args: [String]) -> Int {
        if args.isEmpty || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
            FileHandle.standardOutput.write(Data(usageText.utf8))
            return 0
        }
        if args[0] == "version" || args[0] == "--version" {
            print(AlpineSimPool.version)
            return 0
        }
        let parsed = Options.parse(args)
        if parsed.code >= 0 { return parsed.code }
        let words = parsed.words
        guard let name = words.first else {
            fail("unknown command\n\n\(usageText)")
            return 2
        }
        switch name {
        case "serve":
            if words.count != 1 { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return serve(parsed.options)
        case "mcp":
            if words.count != 1 { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return mcp(parsed.options)
        case "pool":
            guard words.count == 2 else { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return call(words[1], parsed.options)
        case "slim":
            guard words.count == 2 else { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return call("slim-\(words[1])", parsed.options)
        case "start", "stop", "doctor", "pools":
            guard words.count == 1 || words.count == 2 && ["start", "stop"].contains(name) else { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return setup(name, words.count == 2 ? words[1] : nil, parsed.options)
        case "ui":
            if words.count != 1 { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return ui(parsed.options)
        case "guide":
            print(AgentGuide.text(topic: words.dropFirst().joined(separator: " ")), terminator: "")
            return 0
        case "connect", "disconnect":
            guard words.count == 2, let client = AgentClient(rawValue: words[1]) else {
                fail("say which agent: \(name) \(AgentClient.allCases.map(\.rawValue).joined(separator: " or "))")
                return 2
            }
            return connect(client, name == "connect", parsed.options)
        case "prune":
            if words.count != 1 { fail("unknown command \"\(words.joined(separator: " "))\"\n\n\(usageText)"); return 2 }
            return call("prune", parsed.options)
        default:
            fail("unknown command \"\(name)\"\n\n\(usageText)")
            return 2
        }
    }

    private static func serve(_ options: Options) -> Int {
        do {
            // Every start has a new key. The mock has nothing to protect.
            let key = options.mock ? nil : UUID().uuidString + UUID().uuidString
            let host: PoolHost, listen: String
            if options.all {
                if !options.config.isEmpty || !options.listen.isEmpty || options.mock || options.takeOver { throw PoolError.invalid("serve --all takes its pools and its address from: alpinesimpool start") }
                let registry = PoolRegistry()
                let place = try registry.place()
                listen = place.listen
                host = PoolHost(primary: place.primary, key: key, registry: registry, warms: !options.noWarm) { try open($0, path: $1) }
                guard try host.openRegistered() else {
                    fail("no pool is switched on")
                    return 0
                }
            } else {
                let (service, store) = try openService(options)
                listen = service.config.listen
                host = PoolHost(primary: service.config.fleet.id, key: key, warms: !options.noWarm) { try open($0, path: $1) }
                host.add(service, store: store)
            }
            let server = try host.serve(at: listen)
            Thread.detachNewThread {
                while true {
                    Thread.sleep(forTimeInterval: 60)
                    host.expireLeases()
                }
            }
            FileHandle.standardError.write(Data("listening on \(server.url)\n".utf8))
            let sem = DispatchSemaphore(value: 0)
            // The answer to the request that stopped it must still get out.
            host.onEmpty = { DispatchQueue.global().asyncAfter(deadline: .now() + 1) { sem.signal() } }
            #if canImport(Glibc)
            _ = Glibc.signal(SIGINT, SIG_IGN)
            _ = Glibc.signal(SIGTERM, SIG_IGN)
            #else
            _ = Darwin.signal(SIGINT, SIG_IGN)
            _ = Darwin.signal(SIGTERM, SIG_IGN)
            #endif
            let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            interrupt.setEventHandler { sem.signal() }
            terminate.setEventHandler { sem.signal() }
            interrupt.resume()
            terminate.resume()
            sem.wait()
            server.stop()
            // launchd waits 20 seconds before it kills.
            host.settleDown(within: 15)
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func mcp(_ options: Options) -> Int {
        do {
            let api = try openAPI(options)
            let server = MCPServer(api: api, pools: options.mock ? nil : pools)
            server.serve(input: .standardInput, output: .standardOutput)
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func ui(_ options: Options) -> Int {
        do {
            let source: Console.Source
            if options.mock {
                let service = try openService(options).service
                _ = try service.up(source: sourceCLI)
                source = .inside(service)
            } else if !options.daemon.isEmpty, options.pool.isEmpty {
                guard let url = URL(string: options.daemon), url.host != nil else { throw PoolError.invalid("bad daemon url") }
                source = try .daemon(url)
            } else {
                if !options.pool.isEmpty, try !pools.pools().contains(where: { $0.id == options.pool }) {
                    throw PoolError.invalid("there is no pool named \(options.pool)")
                }
                source = .all(pools)
            }
            try Console(source: source, pool: options.pool.isEmpty ? nil : options.pool).run()
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func call(_ name: String, _ options: Options) -> Int {
        let known = ["up", "checkout", "release", "reset", "services", "status", "down", "shutdown", "prune", "slim-on", "slim-off", "slim-list", "slim-profiles"]
        if !known.contains(name) {
            fail("unknown command \"\(name)\"\n\n\(usageText)")
            return 2
        }
        if name == "slim-list" || name == "slim-profiles" {
            emit(ProfileList.builtIn)
            return 0
        }
        do {
            let api = try openAPI(options)
            switch name {
            case "up":
                emit(try api.up(source: sourceCLI, slot: options.slot))
            case "checkout":
                emit(try api.checkout(source: sourceCLI, owner: options.owner, slot: options.slot))
            case "release":
                emit(try api.release(source: sourceCLI, id: options.session.isEmpty ? options.udid : options.session, lease: options.lease))
            case "reset":
                emit(try api.reset(source: sourceCLI, id: options.session.isEmpty ? options.udid : options.session, lease: options.lease))
            case "services":
                emit(try api.services(source: sourceCLI, session: options.session.isEmpty ? options.udid : options.session))
            case "status":
                emit(try api.status(source: sourceCLI))
            case "down":
                emit(try api.down(source: sourceCLI))
            case "shutdown":
                emit(try api.shutdown(source: sourceCLI, slot: options.slot))
            case "prune":
                if options.disk {
                    fail("disk clean is not part of alpinesimpool")
                    return 2
                }
                emit(try api.prune(source: sourceCLI))
            case "slim-on":
                let id = options.session.isEmpty ? options.udid : options.session
                let mode = options.mode.isEmpty ? "on" : options.mode
                emit(try api.slim(source: sourceCLI, session: id, lease: options.lease, mode: mode, except: options.except, keep: options.keep))
            case "slim-off":
                let id = options.session.isEmpty ? options.udid : options.session
                emit(try api.slim(source: sourceCLI, session: id, lease: options.lease, mode: "off", except: [], keep: []))
            default:
                return 2
            }
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func openAPI(_ options: Options) throws -> ControlAPI {
        if !options.pool.isEmpty { return try pools.api(for: options.pool) }
        if !options.daemon.isEmpty {
            guard let url = URL(string: options.daemon) else { throw PoolError.invalid("bad daemon url") }
            return DaemonClient(base: url)
        }
        if !options.mock, let path = try configPath(options) {
            let config = try PoolConfig.load(path: path, mock: false, trusted: !options.config.isEmpty || path != Self.localConfig)
            if let running = PoolDiscovery.find(fleet: config.fleet.id, listen: config.listen) {
                return DaemonClient(base: running.url)
            }
        }
        return try openService(options).service
    }

    // MARK: - setup

    /// This program. launchd and the agents need its real place.
    private static var executable: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }

    private static var pools: PoolSwitch { PoolSwitch(executable: executable) }

    private static func setup(_ name: String, _ poolName: String?, _ options: Options) -> Int {
        do {
            switch name {
            case "doctor":
                return report(Preflight.run()) ? 0 : 1
            case "start":
                let pool: RunningPool
                if !options.config.isEmpty {
                    if poolName != nil || options.new { throw PoolError.invalid("--config names the pool; pass no name and no --new with it") }
                    pool = try PoolAgent().start(executable: executable, config: URL(fileURLWithPath: options.config))
                } else {
                    if options.new, poolName == nil { throw PoolError.invalid("give the new pool a name: alpinesimpool start <name> --new") }
                    if options.new || poolName == nil && !DefaultPool.exists() {
                        guard report(Preflight.run()) else { return 1 }
                    }
                    pool = try pools.start(name: poolName, create: options.new)
                }
                print("pool \(pool.fleetID) is running at \(pool.url.absoluteString)")
                print("It starts again when you log in. To end it: alpinesimpool stop \(pool.fleetID)")
                return 0
            case "pools":
                emit(try pools.pools())
                return 0
            default:
                if options.all, poolName != nil { throw PoolError.invalid("pass a name or --all, not both") }
                let stopped = try pools.stop(name: poolName, all: options.all, source: sourceCLI)
                if stopped.isEmpty { print(poolName.map { "the pool \($0) is off already" } ?? "no pool runs in the background") }
                for name in stopped { print("the pool \(name) is off") }
                return 0
            }
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func report(_ checks: [SetupCheck]) -> Bool {
        for check in checks {
            let mark = check.state == .ok ? "ok     " : check.state == .missing ? "missing" : "?      "
            print("\(mark)  \(check.title): \(check.detail)")
            if !check.fix.isEmpty { print("         run: \(check.fix)") }
        }
        return checks.allSatisfy { $0.state == .ok }
    }

    private static func connect(_ client: AgentClient, _ on: Bool, _ options: Options) -> Int {
        do {
            if !on {
                // What is removed does not depend on the pool.
                try AgentConnector(executable: executable, pool: URL(fileURLWithPath: "/")).disconnect(client)
                print("\(client.name) is disconnected")
                return 0
            }
            let pool: URL
            if !options.pool.isEmpty {
                guard try pools.pools().contains(where: { $0.id == options.pool }) else { throw PoolError.invalid("there is no pool named \(options.pool)") }
                pool = try PoolAgent().address(of: options.pool)
            } else if !options.daemon.isEmpty {
                guard let url = URL(string: options.daemon), url.host != nil else { throw PoolError.invalid("bad daemon url") }
                pool = url
            } else {
                let path = options.config.isEmpty ? DefaultPool.configURL().path : options.config
                guard FileManager.default.fileExists(atPath: path) else { throw PoolError.failed("there is no pool yet; run: alpinesimpool start") }
                let config = try PoolConfig.load(path: path, mock: false)
                // Where it runs counts, not where it should.
                if let url = PoolDiscovery.find(fleet: config.fleet.id, listen: config.listen)?.url {
                    pool = url
                } else {
                    pool = try PoolAgent().address(of: config.fleet.id)
                }
            }
            try AgentConnector(executable: executable, pool: pool).connect(client)
            print("\(client.name) uses the pool at \(pool.absoluteString) from its next start")
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func openService(_ options: Options) throws -> (service: PoolService, store: PoolStateStore?) {
        let path = try configPath(options)
        var config = try path.map { try PoolConfig.load(path: $0, mock: options.mock, trusted: options.mock || !options.config.isEmpty || $0 != Self.localConfig) } ?? PoolConfig.preview()
        if options.mock { config.mock = true }
        if !options.listen.isEmpty {
            try validateListen(options.listen)
            config.listen = options.listen
        }
        return try open(config, path: path, takeOver: options.takeOver)
    }

    private static func open(_ config: PoolConfig, path: String?, takeOver: Bool = false) throws -> (service: PoolService, store: PoolStateStore?) {
        let backend: SimBackend = config.mock
            ? MockSimBackend(baseline: config.baseline)
            : XcodeSimBackend(xcrun: config.xcrun)
        let store = config.mock ? nil : try PoolStateStore(fleet: config.fleet.id)
        let pool = Pool(backend: backend, config: config, store: store, configFile: config.mock ? nil : path.map(ConfigFile.init))
        try pool.recover(takeOver: takeOver)
        return (PoolService(pool: pool, config: config), store)
    }

    /// Found, not chosen: the folder may be somebody else's repository.
    private static let localConfig = "pool.json"

    /// Nil is the built-in mock fleet.
    private static func configPath(_ options: Options) throws -> String? {
        if !options.config.isEmpty { return options.config }
        if FileManager.default.fileExists(atPath: localConfig) { return localConfig }
        if options.mock { return FileManager.default.fileExists(atPath: "pool.example.json") ? "pool.example.json" : nil }
        if DefaultPool.exists() { return DefaultPool.configURL().path }
        let others = PoolDiscovery.all().map { " --daemon \($0.url.absoluteString) uses the running pool \($0.fleetID)." }.joined()
        throw PoolError.invalid("there is no pool yet. Run: alpinesimpool start, or pass --config <file>.\(others)")
    }

    private static func emit<T: Encodable>(_ value: T) {
        guard let data = try? AlpineJSON.pretty(value) else { return }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data(message.utf8))
        if !message.hasSuffix("\n") {
            FileHandle.standardError.write(Data("\n".utf8))
        }
    }
}

struct Options {
    var mock = false
    var config = ""
    var daemon = ProcessInfo.processInfo.environment["ALPINESIMPOOL_URL"] ?? ProcessInfo.processInfo.environment["SLIMPOOL_URL"] ?? ""
    var listen = ""
    /// Empty: the usual one.
    var pool = ""
    var all = false
    var new = false
    var owner = ""
    var slot = ""
    var session = ""
    var lease = ""
    var udid = ""
    var except: [String] = []
    var keep: [String] = []
    var noWarm = false
    var takeOver = false
    var mode = ""
    var disk = false

    /// What each command takes. A flag it would ignore is an error: somebody who
    /// writes `pool down --slot a` does not want to delete everything.
    private static let allowed: [String: Set<String>] = {
        let common: Set = ["--mock", "--config", "--daemon", "--pool"]
        let one = common.union(["--session", "--udid"])
        return [
            "serve": ["--mock", "--config", "--listen", "--no-warm", "--take-over", "--all"],
            "mcp": ["--mock", "--config", "--daemon"],
            "pool up": common.union(["--slot"]),
            "pool checkout": common.union(["--owner", "--slot"]),
            "pool release": one.union(["--lease"]),
            "pool reset": one.union(["--lease"]),
            "pool services": one,
            "pool status": common,
            "pool down": common,
            "pool shutdown": common.union(["--slot"]),
            "slim on": one.union(["--lease", "--mode", "--except", "--keep"]),
            "slim off": one.union(["--lease"]),
            "slim list": common,
            "slim profiles": common,
            "prune": common.union(["--disk"]),
            "pool prune": common.union(["--disk"]),
            // These act on this Mac, so there is no mock of them.
            "start": ["--config", "--new"],
            "stop": ["--all"],
            "pools": [],
            "doctor": [],
            "guide": [],
            "ui": ["--mock", "--daemon", "--pool"],
            "connect": ["--config", "--daemon", "--pool"],
            "disconnect": ["--config", "--daemon"],
        ]
    }()

    static func parse(_ args: [String]) -> (words: [String], options: Options, code: Int) {
        var options = Options()
        var words: [String] = []
        var flags: [String] = []
        func refuse(_ message: String) -> (words: [String], options: Options, code: Int) {
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return ([], options, 2)
        }
        var index = 0
        while index < args.count {
            let arg = args[index]
            index += 1
            if arg == "--" { words.append(contentsOf: args[index...]); break }
            if arg == "-h" || arg == "--help" {
                FileHandle.standardOutput.write(Data(usageText.utf8))
                return ([], options, 0)
            }
            if !arg.hasPrefix("-") {
                words.append(arg)
                continue
            }
            flags.append(arg)
            switch arg {
            case "--mock": options.mock = true; continue
            case "--no-warm": options.noWarm = true; continue
            case "--take-over": options.takeOver = true; continue
            case "--disk": options.disk = true; continue
            case "--all": options.all = true; continue
            case "--new": options.new = true; continue
            default: break
            }
            // An empty value, from a shell variable that is not set, would mean
            // "all of them" to some commands.
            let value = index < args.count ? args[index] : ""
            let list = value.split(separator: ",").map(String.init)
            switch arg {
            case "--config": options.config = value
            case "--daemon": options.daemon = value
            case "--listen": options.listen = value
            case "--pool": options.pool = value
            case "--owner": options.owner = value
            case "--slot": options.slot = value
            case "--session": options.session = value
            case "--lease": options.lease = value
            case "--udid": options.udid = value
            case "--mode": options.mode = value
            case "--except": options.except += list
            case "--keep": options.keep += list
            default: return refuse("unknown flag \(arg)")
            }
            if value.isEmpty || value.hasPrefix("--") { return refuse("\(arg) needs a value") }
            index += 1
        }
        let command = words.prefix(2).joined(separator: " ")
        if let allowed = allowed[command] ?? allowed[words.first ?? ""], let flag = flags.first(where: { !allowed.contains($0) }) {
            return refuse("\(Self.allowed[command] == nil ? words[0] : command) does not take \(flag)")
        }
        if !options.pool.isEmpty, let other = flags.first(where: { ["--daemon", "--config", "--mock"].contains($0) }) {
            return refuse("pass --pool or \(other), not both")
        }
        if options.mock { options.daemon = "" }
        return (words, options, -1)
    }
}
