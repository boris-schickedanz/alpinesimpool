import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data

    /// Nil when the client does not name one.
    func lease() throws -> String? {
        struct Body: Decodable { var lease: String? }
        return try decode(Body.self, body).lease
    }
}

struct HTTPResponse {
    var status: Int
    var contentType: String
    var body: Data

    static func json(_ status: Int, _ object: Any) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json", body: data)
    }

    static func model(_ status: Int, _ value: Encodable) -> HTTPResponse {
        let data = (try? JSON.data(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json", body: data)
    }

    static func error(_ error: Error) -> HTTPResponse {
        json(httpStatus(of: error), ["error": "\(error)"])
    }
}

/// What the server asks: one pool, or the host of several.
protocol RequestHandler: AnyObject {
    func rejection(for request: HTTPRequest) -> HTTPResponse?
    func response(for request: HTTPRequest) -> HTTPResponse
    /// The log to stream, when that is what the request asks for.
    func events(for request: HTTPRequest) -> ActivityLog?
}

/// A web page can reach a loopback port, directly or through a DNS name
/// rebound to 127.0.0.1. Browsers then send an Origin, or a Host that is
/// not loopback; the CLI, MCP server, and dashboard send neither.
func refusal(of request: HTTPRequest, key: String?) -> HTTPResponse? {
    if request.headers["origin"] != nil {
        return .json(403, ["error": "requests from web pages are refused"])
    }
    if let host = request.headers["host"], !isLoopbackHost(host) {
        return .json(403, ["error": "host \(host) is not loopback"])
    }
    // Loopback is open to every user and every sandboxed app of this Mac.
    if let key, request.path != "/api/health", request.headers[keyHeader.lowercased()] != key {
        return .json(401, ["error": "this pool only answers the user who started it"])
    }
    return nil
}

extension PoolService: RequestHandler {
    func rejection(for request: HTTPRequest) -> HTTPResponse? { refusal(of: request, key: key) }

    func events(for request: HTTPRequest) -> ActivityLog? { request.path == "/api/events" ? log : nil }

    func response(for request: HTTPRequest) -> HTTPResponse {
        let source = requestSource(request.headers)
        do {
            switch (request.method, request.path) {
            case ("GET", "/api/health"):
                return .model(200, health())
            case ("GET", "/api/fleet"):
                return .model(200, try status(source: source))
            case ("GET", "/api/activity"):
                let since = UInt64(request.query["since"] ?? "") ?? 0
                return .model(200, log.page(since: since))
            case ("GET", "/api/profiles"), ("GET", "/api/slim/list"):
                return .model(200, try profiles(source: source))
            case ("POST", "/api/pool/up"):
                return .model(200, try up(source: source))
            case ("POST", "/api/pool/down"):
                return .model(200, try down(source: source))
            case ("POST", "/api/pool/checkout"):
                let body = try decode(CheckoutBody.self, request.body)
                return .model(200, try checkout(source: source, owner: body.owner, slot: body.slot))
            case ("POST", "/api/pool/release"):
                let body = try decode(SessionBody.self, request.body)
                return .model(200, try release(source: source, id: body.session, lease: body.lease))
            case ("POST", "/api/pool/reset"):
                let body = try decode(SessionBody.self, request.body)
                return .model(200, try reset(source: source, id: body.session, lease: body.lease))
            case ("POST", "/api/pool/limits"):
                let body = try decode(LimitsBody.self, request.body)
                return .model(200, try saveLimits(source: source, maxSessions: body.maxSessions, leaseMinutes: body.leaseMinutes))
            case ("POST", "/api/pool/prune"):
                return .model(200, try prune(source: source))
            case ("POST", "/api/pool/close"):
                return .model(200, try close(source: source))
            case ("POST", "/api/pool/shutdown"):
                return .model(200, try shutdown(source: source))
            // Paths of their own: a daemon that ignored the slot would act on the
            // whole fleet.
            case ("POST", "/api/slot/up"):
                return .model(200, try up(source: source, slot: try slotName(request.body)))
            case ("POST", "/api/slot/shutdown"):
                return .model(200, try shutdown(source: source, slot: try slotName(request.body)))
            case ("POST", "/api/slot/save"):
                let body = try decode(SaveSlotBody.self, request.body)
                return .model(200, try saveSlot(source: source, slot: body.slot, create: body.create))
            case ("GET", "/api/devices"):
                return .model(200, try deviceOptions(source: source))
            case ("POST", "/api/sim/install"):
                let body = try decode(AppBody.self, request.body)
                try install(source: source, session: body.session, lease: try request.lease(), appPath: body.appPath)
                return .json(200, ["ok": true])
            case ("POST", "/api/sim/launch"):
                let body = try decode(LaunchBody.self, request.body)
                try launch(source: source, session: body.session, lease: try request.lease(), bundleID: body.bundleID)
                return .json(200, ["ok": true])
            case ("POST", "/api/sim/openurl"):
                let body = try decode(URLBody.self, request.body)
                try openURL(source: source, session: body.session, lease: try request.lease(), url: body.url)
                return .json(200, ["ok": true])
            case ("POST", "/api/sim/widget"):
                let body = try decode(WidgetBody.self, request.body)
                do {
                    let result = try installWidget(source: source, session: body.session, lease: try request.lease(), appPath: body.appPath, bundleID: body.bundleID)
                    return .model(200, result)
                } catch let failure as WidgetFailure {
                    let result = (try? JSON.object(failure.result)) ?? [:]
                    return .json(409, ["error": failure.message, "result": result])
                }
            case ("POST", "/api/sim/orientation"):
                let body = try decode(OrientationBody.self, request.body)
                try setOrientation(source: source, session: body.session, lease: try request.lease(), orientation: body.orientation)
                return .json(200, ["ok": true])
            case ("POST", "/api/sim/biometrics"):
                let body = try decode(BiometricBody.self, request.body)
                try biometrics(source: source, session: body.session, lease: try request.lease(), kind: body.kind, match: body.match)
                return .json(200, ["ok": true])
            case ("POST", "/api/sim/memory-warning"):
                let body = try decode(MemoryBody.self, request.body)
                try memoryWarning(source: source, session: body.session, lease: try request.lease(), pid: body.pid)
                return .json(200, ["ok": true])
            case ("POST", "/api/slim/on"):
                let body = try decode(SlimBody.self, request.body)
                return .model(200, try slim(source: source, session: body.session, lease: try request.lease(), mode: body.mode.isEmpty ? "on" : body.mode, except: body.except, keep: body.keep))
            case ("POST", "/api/slim/off"):
                let body = try decode(SlimBody.self, request.body)
                return .model(200, try slim(source: source, session: body.session, lease: try request.lease(), mode: "off", except: [], keep: []))
            default:
                if request.method == "GET", let session = sessionID(request.path, suffix: "/screenshot") {
                    let png = try screenshot(source: source, session: session, lease: request.query["lease"])
                    return HTTPResponse(status: 200, contentType: "image/png", body: png)
                }
                if request.method == "GET", let session = sessionID(request.path, suffix: "/services") {
                    return .model(200, try services(source: source, session: session))
                }
                if request.method == "GET", let session = sessionID(request.path, suffix: "/displays") {
                    return HTTPResponse(status: 200, contentType: "application/json", body: try displayInfo(source: source, session: session, lease: request.query["lease"]))
                }
                return .json(404, ["error": "not found"])
            }
        } catch {
            return .error(error)
        }
    }

    public func makeServer() throws -> TelemetryServer {
        try TelemetryServer(address: config.listen, handler: self)
    }
}

private let keyHeader = "X-AlpineSimPool-Key"

private func isLoopbackHost(_ host: String) -> Bool {
    let name = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    return name == "127.0.0.1" || name.caseInsensitiveCompare("localhost") == .orderedSame
}

func requestSource(_ headers: [String: String]) -> String {
    for key in ["x-alpinesimpool-source", "x-slimpool-source"] {
        switch headers[key] {
        case sourceMCP, sourceCLI, sourceUI:
            return headers[key] ?? sourceCLI
        default:
            continue
        }
    }
    // Not the app, which always says so.
    return sourceCLI
}

private func sessionID(_ path: String, suffix: String) -> String? {
    let prefix = "/api/sessions/"
    guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
    let start = path.index(path.startIndex, offsetBy: prefix.count)
    let end = path.index(path.endIndex, offsetBy: -suffix.count)
    guard start < end else { return nil }
    return String(path[start..<end]).removingPercentEncoding
}

func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
    if data.isEmpty {
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch {
        throw PoolError.invalid("invalid JSON body")
    }
}

private func slotName(_ data: Data) throws -> String {
    let slot = try decode(CheckoutBody.self, data).slot
    if slot.isEmpty { throw PoolError.invalid("slot is required") }
    return slot
}

private struct LimitsBody: Codable {
    var maxSessions: Int
    var leaseMinutes: Int?
}

private struct SaveSlotBody: Codable {
    var slot: Slot
    var create: Bool
}

private struct CheckoutBody: Decodable {
    var owner: String = ""
    var slot: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        owner = try c.decodeIfPresent(String.self, forKey: .owner) ?? ""
        slot = try c.decodeIfPresent(String.self, forKey: .slot) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case owner, slot }
}

private struct SessionBody: Decodable {
    var session: String = ""
    var lease: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        lease = try c.decodeIfPresent(String.self, forKey: .lease) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case session, lease }
}

private struct AppBody: Decodable {
    var session: String = ""
    var appPath: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        appPath = try c.decodeIfPresent(String.self, forKey: .appPath) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case session, appPath }
}

private struct LaunchBody: Decodable {
    var session: String = ""
    var bundleID: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case session, bundleID }
}

private struct URLBody: Decodable {
    var session: String = ""
    var url: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case session, url }
}

private struct WidgetBody: Decodable {
    var session: String = ""
    var appPath: String = ""
    var bundleID: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        appPath = try c.decodeIfPresent(String.self, forKey: .appPath) ?? ""
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case session, appPath, bundleID }
}

private struct OrientationBody: Decodable {
    var session: String = ""
    var orientation: String = ""
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        orientation = try c.decodeIfPresent(String.self, forKey: .orientation) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case session, orientation }
}

private struct BiometricBody: Decodable {
    var session: String = ""
    var kind: String = ""
    var match: Bool = true
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        match = try c.decodeIfPresent(Bool.self, forKey: .match) ?? true
    }
    private enum CodingKeys: String, CodingKey { case session, kind, match }
}

private struct MemoryBody: Decodable {
    var session: String = ""
    var pid: Int = 0
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        pid = try c.decodeIfPresent(Int.self, forKey: .pid) ?? 0
    }
    private enum CodingKeys: String, CodingKey { case session, pid }
}

private struct SlimBody: Decodable {
    var session: String = ""
    var mode: String = ""
    var except: [String] = []
    var keep: [String] = []
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        except = try c.decodeIfPresent([String].self, forKey: .except) ?? []
        keep = try c.decodeIfPresent([String].self, forKey: .keep) ?? []
    }
    private enum CodingKeys: String, CodingKey { case session, mode, except, keep }
}

public final class TelemetryServer {
    public let port: Int
    private let handler: RequestHandler
    private var listenFD: Int32
    private let gate = NSLock()
    private var stopped = false
    private var clients = 0
    /// Each has a thread of its own, and a screenshot or a boot can take long.
    static let maxClients = 128

    public var url: String { "http://127.0.0.1:\(port)" }

    init(address: String, handler: RequestHandler) throws {
        try validateListen(address)
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let requested = UInt16(parts[1]) else {
            throw PoolError.invalid("listen \(address) is not host:port")
        }
        let fd = try Socket.bindLoopback(port: requested)
        self.listenFD = fd
        self.port = try Socket.localPort(fd)
        self.handler = handler
        Thread.detachNewThread { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        gate.lock()
        stopped = true
        let fd = listenFD
        listenFD = -1
        gate.unlock()
        if fd >= 0 { Socket.close(fd) }
    }

    private func isStopped() -> Bool {
        gate.lock()
        defer { gate.unlock() }
        return stopped
    }

    private func acceptLoop() {
        while !isStopped() {
            let client = Socket.accept(listenFD)
            if client < 0 {
                // A client that gave up while queued, or a moment without free
                // descriptors, must not end the server.
                if isStopped() || errno == EBADF || errno == EINVAL { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            guard enter() else {
                _ = Socket.configure(client) && Socket.writeAll(client, Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                Socket.close(client)
                continue
            }
            Thread.detachNewThread { [weak self] in
                self?.serve(client)
                self?.leave()
            }
        }
    }

    private func enter() -> Bool {
        gate.lock()
        defer { gate.unlock() }
        if clients >= Self.maxClients { return false }
        clients += 1
        return true
    }

    private func leave() {
        gate.lock()
        clients -= 1
        gate.unlock()
    }

    private func serve(_ client: Int32) {
        defer { Socket.close(client) }
        guard Socket.configure(client) else { return }
        let request: HTTPRequest
        do {
            guard let received = try Socket.readRequest(client) else { return }
            request = received
        } catch {
            Socket.writeResponse(client, .error(error))
            return
        }
        if let refused = handler.rejection(for: request) {
            Socket.writeResponse(client, refused)
            return
        }
        if let log = handler.events(for: request) {
            streamEvents(client, log, since: UInt64(request.query["since"] ?? "") ?? 0)
            return
        }
        let response = handler.response(for: request)
        Socket.writeResponse(client, response)
    }

    private func streamEvents(_ client: Int32, _ log: ActivityLog, since initial: UInt64) {
        var since = initial
        var header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n"
        header += "event: hello\ndata: {\"ok\":true}\n\n"
        guard Socket.writeAll(client, Data(header.utf8)) else { return }
        while !isStopped() {
            if Socket.hungUp(client) { break }
            let page = log.page(since: since)
            if page.events.isEmpty {
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            var chunk = ""
            for event in page.events {
                let payload = (try? JSON.data(event)) ?? Data("{}".utf8)
                let text = String(data: payload, encoding: .utf8) ?? "{}"
                chunk += "event: activity\ndata: \(text)\n\n"
                if event.id > since { since = event.id }
            }
            guard Socket.writeAll(client, Data(chunk.utf8)) else { return }
        }
    }
}

enum Socket {
    static func bindLoopback(port: UInt16) throws -> Int32 {
        #if canImport(Glibc)
        let fd = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #endif
        if fd < 0 { throw PoolError.failed("socket failed (\(errno))") }
        var yes: Int32 = 1
        #if canImport(Glibc)
        _ = Glibc.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #else
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound: Int32 = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                #if canImport(Glibc)
                Glibc.bind(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Darwin.bind(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        if bound != 0 {
            let code = errno
            close(fd)
            if code == EADDRINUSE {
                throw PoolError.failed("port \(port) is already in use; stop the other program or change \"listen\" in the configuration")
            }
            throw PoolError.failed("bind 127.0.0.1:\(port) failed (\(code))")
        }
        let listening: Int32
        #if canImport(Glibc)
        listening = Glibc.listen(fd, 128)
        #else
        listening = Darwin.listen(fd, 128)
        #endif
        if listening != 0 {
            close(fd)
            throw PoolError.failed("listen failed (\(errno))")
        }
        return fd
    }

    /// Bounds how long a silent peer can hold a thread, and turns a write to a
    /// peer that hung up into an error instead of a fatal SIGPIPE.
    /// False when the peer is already gone: macOS then rejects the options, and
    /// an unprotected write would still raise the signal.
    static func configure(_ fd: Int32) -> Bool {
        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        #if canImport(Darwin)
        var yes: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
        #else
        return true
        #endif
    }

    static func localPort(_ fd: Int32) throws -> Int {
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc: Int32 = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                #if canImport(Glibc)
                Glibc.getsockname(fd, rebound, &length)
                #else
                Darwin.getsockname(fd, rebound, &length)
                #endif
            }
        }
        if rc != 0 { throw PoolError.failed("getsockname failed (\(errno))") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    static func accept(_ fd: Int32) -> Int32 {
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                #if canImport(Glibc)
                Glibc.accept(fd, rebound, &length)
                #else
                Darwin.accept(fd, rebound, &length)
                #endif
            }
        }
    }

    static func close(_ fd: Int32) {
        #if canImport(Glibc)
        _ = Glibc.close(fd)
        #else
        _ = Darwin.close(fd)
        #endif
    }

    /// Nil when the peer went away; throws when what it sent is malformed.
    static func readRequest(_ fd: Int32, within seconds: TimeInterval = 30) throws -> HTTPRequest? {
        let limit = 1_048_576
        // The socket's own timeout starts again with every byte.
        let end = Date().addingTimeInterval(seconds)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let marker = Data("\r\n\r\n".utf8)
        while data.range(of: marker) == nil {
            if data.count > limit { throw PoolError.invalid("request header too large") }
            if Date() > end { throw PoolError.invalid("request took too long") }
            let count = readBytes(fd, &buffer, buffer.count)
            if count <= 0 { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let range = data.range(of: marker) else { return nil }
        var request = try parse(header: data.subdata(in: 0..<range.lowerBound))
        var length = 0
        if let text = request.headers["content-length"] {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(text), value <= limit else {
                throw PoolError.invalid("invalid Content-Length")
            }
            length = value
        }
        var body = data.subdata(in: range.upperBound..<data.count)
        while body.count < length {
            if Date() > end { throw PoolError.invalid("request took too long") }
            let count = readBytes(fd, &buffer, buffer.count)
            if count <= 0 { return nil }
            body.append(contentsOf: buffer.prefix(count))
        }
        request.body = Data(body.prefix(length))
        return request
    }

    static func writeResponse(_ fd: Int32, _ response: HTTPResponse) {
        let reason = statusText(response.status)
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(response.body)
        writeAll(fd, payload)
    }

    @discardableResult
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                #if canImport(Glibc)
                let count = Glibc.send(fd, base + sent, raw.count - sent, 0x4000) // MSG_NOSIGNAL
                #else
                let count = Darwin.send(fd, base + sent, raw.count - sent, 0)
                #endif
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return false }
                sent += count
            }
            return true
        }
    }

    static func hungUp(_ fd: Int32) -> Bool {
        var item = pollfd()
        item.fd = fd
        item.events = Int16(POLLIN)
        let rc: Int32
        #if canImport(Glibc)
        rc = Glibc.poll(&item, 1, 0)
        #else
        rc = Darwin.poll(&item, 1, 0)
        #endif
        if rc < 0 { return false }
        let flags = Int32(item.revents)
        return (flags & POLLHUP) != 0 || (flags & POLLERR) != 0 || (flags & POLLNVAL) != 0
    }

    private static func readBytes(_ fd: Int32, _ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int {
        #if canImport(Glibc)
        Glibc.read(fd, buffer, count)
        #else
        Darwin.read(fd, buffer, count)
        #endif
    }

    /// CRLF is one Swift Character, so splitting on "\n" alone never sees it.
    private static func headerLines(_ header: Data) -> [String] {
        guard let text = String(data: header, encoding: .utf8) else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func parse(header: Data) throws -> HTTPRequest {
        let lines = headerLines(header)
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3 else { throw PoolError.invalid("invalid request line") }
        let target = String(parts[1])
        let bits = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(bits[0]).removingPercentEncoding ?? String(bits[0])
        var query: [String: String] = [:]
        if bits.count == 2 {
            for pair in bits[1].split(separator: "&") {
                let item = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if item.count == 2 {
                    query[String(item[0])] = String(item[1]).removingPercentEncoding ?? String(item[1])
                }
            }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where line.contains(":") {
            let item = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let name = item[0].lowercased()
            // Two values for one of these mean two readings of one request.
            if headers[name] != nil, ["host", "content-length"].contains(name) {
                throw PoolError.invalid("duplicate \(name) header")
            }
            headers[name] = item[1].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { throw PoolError.invalid("Transfer-Encoding is not supported") }
        return HTTPRequest(method: String(parts[0]), path: path, query: query, headers: headers, body: Data())
    }

    private static func statusText(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        default: return "Error"
        }
    }
}

public final class DaemonClient: ControlAPI {
    public let base: URL
    private let session: URLSession
    private let directory: URL
    private let lock = NSLock()
    /// What this pool accepted last.
    private var key: String?

    /// Warming a whole fleet for the first time takes minutes.
    /// `directory` is where the pool left its key.
    public init(base: URL, timeout: TimeInterval = 1800, directory: URL = PoolStateStore.defaultDirectory()) {
        self.base = base
        self.directory = directory
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        session = URLSession(configuration: configuration)
    }

    public func health() throws -> Health { try call("GET", "/api/health", sourceUI, Optional<String>.none) }

    // For the process, not for one of its pools: `base` is the plain address.
    func startPool(source: String, config: String) throws -> PoolHost.Started { try call("POST", "/api/pools/start", source, ["config": config]) }
    func stopPool(source: String, id: String) throws -> [String] { try call("POST", "/api/pools/stop", source, ["pool": id]) }
    func overview() throws -> PoolHost.Overview { try call("GET", "/api/pools", sourceUI, Optional<String>.none) }

    public func up(source: String, slot: String) throws -> Fleet {
        if slot.isEmpty { return try call("POST", "/api/pool/up", source, EmptyBody()) }
        return try call("POST", "/api/slot/up", source, ["slot": slot])
    }
    public func checkout(source: String, owner: String, slot: String) throws -> Session {
        try call("POST", "/api/pool/checkout", source, ["owner": owner, "slot": slot])
    }
    public func release(source: String, id: String, lease: String) throws -> Session {
        try call("POST", "/api/pool/release", source, ["session": id, "lease": lease])
    }
    public func status(source: String) throws -> Fleet { try call("GET", "/api/fleet", source, Optional<String>.none) }
    public func reset(source: String, id: String, lease: String) throws -> Session {
        try call("POST", "/api/pool/reset", source, ["session": id, "lease": lease])
    }
    public func services(source: String, session: String) throws -> ServiceReport {
        try call("GET", "/api/sessions/\(session.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? session)/services", source, Optional<String>.none)
    }
    public func saveLimits(source: String, maxSessions: Int, leaseMinutes: Int?) throws -> Fleet {
        try call("POST", "/api/pool/limits", source, LimitsBody(maxSessions: maxSessions, leaseMinutes: leaseMinutes))
    }

    public func activity(since: UInt64) throws -> ActivityPage {
        let reply = try send("GET", "/api/activity?since=\(since)", sourceUI, Optional<String>.none)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ActivityPage.self, from: reply.body)
    }
    public func saveSlot(source: String, slot: Slot, create: Bool) throws -> Fleet {
        try call("POST", "/api/slot/save", source, SaveSlotBody(slot: slot, create: create))
    }
    public func deviceOptions(source: String) throws -> DeviceOptions { try call("GET", "/api/devices", source, Optional<String>.none) }
    public func down(source: String) throws -> Fleet { try call("POST", "/api/pool/down", source, EmptyBody()) }
    public func shutdown(source: String, slot: String) throws -> Fleet {
        if slot.isEmpty { return try call("POST", "/api/pool/shutdown", source, EmptyBody()) }
        return try call("POST", "/api/slot/shutdown", source, ["slot": slot])
    }
    /// Version 0.2 can only shut down.
    public func close(source: String) throws -> Fleet {
        do {
            return try call("POST", "/api/pool/close", source, EmptyBody())
        } catch PoolError.notFound {
            return try shutdown(source: source, slot: "")
        }
    }
    public func prune(source: String) throws -> PruneResult { try call("POST", "/api/pool/prune", source, EmptyBody()) }
    public func screenshot(source: String, session: String, lease: String? = nil) throws -> Data {
        try send("GET", "/api/sessions/\(session.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? session)/screenshot\(query(lease))", source, Optional<String>.none).body
    }
    public func install(source: String, session: String, lease: String? = nil, appPath: String) throws {
        let _: OKBody = try call("POST", "/api/sim/install", source, StringPair(session: session, lease: lease, appPath: appPath))
    }
    public func launch(source: String, session: String, lease: String? = nil, bundleID: String) throws {
        let _: OKBody = try call("POST", "/api/sim/launch", source, BundlePair(session: session, lease: lease, bundleID: bundleID))
    }
    public func openURL(source: String, session: String, lease: String? = nil, url: String) throws {
        let _: OKBody = try call("POST", "/api/sim/openurl", source, URLPair(session: session, lease: lease, url: url))
    }
    public func profiles(source: String) throws -> ProfileList { try call("GET", "/api/profiles", source, Optional<String>.none) }
    public func installWidget(source: String, session: String, lease: String? = nil, appPath: String, bundleID: String) throws -> WidgetResult {
        try call("POST", "/api/sim/widget", source, WidgetPair(session: session, lease: lease, appPath: appPath, bundleID: bundleID))
    }
    public func setOrientation(source: String, session: String, lease: String? = nil, orientation: String) throws {
        let _: OKBody = try call("POST", "/api/sim/orientation", source, OrientationPair(session: session, lease: lease, orientation: orientation))
    }
    public func displayInfo(source: String, session: String, lease: String? = nil) throws -> Data {
        try send("GET", "/api/sessions/\(session.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? session)/displays\(query(lease))", source, Optional<String>.none).body
    }
    public func biometrics(source: String, session: String, lease: String? = nil, kind: String, match: Bool) throws {
        let _: OKBody = try call("POST", "/api/sim/biometrics", source, BiometricPair(session: session, lease: lease, kind: kind, match: match))
    }
    public func memoryWarning(source: String, session: String, lease: String? = nil, pid: Int) throws {
        let _: OKBody = try call("POST", "/api/sim/memory-warning", source, MemoryPair(session: session, lease: lease, pid: pid))
    }
    public func slim(source: String, session: String, lease: String? = nil, mode: String, except: [String], keep: [String]) throws -> Session {
        let path = mode == "off" ? "/api/slim/off" : "/api/slim/on"
        return try call("POST", path, source, SlimPair(session: session, lease: lease, mode: mode, except: except, keep: keep))
    }

    private func call<T: Decodable>(_ method: String, _ path: String, _ source: String, _ body: Encodable?) throws -> T {
        let reply = try send(method, path, source, body)
        do {
            let value = try JSONDecoder().decode(T.self, from: reply.body)
            // Version 0.2 shows the leases to everybody.
            if var pruned = value as? PruneResult {
                pruned.fleet = pruned.fleet.shown(to: source)
                return pruned as? T ?? value
            }
            return (value as? Fleet)?.shown(to: source) as? T ?? value
        } catch {
            throw PoolError.failed("decode \(path): \(error.localizedDescription) \(String(data: reply.body, encoding: .utf8) ?? "")")
        }
    }

    private func query(_ lease: String?) -> String {
        lease.map { "?lease=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") } ?? ""
    }

    private var lastKey: String? {
        get { lock.lock(); defer { lock.unlock() }; return key }
        set { lock.lock(); key = newValue; lock.unlock() }
    }

    /// A pool has a new key after each start. It refuses a wrong one before it
    /// does anything, so asking again is safe.
    private func send(_ method: String, _ path: String, _ source: String, _ body: Encodable?) throws -> (status: Int, body: Data) {
        let known = lastKey
        do {
            return try exchange(method, path, source, body, key: known)
        } catch let refused as KeyRefused {
            for key in PoolDiscovery.keys(for: base, directory: directory) where key != known {
                do {
                    let reply = try exchange(method, path, source, body, key: key)
                    lastKey = key
                    return reply
                } catch is KeyRefused { continue }
            }
            throw PoolError.failed(refused.message)
        }
    }

    private struct KeyRefused: Error { var message: String }

    private func exchange(_ method: String, _ path: String, _ source: String, _ body: Encodable?, key: String?) throws -> (status: Int, body: Data) {
        let root = base.absoluteString.hasSuffix("/") ? String(base.absoluteString.dropLast()) : base.absoluteString
        guard let absolute = URL(string: root + path) else {
            throw PoolError.invalid("bad daemon url \(root)\(path)")
        }
        var request = URLRequest(url: absolute)
        request.httpMethod = method
        request.setValue(source, forHTTPHeaderField: "X-AlpineSimPool-Source")
        if let key { request.setValue(key, forHTTPHeaderField: keyHeader) }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        var data = Data()
        var response: URLResponse?
        var failure: Error?
        let task = session.dataTask(with: request) { payload, reply, error in
            data = payload ?? Data()
            response = reply
            failure = error
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let failure {
            if (failure as? URLError)?.code == .cannotConnectToHost {
                throw PoolError.failed("the pool is not running at \(root); press Start Pool in the AlpineSimPool app, call pool_start or run: alpinesimpool start")
            }
            throw PoolError.failed("\(failure.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status >= 400 {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data).error) ?? "HTTP \(status)"
            if status == 401 { throw KeyRefused(message: message) }
            throw mapped(status, message)
        }
        if status == 0 { throw PoolError.failed("no HTTP response from \(absolute)") }
        return (status, data)
    }

    private func mapped(_ status: Int, _ message: String) -> Error {
        switch status {
        case 404: return PoolError.notFound
        case 409: return message.lowercased().contains("widget") ? PoolError.widgetsDisabled(message) : PoolError.exhausted
        case 400: return PoolError.invalid(message)
        default: return PoolError.failed(message)
        }
    }
}

private struct EmptyBody: Encodable {}
private struct OKBody: Decodable { var ok: Bool? }
private struct ErrorBody: Decodable { var error: String }
private struct StringPair: Encodable { var session: String; var lease: String?; var appPath: String }
private struct BundlePair: Encodable { var session: String; var lease: String?; var bundleID: String }
private struct URLPair: Encodable { var session: String; var lease: String?; var url: String }
private struct WidgetPair: Encodable { var session: String; var lease: String?; var appPath: String; var bundleID: String }
private struct OrientationPair: Encodable { var session: String; var lease: String?; var orientation: String }
private struct BiometricPair: Encodable { var session: String; var lease: String?; var kind: String; var match: Bool }
private struct MemoryPair: Encodable { var session: String; var lease: String?; var pid: Int }
private struct SlimPair: Encodable { var session: String; var lease: String?; var mode: String; var except: [String]; var keep: [String] }

private struct AnyEncodable: Encodable {
    let value: Encodable
    init(_ value: Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
