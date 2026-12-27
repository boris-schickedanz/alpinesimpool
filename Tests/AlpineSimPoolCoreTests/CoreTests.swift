import XCTest
@testable import AlpineSimPoolCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

final class CatalogTests: XCTestCase {
    func testSlimmableLabelsAndDescriptions() {
        let labels = DaemonCatalog.slimmableLabels
        XCTAssertEqual(labels.count, 173)
        XCTAssertEqual(CatalogData.serviceDescriptions.count, 173)
        for label in labels {
            XCTAssertFalse(DaemonCatalog.description(for: label).isEmpty, label)
        }
        XCTAssertFalse(labels.contains("com.apple.assistantd"))
        XCTAssertTrue(DaemonCatalog.managedLabels.contains("com.apple.assistantd"))
        XCTAssertTrue(DaemonCatalog.managedLabels.contains("com.apple.gamed"))
        XCTAssertTrue(DaemonCatalog.managedLabels.contains("com.apple.sharingd"))
    }

    func testExceptWidgetsKeepsSharedLabels() throws {
        let profile = SlimProfile(name: "agent-widgets", mode: "on", except: ["widgets"])
        try profile.validate()
        let desired = profile.desiredLabels()
        for label in ["com.apple.chronod", "com.apple.PosterBoard", "com.apple.liveactivitiesd", "com.apple.navd", "com.apple.linkd"] {
            XCTAssertFalse(desired.contains(label), label)
        }
        XCTAssertTrue(desired.contains("com.apple.searchd"))
        XCTAssertFalse(desired.contains("com.apple.assistantd"))
        let change = DaemonCatalog.delta(currentDisabled: ["com.apple.assistantd", "com.apple.searchd"], desiredDisabled: desired)
        XCTAssertTrue(change.enable.contains("com.apple.assistantd"))
        XCTAssertFalse(change.disable.contains("com.apple.chronod"))
        XCTAssertFalse(change.enable.contains("com.apple.searchd"))
    }

    func testPlatformExceptions() {
        let watch = DaemonCatalog.desired(except: [], keep: [], platform: "watchOS")
        XCTAssertFalse(watch.contains("com.apple.homed"))
        let vision = DaemonCatalog.desired(except: [], keep: [], platform: "visionOS")
        XCTAssertFalse(vision.contains("com.apple.mobileassetd"))
        let phone = DaemonCatalog.desired(except: [], keep: [], platform: "iOS")
        XCTAssertTrue(phone.contains("com.apple.homed"))
        XCTAssertTrue(phone.contains("com.apple.mobileassetd"))
    }

    func testAutoKeepsWidgets() {
        let auto = SlimProfile(mode: "auto")
        XCTAssertTrue(auto.allowsWidgets())
        XCTAssertTrue(auto.effectiveExcept().contains("widgets"))
        XCTAssertFalse(auto.desiredLabels().contains("com.apple.chronod"))
        let off = SlimProfile(mode: "off")
        XCTAssertTrue(off.desiredLabels().isEmpty)
        XCTAssertTrue(off.allowsWidgets())
        let stripped = SlimProfile(mode: "on")
        XCTAssertFalse(stripped.allowsWidgets())
        XCTAssertTrue(stripped.desiredLabels().contains("com.apple.chronod"))
    }

    func testAutoIsEstimatedLikeTheProfileItEquals() {
        let baseline = PoolConfig.preview().baseline
        let auto = SlimProfile(mode: "auto")
        let widgets = SlimProfile(mode: "on", except: ["widgets"])
        XCTAssertEqual(auto.desiredLabels(), widgets.desiredLabels())
        XCTAssertEqual(ProfileEstimate.bytes(profile: auto, baseline: baseline), ProfileEstimate.bytes(profile: widgets, baseline: baseline))
    }

    func testTogglingChangesOneCategory() {
        let fromOff = SlimProfile(mode: "off").toggling("siri")
        XCTAssertEqual(Set(fromOff.except), Set(DaemonCatalog.categories.map(\.id)).subtracting(["siri"]))
        XCTAssertEqual(SlimProfile(mode: "auto").toggling("siri").except, ["siri", "widgets"])
        XCTAssertEqual(SlimProfile(mode: "auto").toggling("widgets").except, [])
        XCTAssertEqual(SlimProfile(mode: "on", except: ["siri"]).toggling("siri").except, [])
    }

    func testUnknownCategory() {
        XCTAssertThrowsError(try SlimProfile(mode: "on", except: ["nope"]).validate())
    }
}

final class DisabledStoreTests: XCTestCase {
    func testMergePreservesRuntimeEntries() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DisabledStore(root: root)
        let udid = "AAAAAAAA-BBBB-CCCC-DDDD-000000000001"
        let prior: [String: Bool] = [
            "com.apple.runtime": false,
            "com.apple.searchd": true,
            "com.apple.chronod": true,
        ]
        try store.merge(udid: udid, disable: Array(prior.filter { $0.value }.keys), enable: ["com.apple.runtime"])
        try store.merge(udid: udid, disable: ["com.apple.PosterBoard"], enable: ["com.apple.searchd", "com.apple.chronod"])
        let entries = try store.readEntries(udid: udid)
        XCTAssertEqual(entries["com.apple.runtime"], false)
        XCTAssertEqual(entries["com.apple.searchd"], false)
        XCTAssertEqual(entries["com.apple.chronod"], false)
        XCTAssertEqual(entries["com.apple.PosterBoard"], true)
        XCTAssertEqual(try store.readDisabled(udid: udid), ["com.apple.PosterBoard"])
        let leftover = try FileManager.default.contentsOfDirectory(at: store.directory(udid: udid), includingPropertiesForKeys: nil)
        XCTAssertEqual(leftover.map(\.lastPathComponent), ["disabled.plist"])
        let attrs = try FileManager.default.attributesOfItem(atPath: store.path(for: udid).path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o644)
    }

    func testMissingFileIsEmpty() throws {
        let store = DisabledStore(root: temporaryDirectory())
        XCTAssertEqual(try store.readEntries(udid: "missing"), [:])
        XCTAssertEqual(store.path(for: "ABC").path, store.root.appendingPathComponent("com.apple.CoreSimulator.SimDevice.ABC/disabled.plist").path)
        XCTAssertEqual(DisabledStore.hostPath(udid: "ABC"), "/private/var/tmp/com.apple.CoreSimulator.SimDevice.ABC/disabled.plist")
    }

    func testPrintDisabledParser() {
        let text = """
        com.apple.searchd
        com.apple.chronod => disabled
        com.apple.assistantd => enabled
        # comment
        "com.apple.suggestd" => true
        "com.apple.homed" => false
        """
        let parsed = DisabledStore.parsePrintDisabled(text)
        XCTAssertTrue(parsed.contains("com.apple.searchd"))
        XCTAssertTrue(parsed.contains("com.apple.chronod"))
        XCTAssertEqual(parsed, ["com.apple.searchd", "com.apple.chronod", "com.apple.suggestd"])
    }
}

final class PoolTests: XCTestCase {
    func testCheckoutReleaseReuseAndIdempotence() throws {
        let (pool, backend, _) = makePool(maxSessions: 4)
        let first = try pool.checkout(owner: "a", slotID: "phone-17")
        let again = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertEqual(first.id, again.id)
        XCTAssertEqual(first.udid, again.udid)
        let released = try pool.release(id: first.id)
        XCTAssertEqual(released.state, "ready")
        XCTAssertEqual(released.owner, "")
        let second = try pool.checkout(owner: "b", slotID: "phone-17")
        XCTAssertEqual(second.udid, first.udid)
        XCTAssertEqual(backend.operations().filter { $0.kind == "clone" }.count, 1)
        XCTAssertThrowsError(try pool.checkout(owner: "c", slotID: "missing")) { error in
            XCTAssertEqual(error as? PoolError, .unknownSlot)
        }
    }

    func testCheckoutConcurrency() throws {
        let (pool, _, _) = makePool(maxSessions: 4)
        let lock = NSLock()
        var sessions: [Session] = []
        var errors: [PoolError] = []
        let ready = expectation(description: "checkouts")
        ready.expectedFulfillmentCount = 20
        for index in 0..<20 {
            Thread.detachNewThread {
                do {
                    let session = try pool.checkout(owner: "owner-\(index)", slotID: "phone-17")
                    lock.lock()
                    sessions.append(session)
                    lock.unlock()
                } catch let error as PoolError {
                    lock.lock()
                    errors.append(error)
                    lock.unlock()
                } catch {
                    XCTFail("unexpected \(error)")
                }
                ready.fulfill()
            }
        }
        wait(for: [ready], timeout: 10)
        XCTAssertEqual(sessions.count, 4)
        XCTAssertEqual(errors.count, 16)
        XCTAssertTrue(errors.allSatisfy { $0 == .exhausted })
        XCTAssertEqual(Set(sessions.map(\.udid)).count, 4)
        XCTAssertEqual(Set(sessions.map(\.owner)).count, 4)
    }

    func testCloneReslimAndWidgets() throws {
        let (pool, backend, config) = makePool(maxSessions: 4)
        let widgets = try pool.checkout(owner: "widgets", slotID: "phone-17")
        XCTAssertTrue(try backend.plistPresent(udid: widgets.udid))
        let kept = try backend.disabledLabels(udid: widgets.udid)
        XCTAssertFalse(kept.contains("com.apple.chronod"))
        XCTAssertFalse(kept.contains("com.apple.linkd"))
        XCTAssertFalse(kept.contains("com.apple.navd"))
        XCTAssertTrue(kept.contains("com.apple.searchd"))
        let service = PoolService(pool: pool, config: config)
        let app = temporaryDirectory().appendingPathComponent("Widget.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let installed = try service.installWidget(source: sourceCLI, session: widgets.id, appPath: app.path, bundleID: "com.example.Widget")
        XCTAssertTrue(installed.installed)
        XCTAssertTrue(installed.launched)
        XCTAssertEqual(installed.chronod, "enabled")
        XCTAssertEqual(installed.homeScreenPlacement, "unverified")
        let verify = installed.verify.joined(separator: "\n")
        XCTAssertTrue(verify.contains("disabled.plist"))
        XCTAssertTrue(verify.contains("chronod"))
        XCTAssertTrue(verify.contains("simctl clone"))
        XCTAssertTrue(verify.contains("SpringBoard"))

        let air = try pool.checkout(owner: "air", slotID: "phone-air")
        XCTAssertTrue(try backend.disabledLabels(udid: air.udid).contains("com.apple.chronod"))
        XCTAssertThrowsError(try service.installWidget(source: sourceCLI, session: air.id, appPath: app.path, bundleID: "com.example.Widget"))
        XCTAssertFalse(backend.operations().contains { $0.kind == "install" && $0.udid == air.udid.uppercased() })

        let auto = try pool.checkout(owner: "auto", slotID: "phone-17-pro")
        let autoWidget = try service.installWidget(source: sourceCLI, session: auto.id, appPath: app.path, bundleID: "com.example.Widget")
        XCTAssertEqual(autoWidget.chronod, "enabled")
    }

    func testShutdownKeepsUDIDAndPruneDeletesStopped() throws {
        let (pool, backend, _) = makePool(maxSessions: 2)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        let fleet = try pool.shutdownAll()
        XCTAssertEqual(fleet.sessions.first?.state, "stopped")
        XCTAssertEqual(fleet.sessions.first?.udid, session.udid)
        let deleted = try pool.prune()
        XCTAssertEqual(deleted, [session.id])
        XCTAssertThrowsError(try backend.plistPresent(udid: session.udid))
        let after = try pool.down()
        XCTAssertTrue(after.sessions.isEmpty)
    }

    func testActivityMedianSkipsUINoise() throws {
        let log = ActivityLog()
        log.add(source: "CLI", method: "pool.checkout", session: "", summary: "", durationMs: 1, ok: true, error: "")
        log.add(source: "CLI", method: "pool.checkout", session: "", summary: "", durationMs: 2, ok: true, error: "")
        log.add(source: "MCP", method: "pool.checkout", session: "", summary: "", durationMs: 3, ok: true, error: "")
        log.add(source: "MCP", method: "pool.checkout", session: "", summary: "", durationMs: 4, ok: true, error: "")
        let page = log.page(since: 0)
        XCTAssertEqual(page.p50Ms, 2.5)
        XCTAssertEqual(page.events.count, 4)
        let (pool, _, config) = makePool(maxSessions: 1)
        let service = PoolService(pool: pool, config: config, log: ActivityLog())
        _ = try service.status(source: sourceUI)
        _ = try service.profiles(source: sourceUI)
        XCTAssertTrue(service.log.page(since: 0).events.isEmpty)
        _ = try service.checkout(source: sourceCLI, owner: "a", slot: "phone-17")
        _ = try service.screenshot(source: sourceUI, session: "pool-w10-17")
        XCTAssertEqual(service.log.page(since: 0).events.map(\.method), ["pool.checkout"])
    }
}

final class SlotTests: XCTestCase {
    func testSlotsStartAndShutDownOnTheirOwn() throws {
        let (pool, _, config) = makePool(maxSessions: 10)
        XCTAssertEqual(try pool.status().slots?.map(\.id), config.slots.map(\.id))

        XCTAssertEqual(try pool.up(slotID: "phone-17").sessions.map(\.slot), ["phone-17"])
        _ = try pool.up(slotID: "phone-air")
        XCTAssertEqual(try pool.up(slotID: "phone-air").active, 2)
        let held = try pool.checkout(owner: "a", slotID: "phone-air")

        let fleet = try pool.shutdown(slotID: "phone-17")
        XCTAssertEqual(fleet.sessions.first { $0.slot == "phone-17" }?.state, "stopped")
        XCTAssertEqual(fleet.sessions.first { $0.slot == "phone-air" }?.lease, held.lease)

        let udid = fleet.sessions.first { $0.slot == "phone-17" }?.udid
        XCTAssertEqual(try pool.up(slotID: "phone-17").sessions.first { $0.slot == "phone-17" }?.udid, udid)
        XCTAssertEqual(try pool.shutdown(slotID: "phone-air").sessions.first { $0.slot == "phone-air" }?.owner, "")
    }

    func testStartReportsWhatItCannotDo() throws {
        let (pool, _, _) = makePool(maxSessions: 1)
        _ = try pool.up(slotID: "phone-17")
        XCTAssertThrowsError(try pool.up(slotID: "phone-air")) { XCTAssertEqual($0 as? PoolError, .exhausted) }
        XCTAssertThrowsError(try pool.up(slotID: "nope")) { XCTAssertEqual($0 as? PoolError, .unknownSlot) }
        XCTAssertThrowsError(try pool.shutdown(slotID: "nope")) { XCTAssertEqual($0 as? PoolError, .unknownSlot) }
        XCTAssertEqual(try pool.status().active, 1)
    }

    func testSlotKeptOutOfTheWarmFleetStartsByName() throws {
        var config = PoolConfig.preview()
        config.slots = [config.slots[0]]
        config.slots[0].count = 0
        let pool = Pool(backend: MockSimBackend(baseline: config.baseline), config: config)
        XCTAssertEqual(try pool.up().active, 0)
        XCTAssertEqual(try pool.up(slotID: "phone-17").active, 1)
    }

    func testShutdownDoesNotWaitForAnotherSlotBooting() throws {
        let fake = FakeSimctl()
        var config = PoolConfig.preview()
        config.mock = false
        config.slots = Array(config.slots.prefix(2))
        config.slots[1].deviceType = config.slots[0].deviceType
        let pool = Pool(backend: fake.backend, config: config, store: try PoolStateStore(directory: temporaryDirectory(), fleet: config.fleet.id))
        _ = try pool.up(slotID: "phone-17")

        let booting = DispatchSemaphore(value: 0)
        let finishBoot = DispatchSemaphore(value: 0)
        let done = DispatchGroup()
        fake.onBoot = {
            booting.signal()
            finishBoot.wait()
        }
        DispatchQueue.global().async(group: done) { _ = try? pool.up(slotID: "phone-17-pro") }
        XCTAssertEqual(booting.wait(timeout: .now() + 5), .success)
        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async(group: done) {
            _ = try? pool.shutdown(slotID: "phone-17")
            stopped.signal()
        }
        XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success)
        finishBoot.signal()
        done.wait()
        let states = try pool.status().sessions.map { "\($0.slot) \($0.state)" }
        XCTAssertEqual(states, ["phone-17 stopped", "phone-17-pro ready"])
    }

    func testSavedSlotReachesIdleSimulatorsAtOnceAndLeasedOnesAtRelease() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        _ = try pool.up()
        var slot = try XCTUnwrap(pool.status().slots?.first)
        slot.profile.except = ["siri"]
        let udid = try XCTUnwrap(pool.saveSlot(slot, create: false).sessions.first?.udid)
        XCTAssertEqual(fake.disabled(udid), slot.profile.desiredLabels())

        let held = try pool.checkout(owner: "a", slotID: slot.id)
        let before = slot.profile
        slot.profile.except = ["widgets", "siri"]
        XCTAssertEqual(try pool.saveSlot(slot, create: false).sessions.first?.lease, held.lease)
        XCTAssertEqual(fake.disabled(udid), before.desiredLabels())
        _ = try pool.release(id: held.id, token: held.lease)
        XCTAssertEqual(fake.disabled(udid), slot.profile.desiredLabels())
        XCTAssertEqual(try pool.lookup(udid).state, "ready")

        // Another device: the old simulator is never handed out again.
        slot.deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        XCTAssertEqual(try pool.saveSlot(slot, create: false).sessions.map(\.state), ["stopped"])
        XCTAssertNotEqual(try pool.checkout(owner: "b", slotID: slot.id).udid, udid)
    }

    func testAddedSlotIsWrittenToTheConfigAndCanStart() throws {
        let path = temporaryDirectory().appendingPathComponent("pool.json").path
        let original = repoRoot().appendingPathComponent("pool.example.json").path
        try FileManager.default.copyItem(atPath: original, toPath: path)
        let config = try PoolConfig.load(path: path, mock: true)
        let pool = Pool(backend: MockSimBackend(baseline: config.baseline), config: config, configFile: ConfigFile(path: path))

        var slot = config.slots[0]
        XCTAssertThrowsError(try pool.saveSlot(slot, create: true))
        slot.id = "phone-17-lean"
        XCTAssertThrowsError(try pool.saveSlot(slot, create: false)) { XCTAssertEqual($0 as? PoolError, .unknownSlot) }
        XCTAssertThrowsError(try pool.saveSlot(slot, create: true), "duplicate slug")
        XCTAssertEqual(try PoolConfig.load(path: path, mock: true).slots, config.slots)

        slot.slug = "17lean"
        slot.profile = SlimProfile(name: "custom", mode: "on")
        _ = try pool.saveSlot(slot, create: true)
        let reread = try PoolConfig.load(path: path, mock: true)
        XCTAssertEqual(reread.slots, config.slots + [slot])
        XCTAssertEqual(reread.baseline, config.baseline)
        XCTAssertEqual(reread.fleet, config.fleet)
        XCTAssertEqual(try pool.up(slotID: slot.id).sessions.map(\.slot), [slot.id])
    }

    func testSlotThatCannotBeWrittenIsNotChanged() throws {
        var config = PoolConfig.preview()
        config.slots = [config.slots[0]]
        let missing = temporaryDirectory().appendingPathComponent("gone.json").path
        let pool = Pool(backend: MockSimBackend(baseline: config.baseline), config: config, configFile: ConfigFile(path: missing))
        var slot = config.slots[0]
        slot.count = 2
        XCTAssertThrowsError(try pool.saveSlot(slot, create: false))
        XCTAssertEqual(try pool.status().slots, config.slots)
    }

    func testDeviceOptionsAreWhatIsInstalled() throws {
        let options = try FakeSimctl().backend.deviceOptions()
        XCTAssertEqual(options.deviceTypes, ["iPhone 17"])
        XCTAssertEqual(options.runtimes.map(\.name), ["iOS 27.2", "iOS 26.5"])
        XCTAssertEqual(options.runtimes.map(\.deviceTypes), [["iPhone 17"], ["iPhone 17"]])
    }

    func testDaemonActsOnOneSlot() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        let client = DaemonClient(base: URL(string: server.url)!)
        XCTAssertEqual(try client.up(source: sourceUI).active, 4)
        let fleet = try client.shutdown(source: sourceUI, slot: "phone-17")
        XCTAssertEqual(fleet.active, 3)
        XCTAssertEqual(fleet.slots?.count, 4)
        XCTAssertEqual(try client.up(source: sourceUI, slot: "phone-17").active, 4)
        XCTAssertEqual(try http("POST", server.url + "/api/slot/shutdown", Data("{}".utf8), [:]).status, 400)
        XCTAssertEqual(try client.status(source: sourceUI).active, 4)

        var slot = try XCTUnwrap(fleet.slots?.first)
        slot.count = 2
        XCTAssertEqual(try client.saveSlot(source: sourceUI, slot: slot, create: false).slots?.first, slot)
        XCTAssertFalse(try client.deviceOptions(source: sourceUI).deviceTypes.isEmpty)
    }
}

final class PoolLifecycleTests: XCTestCase {
    func testUpRestartsStoppedSimulatorsInsteadOfCloningMore() throws {
        let (pool, backend, _) = makePool(maxSessions: 10)
        let first = try pool.up()
        _ = try pool.shutdownAll()
        let second = try pool.up()
        XCTAssertEqual(Set(second.sessions.map(\.udid)), Set(first.sessions.map(\.udid)))
        XCTAssertEqual(second.active, first.active)
        XCTAssertEqual(backend.operations().filter { $0.kind == "clone" }.count, first.sessions.count)
    }

    func testStoppedSimulatorsCountAgainstTheLimitWhenRestarted() throws {
        let (pool, _, _) = makePool(maxSessions: 1)
        _ = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.shutdownAll()
        _ = try pool.checkout(owner: "b", slotID: "phone-air")
        XCTAssertThrowsError(try pool.checkout(owner: "c", slotID: "phone-17")) {
            XCTAssertEqual($0 as? PoolError, .exhausted)
        }
    }

    func testReleaseRestoresTheSlotProfile() throws {
        let (pool, backend, _) = makePool(maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.reslim(id: session.id, mode: "off", except: [], keep: [])
        XCTAssertEqual(try backend.disabledLabels(udid: session.udid), [])
        let released = try pool.release(id: session.id)
        XCTAssertEqual(released.profileMode, "on")
        XCTAssertEqual(released.state, "ready")
        XCTAssertTrue(try backend.disabledLabels(udid: session.udid).contains("com.apple.searchd"))
    }

    func testCheckoutRepairsSimulatorsChangedFromOutside() throws {
        let (pool, backend, _) = makePool(maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        try backend.shutdown(udid: session.udid)
        XCTAssertEqual(try pool.checkout(owner: "a", slotID: "phone-17").udid, session.udid)
        XCTAssertEqual(backend.device(session.udid)?.state, "booted")
        try backend.delete(udid: session.udid)
        let replacement = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertNotEqual(replacement.udid, session.udid)
        XCTAssertEqual(try pool.status().sessions.count, 1)
    }

    func testSlowBootBlocksNobodyElseAndWarmSimulatorIsWaitedFor() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let gate = DispatchSemaphore(value: 0)
        let booting = DispatchSemaphore(value: 0)
        fake.onBoot = { booting.signal(); gate.wait() }
        let warmed = expectation(description: "up")
        let leased = expectation(description: "checkout")
        Thread.detachNewThread {
            do { _ = try pool.up() } catch { XCTFail("\(error)") }
            warmed.fulfill()
        }
        XCTAssertEqual(booting.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try pool.status().sessions.map(\.state), ["creating"])
        Thread.detachNewThread {
            do {
                let session = try pool.checkout(owner: "a", slotID: "phone-17")
                XCTAssertEqual(session.state, "busy")
            } catch { XCTFail("\(error)") }
            leased.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.1)
        gate.signal()
        wait(for: [warmed, leased], timeout: 10)
        XCTAssertEqual(fake.count("clone"), 1)
    }

    func testFleetSurvivesARestart() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        var leased: Session?
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            leased = try pool.checkout(owner: "a", slotID: "phone-17")
            XCTAssertThrowsError(try PoolStateStore(directory: state, fleet: "w10"))
        }
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            let again = try pool.checkout(owner: "a", slotID: "phone-17")
            XCTAssertEqual(again.udid, leased?.udid)
            XCTAssertEqual(fake.count("create"), 1)
            XCTAssertEqual(fake.count("clone"), 1)
            _ = try pool.down()
            XCTAssertEqual(fake.kinds, ["template-w10-17"])
        }
        let pool = try makeXcodePool(fake, state: state)
        XCTAssertEqual(try pool.status().sessions, [])
        _ = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertEqual(fake.count("create"), 1)
    }

    func testFailedBootLeavesNothingBehind() throws {
        let fake = FakeSimctl()
        fake.failBoot = true
        let pool = try makeXcodePool(fake)
        XCTAssertThrowsError(try pool.checkout(owner: "a", slotID: "phone-17"))
        XCTAssertEqual(try pool.status().sessions, [])
        XCTAssertEqual(fake.kinds, ["template-w10-17"])
        fake.failBoot = false
        XCTAssertEqual(try pool.checkout(owner: "a", slotID: "phone-17").state, "busy")
    }
}

final class LeaseSafetyTests: XCTestCase {
    func testLateReleaseCannotEndTheNextLease() throws {
        let (pool, _, _) = makePool(maxSessions: 1)
        let first = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertEqual(try pool.checkout(owner: "a", slotID: "phone-17").lease, first.lease)
        _ = try pool.release(id: first.id, token: first.lease)
        let second = try pool.checkout(owner: "b", slotID: "phone-17")
        XCTAssertNotEqual(second.lease, first.lease)
        XCTAssertThrowsError(try pool.release(id: first.id, token: first.lease))
        XCTAssertEqual(try pool.lookup(first.id).owner, "b")
        XCTAssertEqual(try pool.release(id: second.id, token: second.lease).owner, "")
    }

    func testReleaseWaitsForCommandsInFlight() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        let gate = DispatchSemaphore(value: 0)
        let opening = DispatchSemaphore(value: 0)
        fake.onOpenURL = { opening.signal(); gate.wait() }
        let released = DispatchSemaphore(value: 0)
        Thread.detachNewThread { try? pool.openURL(id: session.id, url: "x://y") }
        XCTAssertEqual(opening.wait(timeout: .now() + 5), .success)
        Thread.detachNewThread {
            _ = try? pool.release(id: session.id, token: session.lease)
            released.signal()
        }
        XCTAssertEqual(released.wait(timeout: .now() + 0.2), .timedOut)
        XCTAssertEqual(try pool.lookup(session.id).owner, "a")
        gate.signal()
        XCTAssertEqual(released.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try pool.lookup(session.id).owner, "")
    }

    func testNoLeaseIsHandedOutThatCannotBeSaved() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        let pool = try makeXcodePool(fake, state: state)
        _ = try pool.up()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path) }
        XCTAssertThrowsError(try pool.checkout(owner: "a", slotID: "phone-17"))
        XCTAssertEqual(try pool.status().sessions.map(\.owner), [""])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
        XCTAssertEqual(try pool.checkout(owner: "a", slotID: "phone-17").state, "busy")
    }

    func testDevicesOfOthersAreNeverAdopted() throws {
        let fake = FakeSimctl()
        for name in ["pool-w10-17", "template-w10-17"] {
            _ = try fake.backend.create(name: name, deviceType: "iPhone 17", runtime: "iOS")
        }
        let state = temporaryDirectory()
        fake.failCreate = true
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            XCTAssertThrowsError(try pool.checkout(owner: "a", slotID: "phone-17"))
        }
        fake.failCreate = false
        let pool = try makeXcodePool(fake, state: state)
        _ = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.down()
        XCTAssertTrue(Set(fake.names).isSuperset(of: ["pool-w10-17", "template-w10-17"]))
        XCTAssertEqual(fake.names.count, 3)
    }

    func testCloneWhoseReplyWasLostIsRemoved() throws {
        let fake = FakeSimctl()
        fake.loseCloneReply = true
        let pool = try makeXcodePool(fake)
        XCTAssertThrowsError(try pool.checkout(owner: "a", slotID: "phone-17"))
        XCTAssertEqual(fake.kinds, ["template-w10-17"])
    }

    func testFailedListingDeletesNothing() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let udid = try XCTUnwrap(pool.up().sessions.first?.udid)
        _ = try pool.shutdownAll()
        fake.failNextList = true
        XCTAssertThrowsError(try pool.up())
        XCTAssertEqual(try pool.up().sessions.map(\.udid), [udid])
        XCTAssertEqual(fake.count("delete"), 0)
    }

    func testFailedReslimKeepsTheLeaseAndReleaseRestoresTheProfile() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake, maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        fake.failBoot = true
        XCTAssertThrowsError(try pool.reslim(id: session.id, mode: "off", except: [], keep: []))
        fake.failBoot = false
        // Its place is free meanwhile, and the owner cannot exceed the limit.
        let other = try pool.checkout(owner: "b", slotID: "phone-17")
        XCTAssertNotEqual(other.udid, session.udid)
        XCTAssertThrowsError(try pool.checkout(owner: "a", slotID: "phone-17")) {
            XCTAssertEqual($0 as? PoolError, .exhausted)
        }
        XCTAssertEqual(try pool.release(id: session.id, token: session.lease).profileMode, "on")
    }

    func testRecoveryKeepsLeasesAndAppliesNewDefaults() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        var session: Session?
        try autoreleasepool {
            session = try makeXcodePool(fake, state: state).checkout(owner: "a", slotID: "phone-17")
        }
        // The process died while it was restarting the simulator.
        let udid = try XCTUnwrap(session?.udid)
        try autoreleasepool {
            let store = try PoolStateStore(directory: state, fleet: "w10")
            var saved = try store.load()
            saved.leases[0].prepared = false
            try store.save(saved)
            try fake.backend.shutdown(udid: udid)
        }
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            XCTAssertEqual(try pool.lookup(udid).owner, "a")
            XCTAssertEqual(try pool.checkout(owner: "a", slotID: "phone-17").lease, session?.lease)
            _ = try pool.release(id: udid)
        }
        let pool = try makeXcodePool(fake, state: state, profile: SlimProfile(mode: "on", except: ["siri"]))
        XCTAssertEqual(try pool.checkout(owner: "b", slotID: "phone-17").udid, udid)
        XCTAssertEqual(fake.disabled(udid), SlimProfile(mode: "on", except: ["siri"]).desiredLabels())
    }
}

final class PoolFailureTests: XCTestCase {
    private func setWritable(_ directory: URL, _ writable: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: directory.path)
    }

    func testUnsavedChangesLeaveTheLeaseAsItWas() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        let pool = try makeXcodePool(fake, state: state, maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        setWritable(state, false)
        defer { setWritable(state, true) }
        XCTAssertThrowsError(try pool.reslim(id: session.id, mode: "off", except: [], keep: []))
        XCTAssertThrowsError(try pool.release(id: session.id, token: session.lease))
        let now = try pool.lookup(session.id)
        XCTAssertEqual(now.state, "busy")
        XCTAssertEqual(now.profileMode, "on")
        XCTAssertEqual(now.lease, session.lease)
        XCTAssertEqual(fake.count("boot"), 1)
        setWritable(state, true)
        XCTAssertEqual(try pool.release(id: session.id, token: session.lease).state, "ready")
    }

    func testSimulatorThatBootedStaysCountedWhenTheLeaseCannotBeSaved() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        let pool = try makeXcodePool(fake, state: state, maxSessions: 1)
        _ = try pool.up()
        _ = try pool.shutdownAll()
        fake.onBoot = { self.setWritable(state, false) }
        defer { setWritable(state, true) }
        XCTAssertThrowsError(try pool.checkout(owner: "a", slotID: "phone-17"))
        XCTAssertEqual(try pool.status().sessions.map(\.state), ["ready"])
        XCTAssertEqual(try pool.status().sessions.map(\.owner), [""])
    }

    func testCheckoutWaitsForCommandsAndCommandsDoNotCrossLeases() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let id = try XCTUnwrap(pool.up().sessions.first?.id)
        let gate = DispatchSemaphore(value: 0)
        let opening = DispatchSemaphore(value: 0)
        let leased = DispatchSemaphore(value: 0)
        let refused = DispatchSemaphore(value: 0)
        fake.onOpenURL = { opening.signal(); gate.wait() }
        Thread.detachNewThread { try? pool.openURL(id: id, url: "first://") }
        XCTAssertEqual(opening.wait(timeout: .now() + 5), .success)
        Thread.detachNewThread {
            _ = try? pool.checkout(owner: "a", slotID: "phone-17")
            leased.signal()
        }
        while try pool.lookup(id).owner.isEmpty { usleep(1000) }
        Thread.detachNewThread {
            do { try pool.openURL(id: id, url: "second://") } catch { refused.signal() }
        }
        XCTAssertEqual(leased.wait(timeout: .now() + 0.2), .timedOut)
        gate.signal()
        XCTAssertEqual(leased.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(refused.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(fake.ran { $0.last == "second://" })
    }

    func testWarmUpRestoresAnInterruptedLeaseFirst() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake, maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        fake.failBoot = true
        XCTAssertThrowsError(try pool.reslim(id: session.id, mode: "off", except: [], keep: []))
        fake.failBoot = false
        let fleet = try pool.up()
        XCTAssertEqual(fleet.sessions.map(\.udid), [session.udid])
        XCTAssertEqual(fleet.sessions.map(\.lease), [session.lease])
        XCTAssertEqual(fleet.sessions.map(\.state), ["busy"])
    }

    func testSimulatorThatWillNotShutDownIsNotPruned() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake, maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.release(id: session.id, token: session.lease)
        fake.failShutdown = true
        XCTAssertThrowsError(try pool.reslim(id: session.id, mode: "off", except: [], keep: []))
        XCTAssertEqual(try pool.lookup(session.id).state, "failed")
        XCTAssertEqual(try pool.prune(), [])
        fake.failShutdown = false
        XCTAssertEqual(try pool.checkout(owner: "b", slotID: "phone-17").udid, session.udid)
    }

    func testChangedDeviceTypeFreesThePlace() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        let old = try autoreleasepool {
            try XCTUnwrap(makeXcodePool(fake, state: state, maxSessions: 1).up().sessions.first)
        }
        let pool = try makeXcodePool(fake, state: state, maxSessions: 1, deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
        XCTAssertEqual(try pool.lookup(old.udid).state, "stopped")
        XCTAssertNotEqual(try pool.checkout(owner: "a", slotID: "phone-17").udid, old.udid)
        XCTAssertEqual(try pool.prune(), [old.id])
    }

    func testPruneSparesASimulatorBootedOutsideThePool() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let udid = try XCTUnwrap(pool.up().sessions.first?.udid)
        _ = try pool.shutdownAll()
        try fake.backend.bootSlim(udid: udid, profile: SlimProfile(mode: "on"))
        XCTAssertEqual(try pool.prune(), [])
        XCTAssertEqual(try pool.up().sessions.map(\.udid), [udid])
    }

    func testShutdownForgetsADeletedSimulator() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake, maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.shutdownAll()
        try fake.backend.delete(udid: session.udid)
        XCTAssertEqual(try pool.shutdownAll().sessions.count, 0)
        XCTAssertNotEqual(try pool.checkout(owner: "b", slotID: "phone-17").udid, session.udid)
    }

    func testFailedDeletionCanBeRetried() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake, maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.reslim(id: session.id, mode: "off", except: [], keep: [])
        fake.failDelete = true
        XCTAssertThrowsError(try pool.down())
        XCTAssertEqual(try pool.lookup(session.id).state, "stopped")
        XCTAssertEqual(try pool.lookup(session.id).owner, "")
        XCTAssertEqual(try pool.lookup(session.id).profileMode, "on")
        fake.failDelete = false
        XCTAssertEqual(try pool.prune(), [session.id])
        XCTAssertEqual(fake.kinds, ["template-w10-17"])
    }

    func testSecondWarmUpWaitsForTheFirst() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let gate = DispatchSemaphore(value: 0)
        let booting = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        fake.onBoot = { booting.signal(); gate.wait() }
        Thread.detachNewThread { _ = try? pool.up() }
        XCTAssertEqual(booting.wait(timeout: .now() + 5), .success)
        Thread.detachNewThread {
            if (try? pool.up().sessions.map(\.state)) == ["ready"] { finished.signal() }
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 0.2), .timedOut)
        gate.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
    }

    func testMCPReleaseNeedsTheLease() throws {
        let (pool, _, config) = makePool(maxSessions: 1)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        let input = Pipe()
        let output = Pipe()
        input.fileHandleForWriting.write(Data((#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pool_release","arguments":{"session":"\#(session.id)"}}}"# + "\n").utf8))
        try input.fileHandleForWriting.close()
        MCPServer(api: PoolService(pool: pool, config: config))
            .serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        let reply = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(reply.contains("\"isError\":true"))
        XCTAssertEqual(try pool.lookup(session.id).owner, "a")
    }
}

final class XcodeBackendTests: XCTestCase {
    func testCloneIsSlimOnItsFirstBoot() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertEqual(fake.verbs.filter { ["create", "clone", "boot", "bootstatus"].contains($0) }, ["create", "clone", "boot", "bootstatus"])
        XCTAssertFalse(fake.ran { $0.first != "xcrun" && $0.first != "/bin/ps" })
        XCTAssertFalse(fake.ran { $0.contains("disable") })
        XCTAssertEqual(fake.disabled(session.udid), SlimProfile(mode: "on", except: ["widgets"]).desiredLabels())
        XCTAssertTrue(session.disabledPlistPresent)
        // "iOS" is the newest runtime that runs this device type.
        XCTAssertEqual(session.runtime, "iOS 27.2")
        XCTAssertTrue(fake.ran { $0.contains("create") && $0.last == "com.apple.CoreSimulator.SimRuntime.iOS-27-2" })
        // No invented pids on a real simulator.
        XCTAssertFalse(session.footprintMeasured)
        XCTAssertEqual(session.processes, [])
    }

    func testIgnoredStoreFallsBackToLaunchctl() throws {
        let fake = FakeSimctl()
        fake.ignoresStore = true
        let pool = try makeXcodePool(fake)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertEqual(fake.disabled(session.udid), SlimProfile(mode: "on", except: ["widgets"]).desiredLabels())
        XCTAssertTrue(fake.ran { $0 == ["xcrun", "simctl", "spawn", session.udid, "launchctl", "disable", "system/com.apple.searchd"] })
        XCTAssertEqual(fake.count("boot"), 2)
    }

    func testReslimRebootsABootedSimulatorAndDeleteCleansUp() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let session = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.reslim(id: session.id, mode: "on", except: ["widgets", "search"], keep: [])
        XCTAssertFalse(fake.disabled(session.udid).contains("com.apple.searchd"))
        XCTAssertEqual(fake.count("boot"), 2)
        let directory = fake.store.directory(udid: session.udid).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory))
        _ = try pool.down()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }

    func testNewestMeansTheNewestInstalledNow() throws {
        let fake = FakeSimctl()
        fake.hasNewest = false
        let pool = try makeXcodePool(fake)
        XCTAssertEqual(try pool.up().sessions.map(\.runtime), ["iOS 26.5"])
        fake.hasNewest = true
        // The running one stays. New ones have the new iOS, and the old template is gone.
        XCTAssertEqual(try pool.status().sessions.map(\.runtime), ["iOS 26.5"])
        _ = try pool.down()
        XCTAssertEqual(try pool.up().sessions.map(\.runtime), ["iOS 27.2"])
        XCTAssertEqual(fake.kinds.filter { $0.hasPrefix("template") }.count, 1)
        _ = try pool.down()
        _ = try pool.up()
        XCTAssertEqual(fake.count("create"), 2)
    }

    func testMissingRuntimeNamesTheInstalledOnes() throws {
        let backend = FakeSimctl().backend
        XCTAssertThrowsError(try backend.create(name: "x", deviceType: "iPhone 17", runtime: "iOS 27.3")) {
            XCTAssertTrue("\($0)".contains("installed: iOS 26.5, iOS 27.2"), "\($0)")
        }
    }

    func testDevicectlArguments() throws {
        let fake = FakeSimctl()
        try fake.backend.setOrientation(udid: "U", orientation: "LandscapeLeft")
        try fake.backend.biometrics(udid: "U", match: false)
        XCTAssertTrue(fake.ran { $0 == ["xcrun", "devicectl", "device", "orientation", "set", "--device", "U", "landscapeLeft", "--json-output", "-"] })
        XCTAssertTrue(fake.ran { $0 == ["xcrun", "devicectl", "device", "simulate", "biometrics", "--device", "U", "--failure", "--json-output", "-"] })
    }

    func testRunnerReadsMoreThanAPipeHolds() throws {
        let output = try FoundationRunner().run(executable: "sh", arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b >&2; exit 3"], timeout: 20)
        XCTAssertEqual(output.stdout.count, 300_000)
        XCTAssertEqual(output.stderr.count, 300_000)
        XCTAssertEqual(output.status, 3)
    }

    func testRunnerStopsACommandThatHangs() {
        let start = Date()
        XCTAssertThrowsError(try FoundationRunner().run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.2))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testMeasureSumsTheProcessTree() {
        let ps = """
            1     0 /sbin/launchd
          100     1 launchd_sim /Users/me/Library/Developer/CoreSimulator/Devices/AAA/data/var/run/launchd_bootstrap.plist
          101   100 /Runtime Root/SpringBoard
          102   101 /Runtime Root/helper
          200     1 launchd_sim /Users/me/Library/Developer/CoreSimulator/Devices/BBB/data/var/run/launchd_bootstrap.plist
          300     1 grep AAA/data/var/run/launchd_bootstrap
        """
        let result = ProcessTree.measure(ps: ps, udids: ["AAA", "CCC"]) { ("p\($0)", Int64($0)) }
        XCTAssertEqual(Set(result.keys), ["AAA"])
        XCTAssertEqual(result["AAA"]?.footprintBytes, 303)
        XCTAssertEqual(result["AAA"]?.largest.map(\.pid), [102, 101, 100])
        XCTAssertEqual(ProcessTree.measure(ps: ps, udids: ["AAA"]) { _ in nil }, [:])
    }
}

final class MCPTests: XCTestCase {
    func testStdioRoundTripAndContentLength() throws {
        let (pool, _, config) = makePool(maxSessions: 2)
        let service = PoolService(pool: pool, config: config)
        let input = Pipe()
        let output = Pipe()
        let server = MCPServer(api: service)
        let thread = Thread {
            server.serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        }
        thread.start()
        let messages = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pool_checkout","arguments":{"owner":"mcp","slot":"phone-17"}}}"#,
        ]
        let payload = messages.joined(separator: "\n") + "\n"
        input.fileHandleForWriting.write(Data(payload.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let lines = String(data: data, encoding: .utf8)!.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("2025-11-25"))
        XCTAssertTrue(lines[1].contains("pool_checkout"))
        XCTAssertTrue(lines[1].contains("sim_install_widget"))
        XCTAssertTrue(lines[1].contains("disabled.plist"))
        XCTAssertTrue(lines[1].contains("Device Hub"))
        XCTAssertTrue(lines[2].contains("iPhone 17"))
        XCTAssertFalse(lines[2].contains("\"isError\":true"))

        let framed = Pipe()
        let framedOut = Pipe()
        let again = MCPServer(api: service)
        let other = Thread {
            again.serve(input: framed.fileHandleForReading, output: framedOut.fileHandleForWriting)
        }
        other.start()
        let body = Data(#"{"jsonrpc":"2.0","id":"abc","method":"ping"}"#.utf8)
        framed.fileHandleForWriting.write(Data("Content-Length: \(body.count)\r\n\r\n".utf8))
        framed.fileHandleForWriting.write(body)
        let batch = Data(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#.utf8)
        framed.fileHandleForWriting.write(Data((String(data: batch, encoding: .utf8)! + "\n").utf8))
        let unknown = Data(#"{"jsonrpc":"2.0","id":9,"method":"nope","params":{"protocolVersion":"1999-01-01"}}"#.utf8 + Data("\n".utf8))
        framed.fileHandleForWriting.write(unknown)
        try framed.fileHandleForWriting.close()
        let framedText = String(data: framedOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(framedText.contains("Content-Length:"))
        XCTAssertTrue(framedText.contains("batches are not supported"))
        XCTAssertTrue(framedText.contains("method not found"))
    }

    func testGuideIsTheFileAndNamesRealTools() throws {
        let file = try String(contentsOf: repoRoot().appendingPathComponent("docs/agent-instructions.md"), encoding: .utf8)
        XCTAssertEqual(AgentGuide.text(), file)
        let tools = Set(toolDefs().compactMap { $0["name"] as? String })
        let pattern = try NSRegularExpression(pattern: "`((?:pool|sim)_[a-z_]+)`")
        let named = pattern.matches(in: file, range: NSRange(file.startIndex..., in: file)).map { String(file[Range($0.range(at: 1), in: file)!]) }
        XCTAssertGreaterThan(named.count, 10)
        XCTAssertEqual(Set(named).subtracting(tools), [])
        XCTAssertTrue(AgentGuide.topics.contains("Leases"))
        // The app shows all of it, with the part for its reader first.
        XCTAssertEqual(AgentGuide.chapters.first?.title, "For you")
        XCTAssertEqual(AgentGuide.chapters.count, AgentGuide.topics.count + 1)
        XCTAssertTrue(AgentGuide.chapters[1].text.contains("Borrow one, use it, give it back."))
        XCTAssertFalse(AgentGuide.chapters[1].text.contains("## "))
        XCTAssertTrue(AgentGuide.text(topic: "leases").hasPrefix("## Leases\n"))
        XCTAssertFalse(AgentGuide.text(topic: "leases").contains("## Clean state"))
        XCTAssertEqual(AgentGuide.text(topic: "nonsense"), file)
    }

    func testHelpAnswersWithAndWithoutAPool() throws {
        func ask(_ api: ControlAPI, _ arguments: String) throws -> String {
            let input = Pipe(), output = Pipe()
            input.fileHandleForWriting.write(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pool_help","arguments":\#(arguments)}}"#.utf8))
            try input.fileHandleForWriting.close()
            // Read first: the guide could fill the pipe.
            Thread.detachNewThread { MCPServer(api: api).serve(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as? [String: Any])
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            XCTAssertNil(result["isError"])
            return try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        }
        let (pool, _, config) = makePool(maxSessions: 2)
        let on = try ask(PoolService(pool: pool, config: config), "{}")
        XCTAssertTrue(on.contains("phone-17 (iPhone 17, newest iOS)"), on)
        XCTAssertTrue(on.contains("Leases do not end by themselves"), on)
        XCTAssertTrue(on.hasSuffix(AgentGuide.text()))
        let off = try ask(DaemonClient(base: URL(string: "http://127.0.0.1:1")!), #"{"topic":"Problems"}"#)
        XCTAssertTrue(off.hasPrefix("The pool does not answer"), off)
        XCTAssertTrue(off.contains("pool is exhausted"))
        XCTAssertFalse(off.contains("## Slots"))
    }

    func testTruncatedFrameIsNotRun() throws {
        let (pool, _, config) = makePool(maxSessions: 1)
        let input = Pipe()
        let output = Pipe()
        let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        input.fileHandleForWriting.write(Data("Content-Length: \(body.utf8.count + 1)\r\n\r\n\(body)".utf8))
        try input.fileHandleForWriting.close()
        MCPServer(api: PoolService(pool: pool, config: config))
            .serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(), Data())
    }

    /// Clients wait for each answer with the pipe still open.
    func testAnswersWhileInputStaysOpen() throws {
        let (pool, _, config) = makePool(maxSessions: 1)
        let input = Pipe()
        let output = Pipe()
        Thread.detachNewThread {
            MCPServer(api: PoolService(pool: pool, config: config))
                .serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        }
        let replies = DispatchQueue(label: "replies")
        for id in 1...3 {
            input.fileHandleForWriting.write(Data("\r\n\n{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}\r\n".utf8))
            let answered = expectation(description: "reply \(id)")
            replies.async {
                let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                XCTAssertTrue(text.contains("\"id\":\(id)"), text)
                answered.fulfill()
            }
            wait(for: [answered], timeout: 5)
        }
        // Garbage is answered, and the last message needs no newline.
        input.fileHandleForWriting.write(Data("hello\n{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}".utf8))
        try input.fileHandleForWriting.close()
        let rest = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(rest.contains("-32700"))
        XCTAssertTrue(rest.contains("\"id\":4"))
    }
}

final class TelemetryTests: XCTestCase {
    func testHealthCheckoutAndSSE() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        config.mock = true
        let backend = MockSimBackend(baseline: config.baseline)
        let service = PoolService(pool: Pool(backend: backend, config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        let health = try http("GET", "\(server.url)/api/health", nil, [:])
        XCTAssertEqual(health.status, 200)
        XCTAssertTrue(health.body.contains("\"ok\":true"))
        let checkout = try http("POST", "\(server.url)/api/pool/checkout", Data(#"{"owner":"smoke","slot":"phone-17"}"#.utf8), ["X-AlpineSimPool-Source": "CLI"])
        XCTAssertEqual(checkout.status, 200)
        XCTAssertTrue(checkout.body.contains("\"udid\""))
        let legacy = try http("POST", "\(server.url)/api/pool/checkout", Data(#"{"owner":"smoke","slot":"phone-17"}"#.utf8), ["X-Slimpool-Source": "CLI"])
        XCTAssertEqual(legacy.status, 200)
        let activity = try http("GET", "\(server.url)/api/activity", nil, [:])
        XCTAssertTrue(activity.body.contains("\"source\":\"CLI\""))

        let fd = try connect(server.port)
        defer { Socket.close(fd) }
        Socket.writeAll(fd, Data("GET /api/events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
        var text = ""
        let deadline = Date().addingTimeInterval(3)
        while !text.contains("pool.checkout") && Date() < deadline {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(fd, &buffer, buffer.count)
            if count > 0 { text += String(bytes: buffer.prefix(count), encoding: .utf8) ?? "" }
            else { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertTrue(text.contains("event: hello"))
        XCTAssertTrue(text.contains("pool.checkout"))

        let client = DaemonClient(base: URL(string: server.url)!)
        let fleet = try client.status(source: sourceMCP)
        XCTAssertEqual(fleet.toolLabel, "alpinesimpool")
        XCTAssertEqual(fleet.hostLabel, "Device Hub")
        XCTAssertTrue(service.log.page(since: 0).events.contains { $0.source == sourceMCP && $0.method == "pool.status" })
    }

    func testRefusesWebPagesAndSurvivesAbortedClients() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        func raw(_ headers: String) throws -> String {
            let fd = try connect(server.port)
            defer { Socket.close(fd) }
            Socket.writeAll(fd, Data("POST /api/pool/up HTTP/1.1\r\n\(headers)\r\n\r\n".utf8))
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = read(fd, &buffer, buffer.count)
            return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
        }
        XCTAssertTrue(try raw("Host: 127.0.0.1\r\nOrigin: https://evil.example").hasPrefix("HTTP/1.1 403"))
        XCTAssertTrue(try raw("Host: evil.example:\(server.port)").hasPrefix("HTTP/1.1 403"))
        for bad in ["Content-Length: -12", "Content-Length: 1x2", "Content-Length: 99999999999999999999", "Content-Length: 0\r\nContent-Length: 2", "Transfer-Encoding: chunked", "Host: localhost\r\nHost: evil.example"] {
            XCTAssertTrue(try raw(bad).hasPrefix("HTTP/1.1 400"), bad)
        }
        XCTAssertEqual(try service.status(source: sourceUI).sessions.count, 0)

        for _ in 0..<100 {
            let fd = try connect(server.port)
            var reset = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
            XCTAssertTrue(Socket.configure(fd))
            Socket.writeAll(fd, Data("GET /api/profiles HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
            Socket.close(fd)
        }
        XCTAssertTrue(try raw("Host: localhost:\(server.port)").hasPrefix("HTTP/1.1 200"))
    }

    func testTooManyClientsAndSlowOnesAreTurnedAway() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        var held: [Int32] = []
        defer { held.forEach { Socket.close($0) } }
        for _ in 0 ..< TelemetryServer.maxClients { held.append(try connect(server.port)) }
        let extra = try connect(server.port)
        defer { Socket.close(extra) }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(extra, &buffer, buffer.count)
        XCTAssertTrue(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self).hasPrefix("HTTP/1.1 503"))
        // There is room again once they leave.
        held.forEach { Socket.close($0) }
        held = []
        var status = 0
        for _ in 0 ..< 100 where status != 200 {
            status = (try? http("GET", "\(server.url)/api/health", nil, [:]).status) ?? 0
            if status != 200 { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertEqual(status, 200)

        // A byte now and then does not keep a thread for ever.
        var pair: [Int32] = [0, 0]
        #if canImport(Glibc)
        XCTAssertEqual(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair), 0)
        #else
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        #endif
        defer { pair.forEach { Socket.close($0) } }
        let (reader, writer) = (pair[0], pair[1])
        Thread.detachNewThread {
            for _ in 0 ..< 20 {
                _ = write(writer, "G", 1)
                usleep(50_000)
            }
        }
        XCTAssertThrowsError(try Socket.readRequest(reader, within: 0.3))
    }

    func testMessageWithoutAnEndIsRefused() throws {
        let (pool, _, config) = makePool(maxSessions: 1)
        let input = Pipe(), output = Pipe()
        Thread.detachNewThread { MCPServer(api: PoolService(pool: pool, config: config)).serve(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
        let chunk = Data(repeating: 65, count: 1_048_576)
        // On a thread of its own: nobody reads the rest once it was refused.
        Thread.detachNewThread { for _ in 0 ... MCPServer.maxMessage / chunk.count { input.fileHandleForWriting.write(chunk) } }
        XCTAssertTrue(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains("message too large"))
    }

    func testOnlyTheUserWhoStartedItGetsIn() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        service.key = "one"
        let server = try service.makeServer()
        defer { server.stop() }
        XCTAssertEqual(try http("GET", "\(server.url)/api/health", nil, [:]).status, 200)
        for path in ["/api/fleet", "/api/events", "/api/activity", "/api/nothing"] {
            XCTAssertEqual(try http("GET", server.url + path, nil, [:]).status, 401, path)
        }
        XCTAssertEqual(try http("POST", "\(server.url)/api/pool/down", nil, ["X-AlpineSimPool-Key": "two"]).status, 401)
        XCTAssertEqual(try http("GET", "\(server.url)/api/fleet", nil, ["X-AlpineSimPool-Key": "one"]).status, 200)

        let directory = temporaryDirectory()
        let client = DaemonClient(base: try XCTUnwrap(URL(string: server.url)), directory: directory)
        XCTAssertThrowsError(try client.status(source: sourceUI))
        // A pool that died had the same port.
        try Data("\(server.url)\nold".utf8).write(to: directory.appendingPathComponent("gone.lock"))
        let store = try PoolStateStore(directory: directory, fleet: "w10")
        store.publish(url: server.url, key: "one")
        XCTAssertNoThrow(try client.status(source: sourceUI))
        // It was restarted while the client went on.
        service.key = "three"
        store.publish(url: server.url, key: "three")
        XCTAssertNoThrow(try client.status(source: sourceUI))
        let mode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("w10.lock").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testRefusesNonLoopback() {
        XCTAssertThrowsError(try validateListen("0.0.0.0:8765"))
    }
}

final class SupplyChainTests: XCTestCase {
    func testPackageHasNoThirdPartyAndNoticeIsPresent() throws {
        let root = repoRoot()
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertFalse(manifest.contains(".package("))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("go.mod").path))
        let notice = try String(contentsOf: root.appendingPathComponent("NOTICE"), encoding: .utf8)
        XCTAssertTrue(notice.contains("Interlap"))
        XCTAssertTrue(notice.contains("MIT License"))
        XCTAssertTrue(notice.contains("Copyright (c) 2026 Interlap"))
        let goFiles = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".go") }
        XCTAssertEqual(goFiles, [])
    }
}

final class LeaseTests: XCTestCase {
    private func service(leaseMinutes: Int?) -> (PoolService, MockSimBackend, (TimeInterval) -> Void) {
        var config = PoolConfig.preview()
        config.fleet.leaseMinutes = leaseMinutes
        let backend = MockSimBackend(baseline: config.baseline)
        let pool = Pool(backend: backend, config: config)
        var time = Date(timeIntervalSince1970: 1_000_000)
        pool.now = { time }
        return (PoolService(pool: pool, config: config), backend, { time += $0 * 60 })
    }

    func testForgottenLeaseEnds() throws {
        let (service, _, wait) = service(leaseMinutes: 30)
        let first = try service.checkout(source: sourceMCP, owner: "crashed", slot: "phone-17")
        wait(29)
        XCTAssertEqual(try service.status(source: sourceUI).busy, 1)
        wait(2)
        let fleet = try service.status(source: sourceUI)
        XCTAssertEqual(fleet.busy, 0)
        XCTAssertEqual(fleet.ready, 1)
        let event = try XCTUnwrap(service.log.page(since: 0).events.last)
        XCTAssertEqual([event.source, event.method, event.session], ["POOL", "pool.expire", first.id])
        let next = try service.checkout(source: sourceMCP, owner: "next", slot: "phone-17")
        XCTAssertEqual(next.udid, first.udid)
        XCTAssertThrowsError(try service.release(source: sourceMCP, id: first.id, lease: first.lease))
    }

    func testUseKeepsALeaseAndWatchingDoesNot() throws {
        let (service, _, wait) = service(leaseMinutes: 30)
        let held = try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17")
        for _ in 0 ..< 3 {
            wait(20)
            _ = try service.screenshot(source: sourceMCP, session: held.id)
            XCTAssertEqual(try service.status(source: sourceUI).busy, 1)
        }
        // The same owner asking again keeps it as well, also when it is late.
        wait(40)
        XCTAssertEqual(try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17").lease, held.lease)
        wait(20)
        _ = try service.screenshot(source: sourceUI, session: held.id)
        _ = try service.services(source: sourceUI, session: held.id)
        let seen = try XCTUnwrap(service.status(source: sourceUI).sessions.first)
        XCTAssertEqual(seen.idleSeconds, 20 * 60)
        XCTAssertEqual(seen.heldSeconds, 120 * 60)
        wait(11)
        XCTAssertEqual(try service.status(source: sourceUI).busy, 0)
    }

    func testOnlyTheAppSeesTheLeasesOfOthers() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        let client = DaemonClient(base: try XCTUnwrap(URL(string: server.url)))
        let held = try client.checkout(source: sourceMCP, owner: "a", slot: "phone-17")
        XCTAssertFalse(held.lease.isEmpty)
        func leases(_ fleet: Fleet) -> [String] { fleet.sessions.filter { $0.owner == "a" }.map(\.lease) }
        for api in [service, client] as [ControlAPI] {
            XCTAssertEqual(leases(try api.status(source: sourceUI)), [held.lease])
            for source in [sourceMCP, sourceCLI] {
                XCTAssertEqual(leases(try api.status(source: source)), [""])
                XCTAssertEqual(leases(try api.up(source: source, slot: "phone-17")), [""])
                XCTAssertEqual(leases(try api.shutdown(source: source, slot: "phone-air")), [""])
                XCTAssertEqual(leases(try api.prune(source: source).fleet), [""])
                XCTAssertEqual(leases(try api.saveLimits(source: source, maxSessions: 4, leaseMinutes: nil)), [""])
                XCTAssertEqual(leases(try api.saveSlot(source: source, slot: config.slots[0], create: false)), [""])
                XCTAssertEqual(try api.slim(source: source, session: held.id, lease: nil, mode: "off", except: [], keep: []).lease, "")
                XCTAssertEqual(try api.slim(source: source, session: held.id, lease: held.lease, mode: "on", except: [], keep: []).lease, held.lease)
            }
        }
        // A program that does not say what it is.
        XCTAssertFalse(try http("GET", "\(server.url)/api/fleet", nil, [:]).body.contains(held.lease))
        // The owner gets it again, and it still works.
        XCTAssertEqual(try client.checkout(source: sourceCLI, owner: "a", slot: "phone-17").lease, held.lease)
        XCTAssertEqual(try client.release(source: sourceMCP, id: held.id, lease: held.lease).owner, "")
    }

    func testWithoutALimitLeasesStay() throws {
        let (service, _, wait) = service(leaseMinutes: nil)
        _ = try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17")
        wait(100_000)
        XCTAssertEqual(try service.status(source: sourceUI).busy, 1)
        XCTAssertEqual(try service.saveLimits(source: sourceUI, maxSessions: 3, leaseMinutes: 60).leaseMinutes, 60)
        XCTAssertEqual(try service.status(source: sourceUI).busy, 0)
        XCTAssertThrowsError(try service.saveLimits(source: sourceUI, maxSessions: 0, leaseMinutes: nil))
        XCTAssertThrowsError(try service.saveLimits(source: sourceUI, maxSessions: 1, leaseMinutes: 0))
    }

    func testResetErasesAndKeepsTheLease() throws {
        let (service, backend, _) = service(leaseMinutes: nil)
        let held = try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17")
        try service.install(source: sourceMCP, session: held.id, appPath: NSTemporaryDirectory())
        XCTAssertThrowsError(try service.reset(source: sourceMCP, id: held.id, lease: "other"))
        XCTAssertEqual(backend.device(held.udid)?.installed.count, 1)
        let clean = try service.reset(source: sourceMCP, id: held.id, lease: held.lease)
        XCTAssertEqual([clean.udid, clean.lease, clean.state], [held.udid, held.lease, "busy"])
        XCTAssertEqual(backend.device(held.udid)?.installed, [])
        XCTAssertEqual(backend.operations().suffix(3).map(\.kind), ["erase", "apply", "boot"])

        _ = try service.shutdown(source: sourceUI)
        XCTAssertEqual(try service.reset(source: sourceUI, id: held.id, lease: "").state, "stopped")
    }

    func testFailedResetDoesNotStayUsable() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        let held = try pool.checkout(owner: "a", slotID: "phone-17")
        fake.failBoot = true
        XCTAssertThrowsError(try pool.reset(id: held.id, token: held.lease))
        XCTAssertEqual(try pool.lookup(held.id).state, "stopped")
        fake.failBoot = false
        let again = try pool.checkout(owner: "a", slotID: "phone-17")
        XCTAssertEqual([again.udid, again.state], [held.udid, "busy"])
        XCTAssertEqual(fake.disabled(held.udid), SlimProfile(mode: "on", except: ["widgets"]).desiredLabels())
    }

    func testCheckoutWithoutASlotKeepsWhatTheOwnerHas() throws {
        let (service, _, _) = service(leaseMinutes: nil)
        let held = try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17-pro")
        XCTAssertEqual(try service.checkout(source: sourceMCP, owner: "a", slot: "").lease, held.lease)
        XCTAssertThrowsError(try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17"))
    }

    func testCheckoutNamesTheSlots() throws {
        let (service, _, _) = service(leaseMinutes: nil)
        XCTAssertEqual(try service.checkout(source: sourceMCP, owner: "a", slot: "").slot, "phone-17")
        XCTAssertThrowsError(try service.checkout(source: sourceMCP, owner: "b", slot: "iphone")) {
            XCTAssertTrue("\($0)".contains("phone-17, phone-17-pro"), "\($0)")
        }
    }

    func testResetOfAFreeSimulatorSparesTheNextLease() throws {
        let (service, backend, _) = service(leaseMinutes: nil)
        let free = try XCTUnwrap(service.up(source: sourceUI, slot: "phone-17").sessions.first)
        // An agent takes it while the confirmation is open.
        let held = try service.checkout(source: sourceMCP, owner: "a", slot: "phone-17")
        XCTAssertEqual(held.id, free.id)
        try service.install(source: sourceMCP, session: held.id, lease: held.lease, appPath: NSTemporaryDirectory())
        XCTAssertThrowsError(try service.reset(source: sourceUI, id: free.id, lease: free.lease)) {
            XCTAssertTrue("\($0)".contains("in use by a"), "\($0)")
        }
        XCTAssertEqual(backend.device(held.udid)?.installed.count, 1)
        _ = try service.release(source: sourceMCP, id: held.id, lease: held.lease)
        XCTAssertNoThrow(try service.reset(source: sourceUI, id: free.id, lease: ""))
        XCTAssertEqual(backend.device(held.udid)?.installed, [])
    }

    func testCommandsOfAnEndedLeaseAreRefused() throws {
        var config = PoolConfig.preview()
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        let client = DaemonClient(base: try XCTUnwrap(URL(string: server.url)), directory: temporaryDirectory())
        let old = try client.checkout(source: sourceMCP, owner: "a", slot: "phone-17")
        _ = try client.release(source: sourceMCP, id: old.id, lease: old.lease)
        let new = try client.checkout(source: sourceMCP, owner: "b", slot: "phone-17")
        XCTAssertEqual(new.id, old.id)
        let app = NSTemporaryDirectory()
        for api in [client, service] as [ControlAPI] {
            func calls(_ lease: String) -> [(String, () throws -> Void)] { [
                ("install", { try api.install(source: sourceMCP, session: old.id, lease: lease, appPath: app) }),
                ("launch", { try api.launch(source: sourceMCP, session: old.id, lease: lease, bundleID: "a.b") }),
                ("url", { try api.openURL(source: sourceMCP, session: old.id, lease: lease, url: "x://y") }),
                ("screenshot", { _ = try api.screenshot(source: sourceMCP, session: old.id, lease: lease) }),
                ("widget", { _ = try api.installWidget(source: sourceMCP, session: old.id, lease: lease, appPath: app, bundleID: "a.b") }),
                ("orientation", { try api.setOrientation(source: sourceMCP, session: old.id, lease: lease, orientation: "portrait") }),
                ("displays", { _ = try api.displayInfo(source: sourceMCP, session: old.id, lease: lease) }),
                ("biometrics", { try api.biometrics(source: sourceMCP, session: old.id, lease: lease, kind: "", match: true) }),
                ("memory", { try api.memoryWarning(source: sourceMCP, session: old.id, lease: lease, pid: 1) }),
                ("slim", { _ = try api.slim(source: sourceMCP, session: old.id, lease: lease, mode: "on", except: ["widgets"], keep: []) }),
            ] }
            for (name, call) in calls(old.lease) {
                XCTAssertThrowsError(try call(), name) { XCTAssertTrue("\($0)".contains("already ended"), "\(name): \($0)") }
            }
            for (name, call) in calls(new.lease) { XCTAssertNoThrow(try call(), name) }
        }
    }

    func testEveryToolThatTouchesASimulatorNeedsTheLease() {
        for tool in toolDefs() {
            let schema = tool["inputSchema"] as? [String: Any]
            let required = schema?["required"] as? [String] ?? []
            XCTAssertEqual(required.contains("session"), required.contains("lease"), "\(tool["name"] ?? "")")
        }
    }

    func testForgottenLeaseEndsAcrossRestarts() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        var time = Date(timeIntervalSince1970: 1_000_000)
        func open() throws -> Pool {
            var config = PoolConfig.preview()
            config.mock = false
            config.fleet.leaseMinutes = 30
            let pool = Pool(backend: fake.backend, config: config, store: try PoolStateStore(directory: state, fleet: "w10"))
            pool.now = { time }
            try pool.recover()
            return pool
        }
        let held = try autoreleasepool { try open().checkout(owner: "a", slotID: "phone-17") }
        time += 20 * 60
        try autoreleasepool { try open().openURL(id: held.id, lease: held.lease, url: "x://y") }
        time += 20 * 60
        try autoreleasepool { XCTAssertEqual(try open().expireLeases().count, 0) }
        time += 11 * 60
        try autoreleasepool { XCTAssertEqual(try open().expireLeases().map(\.owner), ["a"]) }
    }

    func testShutdownEndsTheProfileOfTheLease() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        let promised = SlimProfile(mode: "on", except: ["widgets"]).desiredLabels()
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            let held = try pool.checkout(owner: "a", slotID: "phone-17")
            _ = try pool.reslim(id: held.id, lease: held.lease, mode: "off", except: [], keep: [])
            _ = try pool.shutdownAll()
        }
        try autoreleasepool {
            let next = try makeXcodePool(fake, state: state).checkout(owner: "b", slotID: "phone-17")
            XCTAssertEqual(next.profileMode, "on")
            XCTAssertEqual(fake.disabled(next.udid), promised)
        }
        // The same when the simulator was shut down while no pool ran.
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            let held = try pool.checkout(owner: "b", slotID: "phone-17")
            _ = try pool.reslim(id: held.id, lease: held.lease, mode: "off", except: [], keep: [])
            try fake.backend.shutdown(udid: held.udid)
        }
        let last = try makeXcodePool(fake, state: state).checkout(owner: "c", slotID: "phone-17")
        XCTAssertEqual(fake.disabled(last.udid), promised)
    }

    func testNothingStartsWhileThePoolShutsDown() throws {
        let fake = FakeSimctl()
        let pool = try makeXcodePool(fake)
        _ = try pool.checkout(owner: "a", slotID: "phone-17")
        _ = try pool.checkout(owner: "b", slotID: "phone-17")
        var refused = 0
        fake.onCommand = { verb in
            guard verb == "shutdown" else { return }
            do { _ = try pool.checkout(owner: "c", slotID: "phone-17") } catch { refused += 1 }
            do { _ = try pool.up() } catch { refused += 1 }
        }
        XCTAssertEqual(try pool.shutdownAll().sessions.map(\.state), ["stopped", "stopped"])
        XCTAssertEqual(refused, 4)
        fake.onCommand = nil
        XCTAssertEqual(try pool.checkout(owner: "c", slotID: "phone-17").state, "busy")
        // A simulator that will not shut down leaves the pool open.
        fake.failShutdown = true
        XCTAssertThrowsError(try pool.close())
        fake.failShutdown = false
        XCTAssertEqual(try pool.checkout(owner: "c", slotID: "phone-17").state, "busy")
        _ = try pool.close()
        XCTAssertThrowsError(try pool.checkout(owner: "c", slotID: "phone-17"))
    }

    func testInterruptedResetKeepsTheLease() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        var session: Session?
        var during: Data?
        let file = state.appendingPathComponent("w10.json")
        try autoreleasepool {
            let pool = try makeXcodePool(fake, state: state)
            let held = try pool.checkout(owner: "a", slotID: "phone-17")
            session = held
            fake.onCommand = { if $0 == "erase" { during = try? Data(contentsOf: file) } }
            _ = try pool.reset(id: held.id, token: held.lease)
            fake.onCommand = nil
            try fake.backend.shutdown(udid: held.udid)
        }
        // The process died while the simulator was erased.
        try XCTUnwrap(during).write(to: file)
        let pool = try makeXcodePool(fake, state: state)
        XCTAssertEqual(try pool.lookup(try XCTUnwrap(session?.id)).owner, "a")
        XCTAssertEqual(try pool.checkout(owner: "a", slotID: "phone-17").lease, session?.lease)
    }

    func testFleetOfAnotherConfigurationIsNotTakenOver() throws {
        let fake = FakeSimctl()
        let state = temporaryDirectory()
        func open(_ file: URL, _ type: String, takeOver: Bool = false) throws -> Pool {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: repoRoot().appendingPathComponent("pool.example.json"))) as? [String: Any])
            var slot = try XCTUnwrap((root["slots"] as? [[String: Any]])?.first)
            slot["deviceType"] = type
            root["slots"] = [slot]
            try JSONSerialization.data(withJSONObject: root).write(to: file)
            let config = try PoolConfig.load(path: file.path, mock: false)
            let pool = Pool(backend: fake.backend, config: config, store: try PoolStateStore(directory: state, fleet: "w10"), configFile: ConfigFile(path: file.path))
            try pool.recover(takeOver: takeOver)
            return pool
        }
        let first = temporaryDirectory().appendingPathComponent("pool.json")
        let second = temporaryDirectory().appendingPathComponent("pool.json")
        let udid = try autoreleasepool { try XCTUnwrap(open(first, "iPhone 17").up().sessions.first?.udid) }
        let before = fake.count("shutdown")
        XCTAssertThrowsError(try open(second, "iPhone Air")) { XCTAssertTrue("\($0)".contains(first.lastPathComponent), "\($0)") }
        XCTAssertEqual(fake.count("shutdown"), before)
        XCTAssertFalse(udid.isEmpty)
        // A copy with the same simulators is the same pool, from a worktree for example.
        try autoreleasepool { XCTAssertEqual(try open(second, "iPhone 17").status().ready, 1) }
        try autoreleasepool { XCTAssertNoThrow(try open(first, "iPhone 17")) }
        // Asked for, or after the first file is gone.
        try autoreleasepool { XCTAssertEqual(try open(second, "iPhone Air", takeOver: true).status().ready, 0) }
    }

    func testReadsTheStateOfAnOlderVersion() throws {
        let directory = temporaryDirectory()
        let lease = PoolState.Lease(id: "pool-a", deviceName: "d", udid: "", runtimeName: "", slot: PoolConfig.preview().slots[0], profile: SlimProfile(mode: "on"), owner: "", token: "", prepared: false, since: nil)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(PoolState(leases: [lease]))) as? [String: Any])
        object["futureKey"] = 1
        let store = try PoolStateStore(directory: directory, fleet: "a")
        try JSONSerialization.data(withJSONObject: object).write(to: store.url)
        XCTAssertEqual(try store.load().leases, [lease])
        var dated = lease
        dated.since = Date(timeIntervalSince1970: 1_000_000)
        try store.save(PoolState(leases: [dated]))
        XCTAssertEqual(try store.load().leases, [dated])
    }
}

final class ServiceReportTests: XCTestCase {
    func testTellsRunningFromWaiting() {
        let list = "PID\tStatus\tLabel\n123\t0\tcom.apple.chronod\n-\t0\tcom.apple.searchd\n-\t0\tcom.apple.suggestd\n77\t0\tcom.example.other\n"
        let report = ServiceReport(jobs: parseLaunchctlList(list), disabled: ["com.apple.suggestd", "com.apple.homed"])
        XCTAssertEqual(report.running, ["com.apple.chronod"])
        XCTAssertEqual(report.waiting, ["com.apple.searchd"])
        XCTAssertEqual(report.off, ["com.apple.homed", "com.apple.suggestd"])
        XCTAssertEqual(report.absent.count, 173 - 4)
    }
}

final class SetupTests: XCTestCase {
    /// Answers commands by their first arguments, and records them.
    private final class Script: CommandRunner {
        var commands: [[String]] = []
        let answer: ([String]) -> CommandOutput
        init(_ answer: @escaping ([String]) -> CommandOutput) { self.answer = answer }
        func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> CommandOutput {
            commands.append([executable] + arguments)
            return answer([executable] + arguments)
        }
    }

    private func ok(_ text: String = "") -> CommandOutput { CommandOutput(stdout: text, stderr: "", status: 0) }
    private func fail(_ text: String, _ status: Int32 = 1) -> CommandOutput { CommandOutput(stdout: "", stderr: text, status: status) }

    func testPreflightFindsWhatIsMissing() {
        let runtime = #"{"runtimes":[{"name":"iOS 26.5","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5","isAvailable":true},{"name":"watchOS 26","identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-26-0"}]}"#
        func states(_ select: CommandOutput, _ list: CommandOutput) -> [SetupCheck.State] {
            Preflight.run(runner: Script { $0[0].hasSuffix("xcode-select") ? select : list }, xcode: "/nowhere").map(\.state)
        }
        let xcode = ok("/Applications/Xcode.app/Contents/Developer\n")
        XCTAssertEqual(states(xcode, ok(runtime)), [.ok, .ok, .ok])
        XCTAssertEqual(states(xcode, ok(#"{"runtimes":[]}"#)), [.ok, .ok, .missing])
        XCTAssertEqual(states(xcode, fail("You have not agreed to the Xcode license", 69)), [.ok, .missing, .unknown])
        XCTAssertEqual(states(ok("/Library/Developer/CommandLineTools"), ok(runtime)), [.missing, .unknown, .unknown])
        XCTAssertEqual(states(fail("no developer tools"), ok(runtime)), [.missing, .unknown, .unknown])
    }

    func testDefaultPoolIsOneIPhoneAndNeverOverwritten() throws {
        let directory = temporaryDirectory()
        let old = DeviceOptions.Runtime(name: "iOS 26.5", deviceTypes: ["iPhone 16"])
        let new = DeviceOptions.Runtime(name: "iOS 27.3", deviceTypes: ["iPad Air", "iPhone 9", "iPhone 18 Pro", "iPhone 17", "iPhone Air"])
        XCTAssertFalse(DefaultPool.exists(directory: directory))
        let url = try DefaultPool.create(options: DeviceOptions(deviceTypes: [], runtimes: [new, old]), directory: directory)
        let config = try DefaultPool.load(directory: directory)
        XCTAssertEqual(config.slots.map(\.deviceType), ["iPhone 17"])
        XCTAssertEqual(config.slots[0].runtimeName, "iOS 27.3")
        XCTAssertEqual(config.fleet, FleetLimits(id: "main", maxSessions: 4, leaseMinutes: 120))
        let before = try Data(contentsOf: url)
        try DefaultPool.create(options: DeviceOptions(deviceTypes: [], runtimes: [old]), directory: directory)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertThrowsError(try DefaultPool.create(options: DeviceOptions(deviceTypes: [], runtimes: []), directory: temporaryDirectory()))
    }

    func testSavingLimitsKeepsTheRestOfTheFile() throws {
        let url = temporaryDirectory().appendingPathComponent("pool.json")
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: repoRoot().appendingPathComponent("pool.example.json"))) as? [String: Any])
        root["note"] = "mine"
        root["fleet"] = ["id": "w10", "maxSessions": 10, "extra": true]
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        let config = try PoolConfig.load(path: url.path, mock: true)
        let pool = Pool(backend: MockSimBackend(baseline: config.baseline), config: config, configFile: ConfigFile(path: url.path))
        func saved() throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]) }
        _ = try pool.saveLimits(maxSessions: 6, leaseMinutes: 45)
        XCTAssertEqual(try PoolConfig.load(path: url.path, mock: true).fleet, FleetLimits(id: "w10", maxSessions: 6, leaseMinutes: 45))
        _ = try pool.saveLimits(maxSessions: 6, leaseMinutes: nil)
        XCTAssertEqual(try PoolConfig.load(path: url.path, mock: true).fleet, FleetLimits(id: "w10", maxSessions: 6))
        XCTAssertEqual(try saved()["note"] as? String, "mine")
        XCTAssertEqual((try saved()["fleet"] as? [String: Any])?["extra"] as? Bool, true)
        XCTAssertEqual((try saved()["slots"] as? [Any])?.count, 5)
    }

    func testDiscoveryFindsTheRightPool() throws {
        let directory = temporaryDirectory()
        let store = try PoolStateStore(directory: directory, fleet: "mine")
        var config = PoolConfig.preview()
        config.fleet.id = "mine"
        config.mock = false
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        let server = try service.makeServer()
        defer { server.stop() }
        let nowhere = "127.0.0.1:1"
        XCTAssertNil(PoolDiscovery.find(fleet: "mine", listen: nowhere, directory: directory))
        store.publish(url: server.url)
        XCTAssertEqual(PoolDiscovery.find(fleet: "mine", listen: nowhere, directory: directory)?.url.absoluteString, server.url)
        XCTAssertEqual(PoolDiscovery.all(directory: directory, listen: nowhere).map(\.fleetID), ["mine"])
        // The address of a process that died may belong to another pool now.
        try Data(server.url.utf8).write(to: directory.appendingPathComponent("gone.lock"))
        XCTAssertNil(PoolDiscovery.find(fleet: "gone", listen: nowhere, directory: directory))
        XCTAssertEqual(PoolDiscovery.all(directory: directory, listen: nowhere).count, 1)
        try Data("http://example.com:80".utf8).write(to: directory.appendingPathComponent("evil.lock"))
        XCTAssertNil(PoolDiscovery.find(fleet: "evil", listen: nowhere, directory: directory))

        let client = DaemonClient(base: try XCTUnwrap(URL(string: server.url)))
        let held = try client.checkout(source: sourceCLI, owner: "a", slot: "phone-17")
        XCTAssertEqual(try client.services(source: sourceCLI, session: held.id).off.count, held.daemons.stripped)
        XCTAssertEqual(try client.reset(source: sourceCLI, id: held.id, lease: held.lease).lease, held.lease)
        XCTAssertEqual(try client.saveLimits(source: sourceCLI, maxSessions: 7, leaseMinutes: 15).capacity, 7)
        XCTAssertNil(try client.saveLimits(source: sourceCLI, maxSessions: 7, leaseMinutes: nil).leaseMinutes)
    }

    func testCursorKeepsEverythingElse() throws {
        let home = temporaryDirectory()
        let file = home.appendingPathComponent(".cursor/mcp.json")
        let connector = AgentConnector(executable: URL(fileURLWithPath: "/A B/alpinesimpool"), pool: URL(string: "http://127.0.0.1:8765")!, home: home, runner: Script { _ in self.ok() })
        try connector.connect(.cursor)
        XCTAssertEqual(connector.status(of: .cursor), .connected)
        let copy = home.appendingPathComponent("alpinesimpool")
        XCTAssertTrue(FileManager.default.createFile(atPath: copy.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        func entry(_ command: String, _ port: Int) -> Data {
            Data(#"{"mcpServers":{"alpinesimpool":{"command":"\#(command)","args":["mcp","--daemon","http://127.0.0.1:\#(port)"]}}}"#.utf8)
        }
        try entry(copy.path, 8765).write(to: file)
        XCTAssertEqual(connector.status(of: .cursor), .connected)
        // Somebody else's server with our name, or settings we do not understand.
        for foreign in [entry("/bin/ls", 8765), Data(#"{"mcpServers":{"alpinesimpool":{"url":"http://x"}}}"#.utf8), Data(#"{"mcpServers":[1]}"#.utf8)] {
            try foreign.write(to: file)
            XCTAssertNotEqual(connector.status(of: .cursor), .connected)
            XCTAssertThrowsError(try connector.connect(.cursor))
            XCTAssertThrowsError(try connector.disconnect(.cursor))
            XCTAssertEqual(try Data(contentsOf: file), foreign)
        }
        try entry(copy.path, 8766).write(to: file)
        XCTAssertNotEqual(connector.status(of: .cursor), .connected)
        // Another pool of the same process is within reach.
        let second = AgentConnector(executable: copy, pool: URL(string: "http://127.0.0.1:8766/pool/work")!, home: home, runner: Script { _ in self.ok() })
        XCTAssertEqual(second.status(of: .cursor), .connected)
        try entry("/gone/alpinesimpool", 8765).write(to: file)
        XCTAssertNotEqual(connector.status(of: .cursor), .connected)
        try Data(#"{"other":1,"mcpServers":{"x":{"command":"y"},"alpinesimpool":{"command":"/old/alpinesimpool","args":["mcp"]}}}"#.utf8).write(to: file)
        XCTAssertEqual(connector.status(of: .cursor), .other("/old/alpinesimpool mcp"))
        try connector.connect(.cursor)
        XCTAssertEqual(connector.status(of: .cursor), .connected)
        try connector.disconnect(.cursor)
        XCTAssertEqual(connector.status(of: .cursor), .notConnected)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(root["other"] as? Int, 1)
        XCTAssertEqual(Array((root["mcpServers"] as? [String: Any] ?? [:]).keys), ["x"])
        // A file we cannot read is the user's to repair.
        try Data("{ // comment".utf8).write(to: file)
        XCTAssertThrowsError(try connector.connect(.cursor))
        XCTAssertEqual(try Data(contentsOf: file), Data("{ // comment".utf8))
    }

    func testClaudeIsAskedToChangeItsOwnFile() throws {
        let home = temporaryDirectory()
        let binary = home.appendingPathComponent(".local/bin/claude")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: binary.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        let file = home.appendingPathComponent(".claude.json")
        // Stands in for `claude mcp add` and `remove`.
        let script = Script { words in
            var servers: [String: Any] = [:]
            if let end = words.firstIndex(of: "--") { servers["alpinesimpool"] = ["command": words[end + 1], "args": Array(words[(end + 2)...])] }
            try? JSONSerialization.data(withJSONObject: ["mcpServers": servers]).write(to: file)
            return self.ok()
        }
        let connector = AgentConnector(executable: URL(fileURLWithPath: "/A/alpinesimpool"), pool: URL(string: "http://127.0.0.1:8766")!, home: home, runner: script)
        XCTAssertEqual(connector.status(of: .claude), .notConnected)
        try connector.connect(.claude)
        XCTAssertEqual(connector.status(of: .claude), .connected)
        XCTAssertEqual(Array(script.commands[0].dropFirst(2)), [binary.path, "mcp", "add", "--scope", "user", "alpinesimpool", "--", "/A/alpinesimpool", "mcp", "--daemon", "http://127.0.0.1:8766"])
        try connector.disconnect(.claude)
        XCTAssertEqual(connector.status(of: .claude), .notConnected)
        let broken = AgentConnector(executable: URL(fileURLWithPath: "/A/alpinesimpool"), pool: URL(string: "http://127.0.0.1:8766")!, home: home, runner: Script { _ in self.fail("nope") })
        XCTAssertThrowsError(try broken.connect(.claude)) { XCTAssertEqual("\($0)", "Claude Code: nope") }

        // What was there comes back when the new entry is refused.
        try connector.connect(.claude)
        let refusing = Script { words in
            if words.contains("add") { return self.fail("nope") }
            return try! script.run(executable: words[0], arguments: Array(words.dropFirst()), timeout: 1)
        }
        let other = AgentConnector(executable: URL(fileURLWithPath: "/B/alpinesimpool"), pool: URL(string: "http://127.0.0.1:9")!, home: home, runner: refusing)
        XCTAssertThrowsError(try other.connect(.claude))
        let restored = try XCTUnwrap(refusing.commands.last)
        XCTAssertEqual(Array(restored.dropFirst(3).prefix(5)), ["mcp", "add-json", "--scope", "user", "alpinesimpool"])
        XCTAssertTrue(restored.last?.contains("8766") == true)
    }

    func testTerminalCommandNeverReplacesAnother() throws {
        let root = temporaryDirectory()
        func app(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent("\(name).app/Contents/Helpers")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.appendingPathComponent("alpinesimpool")
        }
        let program = try app("a")
        try Data("a".utf8).write(to: program)
        let folder = root.appendingPathComponent("bin")
        let link = folder.appendingPathComponent("alpinesimpool")
        let command = TerminalCommand(executable: program, folders: [folder])
        XCTAssertEqual(command.state, .missing)
        try command.install()
        XCTAssertEqual(command.state, .installed(link.path))
        // The app was moved: the old link is replaced.
        let moved = try app("b")
        try FileManager.default.moveItem(at: program, to: moved)
        let after = TerminalCommand(executable: moved, folders: [folder])
        XCTAssertEqual(after.state, .missing)
        try after.install()
        XCTAssertEqual(after.state, .installed(link.path))
        // Somebody else's link stays, also when its target is missing now.
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Volumes/x/bin/alpinesimpool")
        XCTAssertThrowsError(try after.install())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "/Volumes/x/bin/alpinesimpool")
        // Somebody's own copy stays.
        try FileManager.default.removeItem(at: link)
        try Data("mine".utf8).write(to: link)
        XCTAssertEqual(after.state, .other(link.path))
        try after.install()
        XCTAssertEqual(try Data(contentsOf: link), Data("mine".utf8))
    }

    func testStopEndsThePoolThatRunsNotTheOneInTheFile() throws {
        let directory = temporaryDirectory()
        var config = PoolConfig.preview()
        config.fleet.id = "running"
        config.mock = false
        config.listen = "127.0.0.1:0"
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        service.key = "secret"
        let store = try PoolStateStore(directory: directory, fleet: "running")
        let server = try service.makeServer()
        defer { server.stop() }
        store.publish(url: server.url, key: "secret")
        _ = try service.checkout(source: sourceCLI, owner: "a", slot: "phone-17")

        // The file has been edited since: it names another fleet now.
        let file = directory.appendingPathComponent("pool.json")
        try Data(contentsOf: repoRoot().appendingPathComponent("pool.example.json")).write(to: file)
        var loaded = true
        let script = Script { words in
            if words.contains("bootout") { loaded = false }
            return loaded ? CommandOutput(stdout: "\tpid = \(ProcessInfo.processInfo.processIdentifier)\n", stderr: "", status: 0) : self.fail("", 113)
        }
        let agent = PoolAgent(label: "test.alpinesimpool", directory: directory, log: directory.appendingPathComponent("log"), state: directory, listen: "127.0.0.1:1", runner: script)
        try agent.definition(executable: URL(fileURLWithPath: "/A/alpinesimpool"), serving: ["--config", file.path]).write(to: agent.plist)
        XCTAssertThrowsError(try agent.start(executable: URL(fileURLWithPath: "/A/alpinesimpool"), config: file)) {
            XCTAssertTrue("\($0)".contains("running already runs"), "\($0)")
        }
        try agent.stop(source: sourceCLI)
        XCTAssertFalse(loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: agent.plist.path))
        XCTAssertEqual(try service.status(source: sourceUI).sessions.map(\.state), ["stopped"])
        // Nothing comes back between the shutdown and the end of the process.
        XCTAssertThrowsError(try service.checkout(source: sourceCLI, owner: "b", slot: "phone-17"))

        // A pool that does not answer is ended too, but not silently.
        server.stop()
        loaded = true
        XCTAssertThrowsError(try agent.stop(source: sourceCLI)) { XCTAssertTrue("\($0)".contains("may still run"), "\($0)") }
        XCTAssertFalse(loaded)
    }

    func testNumbersThatDoNotFitAreRefused() throws {
        for text in ["999999999999999999999GB", "1e400"] { XCTAssertThrowsError(try ByteSize.parse(text), text) }
        XCTAssertThrowsError(try JSONDecoder().decode([ByteCount].self, from: Data("[1e30]".utf8)))
        func refuses(_ change: (inout PoolConfig) -> Void) {
            var config = PoolConfig.preview()
            XCTAssertNoThrow(try config.validate())
            change(&config)
            XCTAssertThrowsError(try config.validate())
        }
        refuses { $0.fleet.leaseMinutes = Int.max / 2 }
        refuses { $0.fleet.maxSessions = Int.max }
        refuses { $0.slots[0].count = Int.max }
        refuses { $0.baseline.comparisonStock = ByteCount(Int64.max / 2) }
        refuses { $0.baseline.stock = ByteCount(-1) }
    }

    func testSavingASlotKeepsUnknownKeysAtEveryLevel() throws {
        let file = temporaryDirectory().appendingPathComponent("pool.json")
        try Data(#"{"a":1,"slots":[{"id":"phone-17","b":2,"profile":{"mode":"off","c":3}}]}"#.utf8).write(to: file)
        try ConfigFile(path: file.path).save(PoolConfig.preview().slots[0])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let slot = try XCTUnwrap((root["slots"] as? [[String: Any]])?.first)
        let profile = try XCTUnwrap(slot["profile"] as? [String: Any])
        XCTAssertEqual([root["a"] as? Int, slot["b"] as? Int, profile["c"] as? Int], [1, 2, 3])
        XCTAssertEqual(profile["mode"] as? String, "on")
    }

    func testFoundConfigurationCannotChooseAProgram() throws {
        let file = temporaryDirectory().appendingPathComponent("pool.json")
        let example = try String(contentsOf: repoRoot().appendingPathComponent("pool.example.json"), encoding: .utf8)
        try Data(example.utf8).write(to: file)
        XCTAssertNoThrow(try PoolConfig.load(path: file.path, mock: false, trusted: false))
        try Data(example.replacingOccurrences(of: #""xcrun": "xcrun""#, with: #""xcrun": "./evil""#).utf8).write(to: file)
        XCTAssertThrowsError(try PoolConfig.load(path: file.path, mock: false, trusted: false))
        XCTAssertEqual(try PoolConfig.load(path: file.path, mock: false).xcrun, "./evil")
    }

    func testAgentJobCanBeReadBack() throws {
        let directory = temporaryDirectory()
        let config = directory.appendingPathComponent("pool.json")
        try Data(contentsOf: repoRoot().appendingPathComponent("pool.example.json")).write(to: config)
        let agent = PoolAgent(label: "test.alpinesimpool", directory: directory, log: directory.appendingPathComponent("log"), state: directory, listen: "127.0.0.1:1", runner: Script { _ in self.fail("", 113) })
        XCTAssertFalse(agent.isOn)
        try agent.definition(executable: URL(fileURLWithPath: "/A/alpinesimpool"), serving: ["--config", config.path]).write(to: agent.plist)
        XCTAssertEqual(try agent.config().fleet.id, "w10")
        let job = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: agent.plist), format: nil) as? [String: Any])
        XCTAssertEqual(job["ProgramArguments"] as? [String], ["/A/alpinesimpool", "serve", "--config", config.path])
        XCTAssertEqual((job["EnvironmentVariables"] as? [String: String])?["ALPINESIMPOOL_STATE_DIR"], directory.path)
        try agent.stop(source: sourceCLI)
        XCTAssertFalse(FileManager.default.fileExists(atPath: agent.plist.path))
    }
}

/// Several pools in one process, on one port.
final class SeveralPoolsTests: XCTestCase {
    /// Stands in for launchd: it runs the real host, inside the test.
    private final class Launchd: CommandRunner {
        let state: URL, fake: FakeSimctl
        var host: PoolHost?, server: TelemetryServer?
        /// What a job of version 0.3 runs.
        var old: (service: PoolService, store: PoolStateStore, server: TelemetryServer)?
        var starts = 0
        private var failure = ""
        private var stores: [PoolStateStore] = []

        init(state: URL, fake: FakeSimctl) { (self.state, self.fake) = (state, fake) }
        deinit { server?.stop(); old?.server.stop() }

        func open(_ config: PoolConfig, _ path: String) throws -> (service: PoolService, store: PoolStateStore?) {
            let store = try PoolStateStore(directory: state, fleet: config.fleet.id)
            let pool = Pool(backend: fake.backend, config: config, store: store, configFile: ConfigFile(path: path))
            try pool.recover()
            stores.append(store)
            return (PoolService(pool: pool, config: config), store)
        }

        func startOld(_ path: String) throws {
            let config = try PoolConfig.load(path: path, mock: false)
            let (service, store) = try open(config, path)
            service.key = "old"
            let server = try service.makeServer()
            store!.publish(url: server.url, key: "old")
            old = (service, store!, server)
        }

        func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> CommandOutput {
            let text: String
            switch arguments[0] {
            case "bootstrap":
                starts += 1
                do {
                    let registry = PoolRegistry(directory: state)
                    let place = try registry.place()
                    let host = PoolHost(primary: place.primary, key: UUID().uuidString, registry: registry, warms: false, open: open)
                    if try host.openRegistered() { server = try host.serve(at: place.listen); self.host = host }
                } catch { failure = "\(error)" }
                text = ""
            case "bootout":
                server?.stop()
                old?.server.stop()
                // The end of a process ends its locks.
                stores.forEach { $0.release() }
                stores = []
                (server, host, old, failure) = (nil, nil, nil, "")
                text = ""
            default:
                if server == nil, old == nil, failure.isEmpty { return CommandOutput(stdout: "", stderr: "", status: 113) }
                text = failure.isEmpty ? "\tpid = \(ProcessInfo.processInfo.processIdentifier)\n" : "\tlast exit code = 1\n"
            }
            return CommandOutput(stdout: text, stderr: "", status: 0)
        }
    }

    private struct Mac {
        let state = temporaryDirectory(), fake = FakeSimctl()
        let launchd: Launchd, agent: PoolAgent, pools: PoolSwitch, port: Int

        init() throws {
            launchd = Launchd(state: state, fake: fake)
            agent = PoolAgent(label: "test.alpinesimpool", directory: state, log: state.appendingPathComponent("log"), state: state, listen: "127.0.0.1:1", runner: launchd)
            pools = PoolSwitch(executable: URL(fileURLWithPath: "/bin/ls"), agent: agent, state: state, runner: fake)
            let fd = try Socket.bindLoopback(port: 0)
            port = try Socket.localPort(fd)
            Socket.close(fd)
        }

        /// A configuration with a fixed port, as the app writes it.
        @discardableResult
        func configure(_ id: String, at file: URL? = nil, listen: Int? = nil) throws -> URL {
            let url = file ?? state.appendingPathComponent("\(id)-config.json")
            let slot = try JSON.object(PoolConfig.preview().slots[0])
            let root: [String: Any] = ["listen": "127.0.0.1:\(listen ?? port)", "fleet": ["id": id, "maxSessions": 2], "slots": [slot]]
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: root).write(to: url)
            return url
        }

        func client(_ pool: RunningPool) -> DaemonClient { DaemonClient(base: pool.url, directory: state) }
    }

    func testASecondPoolSharesThePortAndIsIndependent() throws {
        let mac = try Mac()
        try mac.configure("main", at: DefaultPool.configURL(directory: mac.state))
        let main = try mac.pools.start()
        XCTAssertEqual(main.url.absoluteString, "http://127.0.0.1:\(mac.port)")
        let held = try mac.client(main).checkout(source: sourceCLI, owner: "a", slot: "")

        // A typing error makes nothing.
        XCTAssertThrowsError(try mac.pools.start(name: "work")) { XCTAssertTrue("\($0)".contains("known: main"), "\($0)") }
        let work = try mac.pools.start(name: "work", create: true)
        XCTAssertEqual(work.url.absoluteString, "http://127.0.0.1:\(mac.port)/pool/work")
        XCTAssertEqual(mac.launchd.starts, 1, "the running pool was disturbed")
        XCTAssertThrowsError(try mac.pools.start(name: "Work", create: true))
        XCTAssertThrowsError(try mac.pools.start(name: "../x", create: true))

        // The same owner has one in each, and neither sees the other's.
        let other = try mac.client(work).checkout(source: sourceCLI, owner: "a", slot: "")
        XCTAssertTrue(other.id.hasPrefix("pool-work-"))
        XCTAssertEqual(try mac.client(work).status(source: sourceUI).sessions.map(\.id), [other.id])
        XCTAssertThrowsError(try mac.client(work).release(source: sourceCLI, id: held.id, lease: held.lease))
        XCTAssertEqual(try mac.pools.pools().map { "\($0.id) \($0.on) \($0.background)" }, ["main true true", "work true true"])

        // Starting again changes nothing.
        XCTAssertEqual(try mac.pools.start(name: "work"), work)
        XCTAssertEqual(mac.launchd.starts, 1)

        // The first pool is off, and nobody at its address gets one of the other.
        XCTAssertEqual(try mac.pools.stop(name: "main", source: sourceCLI), ["main"])
        XCTAssertThrowsError(try mac.client(main).checkout(source: sourceCLI, owner: "b", slot: "")) { XCTAssertTrue("\($0)".contains("main is off"), "\($0)") }
        XCTAssertEqual(try mac.client(work).status(source: sourceUI).sessions.map(\.owner), ["a"])
        XCTAssertThrowsError(try mac.pools.api(for: "main"))
        XCTAssertEqual(try mac.pools.stop(name: "main", source: sourceCLI), [], "stopping twice is harmless")

        // Back at the same address, with the same simulator.
        XCTAssertEqual(try mac.pools.start(name: "main").url, main.url)
        XCTAssertEqual(try mac.client(main).checkout(source: sourceCLI, owner: "b", slot: "").udid, held.udid)
        XCTAssertEqual(mac.launchd.starts, 1)

        XCTAssertThrowsError(try mac.pools.stop(name: nil, source: sourceCLI)) { XCTAssertTrue("\($0)".contains("several pools run"), "\($0)") }
        XCTAssertEqual(try mac.pools.stop(name: nil, all: true, source: sourceCLI), ["main", "work"])
        XCTAssertFalse(mac.agent.isOn)
        XCTAssertEqual(try mac.pools.pools().map(\.on), [false, false])

        // Alone it still answers at the same port, and the first one stays off.
        XCTAssertEqual(try mac.pools.start(name: "work").url, work.url)
        XCTAssertEqual(try mac.pools.pools().map(\.on), [false, true])
        try mac.pools.stop(name: nil, source: sourceCLI)
    }

    func testAJobOfAnOlderVersionGoesOnBesideTheNewPool() throws {
        let mac = try Mac()
        let file = try mac.configure("main", at: DefaultPool.configURL(directory: mac.state))
        try mac.launchd.startOld(file.path)
        try mac.agent.definition(executable: URL(fileURLWithPath: "/A/alpinesimpool"), serving: ["--config", file.path]).write(to: mac.agent.plist)
        let address = try XCTUnwrap(URL(string: "http://127.0.0.1:\(mac.port)"))
        let held = try DaemonClient(base: address, directory: mac.state).checkout(source: sourceCLI, owner: "a", slot: "")

        // Its own port is not used: it is that of the first pool.
        let work = try mac.agent.start(executable: URL(fileURLWithPath: "/bin/ls"), config: try mac.configure("work", listen: 1))
        XCTAssertEqual(work.url.absoluteString, "\(address)/pool/work")
        XCTAssertEqual(try DaemonClient(base: address, directory: mac.state).checkout(source: sourceCLI, owner: "a", slot: "").lease, held.lease)
        let job = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: mac.agent.plist), format: nil) as? [String: Any])
        XCTAssertEqual(job["ProgramArguments"] as? [String], ["/bin/ls", "serve", "--all"])
        try mac.pools.stop(name: nil, all: true, source: sourceCLI)
    }

    func testAChangedFileIsTakenOverAndABrokenPoolLeavesTheOthersAlone() throws {
        let mac = try Mac()
        try mac.configure("main", at: DefaultPool.configURL(directory: mac.state))
        let main = try mac.pools.start()
        let held = try mac.client(main).checkout(source: sourceCLI, owner: "a", slot: "")
        // What the app saves is no change.
        _ = try mac.client(main).saveLimits(source: sourceUI, maxSessions: 3, leaseMinutes: 5)
        var slot = PoolConfig.preview().slots[0]
        slot.count = 2
        _ = try mac.client(main).saveSlot(source: sourceUI, slot: slot, create: false)
        try mac.pools.start()
        XCTAssertEqual(mac.launchd.starts, 1)
        // Edited by hand.
        try mac.configure("main", at: DefaultPool.configURL(directory: mac.state))
        try mac.pools.start()
        XCTAssertEqual(mac.launchd.starts, 2)
        XCTAssertEqual(try mac.client(main).status(source: sourceUI).capacity, 2)
        XCTAssertEqual(try mac.client(main).checkout(source: sourceCLI, owner: "a", slot: "").lease, held.lease)

        // Somebody else has the simulators of this one.
        let taken = try PoolStateStore(directory: mac.state, fleet: "work")
        let file = try mac.configure("work")
        XCTAssertThrowsError(try mac.agent.start(executable: URL(fileURLWithPath: "/bin/ls"), config: file)) { XCTAssertTrue("\($0)".contains("managed by another"), "\($0)") }
        XCTAssertEqual(try mac.pools.pools().filter(\.on).map(\.id), ["main"])
        taken.release()
        XCTAssertNoThrow(try mac.agent.start(executable: URL(fileURLWithPath: "/bin/ls"), config: file))
        try mac.pools.stop(name: nil, all: true, source: sourceCLI)
    }

    func testAJobWithAnotherFolderIsLeftAlone() throws {
        let mine = try Mac(), other = try Mac()
        try mine.configure("main", at: DefaultPool.configURL(directory: mine.state))
        try other.configure("main", at: DefaultPool.configURL(directory: other.state))
        let main = try mine.pools.start()
        // The same user, the same job, another ALPINESIMPOOL_STATE_DIR.
        let agent = PoolAgent(label: "test.alpinesimpool", directory: mine.state, log: other.state.appendingPathComponent("log"), state: other.state, listen: "127.0.0.1:1", runner: mine.launchd)
        for attempt in [
            { _ = try agent.start(executable: URL(fileURLWithPath: "/bin/ls"), config: DefaultPool.configURL(directory: other.state)) },
            { _ = try agent.stop(source: sourceCLI) }, { _ = try agent.stop(source: sourceCLI, pool: "main") },
        ] {
            XCTAssertThrowsError(try attempt()) { XCTAssertTrue("\($0)".contains("keeps its pools in"), "\($0)") }
        }
        XCTAssertEqual(mine.launchd.starts, 1)
        XCTAssertNoThrow(try mine.client(main).status(source: sourceUI))
        try mine.pools.stop(name: nil, source: sourceCLI)
    }

    /// As `serve --config` runs it: on a port of its own, and it ends with its pool.
    func testAPoolFromATerminalIsSeenAndStoppedButTakesNoOthers() throws {
        let mac = try Mac()
        let file = try mac.configure("project", listen: 0)
        let config = try PoolConfig.load(path: file.path, mock: false)
        let (service, store) = try mac.launchd.open(config, file.path)
        let host = PoolHost(primary: "project", key: "secret", warms: false, open: mac.launchd.open)
        host.add(service, store: store)
        let ended = expectation(description: "ended")
        host.onEmpty = { ended.fulfill() }
        let server = try host.serve(at: config.listen)
        defer { server.stop() }

        let pool = try XCTUnwrap(try mac.pools.pools().first)
        XCTAssertEqual([pool.id, pool.url], ["project", server.url])
        XCTAssertFalse(pool.background)
        // Its scripts use the plain address, and the UDID as the session.
        let client = DaemonClient(base: try XCTUnwrap(URL(string: server.url)), directory: mac.state)
        XCTAssertEqual(try client.status(source: sourceCLI).fleetId, "project")
        let held = try client.checkout(source: sourceCLI, owner: "test-ui-1", slot: "phone-17")
        XCTAssertNoThrow(try client.release(source: sourceCLI, id: held.udid, lease: held.lease))

        XCTAssertThrowsError(try client.startPool(source: sourceCLI, config: file.path)) { XCTAssertTrue("\($0)".contains("cannot join"), "\($0)") }
        XCTAssertThrowsError(try mac.pools.start(name: "project")) { XCTAssertTrue("\($0)".contains("already runs"), "\($0)") }
        XCTAssertEqual(try http("POST", "\(server.url)/api/pools/stop", Data(#"{"pool":"project"}"#.utf8), [:]).status, 401)
        // The user's own pool starts beside it, at its own port.
        try mac.configure("main", at: DefaultPool.configURL(directory: mac.state))
        XCTAssertEqual(try mac.pools.start().url.port, mac.port)
        XCTAssertEqual(try mac.pools.stop(name: "project", source: sourceUI), ["project"])
        wait(for: [ended], timeout: 2)
        XCTAssertEqual(try mac.pools.pools().map(\.id), ["main"])
        try mac.pools.stop(name: nil, source: sourceCLI)
    }

    func testAgentsSwitchPoolsAndNameThem() throws {
        let mac = try Mac()
        try mac.configure("main", at: DefaultPool.configURL(directory: mac.state))
        let api = DaemonClient(base: try XCTUnwrap(URL(string: "http://127.0.0.1:\(mac.port)")), directory: mac.state)
        func call(_ tool: String, _ arguments: [String: Any] = [:]) throws -> (text: String, failed: Bool) {
            let input = Pipe(), output = Pipe()
            let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
            input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: request))
            try input.fileHandleForWriting.close()
            Thread.detachNewThread { MCPServer(api: api, pools: mac.pools).serve(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as? [String: Any])
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            return (try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String), result["isError"] != nil)
        }
        XCTAssertTrue(try call("pool_checkout", ["owner": "a"]).failed)
        XCTAssertTrue(try call("pool_list").text.contains("\"on\" : false"))
        XCTAssertFalse(try call("pool_start").failed)
        XCTAssertTrue(try call("pool_start", ["pool": "work"]).failed)
        XCTAssertFalse(try call("pool_start", ["pool": "work", "create": true]).failed)
        let held = try call("pool_checkout", ["owner": "a", "pool": "work"])
        XCTAssertTrue(held.text.contains("pool-work-iphone"), held.text)
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(held.text.utf8)) as? [String: Any])
        var release: [String: Any] = ["session": session["id"] ?? "", "lease": session["lease"] ?? ""]
        // Forgotten: it is not looked for in another pool, and the answer says why.
        let lost = try call("pool_release", release)
        XCTAssertTrue(lost.failed && lost.text.contains("pass it as pool"), lost.text)
        release["pool"] = "work"
        XCTAssertFalse(try call("pool_release", release).failed)
        XCTAssertTrue(try call("pool_stop").failed, "it must say which")
        XCTAssertFalse(try call("pool_stop", ["pool": "work"]).failed)
        XCTAssertFalse(try call("pool_checkout", ["owner": "a"]).failed)
        XCTAssertFalse(try call("pool_stop", ["pool": "main"]).failed)
        XCTAssertFalse(mac.agent.isOn)
    }
}

private func makePool(maxSessions: Int) -> (Pool, MockSimBackend, PoolConfig) {
    var config = PoolConfig.preview()
    config.fleet.maxSessions = maxSessions
    config.mock = true
    let backend = MockSimBackend(baseline: config.baseline)
    return (Pool(backend: backend, config: config), backend, config)
}

private func makeXcodePool(_ fake: FakeSimctl, state: URL? = nil, maxSessions: Int = 2, profile: SlimProfile? = nil, deviceType: String? = nil) throws -> Pool {
    var config = PoolConfig.preview()
    config.mock = false
    config.fleet.maxSessions = maxSessions
    config.slots = [config.slots[0]]
    if let profile { config.slots[0].profile = profile }
    if let deviceType { config.slots[0].deviceType = deviceType }
    let store = try PoolStateStore(directory: state ?? temporaryDirectory(), fleet: config.fleet.id)
    let pool = Pool(backend: fake.backend, config: config, store: store)
    try pool.recover()
    return pool
}

private func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("alpinesimpool-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func repoRoot() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    while url.path != "/" {
        if FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
            return url
        }
        url.deleteLastPathComponent()
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
}

private func http(_ method: String, _ urlString: String, _ body: Data?, _ headers: [String: String]) throws -> (status: Int, body: String) {
    let url = URL(string: urlString)!
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpBody = body
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    let sem = DispatchSemaphore(value: 0)
    var data = Data()
    var response: URLResponse?
    var failure: Error?
    URLSession.shared.dataTask(with: request) { payload, reply, error in
        data = payload ?? Data()
        response = reply
        failure = error
        sem.signal()
    }.resume()
    sem.wait()
    if let failure { throw failure }
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(data: data, encoding: .utf8) ?? "")
}

private func connect(_ port: Int) throws -> Int32 {
    #if canImport(Glibc)
    let fd = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #else
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    #endif
    if fd < 0 { throw PoolError.failed("socket") }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(port).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var last = ""
    for _ in 0..<50 {
        let rc: Int32 = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                #if canImport(Glibc)
                Glibc.connect(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Darwin.connect(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        if rc == 0 { return fd }
        last = "\(errno)"
        Thread.sleep(forTimeInterval: 0.02)
    }
    Socket.close(fd)
    throw PoolError.failed("connect \(port) failed \(last)")
}

/// Enough of simctl to boot, clone, and slim: launchd takes its overrides from
/// the store when a device boots, as launchd_sim does.
private final class FakeSimctl: CommandRunner {
    struct Device {
        var name: String
        var booted = false
        var disabled: Set<String> = []
    }

    let store = DisabledStore(root: temporaryDirectory())
    var onBoot: (() -> Void)?
    var onOpenURL: (() -> Void)?
    var onCommand: ((String) -> Void)?
    var failBoot = false
    var failCreate = false
    var failShutdown = false
    var failDelete = false
    var failNextList = false
    /// A newer iOS for the iPhone 17 is installed.
    var hasNewest = true
    /// The clone is made, but simctl reports an error.
    var loseCloneReply = false
    var ignoresStore = false
    private let lock = NSLock()
    private var devices: [String: Device] = [:]
    private var commands: [[String]] = []

    var backend: XcodeSimBackend {
        XcodeSimBackend(store: store, runner: self, footprint: { _ in nil }, retryDelays: [])
    }

    var names: [String] { locked { devices.values.map(\.name).sorted() } }
    /// Device names without their random tag.
    var kinds: [String] { names.map { String($0.dropLast(9)) } }
    var verbs: [String] { locked { commands.filter { $0.count > 2 }.map { $0[2] } } }
    func count(_ verb: String) -> Int { verbs.filter { $0 == verb }.count }
    func ran(_ match: ([String]) -> Bool) -> Bool { locked { commands.contains(where: match) } }
    func disabled(_ udid: String) -> Set<String> { locked { devices[udid]?.disabled ?? [] } }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> CommandOutput {
        locked { commands.append([executable] + arguments) }
        guard arguments.first == "simctl" else { return CommandOutput(stdout: "{}", stderr: "", status: 0) }
        if arguments[1] == "boot" {
            onBoot?()
            if failBoot { return CommandOutput(stdout: "", stderr: "boot failed", status: 1) }
        }
        if arguments[1] == "openurl" { onOpenURL?() }
        onCommand?(arguments[1])
        return try locked { try simctl(Array(arguments.dropFirst())) }
    }

    private func simctl(_ arguments: [String]) throws -> CommandOutput {
        func ok(_ text: String = "") -> CommandOutput { CommandOutput(stdout: text, stderr: "", status: 0) }
        func fail(_ text: String) -> CommandOutput { CommandOutput(stdout: "", stderr: text, status: 1) }
        let phone = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        let runtime = "com.apple.CoreSimulator.SimRuntime"
        switch arguments[0] {
        case "list" where arguments[1] == "devicetypes":
            return ok(#"{"devicetypes":[{"name":"iPhone 17","identifier":"\#(phone)"}]}"#)
        case "list" where arguments[1] == "runtimes":
            func item(_ name: String, _ id: String, _ type: String) -> String {
                #"{"name":"iOS \#(name)","version":"\#(name)","isAvailable":true,"identifier":"\#(runtime).\#(id)","supportedDeviceTypes":[{"identifier":"\#(type)"}]}"#
            }
            return ok("{\"runtimes\":[\(item("27.2", "iOS-27-2-iPhone19-4", "other")),\(item("26.5", "iOS-26-5", phone))\(hasNewest ? "," + item("27.2", "iOS-27-2", phone) : "")]}")
        case "list" where failNextList:
            failNextList = false
            return fail("list failed")
        case "create" where failCreate:
            return fail("create failed")
        case "list":
            let rows = devices.map { #"{"udid":"\#($0.key)","name":"\#($0.value.name)","state":"\#($0.value.booted ? "Booted" : "Shutdown")"}"# }
            return ok("{\"devices\":{\"r\":[\(rows.joined(separator: ","))]}}")
        case "create", "clone":
            let udid = UUID().uuidString
            devices[udid] = Device(name: arguments[arguments[0] == "create" ? 1 : 2])
            return loseCloneReply && arguments[0] == "clone" ? fail("connection lost") : ok(udid + "\n")
        default:
            break
        }
        let udid = arguments[1]
        guard var device = devices[udid] else { return fail("Invalid device: \(udid)") }
        defer { if arguments[0] != "delete" { devices[udid] = device } }
        switch arguments[0] {
        case "boot":
            if device.booted { return fail("Unable to boot device in current state: Booted") }
            device.booted = true
            if !ignoresStore { device.disabled = try store.readDisabled(udid: udid) }
        case "delete" where failDelete:
            return fail("delete failed")
        case "shutdown" where failShutdown:
            return fail("shutdown failed")
        case "shutdown":
            if !device.booted { return fail("Unable to shutdown device in current state: Shutdown") }
            device.booted = false
        case "delete":
            devices[udid] = nil
        case "spawn" where arguments[3] == "print-disabled":
            return ok(device.disabled.map { "\t\t\"\($0)\" => disabled\n" }.joined())
        case "spawn":
            guard arguments[4].hasPrefix("system/") else { return fail("Unrecognized target specifier") }
            let label = String(arguments[4].dropFirst("system/".count))
            if arguments[3] == "disable" { device.disabled.insert(label) } else { device.disabled.remove(label) }
        default:
            break
        }
        return ok()
    }
}
