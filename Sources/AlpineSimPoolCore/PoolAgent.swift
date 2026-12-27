import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Runs the pools in the background under launchd, for the app, the command line
/// and MCP alike: one process, `alpinesimpool serve --all`, with one port. While
/// one is on it starts again at login and after a crash, and does not need the
/// app to be open.
public final class PoolAgent {
    public static let defaultLabel = "local.alpinesimpool.pool"

    public let label: String
    public let plist: URL
    public let log: URL
    private let runner: CommandRunner
    private let state: URL
    private let listen: String

    public init(
        label: String = PoolAgent.defaultLabel,
        directory: URL? = nil,
        log: URL? = nil,
        state: URL = PoolStateStore.defaultDirectory(),
        listen: String = PoolDiscovery.defaultListen,
        runner: CommandRunner = FoundationRunner()
    ) {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        self.label = label
        self.runner = runner
        self.state = state
        self.listen = listen
        plist = (directory ?? library.appendingPathComponent("LaunchAgents", isDirectory: true)).appendingPathComponent("\(label).plist")
        self.log = log ?? library.appendingPathComponent("Logs/alpinesimpool.log")
    }

    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(label)" }

    private func launchctl(_ arguments: [String]) throws -> CommandOutput {
        try runner.run(executable: "/bin/launchctl", arguments: arguments, timeout: 60)
    }

    /// Whether launchd has the job. The pools may still be on their way up.
    public var isOn: Bool { (try? launchctl(["print", target]))?.status == 0 }

    private var registry: PoolRegistry { PoolRegistry(directory: state) }

    // MARK: - which pools

    private func running() -> [RunningPool] {
        let contents = try? registry.read()
        let listen = contents?.primary == nil ? listen : contents.map(registry.listen) ?? listen
        return PoolDiscovery.all(directory: state, listen: listen).filter { !$0.mock }
    }

    /// Those of `pools` that the job runs. Its process decides, not a file, which
    /// may have been edited since. Empty when it does not answer.
    private func ours(_ pools: [RunningPool]) -> [RunningPool] {
        let text = (try? launchctl(["print", target]).stdout) ?? ""
        guard let line = text.range(of: #"\bpid = [0-9]+"#, options: .regularExpression), let pid = Int(text[line].dropFirst("pid = ".count)) else { return [] }
        let mine = pools.filter { $0.pid == pid }
        if !mine.isEmpty { return mine }
        // The first builds of 0.3 did not tell their process.
        guard let old = try? config() else { return [] }
        return pools.filter { $0.pid == nil && $0.fleetID == old.fleet.id }
    }

    /// Every pool of this Mac: those that run, and those that can be started by name.
    public func pools(among found: [RunningPool]? = nil) throws -> [KnownPool] {
        let running = found ?? running()
        let ours = Set(ours(running).map(\.fleetID))
        let entries = try registry.read().pools
        var known = entries.map { entry in
            KnownPool(id: entry.id, on: false, url: nil, config: entry.config, background: false)
        }
        for pool in running {
            let index = known.firstIndex { $0.id == pool.fleetID } ?? known.endIndex
            let isOurs = ours.contains(pool.fleetID)
            let entry = KnownPool(id: pool.fleetID, on: true, url: pool.url.absoluteString, config: isOurs && index < known.endIndex ? known[index].config : nil, background: isOurs)
            if index < known.endIndex { known[index] = entry } else { known.append(entry) }
        }
        return known
    }

    /// Where a pool answers, or will once it is started.
    public func address(of id: String) throws -> URL {
        if let pool = running().first(where: { $0.fleetID == id }) { return pool.url }
        let contents = try registry.read()
        guard contents[id] != nil, let url = PoolDiscovery.address(registry.listen(contents)), url.port != 0 else {
            throw PoolError.failed("the pool \(id) has no fixed address; start it first")
        }
        return contents.primary == id ? url : PoolDiscovery.below(url, id)
    }

    /// The pool that answers at the plain address.
    var primary: String? { (try? registry.read())?.primary }

    /// The configuration of a job of version 0.3, which ran a single pool.
    public func config() throws -> PoolConfig { try PoolConfig.load(path: oldConfigPath(), mock: false) }

    private func program() throws -> [String] {
        let job = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any]
        guard let words = job?["ProgramArguments"] as? [String], words.count > 2 else { throw PoolError.failed("\(plist.path) is not a pool") }
        return words
    }

    /// There is one job for each user. One that keeps its pools in another folder
    /// is not ours to change.
    private func checkFolder() throws {
        guard isOn, let job = try? PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any] else { return }
        let folder = (job["EnvironmentVariables"] as? [String: String])?["ALPINESIMPOOL_STATE_DIR"] ?? PoolStateStore.standardDirectory().path
        if URL(fileURLWithPath: folder).standardizedFileURL.path != state.standardizedFileURL.path {
            throw PoolError.failed("the background process of this user keeps its pools in \(folder), not in \(state.path) (ALPINESIMPOOL_STATE_DIR)")
        }
    }

    private func oldConfigPath() throws -> String {
        let words = try program()
        guard words.count == 4, words[2] == "--config" else { throw PoolError.failed("\(plist.path) runs more than one pool") }
        return words[3]
    }

    // MARK: - start

    /// Starts the pool of `config` beside those that run, and returns once it
    /// answers. All of them share one process and its port. That process is only
    /// started again when it has to be: it is older than this program, or the
    /// file of the pool was changed. Simulators and leases stay then.
    @discardableResult
    public func start(executable: URL, config: URL, timeout: TimeInterval = 90) throws -> RunningPool {
        try registry.locked("agent.lock") {
            try checkFolder()
            let path = config.standardizedFileURL.path
            let id = try PoolConfig.load(path: path, mock: false).fleet.id
            let isOn = isOn, running = running(), ours = isOn ? ours(running) : []
            if let other = running.first(where: { $0.fleetID == id }), !ours.contains(other) {
                throw PoolError.failed("the pool \(id) already runs at \(other.url.absoluteString), outside the background process; stop it first: alpinesimpool stop \(id)")
            }
            var program = executable
            if let host = ours.first?.host, let version = ours.first?.version {
                let age = version.compare(AlpineSimPool.version, options: .numeric)
                if age != .orderedAscending {
                    let started = try DaemonClient(base: host, directory: state).startPool(source: sourceCLI, config: path)
                    if !started.restart, let pool = find(id) { return pool }
                }
                // Never back to an older version.
                if age == .orderedDescending, let newer = try? self.program()[0] { program = URL(fileURLWithPath: newer) }
            }

            let old = isOn ? try oldPool(ours) : nil
            let listen = try registry.change { contents in
                // Without a process nothing is on, whatever the file still says.
                if !isOn { contents.turnOff() }
                if let old {
                    if contents.primary == nil || contents.pools.allSatisfy({ !$0.on }) { contents.primary = old.id }
                    contents.put(old.id, config: old.path, on: true)
                }
                contents.put(id, config: path, on: true)
                return registry.listen(contents)
            }
            if let port = PoolDiscovery.address(listen)?.port, port != 0,
               let other = running.first(where: { !ours.contains($0) && $0.url.port == port }) {
                try registry.change { $0.turnOff(id) }
                throw PoolError.failed("the pool \(other.fleetID) runs outside the background process and has its port \(port); stop it first: alpinesimpool stop \(other.fleetID)")
            }
            let logged = size(log)
            do {
                try launch(program)
                return try wait(for: id, timeout: timeout, logged: logged)
            } catch {
                if !self.isOn { try? registry.change { $0.turnOff() } }
                throw error
            }
        }
    }

    private func find(_ id: String) -> RunningPool? { running().first { $0.fleetID == id } }

    /// What a job of version 0.3 runs, so that it goes on beside the new pool.
    private func oldPool(_ ours: [RunningPool]) throws -> (id: String, path: String)? {
        guard let path = try? oldConfigPath() else { return nil }
        let named = try? PoolConfig.load(path: path, mock: false).fleet.id
        guard let id = ours.first?.fleetID ?? named else { return nil }
        // Its file was edited, and names another pool or none.
        guard id == named else { throw PoolError.failed("the pool \(id) already runs in the background, but \(path) does not name it any more; stop it first: alpinesimpool stop \(id)") }
        return (id, path)
    }

    private func launch(_ executable: URL) throws {
        try remove()
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try definition(executable: executable).write(to: plist, options: .atomic)
        // launchd refuses a label for a moment after it was removed.
        var output = try launchctl(["bootstrap", domain, plist.path])
        for _ in 0 ..< 10 where output.status != 0 {
            Thread.sleep(forTimeInterval: 0.5)
            output = try launchctl(["bootstrap", domain, plist.path])
        }
        if output.status != 0 {
            try? FileManager.default.removeItem(at: plist)
            throw PoolError.failed("launchd did not take the pool (\(output.status)): \(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private func wait(for id: String, timeout: TimeInterval, logged: Int) throws -> RunningPool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let running = running()
            if let pool = running.first(where: { $0.fleetID == id }) { return pool }
            // It answers once all pools are open: this one could not be.
            if let host = ours(running).first?.host, let overview = try? DaemonClient(base: host, directory: state).overview(), !overview.pools.contains(id) {
                try? registry.change { $0.turnOff(id) }
                throw PoolError.failed("the pool \(id) did not start: \(overview.failed[id] ?? "see \(log.path)")")
            }
            if let text = try? launchctl(["print", target]).stdout, text.range(of: #"last exit code = [1-9]"#, options: .regularExpression) != nil {
                // Off again: launchd would retry the same failure for ever.
                try? remove()
                throw PoolError.failed("the pool did not start: \(lastLine(after: logged))")
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        throw PoolError.failed("the pool does not answer yet; see \(log.path)")
    }

    // MARK: - stop

    /// Shuts the simulators of a pool down, which frees their memory, and keeps
    /// it from coming back. The others go on; with the last one the process
    /// ends. Without a name it is the only one that runs in the background.
    /// Returns the names of those that were stopped.
    @discardableResult
    public func stop(source: String, pool name: String? = nil, all: Bool = false) throws -> [String] {
        try registry.locked("agent.lock") {
            let isOn = isOn, running = running(), ours = isOn ? ours(running) : []
            // Another one outside the job can be stopped all the same.
            if !running.contains(where: { $0.fleetID == name }) { try checkFolder() }
            if isOn, ours.isEmpty, name == nil || !running.contains(where: { $0.fleetID == name }) {
                return try stopSilent(name)
            }
            if all {
                for pool in ours { try stop(pool, isOurs: true, source) }
                return ours.map(\.fleetID)
            }
            if name == nil, ours.count > 1 {
                throw PoolError.invalid("several pools run: \(ours.map(\.fleetID).joined(separator: ", ")). Name the one to stop, or pass --all")
            }
            guard let pool = name == nil ? ours.first : running.first(where: { $0.fleetID == name }) else {
                if let name, try registry.read()[name] == nil { throw PoolError.invalid("there is no pool named \(name)") }
                // Already off. A job file that was left behind goes too.
                if !isOn { try remove() }
                return []
            }
            try stop(pool, isOurs: ours.contains(pool), source)
            return [pool.fleetID]
        }
    }

    private func stop(_ pool: RunningPool, isOurs: Bool, _ source: String) throws {
        if let host = pool.host {
            let left = try DaemonClient(base: host, directory: state).stopPool(source: source, id: pool.fleetID)
            if isOurs, left.isEmpty { try remove() }
        } else if isOurs {
            _ = try DaemonClient(base: pool.url, directory: state).close(source: source)
            try remove()
        } else {
            throw PoolError.failed("the pool \(pool.fleetID) was started by version \(pool.version), outside the background process; stop it where it was started")
        }
    }

    /// The job is there and does not answer. Its process can only be ended as a
    /// whole; the pools that were not named start again.
    private func stopSilent(_ name: String?) throws -> [String] {
        let program = try? program()[0]
        let contents = try registry.read()
        if let name, contents[name]?.on != true, (try? config())?.fleet.id != name {
            throw PoolError.failed("the background process does not answer; see \(log.path)")
        }
        try remove()
        let goesOn = try registry.change { contents in
            contents.turnOff(name)
            return contents.pools.contains(where: \.on)
        }
        if goesOn, let program { try launch(URL(fileURLWithPath: program)) }
        throw PoolError.failed("\(name ?? "the pool") is off, but it did not answer before, so its simulators may still run. To shut them down, start it and stop it again")
    }

    private func remove() throws {
        if isOn {
            let output = try launchctl(["bootout", target])
            for _ in 0 ..< 60 where isOn { Thread.sleep(forTimeInterval: 0.5) }
            if isOn { throw PoolError.failed("launchd did not stop the pool (\(output.status)): \(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
        }
        if FileManager.default.fileExists(atPath: plist.path) { try FileManager.default.removeItem(at: plist) }
    }

    func definition(executable: URL, serving: [String] = ["--all"]) throws -> Data {
        var environment: [String: String] = [:]
        for name in ["DEVELOPER_DIR"] { environment[name] = ProcessInfo.processInfo.environment[name] }
        if state.path != PoolStateStore.defaultDirectory().path || ProcessInfo.processInfo.environment["ALPINESIMPOOL_STATE_DIR"] != nil {
            environment["ALPINESIMPOOL_STATE_DIR"] = state.path
        }
        var job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable.path, "serve"] + serving,
            "RunAtLoad": true,
            // A normal end is meant; a crash is not.
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "StandardOutPath": log.path,
            "StandardErrorPath": log.path,
        ]
        if !environment.isEmpty { job["EnvironmentVariables"] = environment }
        if let app = enclosingApp(executable), let id = Bundle(url: app)?.bundleIdentifier {
            // System Settings then shows the app and not a bare file name.
            job["AssociatedBundleIdentifiers"] = id
        }
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    private func enclosingApp(_ executable: URL) -> URL? {
        var url = executable
        while url.path != "/" {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" { return url }
        }
        return nil
    }

    private func size(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    private func lastLine(after offset: Int) -> String {
        let data = (try? Data(contentsOf: log)) ?? Data()
        let lines = String(decoding: data.dropFirst(offset), as: UTF8.self).split(whereSeparator: \.isNewline)
        return lines.last.map(String.init) ?? "see \(log.path)"
    }
}
