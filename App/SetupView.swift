#if os(macOS)
import AlpineSimPoolCore
import AppKit
import SwiftUI

/// Everything between a fresh download and an agent that uses the pool, in the
/// order it has to happen. It is the first screen, and later the Setup sheet.
struct SetupView: View {
    var isFirstRun = false
    var startsAtAgents = false
    @Environment(DashboardModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsStop = false

    private var setup: PoolSetup { model.setup }
    private var isLocal: Bool { model.launch == .local }

    var body: some View {
        VStack(spacing: 0) {
            if !isFirstRun {
                HStack {
                    Text("Setup").font(Alpine.font(.semibold, 20)).tracking(-0.3).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Done") { dismiss() }.buttonStyle(AlpineButtonStyle()).keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20).frame(height: 56)
                Rule()
            }
            ScrollViewReader { scroll in ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if isFirstRun { welcome }
                    if !setup.error.isEmpty { problem }
                    if isLocal { step(1, "This Mac") { thisMac } }
                    step(2, "Pool") { pool }
                    step(3, "Coding agents") { agents }.id("agents")
                    if isLocal { step(4, "Terminal") { terminal } }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, isFirstRun ? 32 : 20)
                .frame(maxWidth: 600, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            // The checks above make the form longer once they are done.
            .onChange(of: setup.checks, initial: true) { if startsAtAgents { scroll.scrollTo("agents", anchor: .top) } }
            }
        }
        .frame(width: isFirstRun ? nil : 600, height: isFirstRun ? nil : 680)
        .background(Alpine.background)
        .foregroundStyle(Alpine.ink)
        .tint(Alpine.ink)
        .task {
            if isLocal { await setup.check() }
            if let address = model.address { await setup.lookAtAgents(pool: address) }
        }
        .confirmationDialog("Stop the pool \(model.shownPool ?? "")?", isPresented: $confirmsStop) {
            Button("Stop Pool", role: .destructive) { model.stopPool() }
        } message: {
            Text(model.stopMessage)
        }
    }

    private var welcome: some View {
        HStack(spacing: 18) {
            CompanyLogo(size: 72)
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up your pool").font(Alpine.font(.semibold, 28)).tracking(-0.7).accessibilityAddTraits(.isHeader)
                Text("AlpineSimPool keeps slimmed iOS simulators booted in the background so coding agents and test runs can check them out immediately.")
                    .font(Alpine.font(.regular, 15)).foregroundStyle(Alpine.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if model.isAddingPool {
                Button("Cancel") { model.cancelAddingPool() }.buttonStyle(AlpineButtonStyle())
            }
        }
    }

    private var problem: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusCode(word: "ERROR", tone: Alpine.limit)
            Text(setup.error).font(Alpine.mono()).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private func step(_ number: Int, _ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if isFirstRun { Text("\(number)").font(Alpine.mono(12, .semibold)).foregroundStyle(Alpine.tertiary) }
                Text(title).font(Alpine.font(.semibold, 15)).accessibilityAddTraits(.isHeader)
            }
            .padding(.bottom, 8)
            Rule()
            content()
        }
    }

    // MARK: - 1

    @ViewBuilder
    private var thisMac: some View {
        if setup.mustMove {
            FormRow("App location", detail: "Move AlpineSimPool to your Applications folder and reopen it.") {
                StatusCode(word: "MOVE IT", tone: Alpine.limit)
            }
        }
        if setup.checks.isEmpty {
            FormNote("Checking this Mac…")
        }
        ForEach(setup.checks) { check in
            FormRow(check.title, detail: check.detail) {
                switch check.state {
                case .ok: StatusCode(word: "OK", tone: Alpine.good)
                case .missing: StatusCode(word: "MISSING", tone: Alpine.limit)
                case .unknown: StatusCode(word: "WAITING", tone: Alpine.tertiary, filled: false)
                }
            }
            if !check.fix.isEmpty {
                FormNote("Run this in Terminal:")
                CommandBox(command: check.fix).padding(.vertical, 8)
            }
        }
        if setup.checks.contains(where: { $0.state != .ok }) {
            Button(setup.isChecking ? "Checking…" : "Check Again") { Task { await setup.check() } }
                .buttonStyle(AlpineButtonStyle(compact: true)).disabled(setup.isChecking).padding(.top, 10)
        }
    }

    // MARK: - 2

    @ViewBuilder
    private var pool: some View {
        if model.phase == .on, let fleet = model.fleet {
            FormRow("Pool \(fleet.fleetId)", detail: poolDetail) {
                if !setup.working.isEmpty {
                    Text(setup.working + "…").font(Alpine.mono()).foregroundStyle(Alpine.secondary)
                } else if model.canStop {
                    if model.isOutdated { Button("Restart") { model.startPool() }.buttonStyle(AlpineButtonStyle()) }
                    Button("Stop Pool") { confirmsStop = true }.buttonStyle(AlpineButtonStyle())
                } else {
                    StatusCode(word: "ON", tone: Alpine.good)
                }
            }
            if model.isCurrent {
                FormRow("Max concurrent simulators", detail: "Each slimmed simulator uses roughly 0.7 GB of RAM.") {
                    Text("\(model.capacity)").font(Alpine.mono(13, .semibold))
                    Stepper("Max concurrent simulators", value: capacity, in: 1 ... 64).labelsHidden()
                }
                FormRow("Idle lease timeout", detail: "Reclaim a simulator automatically if its agent stops sending pool commands.") {
                    AlpineMenu(title: "Idle lease timeout", options: leaseOptions, selection: lease).frame(width: 150)
                }
            }
        } else {
            FormRow(setup.known.count > 1 ? "Pool \(model.shownPool ?? "")" : "Pool", detail: (setup.own == nil ? "Creates a default pool with one iPhone. Runs" : "Runs") + " in the background via launchd and resumes at login.") {
                Button(setup.working.isEmpty ? "Start Pool" : setup.working + "…") { model.startPool() }
                    .buttonStyle(AlpineButtonStyle(isPrimary: true))
                    .disabled(!setup.isReady || !setup.working.isEmpty)
            }
        }
        // One from a terminal has its own file, which we do not know.
        if isLocal, let file = model.configFile {
            FormRow("Configuration file", detail: file.path) {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([file]) }.buttonStyle(AlpineButtonStyle(compact: true))
            }
        }
    }

    private var poolDetail: String {
        if model.isOutdated { return "Daemon is running v\(model.fleet?.version ?? ""). Restart to upgrade without dropping booted simulators or active leases." }
        if model.isOurs { return "Runs in the background via launchd and resumes at login." }
        if !isLocal { return model.address?.absoluteString ?? "In-memory mock preview without real simulators." }
        return model.canStop ? "Running as a standalone process outside the shared background daemon." : "Started externally. Stop it where it was launched."
    }

    private var capacity: Binding<Int> {
        Binding(get: { model.capacity }, set: { model.saveLimits(maxSessions: $0, leaseMinutes: model.leaseMinutes) })
    }

    private var lease: Binding<Int> {
        Binding(get: { model.leaseMinutes ?? 0 }, set: { model.saveLimits(maxSessions: model.capacity, leaseMinutes: $0 == 0 ? nil : $0) })
    }

    private var leaseOptions: [(value: Int, label: String)] {
        let usual = [30, 60, 120, 240, 480]
        let current = model.leaseMinutes ?? 0
        let all = current == 0 || usual.contains(current) ? usual : (usual + [current]).sorted()
        return all.map { ($0, "after " + elapsed($0 * 60)) } + [(0, "never")]
    }

    // MARK: - 3

    @ViewBuilder
    private var agents: some View {
        if let address = model.address, model.phase == .on {
            ForEach(AgentClient.allCases) { client in
                FormRow(client.name, detail: detail(of: client)) { control(of: client, address) }
            }
            FormRow("Other MCP clients", detail: "Paste into your client's MCP configuration.") {
                CopyButton(title: "Copy Setting", text: setup.snippet(pool: address))
            }
            FormRow("Agent guide", detail: "For CLI-driven agents: paste into CLAUDE.md or AGENTS.md.") {
                CopyButton(title: "Copy Instructions", text: AgentGuide.text())
            }
        } else {
            FormRow("Claude Code, Cursor, and other MCP clients", detail: "Start the pool first to configure agent connections.") {}
        }
    }

    private func detail(of client: AgentClient) -> String {
        switch setup.agents[client] {
        case .connected: return "Registered globally. Restart \(client.name) if it is already running."
        case .other(let command): return "Currently points to: \(command)"
        case .notConnected: return "Not connected."
        default: return "Not detected on this Mac."
        }
    }

    @ViewBuilder
    private func control(of client: AgentClient, _ address: URL) -> some View {
        Group {
            switch setup.agents[client] {
            case .connected:
                StatusCode(word: "CONNECTED", tone: Alpine.good)
                Button("Disconnect") { Task { await setup.disconnect(client, pool: address) } }.buttonStyle(AlpineButtonStyle())
            case .other:
                Button("Switch to This Pool") { Task { await setup.connect(client, pool: address) } }.buttonStyle(AlpineButtonStyle())
            case .notConnected:
                Button("Connect") { Task { await setup.connect(client, pool: address) } }.buttonStyle(AlpineButtonStyle())
            default:
                EmptyView()
            }
        }
        .disabled(!setup.working.isEmpty || setup.mustMove)
    }

    // MARK: - 4

    @ViewBuilder
    private var terminal: some View {
        switch setup.command {
        case .installed(let path):
            FormRow("alpinesimpool", detail: "\(path). Ensure that directory is on your shell PATH.") { StatusCode(word: "INSTALLED", tone: Alpine.good) }
        case .other(let path):
            FormRow("alpinesimpool", detail: "Existing binary at \(path) (left untouched).") { StatusCode(word: "INSTALLED", tone: Alpine.good) }
        case .missing:
            FormRow("alpinesimpool", detail: "Install a symlink in ~/.local/bin for CLI and script access.") {
                Button("Install") { Task { await setup.installCommand(pool: model.address ?? URL(string: "http://127.0.0.1:8765")!) } }
                    .buttonStyle(AlpineButtonStyle()).disabled(setup.mustMove || !setup.working.isEmpty)
            }
        }
    }
}

/// A rough length of time: "35 min", "2 h".
func elapsed(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) s" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes) min" }
    return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
}
#endif
