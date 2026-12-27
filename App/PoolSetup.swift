#if os(macOS)
import AlpineSimPoolCore
import Foundation
import Observation

/// Pool and simctl calls block until there is an answer, so they never run on
/// the main thread.
func background<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try work() })
        }
    }
}

/// What this Mac has: the tools a pool needs, the pools that run, the agents
/// that use them, and the command in the terminal.
@MainActor
@Observable
final class PoolSetup {
    /// Where it looks. Replaced when the views are rendered for a check.
    struct Place {
        var state = PoolStateStore.defaultDirectory()
        var home = FileManager.default.homeDirectoryForCurrentUser
        var runner: CommandRunner = FoundationRunner()
        var agent = PoolAgent()
        var listen = PoolDiscovery.defaultListen
        var commandFolders: [URL]?
        var app = Bundle.main.bundleURL
    }

    private(set) var checks: [SetupCheck] = []
    private(set) var isChecking = false
    private(set) var pools: [RunningPool] = []
    /// Every pool of this Mac, also those that are off.
    private(set) var known: [KnownPool] = []
    /// What the configuration files of the known pools say.
    private(set) var configs: [String: PoolConfig] = [:]
    /// False until it is known which pools run.
    private(set) var hasLooked = false
    /// The configuration of the pool that belongs to this app and the CLI.
    private(set) var own: PoolConfig?
    private(set) var agents: [AgentClient: AgentStatus] = [:]
    private(set) var command = TerminalCommand.State.missing
    /// Set while something the user asked for is running.
    private(set) var working = ""
    var error = ""

    private let place: Place

    init(place: Place = Place()) { self.place = place }

    // MARK: - this Mac

    /// macOS runs an app from a hidden copy until it is moved, and a disk image
    /// goes away. Neither place can be given to launchd or to an agent.
    var mustMove: Bool { place.app.path.contains("/AppTranslocation/") || place.app.path.hasPrefix("/Volumes/") }

    /// The command line tool: inside the app, or next to a development build.
    private var executable: URL {
        let bundled = place.app.appendingPathComponent("Contents/Helpers/alpinesimpool")
        if place.app.pathExtension == "app" { return bundled }
        return place.app.appendingPathComponent("alpinesimpool")
    }

    var isReady: Bool { !mustMove && !checks.isEmpty && checks.allSatisfy { $0.state == .ok } }

    func check() async {
        guard !isChecking else { return }
        isChecking = true
        let runner = place.runner
        checks = (try? await background { Preflight.run(runner: runner) }) ?? []
        isChecking = false
    }

    // MARK: - pools

    private var poolSwitch: PoolSwitch {
        PoolSwitch(executable: executable, agent: place.agent, state: place.state, runner: place.runner)
    }

    /// Whether it runs in the background process, and comes back after a login.
    func isBackground(_ pool: String) -> Bool { known.contains { $0.id == pool && $0.background } }

    func look() async {
        let place = place
        let found = try? await background {
            let pools = PoolDiscovery.all(directory: place.state, listen: place.listen).filter { !$0.mock }
            var known: [KnownPool]?, problem = ""
            do { known = try place.agent.pools(among: pools) } catch { problem = "\(error)" }
            var configs: [String: PoolConfig] = [:]
            for pool in known ?? [] { configs[pool.id] = pool.config.flatMap { try? PoolConfig.load(path: $0, mock: false) } }
            return (
                pools: pools,
                own: DefaultPool.exists(directory: place.state) ? try? DefaultPool.load(directory: place.state) : nil,
                known: known, configs: configs, problem: problem
            )
        }
        guard let found else { return }
        if pools != found.pools { pools = found.pools }
        own = found.own
        configs = found.configs
        if let fresh = found.known {
            if known != fresh { known = fresh }
        } else if error.isEmpty {
            error = found.problem
        }
        hasLooked = true
    }

    /// Starts a pool beside those that run, or takes over the version of the app.
    /// Without a name it is the default one, which the first start makes.
    func startPool(_ name: String?, create: Bool = false) async -> Bool {
        let pools = poolSwitch
        return await run("Starting the pool") { try pools.start(name: name, create: create) }
    }

    func stopPool(_ name: String) async -> Bool {
        let pools = poolSwitch
        return await run("Stopping the pool") { try pools.stop(name: name, source: sourceUI) }
    }

    func client(_ pool: URL) -> DaemonClient { DaemonClient(base: pool, directory: place.state) }

    // MARK: - agents and terminal

    private func connector(_ pool: URL) -> AgentConnector {
        AgentConnector(executable: executable, pool: pool, home: place.home, runner: place.runner)
    }

    func lookAtAgents(pool: URL) async {
        let connector = connector(pool), terminal = TerminalCommand(executable: executable, folders: place.commandFolders)
        guard let found = try? await background({
            (agents: Dictionary(uniqueKeysWithValues: AgentClient.allCases.map { ($0, connector.status(of: $0)) }), command: terminal.state)
        }) else { return }
        agents = found.agents
        command = found.command
    }

    var hasConnectedAgent: Bool { agents.values.contains(.connected) }

    func connect(_ client: AgentClient, pool: URL) async {
        let connector = connector(pool)
        _ = await run("Connecting \(client.name)") { try connector.connect(client) }
        await lookAtAgents(pool: pool)
    }

    func disconnect(_ client: AgentClient, pool: URL) async {
        let connector = connector(pool)
        _ = await run("Disconnecting \(client.name)") { try connector.disconnect(client) }
        await lookAtAgents(pool: pool)
    }

    func snippet(pool: URL) -> String { connector(pool).snippet }

    func installCommand(pool: URL) async {
        let terminal = TerminalCommand(executable: executable, folders: place.commandFolders)
        _ = await run("Installing the command") { try terminal.install() }
        await lookAtAgents(pool: pool)
    }

    private func run(_ label: String, _ work: @escaping () throws -> Void) async -> Bool {
        guard working.isEmpty else { return false }
        working = label
        error = ""
        defer { working = "" }
        do {
            try await background(work)
        } catch {
            self.error = "\(error)"
        }
        await look()
        return error.isEmpty
    }
}
#endif
