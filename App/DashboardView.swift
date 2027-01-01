#if os(macOS)
import AlpineSimPoolCore
import AppKit
import SwiftUI

/// Something that takes work away from somebody, waiting for the user's yes.
private struct Confirmation {
    var title: String
    var message: String
    var button: String
    var action: () -> Void
}

struct DashboardView: View {
    @Environment(DashboardModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @State private var confirmation: Confirmation?
    @State private var draft: SlotDraft?
    @State private var showsSetup = false
    @State private var isNamingPool = false
    @State private var newPoolName = ""
    /// Whether Setup opens at the coding agents.
    @State private var opensAtAgents = false

    var body: some View {
        VStack(spacing: 0) {
            titleStrip
            Rule()
            switch model.phase {
            case .setup: SetupView(isFirstRun: true)
            case .off: switchedOff
            case .unreachable: unreachable
            case .connecting: message { Text("Looking for the pool…").foregroundStyle(Alpine.tertiary) }
            case .on: dashboard
            }
        }
        .ignoresSafeArea(edges: .top)
        .background(Alpine.background)
        .foregroundStyle(Alpine.ink)
        .font(Alpine.mono())
        .frame(minWidth: 1120, minHeight: 720)
        .sheet(item: $draft) { SlotEditorView(draft: $0) }
        .sheet(isPresented: $showsSetup) { SetupView(startsAtAgents: opensAtAgents) }
        .alert("New Pool", isPresented: $isNamingPool) {
            TextField("Name", text: $newPoolName)
            Button("Create and Start") { model.createPool(named: newPoolName) }
                .disabled(newPoolName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Creates a new pool with one iPhone alongside any running pools. Use letters, digits, hyphens, or underscores.")
        }
        .confirmationDialog(
            confirmation?.title ?? "",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            presenting: confirmation
        ) { request in
            Button(request.button, role: .destructive, action: request.action)
        } message: { request in
            Text(request.message)
        }
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            header
            Rule()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if model.launch == .local { poolList }
                    sidebar
                }
                .frame(width: 320)
                Rule(vertical: true)
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                Rule(vertical: true)
                inspector.frame(width: 340)
            }
            Rule()
            activity.frame(height: 200)
        }
    }

    /// The pools stay where they are, so that another one is a click away.
    private var switchedOff: some View {
        VStack(spacing: 0) {
            header
            Rule()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    poolList
                    Spacer(minLength: 0)
                }
                .frame(width: 320)
                Rule(vertical: true)
                poolOff
            }
        }
    }

    /// Asks first when somebody holds one of the simulators.
    private func requestShutdown(_ slot: Slot?) {
        let sessions = slot.map { model.sessions(of: $0) } ?? model.fleet?.sessions ?? []
        let owners = sessions.map(\.owner).filter { !$0.isEmpty }
        let action = { if let slot { model.shutdown(slot) } else { model.shutdownAll() } }
        if owners.isEmpty { return action() }
        confirmation = Confirmation(
            title: "Shut down \(slot?.deviceName ?? "all simulators")?",
            message: "In use by \(owners.joined(separator: ", ")). Shutting down ends the lease.",
            button: "Shut Down", action: action
        )
    }

    private func requestStop() {
        confirmation = Confirmation(title: "Stop the pool \(model.shownPool ?? "")?", message: model.stopMessage, button: "Stop Pool") { model.stopPool() }
    }

    private func requestDelete() {
        let count = model.stoppedSessions.count
        confirmation = Confirmation(
            title: "Delete \(count) stopped simulator\(count == 1 ? "" : "s")?",
            message: "Frees disk space by deleting stopped simulators and their app data. Starting a slot again clones a fresh device.",
            button: "Delete"
        ) { model.deleteStopped() }
    }

    private func requestRelease(_ session: Session) {
        confirmation = Confirmation(
            title: "Release \(session.deviceType)?",
            message: "Ends \(session.owner)'s lease so another agent can check out this simulator. Installed apps remain on the device.",
            button: "Release"
        ) { model.release(session) }
    }

    private func requestReset(_ session: Session) {
        let holder = session.owner.isEmpty ? "" : " \(session.owner) retains the active lease."
        confirmation = Confirmation(
            title: "Reset \(session.deviceType)?",
            message: "Erases all apps, data, and settings on this simulator." + holder,
            button: "Reset"
        ) { model.reset(session) }
    }

    // MARK: - Header

    /// Shares the line of the window buttons, which need the leading space.
    private var titleStrip: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                CompanyLogo(size: 20)
                Text("AlpineSimPool").alpineLabel()
                version
            }
            // With pools to choose from, the sidebar names them.
            if model.launch != .local, let fleet = model.fleet {
                Text("pool \(fleet.fleetId)").foregroundStyle(Alpine.tertiary)
            }
            Spacer()
            if !work.isEmpty {
                Text(work + "…")
            } else if let address = model.address, model.phase == .on {
                Text(address.absoluteString).foregroundStyle(Alpine.tertiary)
            }
            StatusCode(word: link.word, tone: link.tone)
            Button("Help") { openWindow(id: HelpView.window) }.buttonStyle(AlpineButtonStyle(compact: true))
                .help("Usage guide and agent reference")
        }
        .font(Alpine.mono(11))
        .lineLimit(1)
        .padding(.leading, 92)
        .padding(.trailing, 14)
        .frame(height: 32)
    }

    /// The version of the app, and that of the pool when it is another one.
    private var version: some View {
        HStack(spacing: 7) {
            Text(AlpineSimPool.version).foregroundStyle(Alpine.tertiary).accessibilityLabel("Version \(AlpineSimPool.version)")
            if model.phase == .on, let running = model.fleet?.version, running != AlpineSimPool.version {
                Text("pool runs \(running)").foregroundStyle(Alpine.watch)
                    .help(model.isOutdated ? "Restart the pool in Setup to use the version of the app" : "The pool was started by another version")
            }
        }
        .fixedSize()
    }

    private var work: String { model.working.isEmpty ? model.setup.working : model.working }

    private var link: (word: String, tone: Color) {
        switch model.phase {
        case .connecting: return ("CONNECTING", Alpine.watch)
        case .setup, .off: return ("OFF", Alpine.tertiary)
        case .unreachable: return ("OFFLINE", Alpine.limit)
        case .on:
            guard let fleet = model.fleet else { return ("CONNECTING", Alpine.watch) }
            if !model.connectionError.isEmpty { return ("OFFLINE", Alpine.limit) }
            return fleet.mock ? ("DEMO", Alpine.watch) : ("ONLINE", Alpine.good)
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            metric("Simulators", value: model.fleet.map { "\($0.active)" } ?? "–", unit: model.fleet.map { "of \($0.capacity)" } ?? "") {
                fleetCells
            }
            .frame(width: 320 - 14, alignment: .leading)
            Rule(vertical: true).padding(.trailing, 14)
            metric("Fleet memory", value: model.fleet.map { ByteSize.format($0.fleetRamBytes) } ?? "–", unit: model.fleet.map { "of \(ByteSize.format($0.stockRamBytes)) stock" } ?? "") {
                ramBar.frame(width: 220, height: 6)
            }
            .padding(.trailing, 20)
            Rule(vertical: true).padding(.trailing, 14)
            metric(model.fleet?.ramMeasured == true ? "Saved vs stock" : "Saved vs stock (estimate)", value: model.fleet.map { String(format: "%.0f%%", $0.savedPercent) } ?? "–", unit: "") {
                Text(model.fleet.map { ByteSize.format($0.savedRamBytes) } ?? "").font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if model.canStop {
                    Button("Stop Pool") { requestStop() }.buttonStyle(AlpineButtonStyle())
                        .help("Shut down simulators in this pool and stop it")
                }
                Button("Setup") { openSetup() }.buttonStyle(AlpineButtonStyle())
                    .help("System checks, pool limits, MCP setup, and CLI install")
                if needsAgent {
                    Button("Connect Agent") { openSetup(atAgents: true) }.buttonStyle(AlpineButtonStyle(isPrimary: true))
                        .help("Register this pool with Claude Code or Cursor")
                }
            }
            .disabled(!work.isEmpty)
        }
        .padding(.horizontal, 14)
        .frame(height: 84)
    }

    /// Until an agent uses the pool, connecting one is the next step.
    private var needsAgent: Bool {
        model.isOurs && !model.setup.agents.isEmpty && !model.setup.hasConnectedAgent
    }

    private func openSetup(atAgents: Bool = false) {
        opensAtAgents = atAgents
        showsSetup = true
    }

    private func metric(_ label: String, value: String, unit: String, @ViewBuilder detail: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).alpineLabel()
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(Alpine.font(.medium, 24)).tracking(-0.5).monospacedDigit()
                Text(unit).font(Alpine.font(.medium, 12)).foregroundStyle(Alpine.tertiary).monospacedDigit()
            }
            .lineLimit(1)
            detail().frame(height: 12)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    /// One square per simulator that runs or could still run.
    private var fleetCells: some View {
        let running = (model.fleet?.sessions ?? []).filter { $0.state != "stopped" }
        let free = max((model.fleet?.capacity ?? 0) - running.count, 0)
        return HStack(spacing: 3) {
            ForEach(running.prefix(16)) { session in
                let status = Self.status(of: session)
                StatusCell(tone: status.tone, filled: session.state != "creating").help("\(session.id): \(status.word)")
            }
            ForEach(0 ..< min(free, max(16 - running.count, 0)), id: \.self) { _ in
                StatusCell(tone: Alpine.border, filled: false)
            }
            if let fleet = model.fleet {
                Text("\(fleet.ready) idle  \(fleet.busy) in use")
                    .font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary).padding(.leading, 5)
            }
        }
    }

    private var ramBar: some View {
        let stock = Double(model.fleet?.stockRamBytes ?? 0)
        let ratio = stock <= 0 ? 0 : min(Double(model.fleet?.fleetRamBytes ?? 0) / stock, 1)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Alpine.track)
                Rectangle().fill(Alpine.ink).frame(width: geo.size.width * ratio)
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.6), value: ratio)
        .accessibilityHidden(true)
    }

    private func panelHeader(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).alpineLabel().accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            Rule()
        }
    }

    // MARK: - Pools

    /// Every pool of this Mac. The rest of the window is about the selected one.
    private var poolList: some View {
        VStack(spacing: 0) {
            panelHeader("Pools") {
                Button(model.setup.own == nil ? "Add My Own" : "New") { addPool() }
                    .buttonStyle(AlpineButtonStyle(compact: true)).disabled(!work.isEmpty)
                    .help("Create an additional pool")
            }
            ScrollView {
                VStack(spacing: 0) { ForEach(model.setup.known) { poolRow($0) } }
            }
            .frame(height: CGFloat(min(model.setup.known.count, 6)) * 28)
            .padding(.vertical, 6)
            Rule()
        }
    }

    private func poolRow(_ pool: KnownPool) -> some View {
        let selected = pool.id == model.shownPool
        return Button { model.choose(fleet: pool.id) } label: {
            HStack(spacing: 8) {
                Text(selected ? "▸" : " ").accessibilityHidden(true)
                StatusCode(word: pool.on ? "ON" : "OFF", tone: pool.on ? Alpine.good : Alpine.tertiary, filled: pool.on)
                    .frame(width: 60, alignment: .leading)
                Text(pool.id).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let limit = model.setup.configs[pool.id]?.fleet.maxSessions {
                    Text("up to \(limit)").foregroundStyle(Alpine.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(selected ? Alpine.track : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show the pool \(pool.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func addPool() {
        if model.setup.own == nil { return model.addPool() }
        newPoolName = ""
        isNamingPool = true
    }

    // MARK: - Configurations

    private var sidebar: some View {
        VStack(spacing: 0) {
            panelHeader("Configurations") {
                // An older daemon does not list its slots, and cannot add one.
                if model.fleet?.slots != nil {
                    Button("Add") { draft = .new() }.buttonStyle(AlpineButtonStyle(compact: true))
                }
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.fleet?.slots ?? []) { slot in
                        slotSection(slot)
                        Rule(color: Alpine.separator)
                    }
                    ForEach(model.otherSessions) { sessionRow($0) }
                }
            }
            Rule()
            HStack(spacing: 6) {
                Button("Start All") { model.startAll() }
                    .help("Start every configuration that should be kept warm")
                Button("Shut Down All") { requestShutdown(nil) }
                    .disabled(!(model.fleet?.sessions ?? []).contains { $0.state != "stopped" })
                Spacer(minLength: 0)
                Button("Delete Stopped", role: .destructive) { requestDelete() }
                    .disabled(model.stoppedSessions.isEmpty)
                    .help("Delete the simulators that are off")
            }
            .buttonStyle(AlpineButtonStyle(compact: true))
            .disabled(!work.isEmpty || model.fleet == nil)
            .padding(.horizontal, 14)
            .frame(height: 36)
        }
    }

    private func slotSection(_ slot: Slot) -> some View {
        let sessions = model.sessions(of: slot)
        let work = model.slotWork[slot.id]
        let onItsWay = sessions.filter { $0.booted || $0.state == "creating" }.count
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(slot.deviceName).font(Alpine.font(.medium, 15)).lineLimit(1).help(slot.runtimeName)
                Text("\(slot.id)  slim \(slot.profile.mode)  warm \(slot.count)")
                    .font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary).lineLimit(1)
            }
            HStack(spacing: 6) {
                if let work {
                    Text(work + "…").frame(height: 22)
                } else {
                    if onItsWay < max(slot.count, 1) {
                        Button("Start") { model.start(slot) }.buttonStyle(AlpineButtonStyle(compact: true))
                    }
                    // A failed simulator may still be running.
                    if sessions.contains(where: { $0.booted || $0.state == "failed" }) {
                        Button("Shut Down") { requestShutdown(slot) }.buttonStyle(AlpineButtonStyle(compact: true))
                    }
                    Button("Edit") { draft = SlotDraft(slot: slot, isNew: false) }.buttonStyle(AlpineButtonStyle(compact: true))
                }
            }
            .padding(.bottom, 2)
            if !sessions.isEmpty {
                VStack(spacing: 0) { ForEach(sessions) { sessionRow($0) } }.padding(.horizontal, -14)
            }
        }
        .disabled(!model.working.isEmpty)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func sessionRow(_ session: Session) -> some View {
        let selected = session.id == model.selectedID
        let status = Self.status(of: session)
        return Button {
            model.selectedID = session.id
        } label: {
            HStack(spacing: 8) {
                Text(selected ? "▸" : " ").accessibilityHidden(true)
                StatusCode(word: status.word, tone: status.tone, filled: session.booted || session.state == "failed")
                    .frame(width: 60, alignment: .leading)
                Text(session.id).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(session.footprintBytes > 0 ? ByteSize.format(session.footprintBytes) : "–").foregroundStyle(Alpine.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 26)
            .background(selected ? Alpine.track : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(session.owner.isEmpty ? session.id : "\(session.id), in use by \(session.owner)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    static func status(of session: Session) -> (word: String, tone: Color) {
        switch session.state {
        case "ready": return ("IDLE", Alpine.good)
        case "busy": return ("IN USE", Alpine.ink)
        case "creating": return ("BOOT", Alpine.watch)
        case "stopped": return ("OFF", Alpine.tertiary)
        case "failed": return ("FAIL", Alpine.limit)
        default: return (session.state.uppercased(), Alpine.secondary)
        }
    }

    // MARK: - Screen

    private var preview: some View {
        VStack(spacing: 0) {
            panelHeader(model.showingAll ? "Screens" : "Screen") {
                if model.showingSurface { Text("LIVE IOSURFACE").font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary) }
                Button("Copy PNG") { copyPNG() }.buttonStyle(AlpineButtonStyle(compact: true))
                    .disabled(model.showingAll || model.screenshot == nil)
                AlpineSegments(title: "Screens", options: [(false, "One"), (true, "All")], selection: showingAllBinding, height: 22)
                    .frame(width: 130)
            }
            VStack(spacing: 12) {
                if model.showingAll { ScreensGrid() } else { device }
                if !model.lastError.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        StatusCode(word: "ERROR", tone: Alpine.limit)
                        Text(model.lastError).lineLimit(2).textSelection(.enabled)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(alignment: .topTrailing) { ContourLines().offset(x: 50, y: -10) }
            .clipped()
        }
    }

    private var device: some View {
        let image = model.screenshot?.image
        return DeviceFrame(session: model.selected, image: image) {
            ZStack {
                previewContent(image)
                IOSurfacePreviewView(source: model.frameSource, showingSurface: surfaceBinding)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxHeight: 620)
    }

    private var showingAllBinding: Binding<Bool> {
        Binding(get: { model.showingAll }, set: { model.showingAll = $0 })
    }

    // MARK: - No pool

    private func message(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 12) {
            CompanyLogo(size: 96).padding(.bottom, 8)
            content()
        }
        .font(Alpine.font(.regular, 15))
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .topTrailing) { ContourLines().offset(x: 50, y: -10) }
        .clipped()
    }

    private var poolOff: some View {
        message {
            Text(model.setup.known.count > 1 ? "The pool \(model.shownPool ?? "") is off" : "The pool is off").font(Alpine.font(.semibold, 28)).tracking(-0.7)
            Text(offNote).foregroundStyle(Alpine.secondary)
            HStack(spacing: 8) {
                Button(model.setup.working.isEmpty ? "Start Pool" : model.setup.working + "…") { model.startPool() }
                    .buttonStyle(AlpineButtonStyle(isPrimary: true))
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(!model.setup.working.isEmpty)
            .padding(.vertical, 8)
            if !model.setup.error.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StatusCode(word: "ERROR", tone: Alpine.limit)
                    Text(model.setup.error).font(Alpine.mono()).textSelection(.enabled)
                }
                .frame(maxWidth: 640)
            }
            Text("In a terminal: alpinesimpool start \(model.shownPool ?? "")").font(Alpine.mono()).foregroundStyle(Alpine.tertiary)
        }
    }

    private var offNote: String {
        let slots = (model.shownPool.flatMap { model.setup.configs[$0] }?.slots ?? []).filter { $0.count > 0 }
        let names = slots.map { $0.count == 1 ? $0.deviceName : "\($0.count) × \($0.deviceName)" }
        return names.isEmpty ? "Start it to use its simulators." : "Start it to keep ready: \(names.joined(separator: ", "))."
    }

    private var unreachable: some View {
        message {
            Text("Pool not reachable").font(Alpine.font(.semibold, 28)).tracking(-0.7)
            Text("No daemon responding at \(model.address?.absoluteString ?? ""). Reconnecting automatically.")
                .foregroundStyle(Alpine.secondary)
        }
    }

    @ViewBuilder
    private func previewContent(_ image: NSImage?) -> some View {
        if let image {
            Image(nsImage: image).resizable()
                .accessibilityElement()
                .accessibilityLabel("Screen of \(model.selectedID ?? "the simulator")")
        } else {
            VStack(spacing: 10) {
                if model.selected?.booted == true {
                    Text("Loading screen…").foregroundStyle(Alpine.tertiary)
                } else {
                    Text("Nothing running").font(Alpine.font(.semibold, 20)).tracking(-0.3)
                    Text("Start a configuration to see its screen.").foregroundStyle(Alpine.tertiary)
                }
            }
            .font(Alpine.font(.regular, 13))
            .multilineTextAlignment(.center)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var surfaceBinding: Binding<Bool> {
        Binding(get: { model.showingSurface }, set: { model.showingSurface = $0 })
    }

    // MARK: - Inspector

    private var inspector: some View {
        VStack(spacing: 0) {
            panelHeader("Simulator") {
                if let session = model.selected {
                    let status = Self.status(of: session)
                    StatusCode(word: status.word, tone: status.tone)
                }
            }
            ScrollView {
                if let session = model.selected {
                    VStack(alignment: .leading, spacing: 16) {
                        fields(session)
                        actions(session)
                        services(session)
                        if !session.processes.isEmpty { processes(session) }
                        categories(session)
                    }
                    .padding(14)
                } else {
                    Text("No simulator selected")
                        .font(Alpine.font(.regular, 13)).foregroundStyle(Alpine.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
        }
    }

    private func fields(_ session: Session) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(session.deviceType).font(Alpine.font(.semibold, 20)).tracking(-0.3).padding(.bottom, 2)
            field("Runtime", session.runtimeVersion)
            if session.booted {
                field("Memory", (session.footprintMeasured ? "" : "~") + ByteSize.format(session.footprintBytes))
                field("Processes", String(session.processCount))
            }
            field("UDID", session.udid)
        }
    }

    /// Who has it, and the two ways to intervene.
    private func actions(_ session: Session) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Lease")
            if session.owner.isEmpty {
                Text(session.booted ? "Free for the next agent" : "Not running").foregroundStyle(Alpine.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    field("In use by", session.owner)
                    if let held = session.heldSeconds { field("For", elapsed(held)) }
                    if let idle = session.idleSeconds {
                        field("Last used", idle < 5 ? "now" : elapsed(idle) + " ago")
                        if let limit = model.fleet?.leaseMinutes { field("Freed in", elapsed(max(limit * 60 - idle, 0)) + " unless used") }
                    }
                }
            }
            HStack(spacing: 6) {
                if !session.owner.isEmpty {
                    Button("Release") { requestRelease(session) }.help("Take it back from its agent")
                }
                if model.isCurrent, session.state != "creating" {
                    Button("Reset", role: .destructive) { requestReset(session) }.help("Delete its apps, data and settings")
                }
                if let work = model.slotWork[session.slot] { Text(work + "…").padding(.leading, 4) }
            }
            .buttonStyle(AlpineButtonStyle(compact: true))
            .disabled(!work.isEmpty || model.slotWork[session.slot] != nil)
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).alpineLabel().frame(width: 84, alignment: .leading)
            Text(value).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(value)
        }
        .accessibilityElement(children: .combine)
    }

    /// What launchd reports. An older pool only knows what was asked for.
    private func services(_ session: Session) -> some View {
        let report = session.booted ? model.services[session.id] : nil
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Services")
            if let report {
                ServiceGrid(marks: ServiceGrid.marks(report))
                HStack(spacing: 6) {
                    StatusCell(tone: Alpine.ink, size: 7)
                    Text("\(report.running.count) running").padding(.trailing, 6)
                    StatusCell(tone: Alpine.ink, filled: false, size: 7)
                    Text("\(report.waiting.count) waiting").padding(.trailing, 6)
                    StatusCell(tone: Alpine.mist, filled: false, size: 7)
                    Text("\(report.off.count) off")
                    if !report.absent.isEmpty { Text("· \(report.absent.count) not in this iOS") }
                }
                .lineLimit(1)
                .font(Alpine.mono(11))
                .foregroundStyle(Alpine.tertiary)
                .help("Waiting: allowed, and started by iOS when something needs it.")
            } else {
                ServiceGrid(marks: session.daemons.cells.map { $0 == "1" ? .waiting : .off })
                HStack(spacing: 6) {
                    StatusCell(tone: Alpine.ink, filled: false, size: 7)
                    Text("\(session.daemons.total - session.daemons.stripped) allowed").padding(.trailing, 6)
                    StatusCell(tone: Alpine.mist, filled: false, size: 7)
                    Text("\(session.daemons.stripped) off")
                }
                .font(Alpine.mono(11))
                .foregroundStyle(Alpine.tertiary)
            }
        }
    }

    private func processes(_ session: Session) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle("Top processes")
            ForEach(session.processes) { process in
                HStack(spacing: 8) {
                    Text(process.name).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(String(process.pid)).foregroundStyle(Alpine.tertiary)
                    Text(ByteSize.format(process.footprintBytes)).foregroundStyle(Alpine.secondary).frame(width: 64, alignment: .trailing)
                }
            }
        }
    }

    private func categories(_ session: Session) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionTitle("Allowed services").padding(.bottom, 4)
            ForEach(DaemonCatalog.categories, id: \.id) { category in
                categoryRow(category.id, name: category.name, session: session)
                    .help(category.downside)
                    .disabled(!model.working.isEmpty || model.slotWork[session.slot] != nil)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title).alpineLabel().accessibilityAddTraits(.isHeader)
            Rule(color: Alpine.separator)
        }
    }

    private func categoryRow(_ id: String, name: String, session: Session) -> some View {
        // Version 0.2 lists the widgets of an automatic profile on their own.
        let enabled = session.enabledCategories.contains(id) || session.onDemandCategories.contains(id)
        let running = session.booted ? model.services[session.id].map { report in
            (DaemonCatalog.category(id: id)?.labels ?? []).filter(report.running.contains).count
        } : nil
        // A service can run although it is switched off; then that is shown.
        let count = running.flatMap { $0 > 0 ? "\($0) running" : nil }
        let word = enabled ? count ?? "allowed" : count.map { "off, " + $0 } ?? "off"
        return Button {
            model.toggleCategory(id)
        } label: {
            HStack(spacing: 8) {
                Text(enabled ? "[x]" : "[ ]").foregroundStyle(enabled ? Alpine.ink : Alpine.tertiary)
                Text(name).font(Alpine.font(.regular, 13)).lineLimit(1)
                Spacer(minLength: 4)
                Text(word).font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary)
            }
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement()
        .accessibilityLabel(name)
        .accessibilityValue(word)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.toggleCategory(id) }
    }

    // MARK: - Activity

    private var activity: some View {
        VStack(spacing: 0) {
            panelHeader("Activity") {
                Text("p50 \(ByteSize.duration(model.p50Ms))").font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary).padding(.trailing, 4)
                AlpineSegments(title: "Show", options: [(false, "All"), (true, "Selected")], selection: selectedOnlyBinding, height: 22)
                    .frame(width: 170)
                Button(model.paused ? "Resume" : "Pause") { model.paused.toggle() }.buttonStyle(AlpineButtonStyle(compact: true))
                Button("Clear") { model.clearActivity() }.buttonStyle(AlpineButtonStyle(compact: true))
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.visibleActivity.reversed()) { logLine($0) }
                }
            }
        }
    }

    private var selectedOnlyBinding: Binding<Bool> {
        Binding(get: { model.selectedOnly }, set: { model.selectedOnly = $0 })
    }

    /// Every second line is tinted, like the paper of a line printer.
    private func logLine(_ event: ActivityEvent) -> some View {
        HStack(spacing: 12) {
            Text(Self.clock.string(from: event.time)).foregroundStyle(Alpine.secondary)
            Text(event.source).frame(width: 36, alignment: .leading)
            Text(event.ok ? "OK" : "ERR").fontWeight(.semibold).foregroundStyle(event.ok ? Alpine.good : Alpine.limit)
                .frame(width: 26, alignment: .leading)
            Text(event.method).frame(width: 170, alignment: .leading)
            Text(event.ok ? event.summary : event.error).foregroundStyle(event.ok ? Alpine.secondary : Alpine.ink)
                .help(event.ok ? event.summary : event.error)
            Spacer(minLength: 8)
            Text(ByteSize.duration(event.durationMs)).foregroundStyle(Alpine.secondary)
        }
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 20)
        .background(event.id.isMultiple(of: 2) ? Alpine.separator.opacity(0.7) : .clear)
        .accessibilityElement(children: .combine)
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func copyPNG() {
        guard let data = model.screenshot?.png else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
    }
}

/// One square per service the pool manages.
private struct ServiceGrid: View {
    enum Mark { case running, waiting, off, absent }
    let marks: [Mark]

    static func marks(_ report: ServiceReport) -> [Mark] {
        let running = Set(report.running), waiting = Set(report.waiting), off = Set(report.off)
        return DaemonCatalog.slimmableLabels.sorted().map {
            running.contains($0) ? .running : waiting.contains($0) ? .waiting : off.contains($0) ? .off : .absent
        }
    }

    private let columns = 24
    private let size: CGFloat = 9
    private let step: CGFloat = 12

    var body: some View {
        let rows = (marks.count + columns - 1) / columns
        Canvas { context, _ in
            for (index, mark) in marks.enumerated() {
                let rect = CGRect(x: CGFloat(index % columns) * step, y: CGFloat(index / columns) * step, width: size, height: size)
                switch mark {
                case .running: context.fill(Path(rect), with: .color(Alpine.ink))
                case .waiting: context.stroke(Path(rect.insetBy(dx: 0.75, dy: 0.75)), with: .color(Alpine.ink), lineWidth: 1.5)
                case .absent: context.fill(Path(rect.insetBy(dx: 3.5, dy: 3.5)), with: .color(Alpine.mist.opacity(0.6)))
                case .off: context.stroke(Path(rect.insetBy(dx: 0.5, dy: 0.5)), with: .color(Alpine.mist.opacity(0.6)), lineWidth: 1)
                }
            }
        }
        .frame(width: CGFloat(columns) * step - 3, height: max(CGFloat(rows) * step - 3, 0))
        .accessibilityHidden(true)
    }
}
#endif
