import Foundation
import CoreFoundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Per-UDID launchd_sim disable overrides.
///
/// The file is `/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`.
/// launchd_sim reads it when it starts. A raw `simctl clone` does not copy it,
/// so a cloned device must be slimmed again before boot. Merges keep every
/// entry the runtime wrote, including explicit `false` (enabled) values.
public final class DisabledStore {
    public let root: URL

    public init(root: URL = URL(fileURLWithPath: "/private/var/tmp")) {
        self.root = root
    }

    public static func hostPath(udid: String) -> String {
        "/private/var/tmp/com.apple.CoreSimulator.SimDevice.\(udid)/disabled.plist"
    }

    public func directory(udid: String) -> URL {
        root.appendingPathComponent("com.apple.CoreSimulator.SimDevice.\(udid)", isDirectory: true)
    }

    public func path(for udid: String) -> URL {
        directory(udid: udid).appendingPathComponent("disabled.plist")
    }

    /// Missing file means nothing is disabled. Any other read error is thrown.
    public func readEntries(udid: String) throws -> [String: Bool] {
        let file = path(for: udid)
        guard FileManager.default.fileExists(atPath: file.path) else {
            return [:]
        }
        let data = try Data(contentsOf: file)
        return try Self.parse(data)
    }

    public func readDisabled(udid: String) throws -> Set<String> {
        let entries = try readEntries(udid: udid)
        return Set(entries.compactMap { label, off in off ? label : nil })
    }

    /// Merge transitions into the store. `false` entries are written, not deleted,
    /// so a runtime enable stays visible. The file is replaced atomically.
    public func merge(udid: String, disable: [String], enable: [String]) throws {
        var entries = try readEntries(udid: udid)
        for label in disable {
            entries[label] = true
        }
        for label in enable {
            entries[label] = false
        }
        let dir = directory(udid: udid)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let data = try Self.encode(entries)
        let temp = dir.appendingPathComponent(".disabled-\(UUID().uuidString).plist")
        try data.write(to: temp)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: temp.path)
        let final = path(for: udid)
        #if canImport(Glibc)
        let renamed = Glibc.rename(temp.path, final.path)
        #else
        let renamed = Darwin.rename(temp.path, final.path)
        #endif
        if renamed != 0 {
            let err = errno
            try? FileManager.default.removeItem(at: temp)
            throw PoolError.failed("rename disabled.plist failed (\(err))")
        }
    }

    /// Forgets a deleted simulator.
    public func remove(udid: String) throws {
        let dir = directory(udid: udid)
        guard !udid.isEmpty, FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    public static func parse(_ data: Data) throws -> [String: Bool] {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw PoolError.failed("parse launchd disable store: \(error.localizedDescription)")
        }
        guard let dict = object as? [String: Any] else {
            throw PoolError.failed("launchd disable store is not a dictionary")
        }
        var entries: [String: Bool] = [:]
        for (key, value) in dict {
            if let flag = value as? Bool {
                entries[key] = flag
            } else if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                entries[key] = number.boolValue
            }
        }
        return entries
    }

    /// XML plist via PropertyListSerialization. Bool values stay bools, including false.
    public static func encode(_ entries: [String: Bool]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
    }

    /// `launchctl print-disabled` text. A line that is only a label, or that
    /// marks a label disabled, counts. Lines that say enabled are skipped.
    public static func parsePrintDisabled(_ text: String) -> Set<String> {
        var disabled = Set<String>()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            let lower = line.lowercased()
            if lower.hasSuffix("=> false") || lower.contains("enabled") && !lower.contains("disabled") {
                continue
            }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" || $0 == ">" || $0 == "\"" || $0 == "," || $0 == ":" })
            for token in tokens {
                let label = String(token)
                guard label.contains(".") else { continue }
                if lower.contains("disabled") || lower.hasSuffix("=> true") || tokens.count == 1 {
                    disabled.insert(label)
                }
            }
        }
        return disabled
    }
}
