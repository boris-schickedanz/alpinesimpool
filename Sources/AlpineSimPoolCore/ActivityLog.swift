import Foundation

public final class ActivityLog {
    private let lock = NSLock()
    private let cap: Int
    private var events: [ActivityEvent] = []
    private var next: UInt64 = 0
    private var seen = 0

    public init(capacity: Int = 400) {
        cap = max(1, capacity)
    }

    @discardableResult
    public func add(source: String, method: String, session: String, summary: String, durationMs: Double, ok: Bool, error: String) -> ActivityEvent {
        lock.lock()
        defer { lock.unlock() }
        next += 1
        seen += 1
        let event = ActivityEvent(
            id: next,
            time: Date(),
            source: source,
            session: session,
            method: method,
            summary: summary,
            durationMs: durationMs,
            ok: ok,
            error: error
        )
        events.append(event)
        if events.count > cap {
            events.removeFirst(events.count - cap)
        }
        return event
    }

    public func page(since: UInt64) -> ActivityPage {
        lock.lock()
        defer { lock.unlock() }
        let fresh = events.filter { $0.id > since }
        let last = events.map(\.id).max() ?? 0
        return ActivityPage(
            events: fresh,
            p50Ms: median(events.map(\.durationMs)),
            buffered: events.count,
            total: seen,
            lastId: last
        )
    }

    private func median(_ samples: [Double]) -> Double {
        if samples.isEmpty { return 0 }
        let sorted = samples.sorted()
        if sorted.count % 2 == 0 {
            let mid = sorted.count / 2
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[(sorted.count - 1) / 2]
    }
}
