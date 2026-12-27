import Foundation

/// A coding agent that can use the pool.
public enum AgentClient: String, CaseIterable, Sendable, Identifiable {
    case claude, cursor
    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .cursor: return "Cursor"
        }
    }
}

public enum AgentStatus: Equatable, Sendable {
    /// The agent itself is not on this Mac.
    case notInstalled
    case notConnected
    case connected
    /// It has an entry of our name that runs something else: an older place of
    /// the app, or another pool.
    case other(String)
}

/// Adds the pool to the MCP servers of a coding agent, for every project.
public final class AgentConnector {
    public static let serverName = "alpinesimpool"

    private let home: URL
    private let runner: CommandRunner
    private let command: [String]

    public init(
        executable: URL,
        pool: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        runner: CommandRunner = FoundationRunner()
    ) {
        self.home = home
        self.runner = runner
        command = [executable.path, "mcp", "--daemon", pool.absoluteString]
    }

    private var entry: [String: Any] { ["command": command[0], "args": Array(command.dropFirst())] }

    /// For any other agent: what most of them take as their MCP configuration.
    public var snippet: String {
        let root = ["mcpServers": [Self.serverName: entry]]
        let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    public func status(of client: AgentClient) -> AgentStatus {
        if let found = (try? servers(client))?[Self.serverName] as? [String: Any] {
            let words = [found["command"] as? String ?? found["url"] as? String ?? ""] + (found["args"] as? [String] ?? [])
            // Another copy of the command is as good, if it is there. So is another
            // pool of the same process: the tools reach all of them by name.
            let reaches = isOurs(found) && words.count == command.count && words[2] == command[2] && sameProcess(words[3], command[3]) && FileManager.default.isExecutableFile(atPath: words[0])
            return words == command || reaches ? .connected : .other(words.joined(separator: " "))
        }
        return isInstalled(client) ? .notConnected : .notInstalled
    }

    private func sameProcess(_ one: String, _ other: String) -> Bool {
        guard let one = URL(string: one), let other = URL(string: other) else { return false }
        return one.host == other.host && one.port == other.port
    }

    /// Any copy of this program, with any pool. Somebody else's server can have
    /// our name too; that one is never changed.
    private func isOurs(_ entry: [String: Any]) -> Bool {
        let program = URL(fileURLWithPath: entry["command"] as? String ?? "").lastPathComponent
        return program == "alpinesimpool" && (entry["args"] as? [String])?.first == "mcp"
    }

    /// The entry that is there now. Throws when it is not ours to change.
    private func ownEntry(_ client: AgentClient) throws -> [String: Any]? {
        guard let found = try servers(client)[Self.serverName] else { return nil }
        guard let entry = found as? [String: Any], isOurs(entry) else {
            throw PoolError.failed("\(client.name) has another server named \(Self.serverName); rename or remove it in \(file(client).path) first")
        }
        return entry
    }

    public func connect(_ client: AgentClient) throws {
        let before = try ownEntry(client)
        switch client {
        case .claude:
            if before != nil { try disconnect(.claude) }
            do {
                try claude(["mcp", "add", "--scope", "user", Self.serverName, "--"] + command)
            } catch {
                if let before, let json = try? JSONSerialization.data(withJSONObject: before) {
                    try? claude(["mcp", "add-json", "--scope", "user", Self.serverName, String(decoding: json, as: UTF8.self)])
                }
                throw error
            }
        case .cursor:
            try changeCursor { $0[Self.serverName] = self.entry }
        }
        guard status(of: client) == .connected else {
            throw PoolError.failed("\(client.name) did not keep the setting")
        }
    }

    public func disconnect(_ client: AgentClient) throws {
        guard try ownEntry(client) != nil else { return }
        switch client {
        case .claude: try claude(["mcp", "remove", "--scope", "user", Self.serverName])
        case .cursor: try changeCursor { $0[Self.serverName] = nil }
        }
    }

    // MARK: - files

    private func file(_ client: AgentClient) -> URL {
        switch client {
        case .claude: return home.appendingPathComponent(".claude.json")
        case .cursor: return home.appendingPathComponent(".cursor/mcp.json")
        }
    }

    private func isInstalled(_ client: AgentClient) -> Bool {
        switch client {
        case .claude: return claudeBinary != nil
        case .cursor:
            return ["/Applications/Cursor.app", home.appendingPathComponent(".cursor").path].contains { FileManager.default.fileExists(atPath: $0) }
        }
    }

    private func root(_ client: AgentClient) throws -> [String: Any] {
        let url = file(client)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return [:] }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PoolError.failed("cannot read \(url.path): it is not valid JSON")
        }
        return root
    }

    private func servers(_ client: AgentClient) throws -> [String: Any] {
        guard let value = try root(client)["mcpServers"] else { return [:] }
        guard let servers = value as? [String: Any] else {
            throw PoolError.failed("cannot read \(file(client).path): mcpServers is not a list of servers")
        }
        return servers
    }

    /// Cursor has no command for this. Everything else in its file is kept.
    private func changeCursor(_ change: (inout [String: Any]) -> Void) throws {
        var root = try root(.cursor)
        var servers = try servers(.cursor)
        change(&servers)
        root["mcpServers"] = servers
        // An atomic write would replace a symlink instead of its target.
        let url = file(.cursor).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
    }

    // MARK: - Claude Code

    /// An app does not get the PATH of the user's shell.
    private var claudeBinary: URL? {
        var folders = [".local/bin", ".claude/local", ".npm-global/bin", ".bun/bin", ".volta/bin"].map { home.appendingPathComponent($0) }
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        folders += ((try? FileManager.default.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil)) ?? []).map { $0.appendingPathComponent("bin") }
        folders += ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0) }
        folders += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        return folders.map { $0.appendingPathComponent("claude") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func claude(_ arguments: [String]) throws {
        guard let binary = claudeBinary else { throw PoolError.failed("Claude Code is not installed") }
        // Its script may need the node that was installed next to it.
        let path = "PATH=\(binary.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let output = try runner.run(executable: "/usr/bin/env", arguments: [path, binary.path] + arguments, timeout: 60)
        if output.status != 0 {
            let text = output.stderr.isEmpty ? output.stdout : output.stderr
            throw PoolError.failed("Claude Code: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}
