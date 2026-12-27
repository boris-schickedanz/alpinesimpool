#if os(macOS)
@preconcurrency import AlpineSimPoolCore
import AppKit
import Foundation
import Observation

enum Launch: Equatable {
    /// The pools of this Mac, with setup and the switch.
    case local
    /// Only the pool at this address.
    case daemon(URL)
    /// Made-up simulators inside the app.
    case preview

    static func parse(_ arguments: [String]) -> Launch {
        if arguments.contains("--preview") { return .preview }
        if let index = arguments.firstIndex(of: "--daemon"), index + 1 < arguments.count, let url = URL(string: arguments[index + 1]) {
            return .daemon(url)
        }
        return .local
    }
}

/// What the window shows.
enum Phase: Equatable {
    case connecting
    /// Nothing is set up on this Mac yet.
    case setup
    /// There is a pool, and it is switched off.
    case off
    case on
    /// The pool named at launch does not answer.
    case unreachable
}

struct Shot {
    var png: Data
    var image: NSImage
}

@MainActor
@Observable
final class DashboardModel {
    var fleet: Fleet?
    var activity: [ActivityEvent] = []
    var p50Ms: Double = 0
    var selectedID: String?
    /// The last picture of each simulator being watched: the selected one, or
    /// all of them. Empty as soon as the pool does not answer.
    private(set) var shots: [String: Shot] = [:]
    var screenshot: Shot? { selectedID.flatMap { shots[$0] } }
    var showingAll = false
    private(set) var services: [String: ServiceReport] = [:]
    var paused = false
    var selectedOnly = false
    var showingSurface = false
    /// Failure of the last command, kept until the next one starts.
    var commandError = ""
    /// Failure of the last poll, cleared by the next that succeeds.
    var connectionError = ""
    var lastError: String { commandError.isEmpty ? connectionError : commandError }
    let frameSource: SimulatorFrameSource = UnattachedFrameSource()
    let launch: Launch
    let setup: PoolSetup
    /// The address of the pool being shown.
    private(set) var address: URL?
    /// The pool the user picked when several run.
    private var chosenFleet: String?
    /// The user wants a pool of their own beside the running one.
    private(set) var isAddingPool = false

    /// Set while a command the user started is running.
    var working = ""
    /// Slots being started or shut down, with the label to show.
    var slotWork: [String: String] = [:]

    private var api: ControlAPI?
    private var feed: ((UInt64) throws -> ActivityPage)?
    private var lastEventID: UInt64 = 0
    private var refreshing = false
    private var refreshAgain = false

    init(launch: Launch, setup: PoolSetup? = nil) {
        self.launch = launch
        self.setup = setup ?? PoolSetup()
    }

    var phase: Phase {
        switch launch {
        case .preview: return .on
        case .daemon: return connectionError.isEmpty ? (fleet == nil ? .connecting : .on) : .unreachable
        case .local:
            if isAddingPool { return .setup }
            if address != nil { return .on }
            if !setup.hasLooked { return .connecting }
            return setup.known.isEmpty ? .setup : .off
        }
    }

    /// The pool to show: the picked one, else our own, else whatever there is.
    private var wantedPool: String? {
        chosenFleet ?? setup.own?.fleet.id ?? setup.pools.first?.fleetID ?? setup.known.first?.id
    }

    /// The pool in the window, also when it is off.
    var shownPool: String? { fleet?.fleetId ?? (launch == .local ? wantedPool : nil) }

    /// Its configuration file, when we know it.
    var configFile: URL? {
        setup.known.first { $0.id == shownPool }?.config.map { URL(fileURLWithPath: $0) }
    }

    /// Older pools lack reset, limits and the service report.
    var isCurrent: Bool {
        guard let version = fleet?.version else { return false }
        return version.compare("0.3.0", options: .numeric) != .orderedAscending
    }

    /// What stopping the pool does, for the question before it.
    var stopMessage: String {
        let owners = (fleet?.sessions ?? []).map(\.owner).filter { !$0.isEmpty }
        let effect = "Its simulators shut down and free their memory. They are kept for the next start."
        return owners.isEmpty ? effect : "In use by \(owners.joined(separator: ", ")). " + effect
    }

    /// Whether the pool being shown runs in the background process of this Mac.
    var isOurs: Bool { launch == .local && fleet.map { setup.isBackground($0.fleetId) } == true }
    /// Also one from a terminal, unless its version cannot be asked to end.
    var canStop: Bool { isOurs || launch == .local && setup.pools.contains { $0.fleetID == fleet?.fleetId && $0.host != nil } }
    /// It runs the program of an earlier version of the app.
    var isOutdated: Bool { isOurs && fleet?.version != AlpineSimPool.version }

    var selected: Session? {
        fleet?.sessions.first { $0.id == selectedID }
    }

    var visibleActivity: [ActivityEvent] {
        guard selectedOnly, let selectedID else { return activity }
        return activity.filter { $0.session == selectedID || $0.session.isEmpty }
    }

    func run() async {
        switch launch {
        case .preview: await showDemo()
        case .daemon(let url): show(url)
        case .local: break
        }
        async let reports: Void = watchServices()
        var tick = 0
        while !Task.isCancelled {
            if launch == .local, tick % 4 == 0 || !connectionError.isEmpty { await choosePool() }
            if !paused { await refresh() }
            tick += 1
            try? await Task.sleep(for: .seconds(1))
        }
        await reports
    }

    // MARK: - which pool

    private func choosePool() async {
        await setup.look()
        // A picked pool that ended and cannot be started here: back to ours, or another one.
        if let chosen = chosenFleet, !setup.known.contains(where: { $0.id == chosen }), !setup.pools.contains(where: { $0.fleetID == chosen }) { chosenFleet = nil }
        let wanted = wantedPool
        let pool = setup.pools.first { $0.fleetID == wanted }
        if pool?.url != address { show(pool?.url) }
    }

    func choose(fleet: String) {
        chosenFleet = fleet
        isAddingPool = false
        Task { await choosePool(); await refresh() }
    }

    func addPool() { isAddingPool = true }
    func cancelAddingPool() { isAddingPool = false }

    /// Starts the pool in the window, or the first one of this Mac.
    func startPool() {
        let name = isAddingPool || setup.known.isEmpty ? nil : shownPool
        Task { await start(pool: name, create: false) }
    }

    /// Makes a pool beside the others, and starts it.
    func createPool(named name: String) {
        Task { await start(pool: name.trimmingCharacters(in: .whitespaces), create: true) }
    }

    private func start(pool name: String?, create: Bool) async {
        guard await setup.startPool(name, create: create) else {
            commandError = setup.error
            return
        }
        chosenFleet = name ?? setup.own?.fleet.id
        isAddingPool = false
        await choosePool()
        await refresh()
    }

    func stopPool() {
        guard let name = shownPool else { return }
        Task {
            let done = await setup.stopPool(name)
            await choosePool()
            if !done { commandError = setup.error }
        }
    }

    private func show(_ url: URL?) {
        address = url
        fleet = nil
        activity = []
        lastEventID = 0
        selectedID = nil
        shots = [:]
        services = [:]
        connectionError = ""
        commandError = ""
        paused = false
        wantedLimits = nil
        guard let url else {
            api = nil
            feed = nil
            return
        }
        let client = setup.client(url)
        api = client
        feed = { try client.activity(since: $0) }
        Task { await setup.lookAtAgents(pool: url) }
    }

    func start(_ slot: Slot) { perform("Starting", slot: slot.id) { _ = try $0.up(source: sourceUI, slot: slot.id) } }
    func shutdown(_ slot: Slot) { perform("Stopping", slot: slot.id) { _ = try $0.shutdown(source: sourceUI, slot: slot.id) } }

    /// Returns when the pool has it, so that the editor can stay open until then.
    func save(_ slot: Slot, create: Bool) async throws {
        guard let api, working.isEmpty, slotWork[slot.id] == nil else {
            throw PoolError.failed("\(slot.id) is busy. Try again in a moment.")
        }
        slotWork[slot.id] = "Saving"
        commandError = ""
        defer { slotWork[slot.id] = nil }
        do {
            try await background { _ = try api.saveSlot(source: sourceUI, slot: slot, create: create) }
        } catch {
            // The editor may have been closed meanwhile.
            commandError = "\(error)"
            throw error
        }
        await refresh()
    }

    func deviceOptions() async throws -> DeviceOptions {
        guard let api else { throw PoolError.failed("not connected") }
        return try await background { try api.deviceOptions(source: sourceUI) }
    }

    func sessions(of slot: Slot) -> [Session] {
        fleet?.sessions.filter { $0.slot == slot.id } ?? []
    }

    /// Simulators whose slot is no longer configured, or all of them when the
    /// daemon does not list its slots.
    var otherSessions: [Session] {
        let known = Set((fleet?.slots ?? []).map(\.id))
        return fleet?.sessions.filter { !known.contains($0.slot) } ?? []
    }

    var stoppedSessions: [Session] { fleet?.sessions.filter { $0.state == "stopped" && $0.owner.isEmpty } ?? [] }

    func startAll() { perform("Starting simulators") { _ = try $0.up(source: sourceUI) } }
    func shutdownAll() { perform("Shutting down") { _ = try $0.shutdown(source: sourceUI) } }
    func deleteStopped() { perform("Deleting") { _ = try $0.prune(source: sourceUI) } }

    func release(_ session: Session) {
        perform("Releasing", slot: session.slot) { _ = try $0.release(source: sourceUI, id: session.id, lease: session.lease) }
    }

    func reset(_ session: Session) {
        perform("Resetting", slot: session.slot) { _ = try $0.reset(source: sourceUI, id: session.id, lease: session.lease) }
    }

    /// What the user set and the pool does not have yet.
    private var wantedLimits: FleetLimits?
    private var isSavingLimits = false
    var capacity: Int { wantedLimits?.maxSessions ?? fleet?.capacity ?? 1 }
    var leaseMinutes: Int? { wantedLimits.map(\.leaseMinutes) ?? fleet?.leaseMinutes }

    /// Shown at once and saved when the clicking stops, so that none is lost.
    func saveLimits(maxSessions: Int, leaseMinutes: Int?) {
        guard let api, let fleet else { return }
        wantedLimits = FleetLimits(id: fleet.fleetId, maxSessions: maxSessions, leaseMinutes: leaseMinutes)
        if isSavingLimits { return }
        isSavingLimits = true
        commandError = ""
        Task {
            while let limits = wantedLimits {
                try? await Task.sleep(for: .milliseconds(400))
                guard limits == wantedLimits else { continue }
                do {
                    try await background { _ = try api.saveLimits(source: sourceUI, maxSessions: limits.maxSessions, leaseMinutes: limits.leaseMinutes) }
                    await refresh()
                } catch {
                    commandError = "\(error)"
                }
                if limits == wantedLimits { wantedLimits = nil }
            }
            isSavingLimits = false
        }
    }

    func clearActivity() { activity.removeAll() }

    func toggleCategory(_ category: String) {
        guard let session = selected else { return }
        let profile = SlimProfile(mode: session.profileMode, except: session.except, keep: session.keep).toggling(category)
        perform("Restarting \(session.deviceType)") {
            _ = try $0.slim(source: sourceUI, session: session.id, lease: session.lease, mode: profile.mode, except: profile.except, keep: profile.keep)
        }
    }

    private func showDemo() async {
        let config = PoolConfig.preview()
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        _ = try? service.up(source: sourceUI)
        api = service
        feed = { service.log.page(since: $0) }
    }

    /// One poll at a time, so an answer from before a command cannot overwrite
    /// the one after it. A refresh asked for meanwhile runs next.
    private func refresh() async {
        refreshAgain = true
        if refreshing { return }
        refreshing = true
        while refreshAgain {
            refreshAgain = false
            await poll()
        }
        refreshing = false
    }

    private func poll() async {
        guard let api, let feed else { return }
        // Another pool may be chosen while this one answers.
        let address = address
        do {
            let fleet = try await background { try api.status(source: sourceUI) }
            guard address == self.address else { return }
            self.fleet = fleet
            if selected == nil { selectedID = fleet.sessions.first?.id }
            let watched = fleet.sessions.filter { $0.booted && (showingAll || $0.id == selectedID) }.map(\.id)
            // A grid of full pictures would be slow to draw.
            let fresh = await Self.pictures(of: watched, from: api, height: showingAll ? 900 : nil)
            let since = lastEventID
            let page = try await background { try feed(since) }
            guard address == self.address else { return }
            shots = fresh
            if page.lastId < since {
                // The pool was restarted and counts from the beginning again.
                activity = []
                lastEventID = 0
                refreshAgain = true
                return
            }
            activity.append(contentsOf: page.events)
            if activity.count > 400 { activity.removeFirst(activity.count - 400) }
            lastEventID = page.lastId
            p50Ms = page.p50Ms
            connectionError = ""
        } catch {
            guard address == self.address else { return }
            connectionError = "\(error)"
            shots = [:]
        }
    }

    /// A few at a time: each is a process of its own on the Mac.
    private static func pictures(of sessions: [String], from api: ControlAPI, height: Int?) async -> [String: Shot] {
        let found = try? await background {
            let lock = NSLock()
            var shots: [String: Shot] = [:]
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 4
            for id in sessions {
                queue.addOperation {
                    guard let png = try? api.screenshot(source: sourceUI, session: id, lease: nil), let image = picture(png, height: height) else { return }
                    lock.withLock { shots[id] = Shot(png: png, image: image) }
                }
            }
            queue.waitUntilAllOperationsAreFinished()
            return shots
        }
        return found ?? [:]
    }

    /// What really runs changes slowly and takes a second to find out.
    private func watchServices() async {
        while !Task.isCancelled {
            if !paused, isCurrent, let api, let session = selected, session.booted {
                let report = try? await background { try api.services(source: sourceUI, session: session.id) }
                services = report.map { [session.id: $0] } ?? [:]
                for _ in 0 ..< 10 where selectedID == session.id && !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func perform(_ label: String, _ body: @escaping (ControlAPI) throws -> Void) {
        guard let api, working.isEmpty else { return }
        working = label
        commandError = ""
        Task {
            do { try await background { try body(api) } } catch { commandError = "\(error)" }
            working = ""
            await refresh()
        }
    }

    /// Slots are independent: one that boots for minutes does not block another.
    private func perform(_ label: String, slot: String, _ body: @escaping (ControlAPI) throws -> Void) {
        guard let api, working.isEmpty, slotWork[slot] == nil else { return }
        slotWork[slot] = label
        commandError = ""
        Task {
            do { try await background { try body(api) } } catch { commandError = "\(error)" }
            slotWork[slot] = nil
            await refresh()
        }
    }
}

private func picture(_ png: Data, height: Int?) -> NSImage? {
    guard let height, let source = CGImageSourceCreateWithData(png as CFData, nil) else { return NSImage(data: png) }
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: height] as [CFString: Any]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { NSImage(cgImage: $0, size: .zero) }
}
#endif
