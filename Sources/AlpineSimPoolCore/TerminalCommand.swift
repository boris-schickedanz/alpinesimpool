import Foundation

/// Makes the `alpinesimpool` inside the app available in the terminal. It is a
/// link, so an updated app brings its command along.
public struct TerminalCommand: Sendable {
    public enum State: Equatable, Sendable {
        case missing
        case installed(String)
        /// Somebody else put one there, with Homebrew or by hand.
        case other(String)
    }

    private let executable: URL
    private let folders: [URL]

    /// Links go into the first folder; the others are only looked at.
    public init(executable: URL, folders: [URL]? = nil) {
        self.executable = executable
        self.folders = folders ?? [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin"),
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
        ]
    }

    public var state: State {
        for link in folders.map({ $0.appendingPathComponent("alpinesimpool") }) where FileManager.default.fileExists(atPath: link.path) {
            let isOurs = link.resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path
            return isOurs ? .installed(link.path) : .other(link.path)
        }
        return .missing
    }

    public func install() throws {
        guard state == .missing else { return }
        let link = folders[0].appendingPathComponent("alpinesimpool")
        try FileManager.default.createDirectory(at: folders[0], withIntermediateDirectories: true)
        // What is left here is a link whose target has been moved or deleted.
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            guard target.hasSuffix(".app/Contents/Helpers/alpinesimpool") else {
                throw PoolError.failed("\(link.path) is a link to \(target), which is not there. Remove it first if you do not need it")
            }
            try FileManager.default.removeItem(at: link)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
    }
}
