import XCTest
@testable import AlpineSimPoolCore

final class ConsoleTests: XCTestCase {
    private func service(count: Int = 1) throws -> PoolService {
        var config = PoolConfig.preview()
        config.slots = Array(config.slots.prefix(2))
        config.slots[0].count = count
        let service = PoolService(pool: Pool(backend: MockSimBackend(baseline: config.baseline), config: config), config: config)
        _ = try service.up(source: sourceUI)
        return service
    }

    private func screen(_ service: PoolService) throws -> ConsoleScreen {
        var screen = ConsoleScreen()
        _ = screen.update(pools: [pool("w10", on: true)])
        try refresh(&screen, service)
        return screen
    }

    private func refresh(_ screen: inout ConsoleScreen, _ service: PoolService) throws {
        screen.update(fleet: try service.status(source: sourceUI), events: service.log.page(since: 0).events, replaces: true)
    }

    private func pool(_ id: String, on: Bool) -> KnownPool { KnownPool(id: id, on: on, url: nil, config: nil, background: on) }

    private func text(_ screen: ConsoleScreen, _ width: Int = 100, _ height: Int = 24) -> [String] {
        screen.lines(width: width, height: height).map { $0.map(\.text).joined() }
    }

    // MARK: - keys

    func testKeysAlsoWhenTheyArriveInPieces() {
        var parser = ConsoleKeyParser()
        XCTAssertEqual(parser.feed(Array("s\u{1B}[A\u{1B}OB\t\u{1B}[Z".utf8)), [.character("s"), .up, .down, .tab, .backTab])
        XCTAssertEqual(parser.feed([0x1B]), [])
        XCTAssertTrue(parser.isWaiting)
        XCTAssertEqual(parser.feed(Array("[".utf8)), [])
        XCTAssertEqual(parser.feed(Array("B".utf8)), [.down])
        XCTAssertFalse(parser.isWaiting)
        XCTAssertEqual(parser.feed([0x1B]), [])
        XCTAssertEqual(parser.flush(), [.escape])
        XCTAssertEqual(parser.feed(Array("\u{1B}[1;5Cé".utf8)), [], "unknown keys do nothing")
    }

    func testPastedTextPressesNoKeys() {
        var parser = ConsoleKeyParser()
        XCTAssertEqual(parser.feed(Array("\u{1B}[200~x".utf8)), [])
        XCTAssertEqual(parser.feed(Array("y\u{1B}[A\u{1B}[201~q".utf8)), [.character("q")])
    }

    // MARK: - what a key does

    func testFreeSimulatorShutsDownWithoutAQuestion() throws {
        var screen = try screen(service())
        XCTAssertNil(screen.press(.down))
        XCTAssertEqual(screen.press(.character("x")), .run(.shutdown(slot: "phone-17-pro")))
    }

    func testShutdownAsksWhenItMeansMoreThanTheSelectedOne() throws {
        var screen = try screen(service(count: 3))
        XCTAssertNil(screen.press(.character("x")))
        XCTAssertEqual(screen.question?.text, "Shut down all 3 simulators of phone-17?")
        XCTAssertNil(screen.press(.escape))
        XCTAssertNil(screen.question)
        XCTAssertNil(screen.press(.character("y")), "the question is gone")
        XCTAssertNil(screen.press(.character("x")))
        XCTAssertEqual(screen.press(.character("y")), .run(.shutdown(slot: "phone-17")))
    }

    func testShutdownNamesWhoLosesIt() throws {
        let service = try service()
        _ = try service.checkout(source: sourceCLI, owner: "claude-a", slot: "phone-17")
        var screen = try screen(service)
        XCTAssertNil(screen.press(.character("x")))
        XCTAssertEqual(screen.question?.text, "Shut down phone-17? Ends the lease of claude-a.")
        XCTAssertNil(screen.press(.character("q")), "any other key only answers the question")
    }

    func testServicesAreSwitchedInThePanel() throws {
        let service = try service()
        var screen = try screen(service)
        XCTAssertNil(screen.press(.character(" ")), "only in the panel")
        XCTAssertNil(screen.question)
        XCTAssertNil(screen.press(.right))
        XCTAssertTrue(screen.isInside)
        let row = screen.selected
        XCTAssertNil(screen.press(.down))
        XCTAssertEqual(screen.selected, row, "the arrows are for the services now")
        XCTAssertNil(screen.press(.character(" ")))
        XCTAssertTrue(screen.question?.text.hasPrefix("Allow ") == true, screen.question?.text ?? "")
        XCTAssertTrue(screen.question?.text.contains("restarts") == true)
        guard case .run(.toggle(let session, let category)) = screen.press(.character("y")) else { return XCTFail("no change") }
        XCTAssertEqual(session.id, row?.session?.id)
        XCTAssertEqual(category, DaemonCatalog.categories[1].id)
        XCTAssertNil(screen.press(.left))
        XCTAssertFalse(screen.isInside)
        XCTAssertNil(screen.press(.down))
        XCTAssertNotEqual(screen.selected, row)
    }

    func testPanelNeedsASimulator() throws {
        let service = try service()
        _ = try service.shutdown(source: sourceUI, slot: "phone-17")
        var screen = try screen(service)
        _ = screen.press(.enter)
        XCTAssertTrue(screen.isInside)
        _ = try service.prune(source: sourceUI)
        try refresh(&screen, service)
        XCTAssertFalse(screen.isInside)
        _ = screen.press(.enter)
        XCTAssertFalse(screen.isInside)
        XCTAssertTrue(screen.problem.contains("no simulator yet"))
    }

    func testReleaseEndsExactlyTheLeaseOnTheScreen() throws {
        let service = try service()
        let first = try service.checkout(source: sourceCLI, owner: "claude-a", slot: "phone-17")
        var screen = try screen(service)
        XCTAssertNil(screen.press(.character("r")))
        // Meanwhile it goes to somebody else.
        _ = try service.release(source: sourceCLI, id: first.id, lease: first.lease)
        _ = try service.checkout(source: sourceCLI, owner: "claude-b", slot: "phone-17")
        try refresh(&screen, service)
        guard case .run(.release(let session)) = screen.press(.character("y")) else { return XCTFail("no release") }
        XCTAssertEqual(session.lease, first.lease)
        XCTAssertThrowsError(try service.release(source: sourceUI, id: session.id, lease: session.lease))
        XCTAssertTrue(try service.status(source: sourceUI).sessions.contains { $0.owner == "claude-b" })
    }

    func testFreeSimulatorCannotBeReleased() throws {
        var screen = try screen(service())
        XCTAssertNil(screen.press(.character("r")))
        XCTAssertNil(screen.question)
        XCTAssertTrue(screen.problem.hasPrefix("Nobody is using"))
        XCTAssertNil(screen.press(.up))
        XCTAssertEqual(screen.problem, "")
    }

    func testOneThingAtATimeForEachSlot() throws {
        var screen = try screen(service())
        let action = ConsoleScreen.Action.shutdown(slot: "phone-17")
        screen.began(action, pool: "w10")
        XCTAssertNil(screen.press(.character("s")))
        XCTAssertEqual(screen.problem, "phone-17 is busy.")
        XCTAssertTrue(text(screen).contains { $0.contains("STOPPING") })
        XCTAssertNil(screen.press(.down))
        XCTAssertEqual(screen.press(.character("s")), .run(.start(slot: "phone-17-pro")))
        screen.ended(action, pool: "w10", error: "it did not work")
        XCTAssertTrue(text(screen).contains { $0.contains("it did not work") })
        XCTAssertNil(screen.press(.up))
        XCTAssertEqual(screen.press(.character("s")), .run(.start(slot: "phone-17")))
    }

    // MARK: - which pool

    func testShowsThePreferredPoolIfItRuns() {
        var screen = ConsoleScreen()
        _ = screen.update(pools: [pool("work", on: true), pool("main", on: true)], preferred: "main")
        XCTAssertEqual(screen.shown, "main")
        screen = ConsoleScreen()
        _ = screen.update(pools: [pool("main", on: false), pool("work", on: true)], preferred: "main")
        XCTAssertEqual(screen.shown, "work")
        // Later news do not take the user away from it.
        XCTAssertFalse(screen.update(pools: [pool("main", on: true), pool("work", on: false)], preferred: "main"))
        XCTAssertEqual(screen.shown, "work")
        XCTAssertEqual(screen.press(.character("s")), .run(.startPool("work")))
        XCTAssertEqual(screen.press(.tab), .changedPool)
        XCTAssertEqual(screen.shown, "main")
        XCTAssertEqual(screen.press(.backTab), .changedPool)
        XCTAssertEqual(screen.shown, "work")
    }

    func testSaysWhatToDoWithoutAPool() {
        var screen = ConsoleScreen()
        XCTAssertTrue(text(screen).contains { $0.contains("Connecting") })
        _ = screen.update(pools: [])
        XCTAssertTrue(text(screen).contains { $0.contains("alpinesimpool start") })
        XCTAssertNil(screen.press(.character("s")))
        XCTAssertNil(screen.press(.character("x")))
        XCTAssertEqual(screen.press(.character("q")), .quit)
    }

    // MARK: - looks

    func testPanelShowsWhatReallyRuns() throws {
        let service = try service()
        var screen = try screen(service)
        let id = try XCTUnwrap(screen.selected?.session?.id)
        XCTAssertTrue(text(screen, 120, 60).contains { $0.contains(" allowed  · ") })
        let report = try service.services(source: sourceUI, session: id)
        screen.update(services: report, of: id)
        XCTAssertTrue(text(screen, 120, 60).contains { $0.contains("\(report.running.count) running") })
        XCTAssertEqual(text(screen, 120, 60).joined().filter { $0 == "■" }.count, report.running.count + 1, "and one in the legend")
        // Not for the next one.
        _ = screen.press(.down)
        XCTAssertFalse(text(screen, 120, 60).contains { $0.contains(" running  ") })
        XCTAssertNotNil(screen.detailed(width: 120))
        XCTAssertNil(screen.detailed(width: 80), "nobody sees it")
        _ = screen.press(.right)
        XCTAssertNotNil(screen.detailed(width: 80))
    }

    func testSelectedServiceStaysInSight() throws {
        var screen = try screen(service())
        _ = screen.press(.right)
        for category in DaemonCatalog.categories {
            for width in [60, 120] {
                let lines = text(screen, width, 14)
                XCTAssertEqual(lines.count, 14)
                XCTAssertEqual(lines.filter { $0.contains("▸[") && $0.contains(category.name) }.count, 1, category.name)
            }
            _ = screen.press(.down)
        }
    }

    func testPanelOpensAtItsTopInANarrowWindow() throws {
        var screen = try screen(service())
        screen.isNarrow = true
        _ = screen.press(.right)
        XCTAssertTrue(text(screen, 80, 24)[2].hasPrefix(" iPhone 17"))
        XCTAssertNil(screen.press(.character(" ")), "no service is selected")
        XCTAssertNil(screen.question)
        _ = screen.press(.down)
        XCTAssertTrue(text(screen, 80, 24).contains { $0.contains("▸[") })
        _ = screen.press(.up)
        XCTAssertTrue(text(screen, 80, 24)[2].hasPrefix(" iPhone 17"))
    }

    func testEveryLineFitsTheWindow() throws {
        let service = try service(count: 9)
        _ = try service.checkout(source: sourceCLI, owner: "エージェント-with-a-very-long-name-that-never-ends", slot: "phone-17")
        var screen = try screen(service)
        let id = try XCTUnwrap(screen.selected?.session?.id)
        screen.update(services: try service.services(source: sourceUI, session: id), of: id)
        for key in [ConsoleKey.character("r"), .escape, .right] {
            _ = screen.press(key)
            for width in [1, 20, 44, 60, 71, 72, 80, 99, 100, 101, 200] {
                for height in [1, 8, 9, 12, 24, 60] {
                    let lines = text(screen, width, height)
                    XCTAssertLessThanOrEqual(lines.count, height, "\(width)x\(height)")
                    for line in lines { XCTAssertLessThanOrEqual(ConsoleText.columns(line), width, "\(width)x\(height): \(line)") }
                }
            }
        }
    }

    func testSelectedSimulatorStaysInSight() throws {
        var screen = try screen(service(count: 9))
        for _ in 0 ..< 12 {
            XCTAssertEqual(text(screen, 80, 12).filter { $0.hasPrefix("▸") }.count, 1)
            _ = screen.press(.down)
        }
        XCTAssertEqual(screen.selected?.slot, "phone-17-pro")
    }

    func testControlCharactersOfAnAgentDoNotReachTheTerminal() throws {
        let service = try service()
        _ = try service.checkout(source: sourceCLI, owner: "a\u{1B}]0;evil\u{07}\u{9B}2J\r\n\u{202E}b", slot: "phone-17")
        var screen = try screen(service)
        screen.failed("\u{1B}[2J")
        let lines = text(screen).joined()
        XCTAssertTrue(lines.contains("evil"))
        XCTAssertFalse(lines.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
    }

    func testColorsCanBeOff() throws {
        let screen = try screen(service())
        XCTAssertTrue(screen.drawing(width: 80, height: 24, colors: true).contains("\u{1B}[32m"))
        XCTAssertFalse(screen.drawing(width: 80, height: 24, colors: false).contains("\u{1B}[3"))
    }
}
