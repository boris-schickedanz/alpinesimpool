import Foundation

public enum PoolError: Error, Equatable, CustomStringConvertible {
    case exhausted
    case notFound
    case unknownSlot
    case notBooted
    case widgetsDisabled(String)
    case invalid(String)
    case failed(String)

    public var description: String {
        switch self {
        case .exhausted: return "pool is exhausted"
        case .notFound: return "session not found"
        case .unknownSlot: return "unknown slot"
        case .notBooted: return "simulator is not booted"
        case .widgetsDisabled(let message): return message
        case .invalid(let message): return message
        case .failed(let message): return message
        }
    }

    public var statusCode: Int {
        switch self {
        case .exhausted, .widgetsDisabled: return 409
        case .notFound: return 404
        case .unknownSlot, .notBooted, .invalid: return 400
        case .failed: return 500
        }
    }
}

public struct SimProcess: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var pid: Int
    public var footprintBytes: Int64
    public var id: String { "\(pid)-\(name)" }
}

/// What the profile asks for. What really runs is in `ServiceReport`.
public struct DaemonGrid: Codable, Sendable, Equatable {
    public var total: Int
    public var stripped: Int
    /// Services the profile keeps, whether they run or not.
    public var running: Int
    public var delivery: String
    public var cells: String
}

/// The managed services of one booted simulator, as its launchd reports them.
public struct ServiceReport: Codable, Sendable, Equatable {
    /// Has a process now.
    public var running: [String]
    /// Allowed, without a process: launchd starts it when something asks.
    public var waiting: [String]
    /// Switched off by the pool.
    public var off: [String]
    /// Not part of this iOS version.
    public var absent: [String]

    public init(running: [String], waiting: [String], off: [String], absent: [String]) {
        self.running = running
        self.waiting = waiting
        self.off = off
        self.absent = absent
    }

    /// `jobs` maps every loaded label to whether it has a process.
    init(jobs: [String: Bool], disabled: Set<String>) {
        self.init(running: [], waiting: [], off: [], absent: [])
        for label in DaemonCatalog.slimmableLabels.sorted() {
            if jobs[label] == true {
                running.append(label)
            } else if disabled.contains(label) {
                off.append(label)
            } else if jobs[label] == false {
                waiting.append(label)
            } else {
                absent.append(label)
            }
        }
    }
}

public struct Session: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var udid: String
    public var slot: String
    public var deviceType: String
    public var runtime: String
    public var runtimeVersion: String
    public var state: String
    public var owner: String
    /// Identifies this checkout. Pass it to release.
    public var lease: String
    public var slim: Bool
    public var profileName: String
    public var profileMode: String
    public var except: [String]
    public var keep: [String]
    public var enabledCategories: [String]
    /// Always empty. Version 0.2 requires it in every answer.
    public var onDemandCategories: [String]
    public var strippedCategories: [String]
    public var footprintBytes: Int64
    /// False while the footprint is the profile's published estimate.
    public var footprintMeasured: Bool
    public var processCount: Int
    public var processes: [SimProcess]
    public var daemons: DaemonGrid
    public var disabledPlist: String
    public var disabledPlistPresent: Bool
    /// How long the owner has held it, and how long ago the pool last got a
    /// command for it. Nil when it is free or the daemon is older.
    public var heldSeconds: Int?
    public var idleSeconds: Int?

    public var booted: Bool { state == "ready" || state == "busy" }
}

/// What a slot can be made of on this machine.
public struct DeviceOptions: Codable, Sendable, Equatable {
    public struct Runtime: Codable, Sendable, Equatable {
        public var name: String
        public var deviceTypes: [String]
    }

    public var deviceTypes: [String]
    /// Newest first.
    public var runtimes: [Runtime]
}

public struct Fleet: Codable, Sendable, Equatable {
    public var version: String
    public var fleetId: String
    public var mock: Bool
    public var active: Int
    public var capacity: Int
    public var busy: Int
    public var ready: Int
    public var fleetRamBytes: Int64
    public var ramMeasured: Bool
    public var stockRamBytes: Int64
    public var savedRamBytes: Int64
    public var savedPercent: Double
    public var comparisonStockBytes: Int64
    public var benchmarkStockBytes: Int64
    public var benchmarkSlimOnBytes: Int64
    public var benchmarkSlimAutoBytes: Int64
    public var hostLabel: String
    public var toolLabel: String
    public var templatesCached: Int
    public var snapshotsSaved: Int
    /// Nil when the daemon is older than this field.
    public var slots: [Slot]?
    /// Nil when leases never end by themselves.
    public var leaseMinutes: Int?
    public var sessions: [Session]
}

public struct ActivityEvent: Codable, Sendable, Identifiable, Equatable {
    public var id: UInt64
    public var time: Date
    public var source: String
    public var session: String
    public var method: String
    public var summary: String
    public var durationMs: Double
    public var ok: Bool
    public var error: String
}

public struct ActivityPage: Codable, Sendable, Equatable {
    public var events: [ActivityEvent]
    public var p50Ms: Double
    public var buffered: Int
    public var total: Int
    public var lastId: UInt64
}

public struct Health: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String
    public var mock: Bool
    public var fleetId: String
    /// Missing in older versions.
    public var pid: Int?
    /// The pools that run in this process. Missing in versions that run only one,
    /// which is `fleetId`.
    public var pools: [String]?
}

public struct PruneResult: Codable, Sendable, Equatable {
    public var deleted: [String]
    public var warnings: [String]
    public var fleet: Fleet
}

public struct WidgetResult: Codable, Sendable, Equatable {
    public var session: String
    public var udid: String
    public var installed: Bool
    public var launched: Bool
    public var profileAllowsWidgets: Bool
    public var mode: String
    public var except: [String]
    public var chronod: String
    public var homeScreenPlacement: String
    public var disabledPlist: String
    public var verify: [String]
}

public struct ProfileList: Codable, Sendable, Equatable {
    public var source: String
    public var note: String
    public var benchmark: String
    public var categories: [DaemonCategory]

    /// The same for every pool of this version.
    public static var builtIn: ProfileList {
        ProfileList(
            source: "embedded simslim v0.18.0 categories",
            note: "Category megabyte figures are not additive. Shared labels stay enabled when any excepted category lists them.",
            benchmark: AlpineSimPool.benchmarkNote,
            categories: DaemonCatalog.categories
        )
    }
}

public enum ProfileEstimate {
    public static func bytes(profile: SlimProfile, baseline: Baseline) -> Int64 {
        switch profile.mode {
        case "off":
            return baseline.stock.raw
        default:
            let extra = Int64(profile.effectiveExcept().count) * 40 * 1024 * 1024
            return min(baseline.stock.raw, baseline.slimOn.raw + extra)
        }
    }

    public static func processCount(profile: SlimProfile) -> Int {
        if profile.mode == "off" { return 258 }
        return profile.allowsWidgets() ? 86 : 78
    }

    public static func processes(profile: SlimProfile) -> [SimProcess] {
        var rows = [
            SimProcess(name: "SpringBoard", pid: 120, footprintBytes: 80 * 1024 * 1024),
            SimProcess(name: "backboardd", pid: 96, footprintBytes: 36 * 1024 * 1024),
        ]
        if profile.allowsWidgets() {
            rows.append(SimProcess(name: "chronod", pid: 188, footprintBytes: 42 * 1024 * 1024))
        }
        return rows
    }
}

public func runtimeVersion(of name: String) -> String {
    if let range = name.range(of: #"\d+\.\d+"#, options: .regularExpression) {
        return String(name[range])
    }
    if let range = name.range(of: #"\d+-\d+"#, options: .regularExpression) {
        return String(name[range]).replacingOccurrences(of: "-", with: ".")
    }
    return name
}

extension Fleet {
    /// The app acts on exactly the lease it shows. An agent has its own from the
    /// checkout, and with another one it could end work that is not its own.
    func shown(to source: String) -> Fleet {
        if source == sourceUI { return self }
        var fleet = self
        for index in fleet.sessions.indices { fleet.sessions[index].lease = "" }
        return fleet
    }
}
