import Foundation

/// The pool of a user who has not written a configuration: one iPhone, in a file
/// that the app and the command line both use.
public enum DefaultPool {
    public static let fleetID = "main"

    /// A folder of its own: the state of a fleet named "pool" is pool.json.
    public static func configURL(directory: URL = PoolStateStore.defaultDirectory()) -> URL {
        directory.appendingPathComponent("config", isDirectory: true).appendingPathComponent("pool.json")
    }

    public static func exists(directory: URL = PoolStateStore.defaultDirectory()) -> Bool {
        FileManager.default.fileExists(atPath: configURL(directory: directory).path)
    }

    public static func load(directory: URL = PoolStateStore.defaultDirectory()) throws -> PoolConfig {
        try PoolConfig.load(path: configURL(directory: directory).path, mock: false)
    }

    /// Where a pool made with a name of its own is configured.
    static func configURL(named name: String, directory: URL) -> URL {
        let first = configURL(directory: directory)
        if name == fleetID { return first }
        return first.deletingLastPathComponent().appendingPathComponent("pools", isDirectory: true).appendingPathComponent("\(name).json")
    }

    /// Writes the first configuration. One that exists is never touched. With
    /// `sharesPort` it has no address of its own: it joins the pools that have one.
    @discardableResult
    public static func create(
        named name: String = DefaultPool.fleetID, options: DeviceOptions, directory: URL = PoolStateStore.defaultDirectory(), sharesPort: Bool = false
    ) throws -> URL {
        try validateName(name, "the name of a pool")
        let url = configURL(named: name, directory: directory)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let device = firstDevice(options) else {
            throw PoolError.failed("no iOS simulator is installed; add one in Xcode, Settings, Components")
        }
        let slot = Slot(
            id: "iphone", slug: "iphone", deviceType: device.name, deviceName: device.name,
            runtime: newestRuntime, runtimeName: device.runtime, count: 1,
            profile: SlimProfile(name: "default", mode: "on", except: ["widgets"])
        )
        let fleet = FleetLimits(id: name, maxSessions: 4, leaseMinutes: 120)
        var root: [String: Any] = [
            "fleet": try JSON.object(fleet),
            "slots": [try JSON.object(slot)],
        ]
        if !sharesPort { root["listen"] = "127.0.0.1:\(freePort())" }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (data + Data("\n".utf8)).write(to: url, options: [.atomic])
        return url
    }

    /// The plain iPhone of the newest generation, on the newest iOS that has one.
    static func firstDevice(_ options: DeviceOptions) -> (name: String, runtime: String)? {
        func generation(_ name: String) -> Int? { name.hasPrefix("iPhone ") ? Int(name.dropFirst("iPhone ".count)) : nil }
        for runtime in options.runtimes {
            let phones = runtime.deviceTypes.filter { $0.hasPrefix("iPhone") }
            let plain = phones.filter { generation($0) != nil }.max { generation($0)! < generation($1)! }
            if let name = plain ?? phones.first ?? runtime.deviceTypes.first { return (name, runtime.name) }
        }
        return nil
    }

    /// Another pool may already have the usual port.
    private static func freePort() -> Int {
        for port in 8765 ... 8799 {
            guard let fd = try? Socket.bindLoopback(port: UInt16(port)) else { continue }
            Socket.close(fd)
            return port
        }
        return 8765
    }
}
