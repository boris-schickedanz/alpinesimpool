import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// What the pool must remember between processes. A record is written before
/// its simulator is created, with the device name it will get. That name ends in
/// a random tag, so after a crash the device can be found again and no other
/// device can be mistaken for it.
struct PoolState: Codable, Equatable {
    struct Template: Codable, Equatable {
        var deviceName: String
        /// Empty until simctl has returned it.
        var udid: String
        var runtimeName: String
        var slot: Slot
    }

    struct Lease: Codable, Equatable {
        var id: String
        var deviceName: String
        /// Empty until simctl has returned it.
        var udid: String
        var runtimeName: String
        var slot: Slot
        var profile: SlimProfile
        var owner: String
        /// Identifies one checkout; empty until it has been handed out.
        var token: String
        /// False until the simulator has booted slim and been read back.
        var prepared: Bool
        /// When this checkout began. Files of older versions have none.
        var since: Date?
        /// When its owner last sent a command. Files of older versions have none.
        var used: Date?

        /// The next owner gets what the slot promises, whatever this one changed.
        mutating func end() {
            owner = ""
            token = ""
            if profile.desiredLabels() != slot.profile.desiredLabels() { prepared = false }
            profile = slot.profile
        }
    }

    var templates: [String: Template] = [:]
    var leases: [Lease] = []
    /// The configuration file that made these simulators.
    var config: String?

    static func deviceName(_ base: String) -> String {
        "\(base)-\(UUID().uuidString.prefix(8))"
    }
}

/// One JSON file per fleet, locked for the lifetime of this object so two
/// processes can never manage the same simulators at once.
public final class PoolStateStore {
    public let url: URL
    private let lock = NSLock()
    /// -1 once released.
    private var lockFD: Int32

    static func lockFile(_ directory: URL, fleet: String) -> URL {
        directory.appendingPathComponent("\(fleet).lock")
    }

    public static func defaultDirectory() -> URL {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["ALPINESIMPOOL_STATE_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return standardDirectory()
    }

    static func standardDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("alpinesimpool", isDirectory: true)
    }

    public init(directory: URL = PoolStateStore.defaultDirectory(), fleet: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("\(fleet).json")
        let lockPath = Self.lockFile(directory, fleet: fleet).path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PoolError.failed("cannot open \(lockPath) (\(errno))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw PoolError.failed("fleet \(fleet) is managed by another alpinesimpool process; use --daemon <url> to reach a running serve")
        }
        lockFD = fd
        fchmod(fd, 0o600)
        ftruncate(fd, 0)
    }

    /// Leaves the address in the lock file, where `PoolDiscovery` finds it, and
    /// the key, which only this user can read there.
    public func publish(url: String, key: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        ftruncate(lockFD, 0)
        _ = ([url] + [key].compactMap { $0 }).joined(separator: "\n").withCString { pwrite(lockFD, $0, strlen($0), 0) }
    }

    /// Lets another process manage the fleet. Nothing is saved from here on.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard lockFD >= 0 else { return }
        ftruncate(lockFD, 0)
        close(lockFD)
        lockFD = -1
    }

    deinit { if lockFD >= 0 { close(lockFD) } }

    func load() throws -> PoolState {
        guard FileManager.default.fileExists(atPath: url.path) else { return PoolState() }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(PoolState.self, from: Data(contentsOf: url))
        } catch {
            throw PoolError.failed("cannot read pool state \(url.path): \(error)")
        }
    }

    func save(_ state: PoolState) throws {
        lock.lock()
        defer { lock.unlock() }
        if lockFD < 0 { throw PoolError.failed("the pool was stopped") }
        try AlpineJSON.pretty(state).write(to: url, options: .atomic)
    }
}
