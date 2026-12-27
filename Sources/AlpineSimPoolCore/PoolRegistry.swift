import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A pool this Mac knows, whether it runs or not.
public struct KnownPool: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var on: Bool
    /// Where it answers. Nil while it is off.
    public var url: String?
    /// Its configuration file. Nil for one that was started in a terminal.
    public var config: String?
    /// Whether it runs in the background process that all pools share.
    public var background: Bool
}

/// The pools of the background process, which of them are on, and the one
/// address they share. It is a file, so that they come back after a login, and
/// so that one can be started by name while nothing runs.
public final class PoolRegistry {
    struct Entry: Codable, Equatable {
        var id: String
        var config: String
        var on: Bool
    }

    struct Contents: Codable, Equatable {
        /// The pool that answers at the plain address. It was the only one once,
        /// and agents are connected to it that way. It never changes, so that
        /// they do not reach another pool when this one is off.
        var primary: String?
        /// Used when the file of the primary pool cannot be read.
        var listen: String?
        var pools: [Entry] = []

        subscript(id: String) -> Entry? { pools.first { $0.id == id } }

        mutating func put(_ id: String, config: String, on: Bool) {
            let entry = Entry(id: id, config: config, on: on)
            if let index = pools.firstIndex(where: { $0.id == id }) { pools[index] = entry } else { pools.append(entry) }
            if primary == nil { primary = id }
        }

        mutating func turnOff(_ id: String? = nil) {
            for index in pools.indices where id == nil || pools[index].id == id { pools[index].on = false }
        }
    }

    private let state: URL
    private let folder: URL
    private var file: URL { folder.appendingPathComponent("registry.json") }

    public init(directory: URL = PoolStateStore.defaultDirectory()) {
        state = directory
        folder = DefaultPool.configURL(directory: directory).deletingLastPathComponent()
    }

    /// With the default pool, which may have been set up before there was a registry.
    func read() throws -> Contents {
        var contents = Contents()
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: file))
            } catch {
                throw PoolError.failed("cannot read \(file.path): \(error)")
            }
        }
        let path = DefaultPool.configURL(directory: state).path
        if !contents.pools.contains(where: { $0.config == path }), let own = try? DefaultPool.load(directory: state), contents[own.fleet.id] == nil {
            contents.put(own.fleet.id, config: path, on: false)
        }
        return contents
    }

    @discardableResult
    func change<T>(_ body: (inout Contents) throws -> T) throws -> T {
        try locked("registry.lock") {
            var contents = try read()
            let result = try body(&contents)
            contents.listen = listen(contents)
            try AlpineJSON.pretty(contents).write(to: file, options: .atomic)
            return result
        }
    }

    /// The one address of all pools of the background process.
    func listen(_ contents: Contents) -> String {
        contents.primary.flatMap { contents[$0] }.flatMap { try? PoolConfig.load(path: $0.config, mock: false).listen }
            ?? contents.listen ?? PoolDiscovery.defaultListen
    }

    /// What the background process needs before it opens its pools.
    public func place() throws -> (primary: String, listen: String) {
        let contents = try read()
        guard let primary = contents.primary else { throw PoolError.failed("there is no pool yet; run: alpinesimpool start") }
        return (primary, listen(contents))
    }

    /// Waits for whoever has the lock, in this process or another one.
    func locked<T>(_ name: String, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent(name).path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PoolError.failed("cannot open \(path) (\(errno))") }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw PoolError.failed("cannot lock \(path) (\(errno))") }
        }
        return try body()
    }
}
