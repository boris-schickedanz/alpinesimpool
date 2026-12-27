import Foundation

/// What the terminal sends, as far as the console cares.
enum ConsoleKey: Equatable {
    case up, down, left, right, enter, tab, backTab, escape
    case character(Character)
}

/// Turns the bytes of a terminal into keys. An escape sequence can arrive in
/// pieces, over SSH for example. Pasted text is dropped: it could hold the keys
/// that shut something down and confirm it.
struct ConsoleKeyParser {
    private var pending: [UInt8] = []
    private var isPasting = false

    /// Part of a sequence is here. When nothing follows, call flush.
    var isWaiting: Bool { !pending.isEmpty }

    mutating func feed(_ bytes: [UInt8]) -> [ConsoleKey] {
        pending += bytes
        var keys: [ConsoleKey] = []
        while let first = pending.first {
            guard first == 0x1B else {
                pending.removeFirst()
                if isPasting { continue }
                if first == 0x09 {
                    keys.append(.tab)
                } else if first == 0x0D {
                    keys.append(.enter)
                } else if first < 0x80 {
                    keys.append(.character(Character(UnicodeScalar(first))))
                }
                continue
            }
            guard pending.count > 1 else { break }
            guard pending[1] == 0x5B || pending[1] == 0x4F else {
                // Escape and another key, or Alt with it.
                pending.removeFirst(pending[1] == 0x1B ? 1 : 2)
                if !isPasting { keys.append(.escape) }
                continue
            }
            guard let end = pending.dropFirst(2).firstIndex(where: { (0x40 ... 0x7E).contains($0) }) else { break }
            let sequence = String(decoding: pending[2 ... end], as: UTF8.self)
            pending.removeFirst(end + 1)
            switch sequence {
            case "200~": isPasting = true
            case "201~": isPasting = false
            case "A" where !isPasting: keys.append(.up)
            case "B" where !isPasting: keys.append(.down)
            case "C" where !isPasting: keys.append(.right)
            case "D" where !isPasting: keys.append(.left)
            case "Z" where !isPasting: keys.append(.backTab)
            default: break
            }
        }
        return keys
    }

    /// Nothing followed: it was the Escape key.
    mutating func flush() -> [ConsoleKey] {
        defer { pending = [] }
        return pending == [0x1B] && !isPasting ? [.escape] : []
    }
}

enum ConsoleText {
    /// Exactly `width` columns. Owners and activity come from agents: a control
    /// character in them must not reach the terminal.
    static func fit(_ text: String, _ width: Int, right: Bool = false) -> String {
        guard width > 0 else { return "" }
        let clean = clean(text)
        var total = columns(clean)
        var shown = clean
        if total > width {
            shown = ""
            total = 1
            for character in clean {
                let size = columns(character)
                if total + size > width { break }
                shown.append(character)
                total += size
            }
            shown += "…"
        }
        let space = String(repeating: " ", count: width - total)
        return right ? space + shown : shown + space
    }

    static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return " "
            default: return scalar
            }
        }))
    }

    static func columns(_ text: String) -> Int { text.reduce(0) { $0 + columns($1) } }

    private static func columns(_ character: Character) -> Int {
        guard let first = character.unicodeScalars.first else { return 0 }
        if first.properties.isEmojiPresentation || character.unicodeScalars.contains("\u{FE0F}") { return 2 }
        switch first.value {
        case 0x1100 ... 0x115F, 0x2E80 ... 0xA4CF, 0xAC00 ... 0xD7A3, 0xF900 ... 0xFAFF,
             0xFE30 ... 0xFE6F, 0xFF00 ... 0xFF60, 0xFFE0 ... 0xFFE6, 0x20000 ... 0x3FFFD: return 2
        default: return first.properties.generalCategory == .nonspacingMark ? 0 : 1
        }
    }

    static func elapsed(_ seconds: Int) -> String {
        if seconds < 60 { return "\(max(seconds, 0))s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        return "\(seconds / 3600)h\(String(format: "%02d", seconds / 60 % 60))"
    }
}

/// The console without its terminal: what it knows, what a key does, and how it
/// looks. Nothing in here waits or talks to a pool.
struct ConsoleScreen {
    enum Action: Equatable {
        case start(slot: String)
        case shutdown(slot: String)
        case release(Session)
        case reset(Session)
        case startPool(String)
        /// Allows a category of services, or switches it off.
        case toggle(Session, category: String)
    }

    enum Command: Equatable {
        case quit, suspend
        /// Another pool is shown.
        case changedPool
        case run(Action)
    }

    struct Row: Equatable {
        var slot: String
        var device: String
        /// Nil for a slot without a simulator.
        var session: Session?
        var id: String { session?.id ?? "slot " + slot }
    }

    /// Nil until it is known.
    private(set) var pools: [KnownPool]?
    private(set) var shown: String?
    private(set) var fleet: Fleet?
    private(set) var activity: [ActivityEvent] = []
    private(set) var question: (text: String, action: Action)?
    /// What runs now, with the label to show. The keys name the pool, too: work goes
    /// on while another pool is shown.
    private var work: [String: String] = [:]
    /// The last failure of a command, until the next key.
    private(set) var problem = ""
    private(set) var connectionProblem = ""
    private var selectedID: String?
    private var selectedIndex = 0
    /// What really runs on one simulator, the selected one as a rule.
    private var services: (id: String, report: ServiceReport)?
    /// The keys are for the services in the panel, not for the list.
    private(set) var isInside = false
    /// Minus one is above them all, at the top of the panel.
    private var categoryIndex = 0
    /// The panel takes the place of the list. The terminal says so.
    var isNarrow = false

    init(shown: String? = nil) { self.shown = shown }

    // MARK: - news

    /// Returns whether another pool is shown now.
    mutating func update(pools: [KnownPool], preferred: String? = nil) -> Bool {
        self.pools = pools
        if let shown, pools.contains(where: { $0.id == shown }) { return false }
        let usual = pools.first { $0.id == preferred }
        let next = usual?.on == true ? usual : pools.first(where: \.on) ?? usual ?? pools.first
        if next?.id == shown { return false }
        show(next?.id)
        return true
    }

    /// `replaces`: the events are all there are, not only the new ones.
    mutating func update(fleet: Fleet, events: [ActivityEvent], replaces: Bool) {
        self.fleet = fleet
        activity = Array(((replaces ? [] : activity) + events).suffix(400))
        connectionProblem = ""
        let rows = rows
        if let index = rows.firstIndex(where: { $0.id == selectedID }) { selectedIndex = index }
        select(selectedIndex)
        if selected?.session == nil { isInside = false }
    }

    mutating func update(services report: ServiceReport?, of id: String) { services = report.map { (id, $0) } }

    mutating func lost(_ reason: String) {
        connectionProblem = reason
        fleet = nil
        services = nil
        isInside = false
        question = nil
    }

    mutating func began(_ action: Action, pool: String) { work[key(action, pool)] = label(action) }

    mutating func ended(_ action: Action, pool: String, error: String?) {
        work[key(action, pool)] = nil
        if let error { problem = error }
    }

    mutating func failed(_ reason: String) { problem = reason }

    private mutating func show(_ pool: String?) {
        shown = pool
        fleet = nil
        services = nil
        isInside = false
        activity = []
        question = nil
        connectionProblem = ""
        selectedID = nil
        selectedIndex = 0
    }

    // MARK: - what there is

    var pool: KnownPool? { pools?.first { $0.id == shown } }

    var rows: [Row] {
        guard let fleet else { return [] }
        let slots = fleet.slots ?? []
        let known = Set(slots.map(\.id))
        let configured = slots.flatMap { slot -> [Row] in
            let sessions = fleet.sessions.filter { $0.slot == slot.id }
            if sessions.isEmpty { return [Row(slot: slot.id, device: slot.deviceName, session: nil)] }
            return sessions.map { Row(slot: slot.id, device: $0.deviceType, session: $0) }
        }
        return configured + fleet.sessions.filter { !known.contains($0.slot) }.map { Row(slot: $0.slot, device: $0.deviceType, session: $0) }
    }

    var selected: Row? {
        let rows = rows
        return rows.indices.contains(selectedIndex) ? rows[selectedIndex] : nil
    }

    private mutating func select(_ index: Int) {
        let rows = rows
        selectedIndex = max(0, min(index, rows.count - 1))
        selectedID = rows.isEmpty ? nil : rows[selectedIndex].id
    }

    private func key(_ action: Action, _ pool: String) -> String {
        switch action {
        case .start(let slot), .shutdown(let slot): return pool + "/" + slot
        case .release(let session), .reset(let session), .toggle(let session, _): return pool + "/" + session.slot
        case .startPool(let id): return id + "/"
        }
    }

    private func label(_ action: Action) -> String {
        switch action {
        case .start, .startPool: return "STARTING"
        case .shutdown: return "STOPPING"
        case .release: return "RELEASING"
        case .reset: return "RESETTING"
        case .toggle: return "CHANGING"
        }
    }

    private func work(on slot: String) -> String? { shown.flatMap { work[$0 + "/" + slot] } }

    // MARK: - keys

    mutating func press(_ key: ConsoleKey) -> Command? {
        if key == .character("\u{03}") { return .quit }
        if key == .character("\u{1A}") { return .suspend }
        problem = ""
        if let asked = question {
            question = nil
            return key == .character("y") || key == .character("Y") ? .run(asked.action) : nil
        }
        switch key {
        case .character("q"): return .quit
        case .up, .character("k"): move(-1)
        case .down, .character("j"): move(1)
        case .right, .enter, .character("l"):
            if isInside { break }
            guard let row = selected else { break }
            if row.session == nil { problem = "There is no simulator yet. s starts one."; break }
            isInside = true
            // One that just opened is read from its top.
            categoryIndex = isNarrow ? -1 : 0
        case .left, .escape, .character("h"): isInside = false
        case .character(" "): return askToggle()
        case .tab: return turn(1)
        case .backTab: return turn(-1)
        case .character("s"):
            if let pool, !pool.on {
                return work(on: "") == nil ? .run(.startPool(pool.id)) : nil
            }
            guard let row = usable(configured: true) else { return nil }
            return .run(.start(slot: row.slot))
        case .character("x"): return askShutdown()
        case .character("r"):
            guard let session = usable()?.session else { return nil }
            if session.owner.isEmpty { problem = "Nobody is using \(session.id)."; return nil }
            question = ("Release \(session.id)? \(session.owner) loses it. Its apps stay installed.", .release(session))
        case .character("e"):
            guard let session = usable()?.session else { return nil }
            if session.state == "creating" { problem = "\(session.id) is still booting."; return nil }
            let holder = session.owner.isEmpty ? "" : " \(session.owner) is using it and keeps it."
            question = ("Reset \(session.id)? Its apps, data and settings are deleted.\(holder)", .reset(session))
        default: break
        }
        return nil
    }

    private mutating func move(_ step: Int) {
        if isInside {
            categoryIndex = max(-1, min(categoryIndex + step, DaemonCatalog.categories.count - 1))
        } else {
            select(selectedIndex + step)
        }
    }

    /// A running simulator restarts for this, so it asks.
    private mutating func askToggle() -> Command? {
        guard isInside, categoryIndex >= 0, let session = usable()?.session else { return nil }
        if session.state == "creating" { problem = "\(session.id) is still booting."; return nil }
        let category = DaemonCatalog.categories[categoryIndex]
        let action = Action.toggle(session, category: category.id)
        if !session.booted, session.owner.isEmpty { return .run(action) }
        let what = Self.allows(session, category.id) ? "Switch off" : "Allow"
        let holder = session.owner.isEmpty ? "" : " \(session.owner) is using it."
        question = ("\(what) \(category.name)?\(session.booted ? " \(session.id) restarts." : "")\(holder)", action)
        return nil
    }

    /// Version 0.2 lists the widgets of an automatic profile on their own.
    private static func allows(_ session: Session, _ category: String) -> Bool {
        session.enabledCategories.contains(category) || session.onDemandCategories.contains(category)
    }

    private mutating func turn(_ step: Int) -> Command? {
        guard let pools, pools.count > 1 else { return nil }
        let index = pools.firstIndex { $0.id == shown } ?? 0
        show(pools[(index + step + pools.count) % pools.count].id)
        return .changedPool
    }

    /// The selected row, unless something is being done to its slot.
    private mutating func usable(configured: Bool = false) -> Row? {
        guard let row = selected else { return nil }
        if work(on: row.slot) != nil { problem = "\(row.slot) is busy."; return nil }
        if configured, let slots = fleet?.slots, !slots.contains(where: { $0.id == row.slot }) {
            problem = "The slot \(row.slot) is not configured any more."
            return nil
        }
        return row
    }

    /// Asks first when somebody holds a simulator of the slot, and when more than
    /// the selected one would go off: a pool shuts down whole slots.
    private mutating func askShutdown() -> Command? {
        guard let row = usable(configured: true) else { return nil }
        let sessions = fleet?.sessions.filter { $0.slot == row.slot } ?? []
        // A failed simulator may still be running.
        let running = sessions.filter { $0.state != "stopped" }.count
        guard running > 0 else { problem = "\(row.slot) is off already."; return nil }
        let owners = sessions.map(\.owner).filter { !$0.isEmpty }
        let action = Action.shutdown(slot: row.slot)
        if owners.isEmpty, running == 1 { return .run(action) }
        let what = running > 1 ? "all \(running) simulators of \(row.slot)" : row.slot
        let effect = owners.isEmpty ? "" : " Ends the lease of \(owners.joined(separator: ", "))."
        question = ("Shut down \(what)?\(effect)", action)
        return nil
    }

    // MARK: - looks

    enum Style { case plain, dim, bold, good, watch, bad, selected }
    typealias Line = [(text: String, style: Style)]

    static let smallest = (width: 44, height: 9)
    /// From here on the panel fits beside the list. Otherwise it takes its place.
    static let wide = 100

    /// The simulator whose services are on the screen and can be asked for.
    func detailed(width: Int) -> String? {
        guard width >= Self.wide || isInside, let session = selected?.session, session.booted else { return nil }
        return session.id
    }

    func lines(width: Int, height: Int) -> [Line] {
        guard width >= Self.smallest.width, height >= Self.smallest.height else {
            return [[(ConsoleText.fit("Make this window larger. q quits.", width), .plain)]]
        }
        let body = height - 4
        var lines = [header(width), rule("", width)]
        if fleet == nil {
            lines += notice(width).prefix(body)
        } else if width >= Self.wide {
            let right = min(60, width * 2 / 5), left = width - right - 1
            let list = table(left, body), panel = details(right, body)
            for index in 0 ..< body {
                let line = index < list.count ? list[index] : [(String(repeating: " ", count: left), .plain)]
                lines.append(line + [("│", .dim)] + (index < panel.count ? panel[index] : []))
            }
        } else {
            lines += (isInside ? details(width, body) : table(width, body)).prefix(body)
        }
        while lines.count < height - 2 { lines.append([]) }
        lines.append(message(width))
        lines.append([(ConsoleText.fit(" " + keys(width), width), .dim)])
        return lines
    }

    private func keys(_ width: Int) -> String {
        if question != nil { return "y yes   any other key no" }
        let tab = (pools?.count ?? 0) > 1 ? "tab pool   " : ""
        if let pool, !pool.on { return "s start pool   \(tab)q quit" }
        if isInside, categoryIndex < 0 { return "↓ services   ← back   q quit" }
        if isInside { return "↑↓ select   space allow or switch off   ← back   q quit" }
        let all = "↑↓ select   → details   s start   x shut down   r release   e reset   \(tab)q quit"
        if ConsoleText.columns(all) < width { return all }
        return "q quit  → details  s start  x off  r release  e reset" + (tab.isEmpty ? "" : "  tab pool")
    }

    private func message(_ width: Int) -> Line {
        if let question { return [(ConsoleText.fit(" " + question.text, width), .bold)] }
        if !problem.isEmpty { return [(ConsoleText.fit(" " + problem, width), .bad)] }
        if isInside, categoryIndex >= 0 { return [(ConsoleText.fit(" When off: " + DaemonCatalog.categories[categoryIndex].downside, width), .plain)] }
        return []
    }

    private func rule(_ title: String, _ width: Int) -> Line {
        let title = title.isEmpty ? "" : "── \(title) "
        return [(title + String(repeating: "─", count: max(0, width - ConsoleText.columns(title))), .dim)]
    }

    private func header(_ width: Int) -> Line {
        var line: Line = [(" alpinesimpool  ", .bold)]
        var left = width - 16
        var totals = ""
        if let fleet {
            let ram = fleet.fleetRamBytes > 0 ? "  " + (fleet.ramMeasured ? "" : "~") + ByteSize.format(fleet.fleetRamBytes) : ""
            totals = "\(fleet.active)/\(fleet.capacity) booted  \(fleet.busy) in use\(ram) "
        }
        if totals.count + 12 > left { totals = "" }
        left -= totals.count
        let pools = pools ?? []
        let names = pools.map { ($0.on ? "● " : "○ ") + ConsoleText.clean($0.id) + "  " }
        if names.reduce(0, { $0 + ConsoleText.columns($1) }) <= left {
            for (pool, name) in zip(pools, names) {
                line.append((name, pool.id == shown ? .bold : .dim))
                left -= ConsoleText.columns(name)
            }
        } else if let index = pools.firstIndex(where: { $0.id == shown }) {
            line.append((ConsoleText.fit("\(names[index])(\(index + 1) of \(pools.count))", left), .bold))
            left = 0
        }
        line.append((String(repeating: " ", count: left) + totals, .plain))
        return line
    }

    /// Instead of the table, while there is nothing to put into it.
    private func notice(_ width: Int) -> [Line] {
        var texts: [String]
        if let pools, pools.isEmpty {
            texts = ["There is no pool on this Mac yet.", "To make one, quit and run: alpinesimpool start"]
        } else if let pool, !pool.on {
            texts = work(on: "") == nil ? ["The pool \(pool.id) is off.", "Press s to start it."] : ["Starting the pool \(pool.id)…"]
        } else if !connectionProblem.isEmpty {
            texts = ["The pool does not answer. Trying again…", connectionProblem]
        } else {
            texts = ["Connecting…"]
        }
        texts.insert("", at: 0)
        return texts.map { [(ConsoleText.fit("  " + $0, width), .plain)] }
    }

    private func table(_ width: Int, _ height: Int) -> [Line] {
        let rows = rows
        // The simulators come first, but some activity stays in sight.
        let count = min(rows.count, max(1, height - 2 - min(4, height / 3)))
        let first = max(0, min(selectedIndex - count / 2, rows.count - count))
        let isWide = width >= 72
        let fixed = 2 + 10 + 9 + (isWide ? 7 : 0)
        let rest = width - fixed
        let name = isWide ? rest * 2 / 5 : rest / 2
        let device = isWide ? (rest - name) / 2 : 0
        let owner = rest - name - device

        func cells(_ values: (name: String, device: String, state: String, owner: String, held: String, ram: String)) -> [String] {
            [
                ConsoleText.fit(values.name, name - 1) + " " + (isWide ? ConsoleText.fit(values.device, device - 1) + " " : ""),
                ConsoleText.fit(values.state, 10),
                ConsoleText.fit(values.owner, owner - 1) + " " + (isWide ? ConsoleText.fit(values.held, 6, right: true) + " " : "")
                    + ConsoleText.fit(values.ram, 8, right: true) + " ",
            ]
        }
        let title = rows.count > count ? "SIMULATOR \(first + 1)–\(first + count) of \(rows.count)" : "SIMULATOR"
        var lines: [Line] = [[("  " + cells((title, "DEVICE", "STATE", "OWNER", "HELD", "RAM")).joined(), .dim)]]
        for (index, row) in rows.enumerated().dropFirst(first).prefix(count) {
            let session = row.session
            var state = Self.state(session)
            if let work = work(on: row.slot) { state = (work, .watch) }
            let ram = session.map(Self.memory) ?? "–"
            let owner = session?.owner ?? ""
            let parts = cells((
                session?.id ?? row.slot, row.device, state.word, owner.isEmpty ? "–" : owner,
                owner.isEmpty ? "" : session?.heldSeconds.map(ConsoleText.elapsed) ?? "", ram
            ))
            if index == selectedIndex {
                lines.append([("▸ " + parts.joined(), isInside ? .bold : .selected)])
            } else {
                lines.append([("  " + parts[0], .plain), (parts[1], state.style), (parts[2], .plain)])
            }
        }
        lines.append(rule("Activity", width))
        for event in activity.reversed().prefix(max(0, height - lines.count)) { lines.append(entry(event, width)) }
        return lines
    }

    private static func memory(_ session: Session) -> String {
        session.footprintBytes > 0 ? (session.footprintMeasured ? "" : "~") + ByteSize.format(session.footprintBytes) : "–"
    }

    // MARK: - the panel

    /// Everything about the selected simulator, as on the right of the app.
    private func details(_ width: Int, _ height: Int) -> [Line] {
        guard let row = selected else { return [] }
        func text(_ value: String, _ style: Style = .plain) -> Line { [(ConsoleText.fit(" " + value, width), style)] }
        func title(_ value: String) -> [Line] { [text(""), [(" ", .dim)] + rule(value, width - 1)] }
        func field(_ label: String, _ value: String) -> Line {
            [(ConsoleText.fit(" " + label, 12), .dim), (ConsoleText.fit(value, width - 12), .plain)]
        }
        guard let session = row.session else {
            return [text(row.device, .bold), text(""), text("No simulator yet. s starts one.")]
        }

        var state = Self.state(session)
        if let work = work(on: row.slot) { state = (work, .watch) }
        var lines: [Line] = [
            [(ConsoleText.fit(" " + session.deviceType, width - 11), .bold), (ConsoleText.fit(state.word, 10, right: true) + " ", state.style)],
            field("Name", session.id),
            field("Runtime", session.runtimeVersion),
        ]
        if session.booted { lines.append(field("Memory", "\(Self.memory(session)) in \(session.processCount) processes")) }
        // Short, so that it fits as a whole and can be copied.
        lines.append([(" UDID ", .dim), (ConsoleText.fit(session.udid, width - 6), .plain)])

        lines += title("Lease")
        if session.owner.isEmpty {
            lines.append(text(session.booted ? "Free for the next agent" : "Not running"))
        } else {
            lines.append(field("In use by", session.owner))
            if let held = session.heldSeconds { lines.append(field("For", ConsoleText.elapsed(held))) }
            if let idle = session.idleSeconds {
                lines.append(field("Last used", idle < 5 ? "now" : ConsoleText.elapsed(idle) + " ago"))
                if let limit = fleet?.leaseMinutes { lines.append(field("Freed in", ConsoleText.elapsed(limit * 60 - idle) + " unless used")) }
            }
        }

        let report = session.booted && services?.id == session.id ? services?.report : nil
        lines += title("Services") + map(session, report, width)

        if !session.processes.isEmpty {
            lines += title("Top processes")
            // At least a few, and more where the services below still fit.
            let room = height - lines.count - 2 - DaemonCatalog.categories.count
            for process in session.processes.prefix(max(5, room)) {
                lines.append([
                    (ConsoleText.fit(" " + process.name, width - 18), .plain),
                    (ConsoleText.fit(String(process.pid), 7, right: true), .dim),
                    (ConsoleText.fit(ByteSize.format(process.footprintBytes), 10, right: true) + " ", .plain),
                ])
            }
        }

        lines += title("Allowed services")
        let top = lines.count
        for (index, category) in DaemonCatalog.categories.enumerated() {
            let isAllowed = Self.allows(session, category.id)
            // A service can run although it is switched off; then that is shown.
            let running = report.map { report in category.labels.filter(report.running.contains).count } ?? 0
            let count = running > 0 ? "\(running) running" : nil
            let word = isAllowed ? count ?? "allowed" : count.map { "off, " + $0 } ?? "off"
            let isCursor = isInside && index == categoryIndex
            let name = (isCursor ? "▸" : " ") + (isAllowed ? "[x] " : "[ ] ") + category.name
            let value = " " + word + " "
            let left = ConsoleText.fit(name, width - value.count)
            lines.append(isCursor ? [(left + value, .selected)] : [(left, isAllowed ? .plain : .dim), (value, .dim)])
        }
        if lines.count <= height { return lines }

        // The last line says that there is more, unless it is the end.
        let first = isInside && categoryIndex >= 0 ? max(0, min(top + categoryIndex + 2 - height, lines.count - height)) : 0
        var shown = Array(lines[first ..< first + height])
        if first + height < lines.count { shown[height - 1] = text(isInside ? "↓ more" : "→ more", .dim) }
        return shown
    }

    /// One mark for each service the pool manages.
    private func map(_ session: Session, _ report: ServiceReport?, _ width: Int) -> [Line] {
        var marks: [(text: String, style: Style)]
        var counts: Line
        if let report {
            let running = Set(report.running), waiting = Set(report.waiting), off = Set(report.off)
            marks = DaemonCatalog.slimmableLabels.sorted().map {
                running.contains($0) ? ("■", .good) : waiting.contains($0) ? ("□", .plain) : off.contains($0) ? ("·", .dim) : (" ", .dim)
            }
            counts = [("■", .good), (" \(report.running.count) running  □ \(report.waiting.count) waiting  · \(report.off.count) off", .plain)]
        } else {
            // Only what the profile asks for: it is off, or the answer is on its way.
            marks = session.daemons.cells.map { $0 == "1" ? ("□", .plain) : ("·", .dim) }
            counts = [("□ \(session.daemons.total - session.daemons.stripped) allowed  · \(session.daemons.stripped) off", .plain)]
        }
        var lines: [Line] = []
        while !marks.isEmpty {
            var line: Line = [(" ", .plain)]
            for mark in marks.prefix(width - 2) {
                if line[line.count - 1].style == mark.style { line[line.count - 1].text += mark.text } else { line.append(mark) }
            }
            lines.append(line)
            marks.removeFirst(min(marks.count, width - 2))
        }
        counts.insert((" ", .plain), at: 0)
        return lines + [counts]
    }

    /// The same words as in the app.
    private static func state(_ session: Session?) -> (word: String, style: Style) {
        switch session?.state {
        case nil: return ("–", .dim)
        case "ready": return ("IDLE", .good)
        case "busy": return ("IN USE", .bold)
        case "creating": return ("BOOT", .watch)
        case "stopped": return ("OFF", .dim)
        case "failed": return ("FAIL", .bad)
        case let other?: return (other.uppercased(), .plain)
        }
    }

    private func entry(_ event: ActivityEvent, _ width: Int) -> Line {
        let method = width >= 72 ? 18 : 14
        let rest = width - (10 + 5 + 4 + method + 1 + 9)
        // Without anything to say, the pool repeats the method.
        let said = event.summary == event.method ? "" : event.summary
        let detail = [event.session, event.ok ? said : event.error].filter { !$0.isEmpty }.joined(separator: "  ")
        return [
            (" " + Self.clock.string(from: event.time) + " ", .dim),
            (ConsoleText.fit(event.source, 5), .plain),
            (event.ok ? "OK  " : "ERR ", event.ok ? .good : .bad),
            (ConsoleText.fit(event.method, method) + " ", .plain),
            (ConsoleText.fit(detail, rest), event.ok ? .dim : .plain),
            (ConsoleText.fit(ByteSize.duration(event.durationMs), 8, right: true) + " ", .dim),
        ]
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Everything a terminal needs to show this. The colors are its own, so they
    /// fit a light and a dark one.
    func drawing(width: Int, height: Int, colors: Bool) -> String {
        let lines = lines(width: width, height: height).map { line in
            line.map { part in
                let code: String
                switch part.style {
                case .plain: return part.text
                case .dim: code = "2"
                case .bold: code = "1"
                case .selected: code = "7"
                case .good: code = colors ? "32" : "0"
                case .watch: code = colors ? "33" : "0"
                case .bad: code = colors ? "31" : "1"
                }
                return "\u{1B}[\(code)m\(part.text)\u{1B}[0m"
            }.joined() + "\u{1B}[K"
        }
        return "\u{1B}[H" + lines.joined(separator: "\r\n") + "\u{1B}[J"
    }
}
