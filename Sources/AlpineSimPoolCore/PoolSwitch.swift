import Foundation

/// Starts and stops pools by name, and finds them. The app, the command line and
/// the MCP server all use it, so that they do the same.
public final class PoolSwitch {
    public let agent: PoolAgent
    /// The command line tool that launchd is to run.
    private let executable: URL
    private let state: URL
    private let runner: CommandRunner

    public init(executable: URL, agent: PoolAgent = PoolAgent(), state: URL = PoolStateStore.defaultDirectory(), runner: CommandRunner = FoundationRunner()) {
        self.executable = executable
        self.agent = agent
        self.state = state
        self.runner = runner
    }

    public func pools() throws -> [KnownPool] { try agent.pools() }

    /// Without a name it is the default pool, which the first start makes. A pool
    /// of another name is only made when `create` says so: a typing error must
    /// not leave a new one behind.
    @discardableResult
    public func start(name: String? = nil, create: Bool = false) throws -> RunningPool {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw PoolError.failed("the command line tool is missing at \(executable.path); install the app again")
        }
        return try agent.start(executable: executable, config: try configuration(name, create: create))
    }

    @discardableResult
    public func stop(name: String?, all: Bool = false, source: String) throws -> [String] {
        try agent.stop(source: source, pool: name, all: all)
    }

    /// The pool of that name, which must be running.
    public func api(for name: String) throws -> ControlAPI {
        guard let pool = try agent.pools().first(where: { $0.id == name }) else { throw unknown(name, try agent.pools()) }
        guard let url = pool.url.flatMap(URL.init(string:)) else {
            throw PoolError.failed("the pool \(name) is off; start it with: alpinesimpool start \(name)")
        }
        return DaemonClient(base: url, directory: state)
    }

    /// The pool that answers at an address.
    func name(of address: URL?) -> String? {
        let parts = address?.pathComponents.filter { $0 != "/" } ?? []
        return parts.count == 2 && parts[0] == "pool" ? parts[1] : agent.primary
    }

    private func unknown(_ name: String, _ known: [KnownPool]) -> PoolError {
        .invalid("there is no pool named \(name)" + (known.isEmpty ? "" : "; known: \(known.map(\.id).joined(separator: ", "))"))
    }

    func configuration(_ name: String?, create: Bool) throws -> URL {
        let known = try agent.pools()
        guard let name else {
            if DefaultPool.exists(directory: state) { return DefaultPool.configURL(directory: state) }
            return try make(DefaultPool.fleetID, known)
        }
        // The names are also file names, and the disk does not tell a from A.
        if let same = known.first(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }), create || same.id == name {
            if create { throw PoolError.invalid("there is already a pool named \(same.id)") }
            guard let path = same.config else {
                throw PoolError.failed("the pool \(name) already runs at \(same.url ?? "another address"), outside the background process")
            }
            let named = try PoolConfig.load(path: path, mock: false).fleet.id
            guard named == name else { throw PoolError.failed("\(path) names the pool \(named) now, not \(name)") }
            return URL(fileURLWithPath: path)
        }
        guard create else {
            var error = unknown(name, known).description
            error += ". To make it, start it as a new one"
            throw PoolError.invalid(error)
        }
        return try make(name, known)
    }

    private func make(_ name: String, _ known: [KnownPool]) throws -> URL {
        let path = DefaultPool.configURL(named: name, directory: state).path
        if FileManager.default.fileExists(atPath: path) { throw PoolError.failed("\(path) is already there, for a pool of another name") }
        let options = try XcodeSimBackend(runner: runner).deviceOptions()
        return try DefaultPool.create(named: name, options: options, directory: state, sharesPort: agent.primary != nil)
    }
}
