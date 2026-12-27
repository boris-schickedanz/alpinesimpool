import Foundation

/// The warm fleet. `cond` guards the state below and is never held while a
/// simulator command runs: an operation that changes a simulator's lifecycle
/// first puts its id in `moving`, so one slow boot never blocks the rest.
public final class Pool {
    private let cond = NSCondition()
    private let backend: SimBackend
    private var config: PoolConfig
    private let configFile: ConfigFile?
    private let store: PoolStateStore?
    private var templates: [String: PoolState.Template] = [:]
    private var busyTemplates: Set<String> = []
    private var records: [String: Record] = [:]
    private var order: [String] = []
    private var moving: Set<String> = []
    /// Held for the whole of `up`, and only ever taken before `cond`.
    private let warming = NSLock()
    /// Commands in flight per simulator. Lifecycle changes wait for them, so an
    /// install can never land in the next owner's lease.
    private var users: [String: Int] = [:]
    private var measurements: [String: Measurement] = [:]
    private var measuredAt = Date.distantPast
    private var measuring = false
    /// Slots that are being shut down, "" for all of them. Nothing is handed out
    /// or started there, or a simulator could come back behind our back.
    private var closing: [String: Int] = [:]
    /// The configuration file that the saved state belongs to.
    private var stateOwner: String?

    /// Replaced by tests.
    var now: () -> Date = { Date() }

    private static let parallelBoots = 3
    private static let measureInterval: TimeInterval = 3

    private enum State: String {
        case creating, ready, busy
        /// Known to be shut down.
        case stopped
        /// Not usable, and not known to be shut down either: it still takes up
        /// a place, and is never pruned.
        case failed
    }

    private struct Record {
        var lease: PoolState.Lease
        var state: State
        /// The last command of its owner. Looking at it in the dashboard is none.
        var lastUsed: Date {
            get { lease.used ?? .distantPast }
            set { lease.used = newValue }
        }
        var live: Bool { state != .stopped }
        var usable: Bool { state == .ready || state == .busy }
    }

    /// Without a `configFile`, changed slots last as long as this object.
    public init(backend: SimBackend, config: PoolConfig, store: PoolStateStore? = nil, configFile: ConfigFile? = nil) {
        self.backend = backend
        self.config = config
        self.store = store
        self.configFile = configFile
    }

    // MARK: - fleet

    /// Picks up the simulators an earlier process left. Only devices this pool
    /// recorded are ever adopted.
    public func recover(takeOver: Bool = false) throws {
        guard let store else { return }
        let saved = try store.load()
        if !takeOver { try checkOwner(saved) }
        stateOwner = configFile?.url.path ?? saved.config
        let devices = try backend.list()
        func find(_ udid: String, _ name: String) -> SimDevice? {
            devices.first { udid.isEmpty ? $0.name == name : $0.udid == udid }
        }
        cond.lock()
        defer { cond.unlock() }
        for (slotID, template) in saved.templates {
            guard let device = find(template.udid, template.deviceName) else { continue }
            templates[slotID] = template
            templates[slotID]?.udid = device.udid
        }
        for var lease in saved.leases {
            guard let device = find(lease.udid, lease.deviceName) else { continue }
            lease.udid = device.udid
            // A lease ends with the simulator's boot session, unless the pool
            // itself was restarting the simulator when the process died.
            if lease.token.isEmpty || lease.prepared && !device.booted {
                if !lease.token.isEmpty { lease.end() }
                lease.owner = ""
            }
            if let slot = config.slot(lease.slot.id), slot.sameDevice(as: lease.slot), slot != lease.slot {
                if lease.owner.isEmpty {
                    lease.prepared = lease.prepared && lease.profile.desiredLabels() == slot.profile.desiredLabels()
                    lease.profile = slot.profile
                }
                lease.slot = slot
            }
            let state: State
            if device.shutDown {
                state = .stopped
            } else if device.booted, lease.prepared {
                state = lease.owner.isEmpty ? .ready : .busy
            } else {
                state = .failed
            }
            lease.used = lease.used ?? now()
            records[lease.id] = Record(lease: lease, state: state)
            order.append(lease.id)
        }
        for id in order { retireIfObsolete(id) }
        try save()
    }

    /// Two projects can use the same fleet id, as copies of the example do. The
    /// second one must not shut down or delete the simulators of the first.
    private func checkOwner(_ saved: PoolState) throws {
        guard let owner = saved.config, let mine = configFile?.url.path, owner != mine,
              !saved.leases.isEmpty || !saved.templates.isEmpty,
              FileManager.default.fileExists(atPath: owner) else { return }
        if let other = try? PoolConfig.load(path: owner, mock: false), other.slots == config.slots { return }
        throw PoolError.failed("the simulators of the fleet \(config.fleet.id) belong to \(owner). Give \(mine) another fleet id, or take them over with: alpinesimpool serve --config \(mine) --take-over")
    }

    /// Fills every slot, or only the named one. A slot started by name gets at
    /// least one simulator, also when its count keeps it out of the warm fleet.
    public func up(slotID: String = "") throws -> Fleet {
        // A second caller waits for the first, then sees to whatever is missing.
        warming.lock()
        defer { warming.unlock() }
        let errors = ErrorBox()
        cond.lock()
        let slots: [Slot]
        do {
            slots = try chosen(slotID).filter { !isClosing($0.id) }
            if slots.isEmpty { throw Self.isShuttingDown }
        } catch {
            cond.unlock()
            throw error
        }
        var work: [String] = []
        // A lease that was interrupted comes before any new simulator.
        for id in order {
            guard let record = records[id], !record.lease.owner.isEmpty, !record.usable, !moving.contains(id) else { continue }
            if !slotID.isEmpty, record.lease.slot.id != slotID { continue }
            if isClosing(record.lease.slot.id) { continue }
            if record.state == .stopped, !hasRoom { continue }
            records[id]?.state = .creating
            moving.insert(id)
            work.append(id)
        }
        for slot in slots {
            let wanted = slotID.isEmpty ? slot.count : max(slot.count, 1)
            let mine = order.compactMap { records[$0] }.filter { matches($0, slot) }
            var have = mine.filter { $0.usable || $0.state == .creating }.count
            let idle = mine.filter { !$0.usable && $0.lease.owner.isEmpty && !moving.contains($0.lease.id) }
            var failed = idle.filter { $0.state == .failed }
            var stopped = idle.filter { $0.state == .stopped }
            while have < wanted {
                have += 1
                if failed.isEmpty, !hasRoom {
                    if !slotID.isEmpty { errors.add(PoolError.exhausted) }
                    break
                }
                if let next = failed.popLast() ?? stopped.popLast() {
                    let id = next.lease.id
                    records[id]?.state = .creating
                    moving.insert(id)
                    work.append(id)
                } else {
                    do { work.append(try reserve(slot, owner: "")) } catch { errors.add(error) }
                }
            }
        }
        cond.unlock()

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = Self.parallelBoots
        for id in work {
            queue.addOperation {
                self.cond.lock()
                defer { self.cond.unlock() }
                do { try self.start(id) } catch { errors.add(error) }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        if let error = errors.first { throw error }
        return try status()
    }

    /// Without a slot it is the simulator the owner already has, or one of the
    /// first slot.
    public func checkout(owner: String, slotID: String) throws -> Session {
        cond.lock()
        defer { cond.unlock() }
        if owner.trimmingCharacters(in: .whitespaces).isEmpty {
            throw PoolError.invalid("owner is required")
        }
        while true {
            // Looked up again after every wait: it may have been changed.
            let held = records.values.first { $0.lease.owner == owner }
            let slotID = slotID.isEmpty ? held?.lease.slot.id ?? config.slots.first?.id ?? "" : slotID
            guard let slot = config.slot(slotID) else { throw PoolError.unknownSlot }
            if isClosing(held?.lease.slot.id ?? slotID) { throw Self.isShuttingDown }
            if let held {
                if held.lease.slot.id != slotID { throw PoolError.invalid("owner \(owner) already holds a lease") }
                if moving.contains(held.lease.id) {
                    cond.wait()
                    continue
                }
                if held.state == .stopped, !hasRoom { throw PoolError.exhausted }
                if let session = try lease(held.lease.id, to: owner) { return session }
                continue
            }
            let free = order.compactMap { records[$0] }.filter { matches($0, slot) && $0.lease.owner.isEmpty }
            let idle = free.filter { !moving.contains($0.lease.id) }
            let pick = idle.first { $0.state == .ready }
                ?? idle.first { $0.state == .failed }
                ?? (hasRoom ? idle.first : nil)
            if let pick {
                if let session = try lease(pick.lease.id, to: owner) { return session }
                continue
            }
            // One is on its way, from `up` for example: take it when it lands.
            if free.contains(where: { moving.contains($0.lease.id) && $0.live }) {
                cond.wait()
                continue
            }
            if !hasRoom { throw PoolError.exhausted }
            let id = try reserve(slot, owner: owner)
            try start(id)
            return try session(id)
        }
    }

    /// Returns the simulator to the warm set. A profile changed during the
    /// lease is undone, so the next owner gets what the slot promises. With a
    /// token only that checkout is ended: a late retry leaves the next one alone.
    public func release(id: String, token: String = "") throws -> Session {
        try release(id: id, token: token, unusedSince: nil)
    }

    /// Ends the leases nobody has used for `leaseMinutes`: an agent that
    /// crashed never gives its simulator back. Returns what was freed.
    public func expireLeases(except owner: String = "") -> [(id: String, owner: String)] {
        cond.lock()
        guard let minutes = config.fleet.leaseMinutes else {
            cond.unlock()
            return []
        }
        let limit = now().addingTimeInterval(-Double(minutes) * 60)
        let old = order.compactMap { records[$0] }.filter {
            !$0.lease.token.isEmpty && $0.lease.owner != owner && $0.lastUsed < limit
                && !moving.contains($0.lease.id) && users[$0.lease.id, default: 0] == 0
        }
        cond.unlock()
        return old.compactMap { record in
            let freed = try? release(id: record.lease.id, token: record.lease.token, unusedSince: limit)
            return freed == nil ? nil : (record.lease.id, record.lease.owner)
        }
    }

    private func release(id: String, token: String, unusedSince limit: Date?) throws -> Session {
        cond.lock()
        defer { cond.unlock() }
        let seen = find(id).flatMap { records[$0]?.lease.token }
        let key = try claim(id)
        defer { settle(key) }
        guard let record = records[key], !record.lease.owner.isEmpty else { return try session(key) }
        if record.lease.token != (token.isEmpty ? seen : token) {
            throw PoolError.invalid("this lease on \(key) has already ended")
        }
        if let limit, record.lastUsed >= limit { throw PoolError.invalid("\(key) is in use again") }
        let profile = record.lease.slot.profile
        do {
            try apply(profile, to: key)
        } catch {
            // Nothing was changed: the lease stands, and release can be retried.
            if records[key]?.lease.profile != profile { throw error }
            warn("\(key) did not restart after its release: \(error)")
        }
        guard let restored = records[key] else { throw PoolError.notFound }
        records[key]?.lease.end()
        if restored.usable { records[key]?.state = .ready }
        do {
            try save()
        } catch {
            records[key] = restored
            throw error
        }
        retireIfObsolete(key)
        return try session(key)
    }

    public func shutdownAll() throws -> Fleet { try shutdown(slotID: "") }

    /// Shuts down the simulators of one slot and ends their leases. Empty means
    /// every slot.
    public func shutdown(slotID: String) throws -> Fleet { try shutdown(slotID: slotID, forGood: false) }

    /// Shuts everything down and hands nothing out any more: the process ends.
    public func close() throws -> Fleet { try shutdown(slotID: "", forGood: true) }

    private func shutdown(slotID: String, forGood: Bool) throws -> Fleet {
        try checkSlot(slotID)
        try closed(slotID, forGood: forGood) {
            try forEach(slotID: slotID, { _ in true }) { key in
                guard let device = try self.device(key) else {
                    self.forget(key)
                    return
                }
                try self.unlocked { try self.backend.shutdown(udid: device.udid) }
                self.records[key]?.state = .stopped
                self.records[key]?.lease.end()
            }
        }
        return try status()
    }

    private static let isShuttingDown = PoolError.failed("the pool is shutting simulators down; try again when that is done")

    private func isClosing(_ slotID: String) -> Bool { closing[""] != nil || closing[slotID] != nil }

    /// After a failure the slot is open again, also one that was to be closed
    /// for good.
    private func closed(_ slotID: String, forGood: Bool = false, _ body: () throws -> Void) throws {
        cond.lock()
        closing[slotID, default: 0] += 1
        cond.broadcast()
        cond.unlock()
        var done = false
        defer {
            if !(done && forGood) {
                cond.lock()
                let left = closing[slotID, default: 1] - 1
                closing[slotID] = left == 0 ? nil : left
                cond.unlock()
            }
        }
        try body()
        done = true
    }

    /// Puts a simulator back to the state of a new one: apps, data and settings
    /// are gone. It keeps its lease and profile, and runs again if it ran before.
    /// The token is that of the lease to keep; without one the simulator must be
    /// free, so nobody's data is erased by accident.
    public func reset(id: String, token: String = "") throws -> Session {
        cond.lock()
        defer { cond.unlock() }
        let key = try claim(id)
        defer { settle(key) }
        guard let before = records[key] else { throw PoolError.notFound }
        try check(before, lease: token, seen: nil)
        guard let udid = try device(key)?.udid else {
            forget(key)
            throw PoolError.notFound
        }
        // On disk first: a process that dies here finds a lease to restore, and
        // not a simulator that was shut down by somebody else.
        records[key]?.lease.prepared = false
        do {
            try save()
        } catch {
            records[key] = before
            throw error
        }
        records[key]?.state = .creating
        do {
            try unlocked { try backend.erase(udid: udid) }
        } catch {
            park(key)
            throw error
        }
        records[key]?.state = .stopped
        if before.usable {
            records[key]?.state = .creating
            do {
                try boot(key)
            } catch {
                if records[key]?.state == .creating { park(key) }
                throw error
            }
            records[key]?.state = before.state
            records[key]?.lastUsed = now()
        }
        return try session(key)
    }

    /// Changes how many simulators may run and when an unused lease ends.
    public func saveLimits(maxSessions: Int, leaseMinutes: Int?) throws -> Fleet {
        do {
            cond.lock()
            defer { cond.unlock() }
            var next = config
            next.fleet.maxSessions = maxSessions
            next.fleet.leaseMinutes = leaseMinutes
            try next.validate()
            try configFile?.save(next.fleet)
            config = next
        }
        return try status()
    }

    /// Adds a slot, or changes the one with the same id. Idle simulators follow
    /// at once, which restarts a running one when its services change. A leased
    /// one stays as it is until its release. A simulator of another device type
    /// or runtime is shut down, for prune to delete.
    public func saveSlot(_ slot: Slot, create: Bool) throws -> Fleet {
        try replaceSlot(slot, create: create)
        try forEach(slotID: slot.id, { _ in true }) { key in
            guard let slot = self.config.slot(slot.id), let lease = self.records[key]?.lease else { return }
            guard slot.sameDevice(as: lease.slot) else {
                self.retireIfObsolete(key)
                return
            }
            self.records[key]?.lease.slot = slot
            if lease.owner.isEmpty { try self.apply(slot.profile, to: key) }
        }
        return try status()
    }

    public func deviceOptions() throws -> DeviceOptions { try backend.deviceOptions() }

    /// Whether this pool runs with what its file says now.
    func follows(_ file: PoolConfig) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        return config.fleet == file.fleet && config.slots == file.slots && config.baseline == file.baseline && config.xcrun == file.xcrun
    }

    /// Before the process ends: lets work in flight finish, as long as that does
    /// not take too long. What is cut off is recorded, and repaired at the next start.
    public func settleDown(within seconds: TimeInterval) {
        cond.lock()
        defer { cond.unlock() }
        let end = Date().addingTimeInterval(seconds)
        while !moving.isEmpty || users.values.contains(where: { $0 > 0 }) {
            if !cond.wait(until: end) { return }
        }
    }

    public var slotIDs: [String] {
        cond.lock()
        defer { cond.unlock() }
        return config.slots.map(\.id)
    }

    private func replaceSlot(_ slot: Slot, create: Bool) throws {
        cond.lock()
        defer { cond.unlock() }
        var next = config
        if let index = next.slots.firstIndex(where: { $0.id == slot.id }) {
            if create { throw PoolError.invalid("a configuration named \(slot.id) already exists") }
            next.slots[index] = slot
        } else {
            if !create { throw PoolError.unknownSlot }
            next.slots.append(slot)
        }
        try next.validate()
        try configFile?.save(slot)
        config = next
    }

    private func checkSlot(_ slotID: String) throws {
        cond.lock()
        defer { cond.unlock() }
        _ = try chosen(slotID)
    }

    public func down() throws -> Fleet {
        try closed("") { try forEach({ _ in true }) { try self.delete($0) } }
        return try status()
    }

    public func prune() throws -> [String] {
        var deleted: [String] = []
        try forEach({ $0.state == .stopped && $0.lease.owner.isEmpty }) { key in
            // Somebody may have booted it outside the pool since.
            if let device = try self.device(key), !device.shutDown {
                self.records[key]?.state = .failed
                return
            }
            try self.delete(key)
            deleted.append(key)
        }
        return deleted
    }

    public func status() throws -> Fleet {
        cond.lock()
        defer { cond.unlock() }
        refreshMeasurements()
        return makeFleet()
    }

    public func lookup(_ id: String) throws -> Session {
        cond.lock()
        defer { cond.unlock() }
        guard let key = find(id) else { throw PoolError.notFound }
        return try session(key)
    }

    /// Changes the profile. A running simulator is rebooted when the set of
    /// disabled services changes; a stopped one gets it at its next boot.
    public func reslim(id: String, lease: String? = nil, mode: String, except: [String], keep: [String]) throws -> Session {
        cond.lock()
        defer { cond.unlock() }
        let seen = find(id).flatMap { records[$0]?.lease.token }
        let key = try claim(id)
        defer { settle(key) }
        guard let record = records[key] else { throw PoolError.notFound }
        try check(record, lease: lease, seen: seen)
        var profile = record.lease.profile
        profile.mode = mode
        profile.except = except
        profile.keep = keep
        try profile.validate()
        try apply(profile, to: key)
        return try session(key)
    }

    // MARK: - using a simulator
    // With a lease, a command only reaches the simulator while that lease holds:
    // an agent that comes too late does not act on somebody else's. Nil takes
    // whatever lease there is now, for the dashboard and the 0.2 clients.

    public func install(id: String, lease: String? = nil, appPath: String) throws {
        try use(id, lease: lease) { try backend.install(udid: $0, appPath: appPath) }
    }

    public func launch(id: String, lease: String? = nil, bundleID: String) throws {
        try use(id, lease: lease) { try backend.launch(udid: $0, bundleID: bundleID) }
    }

    /// `lease` is the one the caller checked the profile of.
    public func installAndLaunch(id: String, lease: String, appPath: String, bundleID: String) throws {
        try use(id, lease: lease) {
            try backend.install(udid: $0, appPath: appPath)
            try backend.launch(udid: $0, bundleID: bundleID)
        }
    }

    public func openURL(id: String, lease: String? = nil, url: String) throws {
        try use(id, lease: lease) { try backend.openURL(udid: $0, url: url) }
    }

    /// `watching` is the dashboard: it must not keep a lease alive.
    public func screenshot(id: String, lease: String? = nil, watching: Bool = false) throws -> Data {
        try use(id, lease: lease, watching: watching) { try backend.screenshot(udid: $0) }
    }

    public func services(id: String) throws -> ServiceReport {
        try use(id, watching: true) { try backend.services(udid: $0) }
    }

    public func setOrientation(id: String, lease: String? = nil, orientation: String) throws {
        try use(id, lease: lease) { try backend.setOrientation(udid: $0, orientation: orientation) }
    }

    public func displayInfo(id: String, lease: String? = nil) throws -> Data {
        try use(id, lease: lease) { try backend.displayInfo(udid: $0) }
    }

    public func biometrics(id: String, lease: String? = nil, kind: String, match: Bool) throws {
        try validateBiometric(kind)
        try use(id, lease: lease) { try backend.biometrics(udid: $0, match: match) }
    }

    public func memoryWarning(id: String, lease: String? = nil, pid: Int) throws {
        try use(id, lease: lease) { try backend.memoryWarning(udid: $0, pid: pid) }
    }

    private func use<T>(_ id: String, lease: String? = nil, watching: Bool = false, _ body: (String) throws -> T) throws -> T {
        cond.lock()
        defer { cond.unlock() }
        let seen = find(id).flatMap { records[$0]?.lease.token }
        while true {
            guard let key = find(id), let record = records[key] else { throw PoolError.notFound }
            try check(record, lease: lease, seen: seen)
            guard record.usable else { throw PoolError.notBooted }
            if moving.contains(key) {
                cond.wait()
                continue
            }
            users[key, default: 0] += 1
            defer {
                users[key, default: 1] -= 1
                if !watching {
                    records[key]?.lastUsed = now()
                    // The next process must know it too, to see who forgot theirs.
                    if config.fleet.leaseMinutes != nil, records[key]?.lease.token.isEmpty == false { saveOrWarn() }
                }
                cond.broadcast()
            }
            return try unlocked { try body(record.lease.udid) }
        }
    }

    // MARK: - lifecycle steps
    // Everything below is called with `cond` held.

    /// The caller meant the lease it names or saw, not the one that followed.
    private func check(_ record: Record, lease: String?, seen: String?) throws {
        if record.lease.token == lease ?? seen { return }
        let id = record.lease.id
        if lease == nil { throw PoolError.invalid("the lease on \(id) changed meanwhile") }
        if lease == "" { throw PoolError.invalid("\(id) is in use by \(record.lease.owner); pass the lease of that checkout") }
        throw PoolError.invalid("this lease on \(id) has already ended")
    }

    private func unlocked<T>(_ body: () throws -> T) rethrows -> T {
        cond.unlock()
        defer { cond.lock() }
        return try body()
    }

    private func claim(_ id: String) throws -> String {
        while true {
            guard let key = find(id) else { throw PoolError.notFound }
            if !moving.contains(key) {
                moving.insert(key)
                drain(key)
                return key
            }
            cond.wait()
        }
    }

    /// Waits for the commands in flight. The id is already in `moving`, which
    /// keeps new ones out, so this always ends.
    private func drain(_ key: String) {
        while users[key, default: 0] > 0 { cond.wait() }
    }

    private func settle(_ key: String) {
        moving.remove(key)
        saveOrWarn()
        cond.broadcast()
    }

    /// Records the clone before it exists; see PoolState.
    private func reserve(_ slot: Slot, owner: String) throws -> String {
        let base = "pool-\(config.fleet.id)-\(slot.slug)"
        var id = base
        var n = 2
        while records[id] != nil {
            id = "\(base)-\(n)"
            n += 1
        }
        var lease = PoolState.Lease(
            id: id, deviceName: PoolState.deviceName(id), udid: "", runtimeName: slot.runtimeName,
            slot: slot, profile: slot.profile, owner: owner, token: "", prepared: false
        )
        lease.used = now()
        records[id] = Record(lease: lease, state: .creating)
        order.append(id)
        do {
            try save()
        } catch {
            forget(id)
            throw error
        }
        moving.insert(id)
        return id
    }

    /// The simulator behind a record. A creation whose outcome was never seen is
    /// looked up by its unique name. Nil when the device does not exist.
    private func device(_ id: String) throws -> SimDevice? {
        guard let lease = records[id]?.lease else { return nil }
        let found = try unlocked {
            try backend.list().first { lease.udid.isEmpty ? $0.name == lease.deviceName : $0.udid == lease.udid }
        }
        records[id]?.lease.udid = found?.udid ?? ""
        return found
    }

    /// Boots a simulator that is already in `moving`, cloning it if needed. A
    /// lease it already carries is kept, whatever happens.
    private func start(_ id: String) throws {
        defer { settle(id) }
        guard let before = records[id] else { throw PoolError.notFound }
        let held = !before.lease.token.isEmpty
        var isNew = false
        do {
            if try device(id) == nil {
                isNew = true
                // Saved without a UDID, so a crash from here on finds the clone.
                try save()
                let made = try clone(before.lease.slot, name: before.lease.deviceName)
                records[id]?.lease.udid = made.udid
                records[id]?.lease.runtimeName = made.runtimeName
                saveOrWarn()
            }
            try boot(id)
            records[id]?.state = before.lease.owner.isEmpty ? .ready : .busy
            if !before.lease.owner.isEmpty, !held { handOut(id) }
            try save()
        } catch {
            if !held {
                records[id]?.lease.owner = ""
                records[id]?.lease.token = ""
                if records[id]?.usable == true { records[id]?.state = .ready }
            }
            if records[id]?.state == .creating { park(id) }
            // Only a clone made just now is thrown away. If that fails too its
            // record stays, so prune can try again.
            if isNew, !held, records[id]?.usable == false { try? delete(id) }
            throw error
        }
    }

    /// Boots with the record's profile. When this throws, either the simulator
    /// was not touched and its state is still `creating`, or it has been parked.
    private func boot(_ id: String) throws {
        guard let lease = records[id]?.lease else { throw PoolError.notFound }
        records[id]?.lease.prepared = false
        do {
            try save()
        } catch {
            records[id]?.lease.prepared = lease.prepared
            throw error
        }
        do {
            try unlocked { try backend.bootSlim(udid: lease.udid, profile: lease.profile) }
        } catch {
            park(id)
            throw error
        }
        records[id]?.lease.prepared = true
        measuredAt = .distantPast
    }

    /// Shuts a simulator down that cannot be used, and records whether that
    /// worked.
    private func park(_ id: String) {
        guard let udid = records[id]?.lease.udid else { return }
        let down = udid.isEmpty || (try? unlocked { try backend.shutdown(udid: udid) }) != nil
        records[id]?.state = down ? .stopped : .failed
    }

    /// A slot that now asks for another device never hands this one out again,
    /// so it must not keep a place. Prune deletes it.
    private func retireIfObsolete(_ id: String) {
        guard let record = records[id], record.live, record.lease.owner.isEmpty else { return }
        if let slot = config.slot(record.lease.slot.id), matches(record, slot) { return }
        park(id)
    }

    private func delete(_ id: String) throws {
        do {
            if let udid = try device(id)?.udid {
                try unlocked { try backend.delete(udid: udid) }
            }
        } catch {
            // The record stays, so that this can be tried again.
            if let slot = records[id]?.lease.slot { records[id]?.lease.profile = slot.profile }
            records[id]?.lease.prepared = false
            records[id]?.lease.owner = ""
            records[id]?.lease.token = ""
            park(id)
            throw error
        }
        forget(id)
    }

    /// Hands an existing simulator to `owner`, starting it if somebody shut it
    /// down. Returns nil when the device no longer exists. The lease is on disk
    /// before anyone hears of it.
    private func lease(_ id: String, to owner: String) throws -> Session? {
        guard let before = records[id] else { return nil }
        moving.insert(id)
        defer { settle(id) }
        records[id]?.lease.owner = owner
        if !before.usable { records[id]?.state = .creating }
        if before.lease.owner.isEmpty { drain(id) }
        do {
            guard let udid = try device(id)?.udid else {
                forget(id)
                return nil
            }
            if try !before.usable || !unlocked({ try backend.list().contains { $0.udid == udid && $0.booted } }) {
                records[id]?.state = .creating
                try boot(id)
            }
            records[id]?.state = .busy
            if before.lease.token.isEmpty { handOut(id) }
            records[id]?.lastUsed = now()
            try save()
            return try session(id)
        } catch {
            records[id]?.lease.owner = before.lease.owner
            records[id]?.lease.token = before.lease.token
            switch records[id]?.state {
            case .creating: records[id]?.state = before.state
            case .busy: records[id]?.state = before.lease.owner.isEmpty ? .ready : .busy
            default: break
            }
            throw error
        }
    }

    private func handOut(_ id: String) {
        records[id]?.lease.token = UUID().uuidString
        records[id]?.lease.since = now()
        records[id]?.lastUsed = now()
    }

    private func apply(_ profile: SlimProfile, to key: String) throws {
        guard let before = records[key] else { throw PoolError.notFound }
        records[key]?.lease.profile = profile
        guard before.usable, before.lease.profile.desiredLabels() != profile.desiredLabels() else { return }
        records[key]?.state = .creating
        do {
            try boot(key)
            records[key]?.state = before.state
        } catch {
            if records[key]?.state == .creating { records[key] = before }
            throw error
        }
    }

    private func clone(_ slot: Slot, name: String) throws -> PoolState.Template {
        while busyTemplates.contains(slot.id) { cond.wait() }
        busyTemplates.insert(slot.id)
        defer {
            busyTemplates.remove(slot.id)
            cond.broadcast()
        }
        var template = try self.template(slot)
        let source = template.udid
        template.udid = try unlocked { try backend.clone(udid: source, name: name) }
        return template
    }

    /// The template is created once and never booted. A simulator that has run
    /// holds absolute paths to itself, which a clone would inherit.
    private func template(_ slot: Slot) throws -> PoolState.Template {
        if var existing = templates[slot.id] {
            let found = try unlocked {
                try backend.list().first { existing.udid.isEmpty ? $0.name == existing.deviceName : $0.udid == existing.udid }
            }
            if let found {
                existing.udid = found.udid
                templates[slot.id] = existing
                if existing.slot.sameDevice(as: slot), !isOutdated(existing) { return existing }
                try unlocked { try backend.delete(udid: found.udid) }
            }
        }
        var template = PoolState.Template(
            deviceName: PoolState.deviceName("template-\(config.fleet.id)-\(slot.slug)"),
            udid: "", runtimeName: slot.runtimeName, slot: slot
        )
        templates[slot.id] = template
        try save()
        // If this throws, the entry stays: the next call looks for the device.
        let name = template.deviceName
        let made = try unlocked { try backend.create(name: name, deviceType: slot.deviceType, runtime: slot.runtime) }
        template.udid = made.udid
        if !made.runtimeName.isEmpty { template.runtimeName = made.runtimeName }
        templates[slot.id] = template
        saveOrWarn()
        return template
    }

    /// The slot asks for the newest iOS, and a newer one was installed since.
    private func isOutdated(_ template: PoolState.Template) -> Bool {
        guard template.slot.runtime.caseInsensitiveCompare(newestRuntime) == .orderedSame,
              let options = try? unlocked({ try backend.deviceOptions() }),
              let newest = options.runtimes.first(where: { $0.deviceTypes.contains(template.slot.deviceType) })?.name else { return false }
        return newest.compare(template.runtimeName, options: .numeric) == .orderedDescending
    }

    private func chosen(_ slotID: String) throws -> [Slot] {
        if slotID.isEmpty { return config.slots }
        guard let slot = config.slot(slotID) else { throw PoolError.unknownSlot }
        return [slot]
    }

    /// Runs `body` on every matching simulator and reports the first failure
    /// after trying them all. Simulators of other slots are not waited for.
    private func forEach(slotID: String = "", _ include: (Record) -> Bool, _ body: (String) throws -> Void) throws {
        cond.lock()
        defer { cond.unlock() }
        var failure: Error?
        for id in order {
            if !slotID.isEmpty, records[id]?.lease.slot.id != slotID { continue }
            guard let key = try? claim(id) else { continue }
            defer { settle(key) }
            guard let record = records[key], include(record) else { continue }
            do { try body(key) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func forget(_ id: String) {
        records[id] = nil
        order.removeAll { $0 == id }
    }

    private func save() throws {
        try store?.save(PoolState(templates: templates, leases: order.compactMap { records[$0]?.lease }, config: stateOwner))
    }

    /// For changes that a later save repeats, or that are safe to lose.
    private func saveOrWarn() {
        do {
            try save()
        } catch {
            warn("cannot save pool state: \(error)")
        }
    }

    private func warn(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    // MARK: - views

    private func matches(_ record: Record, _ slot: Slot) -> Bool {
        record.lease.slot.id == slot.id && record.lease.slot.sameDevice(as: slot)
    }

    private var hasRoom: Bool {
        records.values.filter(\.live).count < config.fleet.maxSessions
    }

    private func find(_ id: String) -> String? {
        if records[id] != nil { return id }
        if id.isEmpty { return nil }
        return records.first { $0.value.lease.udid.caseInsensitiveCompare(id) == .orderedSame }?.key
    }

    private func refreshMeasurements() {
        guard !measuring, Date().timeIntervalSince(measuredAt) > Self.measureInterval else { return }
        let udids = records.values.filter(\.usable).map(\.lease.udid)
        measuring = true
        let fresh = unlocked { (try? backend.measure(udids: udids)) ?? [:] }
        measuring = false
        measurements = fresh
        measuredAt = Date()
    }

    private func session(_ id: String) throws -> Session {
        guard let record = records[id] else { throw PoolError.notFound }
        let lease = record.lease
        let profile = lease.profile
        let parts = DaemonCatalog.partition(profile)
        let booted = record.usable
        let measured = booted ? measurements[lease.udid] : nil
        let estimate = booted ? ProfileEstimate.bytes(profile: profile, baseline: config.baseline) : 0
        // Example processes are for the mock only: their pids are made up.
        let example = booted && config.mock
        return Session(
            id: id,
            udid: lease.udid,
            slot: lease.slot.id,
            deviceType: lease.slot.deviceName,
            runtime: lease.runtimeName,
            runtimeVersion: runtimeVersion(of: lease.runtimeName),
            state: record.state.rawValue,
            owner: lease.owner,
            lease: lease.token,
            slim: profile.mode != "off",
            profileName: profile.name,
            profileMode: profile.mode,
            except: profile.except,
            keep: profile.keep,
            enabledCategories: parts.enabled,
            onDemandCategories: [],
            strippedCategories: parts.stripped,
            footprintBytes: measured?.footprintBytes ?? estimate,
            footprintMeasured: measured != nil,
            processCount: measured?.processCount ?? (example ? ProfileEstimate.processCount(profile: profile) : 0),
            processes: measured?.largest ?? (example ? ProfileEstimate.processes(profile: profile) : []),
            daemons: DaemonCatalog.grid(for: profile),
            disabledPlist: DisabledStore.hostPath(udid: lease.udid),
            disabledPlistPresent: !lease.udid.isEmpty && (try? backend.plistPresent(udid: lease.udid)) == true,
            heldSeconds: lease.token.isEmpty ? nil : lease.since.map { max(0, Int(now().timeIntervalSince($0))) },
            idleSeconds: lease.token.isEmpty ? nil : max(0, Int(now().timeIntervalSince(record.lastUsed)))
        )
    }

    private func makeFleet() -> Fleet {
        let sessions = order.compactMap { try? session($0) }
        let booted = sessions.filter(\.booted)
        let fleetRAM = booted.reduce(Int64(0)) { $0 + $1.footprintBytes }
        let stock = config.baseline.comparisonStock.raw * Int64(booted.count)
        let saved = max(Int64(0), stock - fleetRAM)
        let percent = stock == 0 ? 0 : Double(saved) / Double(stock) * 100
        return Fleet(
            version: AlpineSimPool.version,
            fleetId: config.fleet.id,
            mock: config.mock,
            active: booted.count,
            capacity: config.fleet.maxSessions,
            busy: sessions.filter { $0.state == "busy" }.count,
            ready: sessions.filter { $0.state == "ready" }.count,
            fleetRamBytes: fleetRAM,
            ramMeasured: !booted.isEmpty && booted.allSatisfy(\.footprintMeasured),
            stockRamBytes: stock,
            savedRamBytes: saved,
            savedPercent: percent,
            comparisonStockBytes: config.baseline.comparisonStock.raw,
            benchmarkStockBytes: config.baseline.stock.raw,
            benchmarkSlimOnBytes: config.baseline.slimOn.raw,
            benchmarkSlimAutoBytes: config.baseline.slimAuto.raw,
            hostLabel: "Device Hub",
            toolLabel: "alpinesimpool",
            templatesCached: templates.values.filter { !$0.udid.isEmpty }.count,
            snapshotsSaved: sessions.filter { $0.state == "stopped" }.count,
            slots: config.slots,
            leaseMinutes: config.fleet.leaseMinutes,
            sessions: sessions
        )
    }
}
