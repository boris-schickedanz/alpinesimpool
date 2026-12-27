import Foundation

public struct FleetLimits: Codable, Sendable, Equatable {
    public var id: String
    public var maxSessions: Int
    /// A lease nobody has used for this long ends by itself. Nil: never.
    public var leaseMinutes: Int?
    public init(id: String, maxSessions: Int, leaseMinutes: Int? = nil) {
        self.id = id
        self.maxSessions = maxSessions
        self.leaseMinutes = leaseMinutes
    }
}

public struct Baseline: Codable, Sendable, Equatable {
    public var stock: ByteCount
    public var slimOn: ByteCount
    public var slimAuto: ByteCount
    public var comparisonStock: ByteCount

    public init(stock: Int64, slimOn: Int64, slimAuto: Int64, comparisonStock: Int64) {
        self.stock = ByteCount(stock)
        self.slimOn = ByteCount(slimOn)
        self.slimAuto = ByteCount(slimAuto)
        self.comparisonStock = ByteCount(comparisonStock)
    }
}

/// A configuration the pool can start: a device with its runtime and profile.
public struct Slot: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var slug: String
    public var deviceType: String
    public var deviceName: String
    public var runtime: String
    public var runtimeName: String
    public var count: Int
    public var profile: SlimProfile

    public init(id: String, slug: String, deviceType: String, deviceName: String, runtime: String, runtimeName: String, count: Int, profile: SlimProfile) {
        self.id = id
        self.slug = slug
        self.deviceType = deviceType
        self.deviceName = deviceName
        self.runtime = runtime
        self.runtimeName = runtimeName
        self.count = count
        self.profile = profile
    }

    func sameDevice(as other: Slot) -> Bool {
        deviceType == other.deviceType && runtime == other.runtime
    }
}

public struct PoolConfig: Sendable {
    public var listen: String
    public var mock: Bool
    public var fleet: FleetLimits
    public var baseline: Baseline
    public var slots: [Slot]
    public var xcrun: String

    public init(listen: String, mock: Bool, fleet: FleetLimits, baseline: Baseline, slots: [Slot], xcrun: String) {
        self.listen = listen
        self.mock = mock
        self.fleet = fleet
        self.baseline = baseline
        self.slots = slots
        self.xcrun = xcrun
    }

    public static func preview() -> PoolConfig {
        let mb = 1024 * 1024
        return PoolConfig(
            listen: "127.0.0.1:8765",
            mock: true,
            fleet: FleetLimits(id: "w10", maxSessions: 10),
            baseline: Baseline(
                stock: Int64(2646 * mb),
                slimOn: Int64(688 * mb),
                slimAuto: Int64(491 * mb),
                comparisonStock: Int64(2646 * mb)
            ),
            slots: [
                Slot(id: "phone-17", slug: "17", deviceType: "iPhone 17", deviceName: "iPhone 17", runtime: newestRuntime, runtimeName: "iOS 27.3", count: 1, profile: SlimProfile(name: "agent-widgets", mode: "on", except: ["widgets"])),
                Slot(id: "phone-17-pro", slug: "17pro", deviceType: "iPhone 17 Pro", deviceName: "iPhone 17 Pro", runtime: newestRuntime, runtimeName: "iOS 27.3", count: 1, profile: SlimProfile(name: "agent-auto", mode: "auto")),
                Slot(id: "phone-air", slug: "air", deviceType: "iPhone Air", deviceName: "iPhone Air", runtime: newestRuntime, runtimeName: "iOS 27.3", count: 1, profile: SlimProfile(name: "ci", mode: "on")),
                Slot(id: "ipad-pro", slug: "ipad", deviceType: "iPad Pro 13-inch (M5)", deviceName: "iPad Pro 13-inch (M5)", runtime: newestRuntime, runtimeName: "iOS 27.3", count: 1, profile: SlimProfile(name: "agent-auto", mode: "auto")),
            ],
            xcrun: "xcrun"
        )
    }

    public func slot(_ id: String) -> Slot? {
        slots.first { $0.id == id }
    }

    /// `trusted` is false for a file that was only found in the current folder:
    /// a repository must not choose the program that a status command runs.
    public static func load(path: String, mock: Bool, trusted: Bool = true) throws -> PoolConfig {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let file = try JSONDecoder().decode(PoolFile.self, from: data)
        var config = try file.makeConfig()
        config.mock = mock
        if !trusted, !["xcrun", "/usr/bin/xcrun"].contains(config.xcrun) {
            throw PoolError.invalid("\(path) in this folder wants to run \(config.xcrun) (tools.xcrun). If you trust it, pass --config \(path)")
        }
        try config.validate()
        return config
    }

    public func validate() throws {
        try validateListen(listen)
        if slots.isEmpty { throw PoolError.invalid("pool has no slots") }
        // The upper limits keep sums of them far from an overflow.
        if !(1 ... 1000).contains(fleet.maxSessions) { throw PoolError.invalid("maxSessions must be between 1 and 1000") }
        let sizes = [baseline.stock, baseline.slimOn, baseline.slimAuto, baseline.comparisonStock].map(\.raw)
        if sizes.contains(where: { !(0 ... 1 << 50).contains($0) }) { throw PoolError.invalid("baseline sizes must be between 0 and 1 PB") }
        if let minutes = fleet.leaseMinutes, !(1 ... 525_600).contains(minutes) { throw PoolError.invalid("leaseMinutes must be between 1 and 525600") }
        try validateName(fleet.id, "fleet id")
        var seen = Set<String>()
        var slugs = Set<String>()
        for slot in slots {
            try validateName(slot.slug, "slug of \(slot.id)")
            if !slugs.insert(slot.slug).inserted { throw PoolError.invalid("duplicate slug \(slot.slug)") }
            if slot.id.isEmpty || seen.contains(slot.id) {
                throw PoolError.invalid("duplicate or empty slot id")
            }
            seen.insert(slot.id)
            if !(0 ... 1000).contains(slot.count) { throw PoolError.invalid("count of \(slot.id) must be between 0 and 1000") }
            try slot.profile.validate()
        }
    }
}

/// Fleet ids and slugs become simulator names and file names.
func validateName(_ name: String, _ what: String) throws {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
    if name.isEmpty || name.unicodeScalars.contains(where: { !allowed.contains($0) }) {
        throw PoolError.invalid("\(what) may only contain letters, digits, - and _")
    }
}

/// The file a pool was configured from. Saving changes only what was saved;
/// everything else in the file is kept, also what this version does not know.
public struct ConfigFile: Sendable {
    let url: URL

    public init(path: String) {
        // An atomic write would replace a symlink instead of its target.
        url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    private var notAConfiguration: PoolError { .failed("cannot change \(url.path): it is not a pool configuration") }

    func save(_ fleet: FleetLimits) throws {
        guard var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let object = try JSON.object(fleet) as? [String: Any] else { throw notAConfiguration }
        var limits = root["fleet"] as? [String: Any] ?? [:]
        limits["leaseMinutes"] = nil
        root["fleet"] = limits.merging(object) { $1 }
        try write(root)
    }

    func save(_ slot: Slot) throws {
        guard var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              var slots = root["slots"] as? [[String: Any]],
              let object = try JSON.object(slot) as? [String: Any] else { throw notAConfiguration }
        if let index = slots.firstIndex(where: { $0["id"] as? String == slot.id }) {
            // The profile is an object of its own, with keys we may not know.
            slots[index].merge(object) { old, new in
                guard let old = old as? [String: Any], let new = new as? [String: Any] else { return new }
                return old.merging(new) { $1 }
            }
        } else {
            slots.append(object)
        }
        root["slots"] = slots
        try write(root)
    }

    private func write(_ root: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
    }
}

struct PoolFile: Decodable {
    var listen: String?
    var fleet: FleetLimits?
    var baseline: Baseline?
    var slots: [Slot]
    var tools: ToolsFile?

    struct ToolsFile: Decodable {
        var xcrun: String?
    }

    func makeConfig() throws -> PoolConfig {
        let mb = 1024 * 1024
        let baseline = self.baseline ?? Baseline(
            stock: Int64(2646 * mb),
            slimOn: Int64(688 * mb),
            slimAuto: Int64(491 * mb),
            comparisonStock: Int64(2646 * mb)
        )
        let fleet = self.fleet ?? FleetLimits(id: "w10", maxSessions: max(slots.count, 1))
        return PoolConfig(
            listen: listen ?? "127.0.0.1:8765",
            mock: false,
            fleet: fleet,
            baseline: baseline,
            slots: slots,
            xcrun: tools?.xcrun ?? "xcrun"
        )
    }
}

public func validateListen(_ address: String) throws {
    let parts = address.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, let port = Int(parts[1]), port >= 0, port <= 65535 else {
        throw PoolError.invalid("listen \(address) is not host:port")
    }
    let host = String(parts[0])
    if host.caseInsensitiveCompare("localhost") == .orderedSame || host == "127.0.0.1" {
        return
    }
    throw PoolError.invalid("telemetry must bind to loopback, got \(address)")
}
