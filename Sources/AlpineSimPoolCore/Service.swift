import Foundation

public let sourceMCP = "MCP"
public let sourceCLI = "CLI"
public let sourceUI = "UI"
/// What the pool does by itself.
public let sourcePool = "POOL"

public protocol ControlAPI: AnyObject {
    /// An empty slot means every slot.
    func up(source: String, slot: String) throws -> Fleet
    func checkout(source: String, owner: String, slot: String) throws -> Session
    /// An empty lease releases whoever holds the simulator.
    func release(source: String, id: String, lease: String) throws -> Session
    func status(source: String) throws -> Fleet
    /// Erases a simulator. An empty lease means one that nobody holds.
    func reset(source: String, id: String, lease: String) throws -> Session
    func services(source: String, session: String) throws -> ServiceReport
    func saveLimits(source: String, maxSessions: Int, leaseMinutes: Int?) throws -> Fleet
    /// Adds a slot (`create`) or changes the one with the same id.
    func saveSlot(source: String, slot: Slot, create: Bool) throws -> Fleet
    func deviceOptions(source: String) throws -> DeviceOptions
    func down(source: String) throws -> Fleet
    /// An empty slot means every slot.
    func shutdown(source: String, slot: String) throws -> Fleet
    func prune(source: String) throws -> PruneResult
    // With a lease, these fail once it has ended. Nil means whoever holds it.
    func screenshot(source: String, session: String, lease: String?) throws -> Data
    func install(source: String, session: String, lease: String?, appPath: String) throws
    func launch(source: String, session: String, lease: String?, bundleID: String) throws
    func openURL(source: String, session: String, lease: String?, url: String) throws
    func profiles(source: String) throws -> ProfileList
    func installWidget(source: String, session: String, lease: String?, appPath: String, bundleID: String) throws -> WidgetResult
    func setOrientation(source: String, session: String, lease: String?, orientation: String) throws
    func displayInfo(source: String, session: String, lease: String?) throws -> Data
    func biometrics(source: String, session: String, lease: String?, kind: String, match: Bool) throws
    func memoryWarning(source: String, session: String, lease: String?, pid: Int) throws
    func slim(source: String, session: String, lease: String?, mode: String, except: [String], keep: [String]) throws -> Session
}

public extension ControlAPI {
    func up(source: String) throws -> Fleet { try up(source: source, slot: "") }
    func shutdown(source: String) throws -> Fleet { try shutdown(source: source, slot: "") }
}

public struct WidgetFailure: Error, CustomStringConvertible {
    public var result: WidgetResult
    public var message: String
    public var description: String { message }
}

public final class PoolService: ControlAPI {
    public let pool: Pool
    public let log: ActivityLog
    public let config: PoolConfig
    /// What a request must carry. Nil lets every program on this Mac in, which is
    /// for the mock only. Set it before the server starts.
    public var key: String?

    public init(pool: Pool, config: PoolConfig, log: ActivityLog = ActivityLog()) {
        self.pool = pool
        self.config = config
        self.log = log
    }

    public func health() -> Health {
        Health(ok: true, version: AlpineSimPool.version, mock: config.mock, fleetId: config.fleet.id, pid: Int(ProcessInfo.processInfo.processIdentifier))
    }

    public func up(source: String, slot: String) throws -> Fleet {
        try traced(source, "pool.up", "", summary: slot) { try pool.up(slotID: slot).shown(to: source) }
    }

    /// Frees what was forgotten. `serve` calls it now and then, so that it also
    /// happens while nobody asks for a simulator.
    public func expireLeases(except owner: String = "") {
        let start = Date()
        for freed in pool.expireLeases(except: owner) {
            record(sourcePool, "pool.expire", freed.id, "not used by \(freed.owner) any more", start, nil)
        }
    }

    public func checkout(source: String, owner: String, slot: String) throws -> Session {
        expireLeases(except: owner)
        let start = Date()
        do {
            let session = try pool.checkout(owner: owner, slotID: slot)
            record(source, "pool.checkout", session.id, "\(session.runtime) · \(session.deviceType)", start, nil)
            return session
        } catch {
            var error = error
            if error as? PoolError == .unknownSlot { error = PoolError.invalid("unknown slot \(slot); this pool has \(pool.slotIDs.joined(separator: ", "))") }
            record(source, "pool.checkout", "", "\(owner) \(slot)", start, error)
            throw error
        }
    }

    public func release(source: String, id: String, lease: String) throws -> Session {
        try traced(source, "pool.release", id) { try pool.release(id: id, token: lease) }
    }

    public func reset(source: String, id: String, lease: String) throws -> Session {
        try traced(source, "pool.reset", id) { try pool.reset(id: id, token: lease) }
    }

    public func services(source: String, session: String) throws -> ServiceReport { try pool.services(id: session) }

    public func saveLimits(source: String, maxSessions: Int, leaseMinutes: Int?) throws -> Fleet {
        let summary = "max \(maxSessions), lease \(leaseMinutes.map { "\($0) min" } ?? "unlimited")"
        return try traced(source, "pool.limits", "", summary: summary) {
            try pool.saveLimits(maxSessions: maxSessions, leaseMinutes: leaseMinutes).shown(to: source)
        }
    }

    public func status(source: String) throws -> Fleet {
        expireLeases()
        let start = Date()
        do {
            let fleet = try pool.status().shown(to: source)
            if source == sourceMCP || source == sourceCLI {
                record(source, "pool.status", "", "\(fleet.active)/\(fleet.capacity) active", start, nil)
            }
            return fleet
        } catch {
            if source == sourceMCP || source == sourceCLI {
                record(source, "pool.status", "", "status", start, error)
            }
            throw error
        }
    }

    public func saveSlot(source: String, slot: Slot, create: Bool) throws -> Fleet {
        try traced(source, create ? "pool.add" : "pool.configure", "", summary: slot.id) { try pool.saveSlot(slot, create: create).shown(to: source) }
    }

    public func deviceOptions(source: String) throws -> DeviceOptions { try pool.deviceOptions() }

    public func down(source: String) throws -> Fleet {
        try traced(source, "pool.down", "") { try pool.down().shown(to: source) }
    }

    public func shutdown(source: String, slot: String) throws -> Fleet {
        try traced(source, "pool.shutdown", "", summary: slot) { try pool.shutdown(slotID: slot).shown(to: source) }
    }

    /// Shuts everything down before the process ends.
    public func close(source: String) throws -> Fleet {
        try traced(source, "pool.close", "") { try pool.close().shown(to: source) }
    }

    public func prune(source: String) throws -> PruneResult {
        let start = Date()
        do {
            let deleted = try pool.prune()
            let fleet = try pool.status().shown(to: source)
            let result = PruneResult(deleted: deleted, warnings: ["disk clean is not part of alpinesimpool; simslim is not required"], fleet: fleet)
            record(source, "pool.prune", "", "deleted \(deleted.count)", start, nil)
            return result
        } catch {
            record(source, "pool.prune", "", "prune", start, error)
            throw error
        }
    }

    public func screenshot(source: String, session: String, lease: String? = nil) throws -> Data {
        let start = Date()
        do {
            let data = try pool.screenshot(id: session, lease: lease, watching: source == sourceUI)
            if source == sourceMCP || source == sourceCLI {
                record(source, "sim.screenshot", session, "\(data.count) bytes", start, nil)
            }
            return data
        } catch {
            if source == sourceMCP || source == sourceCLI {
                record(source, "sim.screenshot", session, "screenshot", start, error)
            }
            throw error
        }
    }

    public func install(source: String, session: String, lease: String? = nil, appPath: String) throws {
        try tracedVoid(source, "sim.install", session, appPath) { try pool.install(id: session, lease: lease, appPath: appPath) }
    }

    public func launch(source: String, session: String, lease: String? = nil, bundleID: String) throws {
        try tracedVoid(source, "sim.launch", session, bundleID) { try pool.launch(id: session, lease: lease, bundleID: bundleID) }
    }

    public func openURL(source: String, session: String, lease: String? = nil, url: String) throws {
        try tracedVoid(source, "sim.openurl", session, url) { try pool.openURL(id: session, lease: lease, url: url) }
    }

    public func profiles(source: String) throws -> ProfileList {
        let list = ProfileList.builtIn
        if source == sourceMCP || source == sourceCLI {
            log.add(source: source, method: "sim.profiles", session: "", summary: "\(list.categories.count) categories", durationMs: 0, ok: true, error: "")
        }
        return list
    }

    public func installWidget(source: String, session: String, lease: String? = nil, appPath: String, bundleID: String) throws -> WidgetResult {
        let start = Date()
        let result: WidgetResult
        do {
            result = try makeWidget(session: session, lease: lease, appPath: appPath, bundleID: bundleID)
        } catch let failure as WidgetFailure {
            record(source, "sim.widget", failure.result.session, bundleID, start, failure)
            throw failure
        } catch {
            record(source, "sim.widget", session, bundleID, start, error)
            throw error
        }
        record(source, "sim.widget", result.session, bundleID, start, nil)
        return result
    }

    public func setOrientation(source: String, session: String, lease: String? = nil, orientation: String) throws {
        try tracedVoid(source, "sim.orientation", session, orientation) {
            try pool.setOrientation(id: session, lease: lease, orientation: orientation)
        }
    }

    public func displayInfo(source: String, session: String, lease: String? = nil) throws -> Data {
        let start = Date()
        do {
            let data = try pool.displayInfo(id: session, lease: lease)
            record(source, "sim.displays", session, "displays", start, nil)
            return data
        } catch {
            record(source, "sim.displays", session, "displays", start, error)
            throw error
        }
    }

    public func biometrics(source: String, session: String, lease: String? = nil, kind: String, match: Bool) throws {
        try tracedVoid(source, "sim.biometrics", session, kind) {
            try pool.biometrics(id: session, lease: lease, kind: kind, match: match)
        }
    }

    public func memoryWarning(source: String, session: String, lease: String? = nil, pid: Int) throws {
        try tracedVoid(source, "sim.memoryWarning", session, "pid \(pid)") {
            try pool.memoryWarning(id: session, lease: lease, pid: pid)
        }
    }

    public func slim(source: String, session: String, lease: String? = nil, mode: String, except: [String], keep: [String]) throws -> Session {
        try traced(source, mode == "off" ? "slim.off" : "slim.on", session) {
            var changed = try pool.reslim(id: session, lease: lease, mode: mode, except: except, keep: keep)
            // Whoever did not name the lease does not learn it here.
            if lease == nil, source != sourceUI { changed.lease = "" }
            return changed
        }
    }

    private func makeWidget(session: String, lease: String?, appPath: String, bundleID: String) throws -> WidgetResult {
        let current = try pool.lookup(session)
        if let lease, lease != current.lease { throw PoolError.invalid("this lease on \(current.id) has already ended") }
        let profile = SlimProfile(name: current.profileName, mode: current.profileMode, except: current.except, keep: current.keep, platform: "iOS")
        let allows = profile.allowsWidgets()
        var result = WidgetResult(
            session: current.id,
            udid: current.udid,
            installed: false,
            launched: false,
            profileAllowsWidgets: allows,
            mode: profile.mode,
            except: profile.except,
            chronod: allows ? "enabled" : "stripped",
            homeScreenPlacement: "unverified",
            disabledPlist: current.disabledPlist,
            verify: widgetVerify(udid: current.udid)
        )
        if !allows {
            throw WidgetFailure(result: result, message: "widgets are stripped on this profile; use mode auto or except widgets")
        }
        if appPath.isEmpty || bundleID.isEmpty {
            throw WidgetFailure(result: result, message: "appPath and bundleID are required")
        }
        try pool.installAndLaunch(id: current.id, lease: current.lease, appPath: appPath, bundleID: bundleID)
        result.installed = true
        result.launched = true
        return result
    }

    private func traced<T>(_ source: String, _ method: String, _ session: String, summary: String = "", _ body: () throws -> T) throws -> T {
        let start = Date()
        let summary = summary.isEmpty ? method : summary
        do {
            let value = try body()
            record(source, method, session, summary, start, nil)
            return value
        } catch {
            record(source, method, session, summary, start, error)
            throw error
        }
    }

    private func tracedVoid(_ source: String, _ method: String, _ session: String, _ summary: String, _ body: () throws -> Void) throws {
        let start = Date()
        do {
            try body()
            record(source, method, session, summary, start, nil)
        } catch {
            record(source, method, session, summary, start, error)
            throw error
        }
    }

    private func record(_ source: String, _ method: String, _ session: String, _ summary: String, _ start: Date, _ error: Error?) {
        log.add(
            source: source,
            method: method,
            session: session,
            summary: summary,
            durationMs: Date().timeIntervalSince(start) * 1000,
            ok: error == nil,
            error: error.map { "\($0)" } ?? ""
        )
    }
}

func widgetVerify(udid: String) -> [String] {
    let plist = DisabledStore.hostPath(udid: udid)
    let springboard = "~/Library/Developer/CoreSimulator/Devices/\(udid)/data/Library/SpringBoard/"
    return [
        "Widgets stay available when the profile is auto or on with except widgets. chronod is com.apple.chronod.",
        "After xcrun simctl clone, re-apply the profile before boot. Launchd overrides live at \(plist) and do not survive a raw simctl clone.",
        "Install the WidgetKit host .app with xcrun simctl install and launch the containing app with xcrun simctl launch.",
        "Confirm chronod: xcrun simctl spawn \(udid) launchctl print system/com.apple.chronod",
        "Home Screen placement is not done by this tool. Inspect \(springboard) and take xcrun simctl io \(udid) screenshot.",
    ]
}
