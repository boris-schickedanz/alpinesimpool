import Foundation

/// A pool that answers on this Mac.
public struct RunningPool: Sendable, Equatable, Identifiable {
    /// Its own address: below that of the process, unless it is the primary pool.
    public var url: URL
    public var fleetID: String
    public var version: String
    public var mock: Bool
    /// Nil for version 0.2.
    public var pid: Int?
    /// The address of its process, when that can run several pools and start and
    /// stop them. Nil for older versions.
    public var host: URL?
    public var id: String { fleetID }
}

/// Finds running pools, so that nobody has to pass their address around. Every
/// `serve` leaves it in the lock file of its fleet. An entry of a process that
/// died is harmless: whatever it names is asked who it is before it is used.
public enum PoolDiscovery {
    public static let defaultListen = "127.0.0.1:8765"

    /// The pool that manages `fleet`. `listen` finds one of version 0.2, which
    /// did not publish its address.
    public static func find(fleet: String, listen: String, directory: URL = PoolStateStore.defaultDirectory()) -> RunningPool? {
        for url in [published(PoolStateStore.lockFile(directory, fleet: fleet))?.url, address(listen)].compactMap({ $0 }) {
            if let pool = ask(url).first(where: { $0.fleetID == fleet && !$0.mock }) { return pool }
        }
        return nil
    }

    public static func all(directory: URL = PoolStateStore.defaultDirectory(), listen: String = defaultListen) -> [RunningPool] {
        var urls: [URL] = []
        for url in entries(directory).map(\.url) + [address(listen)].compactMap({ $0 }) where !urls.contains(url) {
            urls.append(url)
        }
        return urls.flatMap(ask).sorted { $0.fleetID < $1.fleetID }
    }

    /// The keys left for this address. A pool that died may have had the same.
    static func keys(for base: URL, directory: URL) -> [String] {
        entries(directory).filter { $0.url.port == base.port }.compactMap(\.key)
    }

    private static func entries(_ directory: URL) -> [(url: URL, key: String?)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "lock" }.compactMap(published)
    }

    static func ask(_ url: URL) -> [RunningPool] {
        guard let health = try? DaemonClient(base: url, timeout: 2).health(), health.ok else { return [] }
        return (health.pools ?? [health.fleetId]).map { id in
            RunningPool(
                url: id == health.fleetId ? url : below(url, id), fleetID: id, version: health.version,
                mock: health.mock, pid: health.pid, host: health.pools == nil ? nil : url
            )
        }
    }

    /// Where a pool answers that is not the primary one of its process.
    static func below(_ url: URL, _ id: String) -> URL { url.appendingPathComponent("pool").appendingPathComponent(id) }

    public static func address(_ listen: String) -> URL? {
        (try? validateListen(listen)) == nil ? nil : URL(string: "http://\(listen)")
    }

    private static func published(_ lockFile: URL) -> (url: URL, key: String?)? {
        guard let text = try? String(contentsOf: lockFile, encoding: .utf8), text.hasPrefix("http://") else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard let url = address(String(lines[0].dropFirst("http://".count))) else { return nil }
        return (url, lines.count > 1 ? lines[1] : nil)
    }
}
