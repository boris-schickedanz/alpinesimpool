import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The pools of this Mac in a terminal: `alpinesimpool ui`. Like the app it only
/// looks at pools and asks them for things, and they run on when it ends.
public final class Console {
    /// Where the pools come from.
    public struct Source {
        public typealias Connection = (api: ControlAPI, activity: (UInt64) throws -> ActivityPage)

        var pools: () throws -> [KnownPool]
        /// For looking, which must notice soon when nobody answers, or for a command,
        /// which can take minutes.
        var connect: (_ pool: KnownPool, _ looking: Bool) throws -> Connection
        var start: (String) throws -> Void
        /// Shown first when it runs.
        var preferred: String?

        /// Every pool of this Mac.
        public static func all(_ pools: PoolSwitch) -> Source {
            Source(
                pools: { try pools.pools() }, connect: client, start: { try pools.start(name: $0) },
                preferred: (try? DefaultPool.load())?.fleet.id ?? DefaultPool.fleetID
            )
        }

        /// Only the pool at this address.
        public static func daemon(_ url: URL) throws -> Source {
            let id = try DaemonClient(base: url, timeout: 10).status(source: sourceUI).fleetId
            return Source(pools: { [KnownPool(id: id, on: true, url: url.absoluteString, config: nil, background: false)] }, connect: client, start: { _ in })
        }

        /// A pool inside this process, which is for the mock.
        public static func inside(_ service: PoolService) -> Source {
            let pool = KnownPool(id: service.config.fleet.id, on: true, url: nil, config: nil, background: false)
            return Source(pools: { [pool] }, connect: { _, _ in (service, { service.log.page(since: $0) }) }, start: { _ in })
        }

        private static func client(_ pool: KnownPool, _ looking: Bool) throws -> Connection {
            guard let url = pool.url.flatMap(URL.init(string:)) else { throw PoolError.failed("the pool \(pool.id) is off") }
            let client = looking ? DaemonClient(base: url, timeout: 30) : DaemonClient(base: url)
            return (client, { try client.activity(since: $0) })
        }
    }

    private enum Event {
        case pools([KnownPool])
        case failed(String)
        case fleet(Int, Fleet, ActivityPage, replaces: Bool)
        case lost(Int, String)
        case services(Int, session: String, ServiceReport?)
        case ended(ConsoleScreen.Action, pool: String, error: String?)
        case resized
        case quit
    }

    private let source: Source
    private let terminal = Terminal()
    private var screen: ConsoleScreen
    /// The pool being watched. Only the main loop changes them.
    private var watched: KnownPool?

    private let lock = NSLock()
    private var events: [Event] = []
    /// Counts the pools watched so far: what an earlier one still says is ignored.
    private var round = 0
    private let lookAtPools = DispatchSemaphore(value: 0)
    private var lookAtFleet = DispatchSemaphore(value: 0)
    private let lookAtServices = DispatchSemaphore(value: 0)
    /// The simulator whose services are on the screen.
    private var detailed: (round: Int, pool: KnownPool, session: String)?

    public init(source: Source, pool: String? = nil) {
        self.source = source
        screen = ConsoleScreen(shown: pool)
    }

    /// Returns when the user quits.
    public func run() throws {
        try terminal.open()
        defer { terminal.close() }
        let signals = [SIGWINCH, SIGINT, SIGTERM, SIGHUP].map { number -> DispatchSourceSignal in
            if number != SIGWINCH { _ = signal(number, SIG_IGN) }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.post(number == SIGWINCH ? .resized : .quit) }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        Thread.detachNewThread { self.watchPools() }
        Thread.detachNewThread { self.watchServices() }

        var parser = ConsoleKeyParser()
        while true {
            terminal.draw(screen)
            let input = terminal.wait(milliseconds: parser.isWaiting ? 50 : 1000)
            var keys: [ConsoleKey] = []
            switch input {
            case .closed: return
            case .nothing: if parser.isWaiting { keys = parser.flush() }
            case .bytes(let bytes): keys = parser.feed(bytes)
            }
            screen.isNarrow = terminal.size.width < ConsoleScreen.wide
            for event in takeEvents() where !handle(event) { return }
            for key in keys where !handle(key) { return }
            chooseDetailed()
        }
    }

    // MARK: - the main loop

    private func post(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
        terminal.wake()
    }

    private func takeEvents() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        defer { events = [] }
        return events
    }

    private var currentRound: Int {
        lock.lock()
        defer { lock.unlock() }
        return round
    }

    /// False ends the console.
    private func handle(_ event: Event) -> Bool {
        switch event {
        case .pools(let pools):
            _ = screen.update(pools: pools, preferred: source.preferred)
            watchShown()
        case .failed(let reason): screen.failed(reason)
        case .fleet(let round, let fleet, let page, let replaces):
            if round == currentRound { screen.update(fleet: fleet, events: page.events, replaces: replaces) }
        case .lost(let round, let reason):
            guard round == currentRound else { break }
            screen.lost(reason)
            // It may have been stopped, or started again at another address.
            lookAtPools.signal()
        case .services(let round, let session, let report):
            if round == currentRound { screen.update(services: report, of: session) }
        case .ended(let action, let pool, let error):
            screen.ended(action, pool: pool, error: error)
            lookAtFleet.signal()
            lookAtServices.signal()
            if case .startPool = action { lookAtPools.signal() }
        case .resized: terminal.forget()
        case .quit: return false
        }
        return true
    }

    private func handle(_ key: ConsoleKey) -> Bool {
        switch screen.press(key) {
        case .quit: return false
        case .suspend: terminal.suspend()
        case .changedPool: watchShown()
        case .run(let action): perform(action)
        case nil: break
        }
        return true
    }

    private func perform(_ action: ConsoleScreen.Action) {
        guard let pool = screen.pool else { return }
        screen.began(action, pool: pool.id)
        let source = source
        Thread.detachNewThread {
            var problem: String?
            do {
                if case .startPool(let id) = action {
                    try source.start(id)
                } else {
                    let api = try source.connect(pool, false).api
                    switch action {
                    case .start(let slot): _ = try api.up(source: sourceUI, slot: slot)
                    case .shutdown(let slot): _ = try api.shutdown(source: sourceUI, slot: slot)
                    case .release(let session): _ = try api.release(source: sourceUI, id: session.id, lease: session.lease)
                    case .reset(let session): _ = try api.reset(source: sourceUI, id: session.id, lease: session.lease)
                    case .toggle(let session, let category):
                        let profile = SlimProfile(mode: session.profileMode, except: session.except, keep: session.keep).toggling(category)
                        _ = try api.slim(source: sourceUI, session: session.id, lease: session.lease, mode: profile.mode, except: profile.except, keep: profile.keep)
                    case .startPool: break
                    }
                }
            } catch {
                problem = "\(error)"
            }
            self.post(.ended(action, pool: pool.id, error: problem))
        }
    }

    // MARK: - watching

    /// Finding the pools takes a moment, so it has a thread of its own.
    private func watchPools() {
        while true {
            do { post(.pools(try source.pools())) } catch { post(.failed("\(error)")) }
            _ = lookAtPools.wait(timeout: .now() + 4)
            // Not more often than this, also when a pool keeps failing.
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    /// Watches the pool on the screen, if that is another one than before.
    private func watchShown() {
        let pool = screen.pool
        if pool?.id == watched?.id, pool?.url == watched?.url, pool?.on == watched?.on { return }
        watched = pool
        let news = DispatchSemaphore(value: 0)
        lookAtFleet = news
        lock.lock()
        round += 1
        let round = round
        lock.unlock()
        guard let pool, pool.on else {
            // Its simulators are not to be seen any more.
            screen.lost("")
            return
        }
        Thread.detachNewThread { self.watch(pool, round: round, news: news) }
    }

    private func chooseDetailed() {
        let round = currentRound
        let session = screen.detailed(width: terminal.size.width)
        let next = screen.pool.flatMap { pool in session.map { (round: round, pool: pool, session: $0) } }
        lock.lock()
        let isSame = next?.round == detailed?.round && next?.session == detailed?.session
        detailed = next
        lock.unlock()
        if !isSame { lookAtServices.signal() }
    }

    /// What really runs changes slowly and takes a second to find out.
    private func watchServices() {
        var connection: (round: Int, api: ControlAPI)?
        while true {
            lock.lock()
            let wanted = detailed
            lock.unlock()
            if let wanted {
                if connection?.round != wanted.round { connection = (try? source.connect(wanted.pool, true)).map { (wanted.round, $0.api) } }
                // Older pools cannot tell. The profile is shown then.
                post(.services(wanted.round, session: wanted.session, try? connection?.api.services(source: sourceUI, session: wanted.session)))
            }
            _ = lookAtServices.wait(timeout: .now() + 10)
            while lookAtServices.wait(timeout: .now()) == .success {}
        }
    }

    private func watch(_ pool: KnownPool, round: Int, news: DispatchSemaphore) {
        var connection: Source.Connection?
        var last: UInt64 = 0
        var replaces = true
        while currentRound == round {
            do {
                let current = try connection ?? source.connect(pool, true)
                connection = current
                let fleet = try current.api.status(source: sourceUI)
                var page = try current.activity(last)
                if page.lastId < last {
                    // The pool was restarted and counts from the beginning again.
                    replaces = true
                    page = try current.activity(0)
                }
                last = page.lastId
                post(.fleet(round, fleet, page, replaces: replaces))
                replaces = false
            } catch {
                post(.lost(round, "\(error)"))
            }
            _ = news.wait(timeout: .now() + 1)
        }
    }
}

// MARK: - the terminal

/// What puts the terminal back, for a crash: there is no time to look for it then.
private let savedModes = UnsafeMutablePointer<termios>.allocate(capacity: 1)
private let leaveText = Array("\u{1B}[?2004l\u{1B}[?7h\u{1B}[?25h\u{1B}[?1049l".utf8)
private let leaveBytes: UnsafeMutablePointer<UInt8> = {
    let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: leaveText.count)
    bytes.initialize(from: leaveText, count: leaveText.count)
    return bytes
}()
private let leaveCount = leaveText.count

private final class Terminal {
    enum Input {
        case nothing
        case bytes([UInt8])
        /// The window is gone.
        case closed
    }

    private var pipe: [Int32] = [-1, -1]
    private var drawn = ""
    private let colors = (ProcessInfo.processInfo.environment["NO_COLOR"] ?? "").isEmpty

    func open() throws {
        guard isatty(0) == 1, isatty(1) == 1, ProcessInfo.processInfo.environment["TERM"] != "dumb" else {
            throw PoolError.invalid("ui needs a terminal; for a script there is: alpinesimpool pool status")
        }
        guard tcgetattr(0, savedModes) == 0, makePipe() == 0 else { throw PoolError.failed("cannot use this terminal (\(errno))") }
        _ = leaveBytes[0]
        _ = leaveCount
        for number in [SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGFPE, SIGSEGV] {
            _ = signal(number) { number in
                _ = write(1, leaveBytes, leaveCount)
                _ = tcsetattr(0, TCSANOW, savedModes)
                _ = signal(number, SIG_DFL)
                _ = raise(number)
            }
        }
        enter()
    }

    private func makePipe() -> Int32 { pipe.withUnsafeMutableBufferPointer { makeDescriptors($0.baseAddress!) } }

    private func enter() {
        var modes = savedModes.pointee
        cfmakeraw(&modes)
        _ = tcsetattr(0, TCSAFLUSH, &modes)
        // A screen of its own, no cursor, no wrapping, and marks around pasted text.
        send("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?7l\u{1B}[?2004h")
        forget()
    }

    func close() {
        send(String(decoding: leaveText, as: UTF8.self))
        _ = tcsetattr(0, TCSAFLUSH, savedModes)
    }

    /// Ctrl-Z. It goes on here after fg.
    func suspend() {
        close()
        _ = raise(SIGTSTP)
        enter()
    }

    /// The next drawing is a whole one.
    func forget() { drawn = "" }

    var size: (width: Int, height: Int) {
        var size = winsize()
        let known = ioctl(1, UInt(TIOCGWINSZ), &size) == 0 && size.ws_col > 0 && size.ws_row > 0
        return known ? (Int(size.ws_col), Int(size.ws_row)) : (80, 24)
    }

    func draw(_ screen: ConsoleScreen) {
        let size = size
        let drawing = screen.drawing(width: size.width, height: size.height, colors: colors)
        if drawing == drawn { return }
        drawn = drawing
        // The marks around it keep a terminal that knows them from showing half of it.
        send("\u{1B}[?2026h" + drawing + "\u{1B}[?2026l")
    }

    private func send(_ text: String) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let count = bytes.withUnsafeBytes { write(1, $0.baseAddress, $0.count) }
            if count > 0 { bytes = bytes.dropFirst(count) } else if errno != EINTR { return }
        }
    }

    /// Ends the wait, from any thread.
    func wake() {
        var byte: UInt8 = 0
        _ = write(pipe[1], &byte, 1)
    }

    func wait(milliseconds: Int32) -> Input {
        var watched = [pollfd(fd: 0, events: Int16(POLLIN), revents: 0), pollfd(fd: pipe[0], events: Int16(POLLIN), revents: 0)]
        guard poll(&watched, 2, milliseconds) > 0 else { return .nothing }
        var buffer = [UInt8](repeating: 0, count: 1024)
        if watched[1].revents != 0 { _ = read(pipe[0], &buffer, buffer.count) }
        guard watched[0].revents != 0 else { return .bytes([]) }
        let count = read(0, &buffer, buffer.count)
        if count > 0 { return .bytes(Array(buffer[..<count])) }
        return count < 0 && errno == EINTR ? .bytes([]) : .closed
    }
}

/// Outside the class, where `pipe` is the function.
private func makeDescriptors(_ descriptors: UnsafeMutablePointer<Int32>) -> Int32 { pipe(descriptors) }
