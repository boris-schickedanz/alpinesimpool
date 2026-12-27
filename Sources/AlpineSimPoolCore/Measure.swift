import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The real memory cost of one booted simulator: the summed phys_footprint of
/// its launchd_sim process tree, the figure Activity Monitor shows.
public struct Measurement: Sendable, Equatable {
    public var footprintBytes: Int64
    public var processCount: Int
    public var largest: [SimProcess]
}

public typealias FootprintReader = (Int32) -> (name: String, bytes: Int64)?

enum ProcessTree {
    static let listed = 12

    /// `ps` is the output of `ps -axo pid=,ppid=,command=`.
    static func measure(ps: String, udids: [String], footprint: FootprintReader) -> [String: Measurement] {
        var children: [Int32: [Int32]] = [:]
        var roots: [String: Int32] = [:]
        for line in ps.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { continue }
            children[parent, default: []].append(pid)
            let command = fields[2].drop(while: { $0 == " " })
            guard command.hasPrefix("launchd_sim") || command.contains("/launchd_sim ") else { continue }
            for udid in udids where command.contains("/\(udid)/data/var/run/launchd_bootstrap") {
                roots[udid] = pid
            }
        }
        return roots.compactMapValues { root in
            var pending = [root]
            var seen = Set<Int32>()
            var processes: [SimProcess] = []
            while let pid = pending.popLast() {
                guard seen.insert(pid).inserted else { continue }
                pending.append(contentsOf: children[pid] ?? [])
                if let found = footprint(pid) {
                    processes.append(SimProcess(name: found.name, pid: Int(pid), footprintBytes: found.bytes))
                }
            }
            processes.sort { ($0.footprintBytes, $1.pid) > ($1.footprintBytes, $0.pid) }
            let total = processes.reduce(0) { $0 + $1.footprintBytes }
            if total <= 0 { return nil }
            return Measurement(
                footprintBytes: total,
                processCount: processes.count,
                largest: Array(processes.prefix(listed))
            )
        }
    }

    static func hostFootprint(_ pid: Int32) -> (name: String, bytes: Int64)? {
        #if canImport(Darwin)
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
            }
        }
        guard status == 0 else { return nil }
        var name = [CChar](repeating: 0, count: 256)
        proc_name(pid, &name, UInt32(name.count))
        return (String(cString: name), Int64(info.ri_phys_footprint))
        #else
        return nil
        #endif
    }
}
