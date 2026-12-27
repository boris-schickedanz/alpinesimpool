import Foundation

public struct SimOp: Sendable, Equatable {
    public var kind: String
    public var udid: String
    public init(kind: String, udid: String) {
        self.kind = kind
        self.udid = udid
    }
}

public struct CreatedDevice: Sendable, Equatable {
    public var udid: String
    /// Name of the runtime it was created on; empty when the backend has none.
    public var runtimeName: String
}

public struct SimDevice: Sendable, Equatable {
    public var udid: String
    public var name: String
    /// CoreSimulator's word for it: Booted, Shutdown, Booting, Shutting Down.
    public var state: String
    public var booted: Bool { state == "Booted" }
    public var shutDown: Bool { state == "Shutdown" }
}

public protocol SimBackend: AnyObject {
    func deviceOptions() throws -> DeviceOptions
    func create(name: String, deviceType: String, runtime: String) throws -> CreatedDevice
    func clone(udid: String, name: String) throws -> String
    /// Boots the simulator with exactly this profile and returns once it is
    /// usable. One that is already booted is shut down first: launchd applies
    /// disable overrides only at boot.
    func bootSlim(udid: String, profile: SlimProfile) throws
    func shutdown(udid: String) throws
    /// Back to the state of a new simulator, shut down.
    func erase(udid: String) throws
    func delete(udid: String) throws
    /// What launchd says about the managed services of a booted simulator.
    func services(udid: String) throws -> ServiceReport
    func screenshot(udid: String) throws -> Data
    func install(udid: String, appPath: String) throws
    func launch(udid: String, bundleID: String) throws
    func openURL(udid: String, url: String) throws
    func disabledLabels(udid: String) throws -> Set<String>
    func plistPresent(udid: String) throws -> Bool
    func list() throws -> [SimDevice]
    /// Real memory use by UDID. Simulators that cannot be measured are absent.
    func measure(udids: [String]) throws -> [String: Measurement]
    func setOrientation(udid: String, orientation: String) throws
    func displayInfo(udid: String) throws -> Data
    func biometrics(udid: String, match: Bool) throws
    func memoryWarning(udid: String, pid: Int) throws
}

public final class MockSimBackend: SimBackend {
    public struct Device {
        public var udid: String
        public var name: String
        public var deviceType: String
        public var runtime: String
        public var state: String
        public var slim: Bool
        public var disabled: Set<String>
        public var plistPresent: Bool
        public var bootedFootprint: Int64
        public var installed: [String]
    }

    private let lock = NSLock()
    private var devices: [String: Device] = [:]
    private var ops: [SimOp] = []
    private var next: UInt64 = 0
    private let baseline: Baseline

    public init(baseline: Baseline) {
        self.baseline = baseline
    }

    public func operations() -> [SimOp] {
        lock.lock()
        defer { lock.unlock() }
        return ops
    }

    public func device(_ udid: String) -> Device? {
        lock.lock()
        defer { lock.unlock() }
        return devices[udid.uppercased()]
    }

    public func deviceOptions() throws -> DeviceOptions {
        let types = ["iPhone 17", "iPhone 17 Pro", "iPhone 17 Pro Max", "iPhone Air", "iPad Pro 13-inch (M5)"]
        return DeviceOptions(deviceTypes: types, runtimes: ["iOS 27.3", "iOS 26.5"].map { .init(name: $0, deviceTypes: types) })
    }

    public func create(name: String, deviceType: String, runtime: String) throws -> CreatedDevice {
        lock.lock()
        defer { lock.unlock() }
        let udid = makeUDID()
        devices[udid] = Device(udid: udid, name: name, deviceType: deviceType, runtime: runtime, state: "shutdown", slim: false, disabled: [], plistPresent: false, bootedFootprint: 0, installed: [])
        ops.append(SimOp(kind: "create", udid: udid))
        return CreatedDevice(udid: udid, runtimeName: runtime == newestRuntime ? "" : runtime)
    }

    public func clone(udid: String, name: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let source = devices[udid.uppercased()] else { throw PoolError.notFound }
        let id = makeUDID()
        // simctl clone does not copy disabled.plist.
        devices[id] = Device(udid: id, name: name, deviceType: source.deviceType, runtime: source.runtime, state: "shutdown", slim: false, disabled: [], plistPresent: false, bootedFootprint: 0, installed: [])
        ops.append(SimOp(kind: "clone", udid: id))
        return id
    }

    public func bootSlim(udid: String, profile: SlimProfile) throws {
        try profile.validate()
        let desired = profile.desiredLabels()
        try mutate(udid) { device in
            device.disabled = desired
            device.slim = profile.mode != "off"
            device.plistPresent = true
            device.state = "booted"
            device.bootedFootprint = ProfileEstimate.bytes(profile: profile, baseline: baseline)
        }
        record("apply", udid)
        record("boot", udid)
    }

    public func shutdown(udid: String) throws {
        try mutate(udid) { device in
            if device.state == "shutdown" { return }
            device.state = "shutdown"
        }
        record("shutdown", udid)
    }

    public func erase(udid: String) throws {
        try mutate(udid) { device in
            device.state = "shutdown"
            device.installed = []
        }
        record("erase", udid)
    }

    public func services(udid: String) throws -> ServiceReport {
        let disabled = try requireBooted(udid).disabled
        let kept = DaemonCatalog.slimmableLabels.subtracting(disabled).sorted()
        // An example, like the processes of the mock: every third one runs.
        let jobs = kept.enumerated().map { ($1, $0.isMultiple(of: 3)) }
        return ServiceReport(jobs: Dictionary(uniqueKeysWithValues: jobs), disabled: disabled)
    }

    public func delete(udid: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = udid.uppercased()
        guard devices.removeValue(forKey: key) != nil else { throw PoolError.notFound }
        ops.append(SimOp(kind: "delete", udid: key))
    }

    public func screenshot(udid: String) throws -> Data {
        let device = try requireBooted(udid)
        record("screenshot", device.udid)
        let isPad = device.deviceType.hasPrefix("iPad")
        return PNGImage.solid(width: isPad ? 60 : 37, height: 80, red: 244, green: 114, blue: 97)
    }

    public func install(udid: String, appPath: String) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: appPath, isDirectory: &isDir) else {
            throw PoolError.invalid("app bundle not found")
        }
        try mutate(udid) { device in
            guard device.state == "booted" else { throw PoolError.notBooted }
            device.installed.append(appPath)
        }
        record("install", udid)
    }

    public func launch(udid: String, bundleID: String) throws {
        if bundleID.trimmingCharacters(in: .whitespaces).isEmpty {
            throw PoolError.invalid("bundle id is required")
        }
        let device = try requireBooted(udid)
        record("launch", device.udid)
    }

    public func openURL(udid: String, url: String) throws {
        if !url.contains("://") { throw PoolError.invalid("url \(url) is not absolute") }
        let device = try requireBooted(udid)
        record("openurl", device.udid)
    }

    public func disabledLabels(udid: String) throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        guard let device = devices[udid.uppercased()] else { throw PoolError.notFound }
        return device.disabled
    }

    public func plistPresent(udid: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let device = devices[udid.uppercased()] else { throw PoolError.notFound }
        return device.plistPresent
    }

    public func list() throws -> [SimDevice] {
        lock.lock()
        defer { lock.unlock() }
        return devices.values.map { SimDevice(udid: $0.udid, name: $0.name, state: $0.state == "booted" ? "Booted" : "Shutdown") }
    }

    public func measure(udids: [String]) throws -> [String: Measurement] { [:] }

    public func setOrientation(udid: String, orientation: String) throws {
        _ = try canonicalOrientation(orientation)
        _ = try requireBooted(udid)
        record("orientation", udid)
    }

    public func displayInfo(udid: String) throws -> Data {
        _ = try requireBooted(udid)
        record("displays", udid)
        return Data(#"{"displays":[{"name":"main","width":402,"height":874}]}"#.utf8)
    }

    public func biometrics(udid: String, match: Bool) throws {
        _ = try requireBooted(udid)
        record("biometrics", udid)
    }

    public func memoryWarning(udid: String, pid: Int) throws {
        if pid <= 0 { throw PoolError.invalid("pid must be positive") }
        _ = try requireBooted(udid)
        record("memory", udid)
    }

    private func requireBooted(_ udid: String) throws -> Device {
        lock.lock()
        defer { lock.unlock() }
        guard let device = devices[udid.uppercased()] else { throw PoolError.notFound }
        if device.state != "booted" { throw PoolError.notBooted }
        return device
    }

    private func mutate(_ udid: String, _ body: (inout Device) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = udid.uppercased()
        guard var device = devices[key] else { throw PoolError.notFound }
        try body(&device)
        devices[key] = device
    }

    private func record(_ kind: String, _ udid: String) {
        lock.lock()
        defer { lock.unlock() }
        ops.append(SimOp(kind: kind, udid: udid.uppercased()))
    }

    private func makeUDID() -> String {
        next += 1
        return String(format: "MOCK0000-0000-4000-8000-%012X", next)
    }
}

/// Orientation names as `devicectl device orientation set` takes them.
public func canonicalOrientation(_ raw: String) throws -> String {
    switch normalized(raw) {
    case "portrait": return "portrait"
    case "portraitupsidedown": return "portraitUpsideDown"
    case "landscapeleft": return "landscapeLeft"
    case "landscaperight": return "landscapeRight"
    default: throw PoolError.invalid("invalid orientation \(raw)")
    }
}

/// devicectl simulates a match on whichever sensor the device has, so the kind
/// is optional and only checked for typos.
func validateBiometric(_ raw: String) throws {
    switch normalized(raw) {
    case "", "faceid", "touchid": return
    default: throw PoolError.invalid("invalid biometric \(raw)")
    }
}

private func normalized(_ raw: String) -> String {
    raw.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
}

/// A slot whose runtime is just "iOS" uses the newest installed one.
let newestRuntime = "iOS"

public final class XcodeSimBackend: SimBackend {
    public let store: DisabledStore
    public let runner: CommandRunner
    public let xcrun: String
    private let footprint: FootprintReader
    private let retryDelays: [TimeInterval]

    private static let commandTimeout: TimeInterval = 120
    /// A first boot migrates data and can take minutes on a busy Mac.
    private static let bootTimeout: TimeInterval = 600
    private static let spawnWorkers = 8

    public init(
        store: DisabledStore = DisabledStore(),
        runner: CommandRunner = FoundationRunner(),
        xcrun: String = "xcrun",
        footprint: FootprintReader? = nil,
        retryDelays: [TimeInterval] = [1, 2, 4, 8]
    ) {
        self.store = store
        self.runner = runner
        self.xcrun = xcrun
        self.footprint = footprint ?? ProcessTree.hostFootprint
        self.retryDelays = retryDelays
    }

    public func deviceOptions() throws -> DeviceOptions {
        let types = try deviceTypes()
        var runtimes: [DeviceOptions.Runtime] = []
        for item in try availableRuntimes() where item.isIOS {
            let names = types.filter { item.supports($0.identifier) }.map(\.name)
            // Several runtimes can share a name; see resolveRuntime.
            if let index = runtimes.firstIndex(where: { $0.name == item.name }) {
                runtimes[index].deviceTypes += names.filter { !runtimes[index].deviceTypes.contains($0) }
            } else {
                runtimes.append(.init(name: item.name, deviceTypes: names))
            }
        }
        runtimes.sort { $0.name.compare($1.name, options: .numeric) == .orderedDescending }
        let usable = Set(runtimes.flatMap(\.deviceTypes))
        return DeviceOptions(deviceTypes: types.map(\.name).filter(usable.contains), runtimes: runtimes)
    }

    public func create(name: String, deviceType: String, runtime: String) throws -> CreatedDevice {
        let type = try resolveDeviceType(deviceType)
        let found = try resolveRuntime(runtime, deviceType: type)
        let output = try simctl(["create", name, type, found.identifier])
        return CreatedDevice(udid: try parseUDID(output.stdout), runtimeName: found.name)
    }

    public func clone(udid: String, name: String) throws -> String {
        try parseUDID(simctl(["clone", udid, name]).stdout)
    }

    /// The overrides go into the file launchd_sim reads when it starts, so one
    /// boot comes up slim. That file is an undocumented CoreSimulator detail:
    /// the booted simulator is always read back, and whatever did not take is
    /// set through launchctl, which needs a second boot.
    public func bootSlim(udid: String, profile: SlimProfile) throws {
        try profile.validate()
        let desired = profile.desiredLabels()
        try shutdown(udid: udid)
        if let stored = try? store.readDisabled(udid: udid) {
            let change = DaemonCatalog.delta(currentDisabled: stored, desiredDisabled: desired)
            try? store.merge(udid: udid, disable: change.disable, enable: change.enable)
        }
        try bootAndWait(udid)
        var missing = DaemonCatalog.delta(currentDisabled: try liveDisabled(udid), desiredDisabled: desired)
        if missing.disable.isEmpty, missing.enable.isEmpty { return }

        try transition(udid, disable: missing.disable, enable: missing.enable)
        try shutdown(udid: udid)
        try bootAndWait(udid)
        missing = DaemonCatalog.delta(currentDisabled: try liveDisabled(udid), desiredDisabled: desired)
        let lost = missing.disable.count + missing.enable.count
        if lost > 0 {
            throw PoolError.failed("\(lost) service overrides did not survive a reboot of \(udid); slimming needs iOS 18.5 or newer")
        }
    }

    public func shutdown(udid: String) throws {
        let output = try run(["simctl", "shutdown", udid], timeout: Self.commandTimeout)
        if output.status != 0, !output.stderr.contains("current state: Shutdown") {
            throw failure(["simctl", "shutdown", udid], output)
        }
        for _ in 0..<60 {
            guard let device = try list().first(where: { $0.udid == udid.uppercased() }), !device.shutDown else { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw PoolError.failed("timed out waiting for \(udid) to shut down")
    }

    public func erase(udid: String) throws {
        try shutdown(udid: udid)
        _ = try exec(["simctl", "erase", udid], timeout: Self.bootTimeout)
    }

    public func services(udid: String) throws -> ServiceReport {
        let jobs = parseLaunchctlList(try simctl(["spawn", udid, "launchctl", "list"]).stdout)
        return ServiceReport(jobs: jobs, disabled: try liveDisabled(udid))
    }

    public func delete(udid: String) throws {
        if try list().contains(where: { $0.udid == udid.uppercased() }) {
            try shutdown(udid: udid)
            _ = try simctl(["delete", udid])
        }
        // simctl leaves the launchd directory of a deleted simulator behind.
        try store.remove(udid: udid)
    }

    public func screenshot(udid: String) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("alpinesimpool-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try simctl(["io", udid, "screenshot", url.path])
        return try Data(contentsOf: url)
    }

    public func install(udid: String, appPath: String) throws {
        guard FileManager.default.fileExists(atPath: appPath) else {
            throw PoolError.invalid("app bundle not found")
        }
        _ = try exec(["simctl", "install", udid, appPath], timeout: Self.bootTimeout)
    }

    public func launch(udid: String, bundleID: String) throws {
        if bundleID.trimmingCharacters(in: .whitespaces).isEmpty {
            throw PoolError.invalid("bundle id is required")
        }
        _ = try simctl(["launch", udid, bundleID])
    }

    public func openURL(udid: String, url: String) throws {
        if !url.contains("://") { throw PoolError.invalid("url \(url) is not absolute") }
        _ = try simctl(["openurl", udid, url])
    }

    public func disabledLabels(udid: String) throws -> Set<String> {
        try store.readDisabled(udid: udid)
    }

    public func plistPresent(udid: String) throws -> Bool {
        FileManager.default.fileExists(atPath: store.path(for: udid).path)
    }

    public func list() throws -> [SimDevice] {
        try parseSimctlDevices(simctl(["list", "devices", "--json"]).stdout)
    }

    public func measure(udids: [String]) throws -> [String: Measurement] {
        if udids.isEmpty { return [:] }
        let arguments = ["-axo", "pid=,ppid=,command="]
        let output = try runner.run(executable: "/bin/ps", arguments: arguments, timeout: Self.commandTimeout)
        return ProcessTree.measure(ps: output.stdout, udids: udids, footprint: footprint)
    }

    public func setOrientation(udid: String, orientation: String) throws {
        let name = try canonicalOrientation(orientation)
        _ = try exec(["devicectl", "device", "orientation", "set", "--device", udid, name, "--json-output", "-"])
    }

    public func displayInfo(udid: String) throws -> Data {
        let output = try exec(["devicectl", "device", "info", "displays", "--device", udid, "--json-output", "-"])
        let data = Data(output.stdout.utf8)
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
            throw PoolError.failed("devicectl displays: invalid JSON")
        }
        return data
    }

    public func biometrics(udid: String, match: Bool) throws {
        _ = try exec(["devicectl", "device", "simulate", "biometrics", "--device", udid, match ? "--success" : "--failure", "--json-output", "-"])
    }

    public func memoryWarning(udid: String, pid: Int) throws {
        if pid <= 0 { throw PoolError.invalid("pid must be positive") }
        _ = try exec(["devicectl", "device", "process", "sendMemoryWarning", "--device", udid, "--pid", String(pid), "--json-output", "-"])
    }

    // MARK: - launchd

    /// `simctl boot` returns long before the simulator is usable; bootstatus
    /// returns when it is.
    private func bootAndWait(_ udid: String) throws {
        let output = try run(["simctl", "boot", udid], timeout: Self.bootTimeout)
        if output.status != 0, !output.stderr.contains("current state: Booted") {
            throw failure(["simctl", "boot", udid], output)
        }
        _ = try exec(["simctl", "bootstatus", udid, "-b"], timeout: Self.bootTimeout)
    }

    /// launchd_sim refuses spawns with error 124 for a few seconds around a boot.
    private func liveDisabled(_ udid: String) throws -> Set<String> {
        let arguments = ["simctl", "spawn", udid, "launchctl", "print-disabled", "system"]
        var delays = retryDelays.makeIterator()
        while true {
            let output = try run(arguments, timeout: Self.commandTimeout)
            if output.status == 0 { return DisabledStore.parsePrintDisabled(output.stdout) }
            let text = output.stdout + output.stderr
            let settling = output.status == 124 || text.contains("code=124") || text.contains("Domain is tearing down")
            guard settling, let delay = delays.next() else { throw failure(arguments, output) }
            Thread.sleep(forTimeInterval: delay)
        }
    }

    private func transition(_ udid: String, disable: [String], enable: [String]) throws {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = Self.spawnWorkers
        let errors = ErrorBox()
        let steps = disable.map { ("disable", $0) } + enable.map { ("enable", $0) }
        for (verb, label) in steps {
            queue.addOperation {
                do {
                    _ = try self.simctl(["spawn", udid, "launchctl", verb, "system/\(label)"])
                } catch {
                    errors.add(error)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        if let error = errors.first { throw error }
    }

    // MARK: - names

    private struct DeviceType: Decodable { var name: String; var identifier: String }

    private struct Runtime: Decodable {
        struct Supported: Decodable { var identifier: String }
        var name: String
        var identifier: String
        var version: String?
        var isAvailable: Bool?
        var supportedDeviceTypes: [Supported]?

        var isIOS: Bool { identifier.contains(".SimRuntime.iOS-") }
        func supports(_ deviceType: String) -> Bool {
            supportedDeviceTypes?.contains { $0.identifier == deviceType } ?? true
        }
    }

    private func deviceTypes() throws -> [DeviceType] {
        struct List: Decodable { var devicetypes: [DeviceType] }
        let output = try simctl(["list", "devicetypes", "--json"])
        return try JSONDecoder().decode(List.self, from: Data(output.stdout.utf8)).devicetypes
    }

    private func availableRuntimes() throws -> [Runtime] {
        struct List: Decodable { var runtimes: [Runtime] }
        let output = try simctl(["list", "runtimes", "--json"])
        return try JSONDecoder().decode(List.self, from: Data(output.stdout.utf8)).runtimes.filter { $0.isAvailable != false }
    }

    private func resolveDeviceType(_ name: String) throws -> String {
        if name.hasPrefix("com.apple.CoreSimulator.SimDeviceType.") { return name }
        if let hit = try deviceTypes().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return hit.identifier
        }
        throw PoolError.invalid("unknown device type \(name)")
    }

    /// Several installed runtimes can share a name (a device-specific iOS 27.2
    /// beside the general one), so only those that run this device type count.
    private func resolveRuntime(_ name: String, deviceType: String) throws -> (identifier: String, name: String) {
        let usable = try availableRuntimes().filter { $0.supports(deviceType) }
        let hit: Runtime?
        if name.caseInsensitiveCompare(newestRuntime) == .orderedSame {
            hit = usable.filter(\.isIOS).max {
                ($0.version ?? "").compare($1.version ?? "", options: .numeric) == .orderedAscending
            }
        } else {
            hit = usable.first { $0.identifier == name || $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        if let hit { return (hit.identifier, hit.name) }
        let installed = usable.map(\.name).joined(separator: ", ")
        throw PoolError.invalid("runtime \(name) is not installed for \(deviceType); installed: \(installed.isEmpty ? "none" : installed)")
    }

    // MARK: - commands

    private func simctl(_ arguments: [String]) throws -> CommandOutput {
        try exec(["simctl"] + arguments)
    }

    private func exec(_ arguments: [String], timeout: TimeInterval = commandTimeout) throws -> CommandOutput {
        let output = try run(arguments, timeout: timeout)
        if output.status != 0 { throw failure(arguments, output) }
        return output
    }

    private func run(_ arguments: [String], timeout: TimeInterval) throws -> CommandOutput {
        try runner.run(executable: xcrun, arguments: arguments, timeout: timeout)
    }

    private func failure(_ arguments: [String], _ output: CommandOutput) -> PoolError {
        let text = output.stderr.isEmpty ? output.stdout : output.stderr
        return .failed("xcrun \(arguments.joined(separator: " ")) failed (\(output.status)): \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    /// Only an exact UDID may reach a later command; simctl also accepts
    /// aliases such as "all" and "booted".
    private func parseUDID(_ stdout: String) throws -> String {
        let text = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let udid = UUID(uuidString: text) else {
            throw PoolError.failed("simctl did not return a UDID: \(text)")
        }
        return udid.uuidString
    }
}

/// Collects errors from concurrent work.
final class ErrorBox {
    private let lock = NSLock()
    private var errors: [Error] = []

    func add(_ error: Error) {
        lock.lock()
        errors.append(error)
        lock.unlock()
    }

    var first: Error? {
        lock.lock()
        defer { lock.unlock() }
        return errors.first
    }
}

/// Lines of `launchctl list`: pid or "-", last exit status, label.
func parseLaunchctlList(_ text: String) -> [String: Bool] {
    var jobs: [String: Bool] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        let fields = line.split(separator: "\t")
        guard fields.count == 3, fields[0] == "-" || Int(fields[0]) != nil else { continue }
        jobs[String(fields[2])] = fields[0] != "-"
    }
    return jobs
}

func parseSimctlDevices(_ json: String) throws -> [SimDevice] {
    struct List: Decodable {
        struct Item: Decodable { var udid: String; var name: String; var state: String }
        var devices: [String: [Item]]
    }
    return try JSONDecoder().decode(List.self, from: Data(json.utf8)).devices.values.joined().map {
        SimDevice(udid: $0.udid.uppercased(), name: $0.name, state: $0.state)
    }
}
