import Foundation

/// One thing this Mac needs before a pool can run, and how to get it.
public struct SetupCheck: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        case ok, missing
        /// Cannot be told before the checks above it pass.
        case unknown
    }

    public var id: String
    public var title: String
    public var state: State
    public var detail: String
    /// A command that fixes it, when there is one.
    public var fix: String

    public init(id: String, title: String, state: State, detail: String, fix: String = "") {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.fix = fix
    }
}

public enum Preflight {
    public static func run(runner: CommandRunner = FoundationRunner(), xcode: String = "/Applications/Xcode.app") -> [SetupCheck] {
        var checks: [SetupCheck] = []
        let path = (try? runner.run(executable: "/usr/bin/xcode-select", arguments: ["-p"], timeout: 20))
            .flatMap { $0.status == 0 ? $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil } ?? ""
        if path.isEmpty || path.contains("CommandLineTools") {
            if FileManager.default.fileExists(atPath: xcode) {
                checks.append(SetupCheck(id: "xcode", title: "Xcode", state: .missing, detail: "Xcode is installed but not selected.", fix: "sudo xcode-select -s \(xcode)"))
            } else {
                checks.append(SetupCheck(id: "xcode", title: "Xcode", state: .missing, detail: "Install Xcode from the App Store and open it once."))
            }
            checks.append(SetupCheck(id: "license", title: "Xcode license", state: .unknown, detail: "Needs Xcode."))
            checks.append(SetupCheck(id: "runtime", title: "iOS simulator", state: .unknown, detail: "Needs Xcode."))
            return checks
        }
        checks.append(SetupCheck(id: "xcode", title: "Xcode", state: .ok, detail: path))

        // Every Xcode tool refuses to run until its license is accepted.
        let list: CommandOutput
        do {
            list = try runner.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "runtimes", "--json"], timeout: 120)
        } catch {
            list = CommandOutput(stdout: "", stderr: "\(error)", status: 1)
        }
        let license = "Xcode license"
        if list.status != 0 {
            let text = (list.stderr.isEmpty ? list.stdout : list.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            if list.status == 69 || text.lowercased().contains("license") {
                checks.append(SetupCheck(id: "license", title: license, state: .missing, detail: "Xcode asks for its license to be accepted.", fix: "sudo xcodebuild -license accept"))
            } else {
                checks.append(SetupCheck(id: "license", title: license, state: .missing, detail: text.isEmpty ? "Xcode does not answer. Open it once." : text, fix: "sudo xcodebuild -runFirstLaunch"))
            }
            checks.append(SetupCheck(id: "runtime", title: "iOS simulator", state: .unknown, detail: "Needs a working Xcode."))
            return checks
        }
        checks.append(SetupCheck(id: "license", title: license, state: .ok, detail: "accepted"))

        let names = runtimes(list.stdout)
        if names.isEmpty {
            checks.append(SetupCheck(id: "runtime", title: "iOS simulator", state: .missing, detail: "Download one in Xcode, Settings, Components. It has several gigabytes.", fix: "xcodebuild -downloadPlatform iOS"))
        } else {
            checks.append(SetupCheck(id: "runtime", title: "iOS simulator", state: .ok, detail: names.joined(separator: ", ")))
        }
        return checks
    }

    private static func runtimes(_ json: String) -> [String] {
        struct List: Decodable {
            struct Item: Decodable { var name: String; var identifier: String; var isAvailable: Bool? }
            var runtimes: [Item]
        }
        let list = try? JSONDecoder().decode(List.self, from: Data(json.utf8))
        var names: [String] = []
        for item in list?.runtimes ?? [] where item.identifier.contains(".SimRuntime.iOS-") && item.isAvailable != false && !names.contains(item.name) {
            names.append(item.name)
        }
        return names.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }
}
