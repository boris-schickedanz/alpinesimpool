import Foundation

/// The pools of one process. They share its port: the primary pool answers at
/// the plain address, as a single pool always did, every other one below
/// `/pool/<name>`. A pool that is off never hands a request to another one.
public final class PoolHost: RequestHandler {
    public typealias Opener = (_ config: PoolConfig, _ path: String) throws -> (service: PoolService, store: PoolStateStore?)

    struct Started: Codable {
        /// It runs, but its file or its address was changed since: only a new process
        /// takes that over.
        var restart: Bool
    }

    struct Overview: Codable {
        var pools: [String]
        /// Those that should run and could not be opened, with the reason.
        var failed: [String: String]
    }

    private struct Hosted {
        var service: PoolService
        var store: PoolStateStore?
        var path: String?
    }

    public let primary: String
    /// What a request must carry; see `PoolService.key`.
    public let key: String?
    /// Called when the last pool was stopped.
    public var onEmpty: (() -> Void)?
    /// Nil in a terminal: that process ends with its pool and takes no others.
    private let registry: PoolRegistry?
    private let open: Opener
    private let warms: Bool
    private let cond = NSCondition()
    private var pools: [String: Hosted] = [:]
    private var failed: [String: String] = [:]
    /// Being started or stopped.
    private var moving: Set<String> = []
    private var address = ""
    private var ended = false

    public init(primary: String, key: String?, registry: PoolRegistry? = nil, warms: Bool = true, open: @escaping Opener) {
        self.primary = primary
        self.key = key
        self.registry = registry
        self.warms = warms
        self.open = open
    }

    // MARK: - life of the process

    /// Before the server starts.
    public func add(_ service: PoolService, store: PoolStateStore?) {
        pools[service.config.fleet.id] = Hosted(service: service, store: store, path: nil)
    }

    /// Opens every pool that is on. One that cannot be opened does not keep the
    /// others off. Returns false when there is nothing to run.
    public func openRegistered() throws -> Bool {
        guard let registry else { return false }
        for entry in try registry.read().pools where entry.on {
            do {
                let config = try PoolConfig.load(path: entry.config, mock: false)
                guard config.fleet.id == entry.id else { throw PoolError.failed("\(entry.config) names the pool \(config.fleet.id) now") }
                let opened = try open(config, entry.config)
                pools[entry.id] = Hosted(service: opened.service, store: opened.store, path: entry.config)
            } catch {
                failed[entry.id] = "\(error)"
                report("pool \(entry.id): \(error)")
            }
        }
        if pools.isEmpty, let reason = failed.values.first { throw PoolError.failed(reason) }
        return !pools.isEmpty
    }

    /// Starts to answer, and lets others find the pools.
    public func serve(at listen: String) throws -> TelemetryServer {
        let server = try TelemetryServer(address: listen, handler: self)
        cond.lock()
        address = server.url
        let all = pools.values
        cond.unlock()
        for hosted in all { publish(hosted) }
        return server
    }

    private func publish(_ hosted: Hosted) {
        hosted.store?.publish(url: address, key: key)
        guard warms else { return }
        // Booting a fleet takes minutes; the API answers meanwhile, and a
        // checkout waits for the simulator that is on its way.
        let service = hosted.service
        Thread.detachNewThread {
            let name = service.config.fleet.id
            do {
                let fleet = try service.up(source: sourceCLI)
                self.report("\(name) warm: \(fleet.active)/\(fleet.capacity) booted")
            } catch {
                self.report("\(name) warm-up failed: \(error)")
            }
        }
    }

    public func expireLeases() {
        for service in services { service.expireLeases() }
    }

    /// Lets work in flight finish, all pools together within `seconds`.
    public func settleDown(within seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        for service in services { service.pool.settleDown(within: max(0, end.timeIntervalSinceNow)) }
    }

    private var services: [PoolService] {
        cond.lock()
        defer { cond.unlock() }
        return pools.values.map(\.service)
    }

    private func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    // MARK: - start and stop

    /// Runs `body` while nobody else starts or stops this pool.
    private func alone<T>(_ id: String, _ body: () throws -> T) throws -> T {
        cond.lock()
        while moving.contains(id) { cond.wait() }
        if ended {
            cond.unlock()
            throw PoolError.failed("the last pool was just stopped; try again in a moment")
        }
        moving.insert(id)
        cond.unlock()
        defer {
            cond.lock()
            moving.remove(id)
            cond.broadcast()
            cond.unlock()
        }
        return try body()
    }

    private func hosted(_ id: String) -> Hosted? {
        cond.lock()
        defer { cond.unlock() }
        return pools[id]
    }

    func start(source: String, path: String) throws -> Started {
        guard let registry else { throw PoolError.failed("the pool \(primary) runs in a terminal; other pools cannot join it") }
        let config = try PoolConfig.load(path: path, mock: false)
        let id = config.fleet.id
        return try alone(id) {
            if let running = hosted(id) {
                guard running.path == path else {
                    throw PoolError.failed("a pool named \(id) already runs, from \(running.path ?? "a terminal")")
                }
                let moved = id == primary && config.listen != running.service.config.listen
                return Started(restart: moved || !running.service.pool.follows(config))
            }
            let begin = Date()
            let opened = try open(config, path)
            let new = Hosted(service: opened.service, store: opened.store, path: path)
            do {
                try registry.change { $0.put(id, config: path, on: true) }
            } catch {
                opened.store?.release()
                throw error
            }
            opened.service.log.add(source: source, method: "pool.start", session: "", summary: id, durationMs: Date().timeIntervalSince(begin) * 1000, ok: true, error: "")
            cond.lock()
            pools[id] = new
            failed[id] = nil
            cond.unlock()
            publish(new)
            return Started(restart: false)
        }
    }

    /// Shuts the simulators of one pool down and forgets it. The others go on.
    /// Returns those that still run.
    func stop(source: String, id: String) throws -> [String] {
        try alone(id) {
            guard let old = hosted(id) else { throw isOff(id) }
            _ = try old.service.close(source: source)
            old.service.pool.settleDown(within: 15)
            cond.lock()
            pools[id] = nil
            let left = pools.keys.sorted()
            ended = left.isEmpty
            cond.unlock()
            old.store?.release()
            defer { if left.isEmpty { onEmpty?() } }
            try registry?.change { $0.turnOff(id) }
            return left
        }
    }

    // MARK: - requests

    public func health() -> Health {
        cond.lock()
        defer { cond.unlock() }
        return Health(
            ok: true, version: AlpineSimPool.version, mock: pools.values.contains { $0.service.config.mock },
            fleetId: primary, pid: Int(ProcessInfo.processInfo.processIdentifier), pools: pools.keys.sorted()
        )
    }

    func rejection(for request: HTTPRequest) -> HTTPResponse? { refusal(of: request, key: key) }

    private func isOff(_ id: String) -> PoolError {
        .failed("the pool \(id) is off; start it in the AlpineSimPool app, with the tool pool_start or with: alpinesimpool start \(id)")
    }

    /// The pool a request is for, and the request as that pool knows it.
    private func route(_ request: HTTPRequest) throws -> (PoolService, HTTPRequest) {
        var request = request
        var id = primary
        let parts = request.path.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: true)
        if parts.count == 3, parts[0] == "pool" {
            id = String(parts[1])
            request.path = "/" + parts[2]
        }
        guard let service = hosted(id)?.service else { throw isOff(id) }
        return (service, request)
    }

    func events(for request: HTTPRequest) -> ActivityLog? {
        guard request.path.hasSuffix("/api/events"), let (service, inner) = try? route(request) else { return nil }
        return service.events(for: inner)
    }

    func response(for request: HTTPRequest) -> HTTPResponse {
        struct Start: Decodable { var config: String }
        struct Stop: Decodable { var pool: String }
        let source = requestSource(request.headers)
        do {
            switch (request.method, request.path) {
            case ("GET", "/api/health"):
                return .model(200, health())
            case ("GET", "/api/pools"):
                cond.lock()
                defer { cond.unlock() }
                return .model(200, Overview(pools: pools.keys.sorted(), failed: failed))
            case ("POST", "/api/pools/start"):
                return .model(200, try start(source: source, path: try decode(Start.self, request.body).config))
            case ("POST", "/api/pools/stop"):
                return .model(200, try stop(source: source, id: try decode(Stop.self, request.body).pool))
            default:
                let (service, inner) = try route(request)
                return service.response(for: inner)
            }
        } catch {
            return .error(error)
        }
    }
}
