// The link between the two Macs (docs/MIRRORING.md): Network.framework TCP on MirrorWire.port, the
// frames of MirrorProtocol.swift, a ping every 2 s, and the `tailscale` command line tool for this
// Mac's addresses, its login and the other Macs on the tailnet.
//
// Sharing Mac (MirrorServer): listens only on this Mac's Tailscale addresses, never on 0.0.0.0;
// without a working `tailscale` it does not listen at all. Each connection is let in only when
// `tailscale whois` names the same login as this Mac's own.
// Viewing Mac (MirrorClient): asks every online Mac of the tailnet for its hello, keeps the ones
// that share, links to the one picked (MirrorConfig.peer) and reconnects after 1, 2, 5, 10 s, then
// every 10 s. Everything runs on the link's own queue; nothing here touches the main thread
// except the callbacks that say so.
import Foundation
import Network

/// A value shared between queues.
final class Locked<T> {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    var get: T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    @discardableResult func update<R>(_ change: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return change(&value) }
}

// MARK: Tailscale

/// The `tailscale` command line tool of the Tailscale app the Macs already have. Every call
/// blocks (at most `timeout` seconds) and must run off the main thread.
enum Tailscale {
    static let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
    static let timeout: TimeInterval = 5

    struct Peer: Equatable {
        var name: String        // as Tailscale shows it, e.g. "Younghun’s Mac mini"
        var host: String        // its Tailscale address (IPv4 first)
        var os: String
        var online: Bool
        var login = ""          // the node owner's login: only the same login as this Mac's is linked
    }

    struct Status: Equatable {
        var running = false
        var ips: [String] = []  // this Mac's Tailscale addresses
        var login = ""          // this Mac's user, e.g. someone@example.com
        var name = ""
        var peers: [Peer] = []
    }

    enum Failure: Error, Equatable { case missing, failed, notRunning }

    /// Tests point this at a script of their own (AIFACE_TAILSCALE).
    static var executable: String? {
        if let path = ProcessInfo.processInfo.environment["AIFACE_TAILSCALE"] {
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func run(_ args: [String], timeout: TimeInterval = timeout) -> Result<Data, Failure> {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard let path = executable else { return .failure(.missing) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        // Tailscale.app's binary acts as the CLI only when it sees TERM or TAILSCALE_BE_CLI; an app
        // started from Finder has neither, and the binary then tries to start a second GUI and fails.
        var env = ProcessInfo.processInfo.environment
        env["TAILSCALE_BE_CLI"] = "1"
        if env["TERM"] == nil { env["TERM"] = "dumb" }
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return .failure(.missing) }
        let data = Locked(Data())
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            data.set(out.fileHandleForReading.readDataToEndOfFile())
            read.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            try? out.fileHandleForReading.close()
            return .failure(.failed)
        }
        guard read.wait(timeout: .now() + 1) == .success, process.terminationStatus == 0 else { return .failure(.failed) }
        return .success(data.get)
    }

    static func status() -> Result<Status, Failure> {
        switch run(["status", "--json"]) {
        case .failure(let f): return .failure(f)
        case .success(let data):
            guard let s = parseStatus(data) else { return .failure(.failed) }
            return s.running ? .success(s) : .failure(.notRunning)
        }
    }

    /// The login of the user owning the Tailscale node at `ip`, nil when unknown.
    static func whois(_ ip: String) -> String? {
        guard case .success(let data) = run(["whois", "--json", ip]) else { return nil }
        return parseWhois(data)
    }

    static func parseStatus(_ data: Data) -> Status? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var s = Status()
        s.running = o["BackendState"] as? String == "Running"
        let me = o["Self"] as? [String: Any] ?? [:]
        s.ips = (me["TailscaleIPs"] as? [String] ?? []).filter(isTailscaleAddress)
        s.name = name(me)
        if let uid = me["UserID"] as? NSNumber, let users = o["User"] as? [String: Any],
           let user = users[uid.stringValue] as? [String: Any] {
            s.login = user["LoginName"] as? String ?? ""
        }
        let users = o["User"] as? [String: Any] ?? [:]
        for case let p as [String: Any] in (o["Peer"] as? [String: Any] ?? [:]).values {
            let ips = (p["TailscaleIPs"] as? [String] ?? []).filter(isTailscaleAddress)
            guard let host = ips.first(where: { !$0.contains(":") }) ?? ips.first else { continue }
            let owner = (p["UserID"] as? NSNumber).flatMap { users[$0.stringValue] as? [String: Any] }
            s.peers.append(Peer(name: name(p), host: host, os: p["OS"] as? String ?? "", online: p["Online"] as? Bool ?? false,
                                login: owner?["LoginName"] as? String ?? ""))
        }
        s.peers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return s
    }

    static func parseWhois(_ data: Data) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let login = (o["UserProfile"] as? [String: Any])?["LoginName"] as? String, !login.isEmpty else { return nil }
        return login
    }

    /// HostName, or the first part of the DNS name for devices that report "localhost".
    private static func name(_ node: [String: Any]) -> String {
        let host = (node["HostName"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if !host.isEmpty && host != "localhost" { return String(host.prefix(100)) }
        let dns = node["DNSName"] as? String ?? ""
        return String((dns.split(separator: ".").first.map(String.init) ?? host).prefix(100))
    }

    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48: the addresses Tailscale gives out.
    static func isTailscaleAddress(_ text: String) -> Bool {
        let ip = text.split(separator: "%").first.map(String.init) ?? text
        if let v4 = IPv4Address(ip) {
            let b = [UInt8](v4.rawValue)
            return b[0] == 100 && b[1] & 0xC0 == 64
        }
        if let v6 = IPv6Address(ip) {
            return [UInt8](v6.rawValue).prefix(6) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        }
        return false
    }

    /// One line for the Mirroring tab.
    static func text(_ f: Failure) -> String {
        switch f {
        case .missing: return L("Tailscale was not found: mirroring needs the Tailscale app.")
        case .failed: return L("Tailscale did not answer: mirroring waits for it.")
        case .notRunning: return L("Tailscale is not connected: mirroring waits for it.")
        }
    }
}

// MARK: One connection

/// One TCP connection of the link: frames in and out, limits, ping and latency. Its callbacks
/// run on the queue it was made with; `send` and `close` may be called from any thread.
final class MirrorConnection {
    enum Role: String { case share, view, ai }

    let host: String
    var device = ""
    var role: Role?
    /// Seconds without a byte from the other end before the connection counts as lost.
    var idleLimit: TimeInterval = 10
    var onReady: (() -> Void)?
    var onMessage: ((MirrorKind, [String: Any], Data) -> Void)?
    var onClose: ((String) -> Void)?
    var onLatency: ((Int) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let accepts: Set<MirrorKind>
    private var parser = MirrorWire.Parser()
    private let lock = NSLock()
    private var queuedBytes = 0
    private var closed = false
    private var inputs = (second: 0, count: 0)
    private var lastHeard = Date()
    private var pinger: DispatchSourceTimer?

    init(_ connection: NWConnection, host: String, queue: DispatchQueue, accepts: Set<MirrorKind>) {
        self.connection = connection
        self.host = host
        self.queue = queue
        self.accepts = accepts
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    /// Bytes handed to the network and not yet sent: the video waits while this is high.
    var queued: Int { lock.lock(); defer { lock.unlock() }; return queuedBytes }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lastHeard = Date()
                self.startPinging()
                self.receive()
                self.onReady?()
            case .waiting: self.closeNow("unreachable")
            case .failed: self.closeNow("failed")
            case .cancelled: self.closeNow("cancelled")
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ kind: MirrorKind, json: [String: Any]) { send(kind, MirrorWire.frame(kind, json: json)) }

    func send(_ kind: MirrorKind, payload: Data) { send(kind, MirrorWire.frame(kind, payload)) }

    private func send(_ kind: MirrorKind, _ frame: Data) {
        let n = frame.count
        lock.lock()
        if closed { lock.unlock(); return }
        queuedBytes += n
        lock.unlock()
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.lock.lock()
            self.queuedBytes -= n
            self.lock.unlock()
            if error != nil { self.queue.async { self.closeNow("send failed") } }
        })
    }

    func close(_ reason: String) { queue.async { self.closeNow(reason) } }

    private func closeNow(_ reason: String) {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        pinger?.cancel()
        pinger = nil
        if case .ready = connection.state {
            let connection = self.connection
            connection.send(content: MirrorWire.frame(.bye, json: ["reason": reason]), completion: .contentProcessed { _ in connection.cancel() })
            queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
        } else {
            connection.cancel()
        }
        let done = onClose
        onClose = nil
        onMessage = nil
        onReady = nil
        done?(reason)
    }

    private func startPinging() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastHeard) > self.idleLimit { self.closeNow("timeout"); return }
            self.send(.ping, json: ["t": Date().timeIntervalSince1970 * 1000])
        }
        timer.resume()
        pinger = timer
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.lastHeard = Date()
                let frames: [(MirrorKind, Data)]
                do { frames = try self.parser.feed(data) } catch {
                    self.closeNow(error as? MirrorWireError == .unknownKind ? "unknown kind" : "frame too large")
                    return
                }
                for (kind, payload) in frames where !self.handle(kind, payload) { return }
            }
            if complete { self.closeNow("closed"); return }
            if error != nil { self.closeNow("receive failed"); return }
            self.receive()
        }
    }

    /// false: the connection was closed.
    private func handle(_ kind: MirrorKind, _ payload: Data) -> Bool {
        guard accepts.contains(kind) else { closeNow("unexpected kind \(kind.rawValue)"); return false }
        var object: [String: Any] = [:]
        if kind != .video {
            guard let o = try? MirrorWire.object(payload) else { closeNow("bad payload"); return false }
            object = o
        }
        switch kind {
        case .input:
            let second = Int(Date().timeIntervalSince1970)
            if inputs.second != second { inputs = (second, 0) }
            inputs.count += 1
            if inputs.count > MirrorWire.maxInputsPerSecond { closeNow("too many inputs"); return false }
        case .windows:
            guard let list = object["windows"] as? [Any], list.count <= MirrorWire.maxWindows else {
                closeNow("too many windows"); return false
            }
        case .ping:
            let t = (object["t"] as? NSNumber)?.doubleValue ?? 0
            if object["echo"] as? Bool == true {
                if t > 0 { onLatency?(max(0, Int((Date().timeIntervalSince1970 * 1000 - t).rounded()))) }
            } else {
                send(.ping, json: ["t": t, "echo": true])
            }
            return true
        case .bye:
            closeNow((object["reason"] as? String).map { "bye: " + $0.prefix(100) } ?? "bye")
            return false
        default: break
        }
        onMessage?(kind, object, payload)
        return !isClosed
    }
}

// MARK: Sharing Mac

/// Listens on this Mac's Tailscale addresses only and lets in only the same Tailscale login.
final class MirrorServer {
    static let accepts: Set<MirrorKind> = [.hello, .keyframeRequest, .input, .aiCall, .ping, .bye]
    static let maxConnections = 16

    let queue = DispatchQueue(label: "local.aiface.mirror-server")
    /// Main thread: the problem to show ("" once it listens).
    var onProblem: ((String) -> Void)?
    /// Server queue: a peer said hello (its role and device are set); the owner answers.
    var onHello: ((MirrorConnection, [String: Any]) -> Void)?
    var onMessage: ((MirrorConnection, MirrorKind, [String: Any], Data) -> Void)?
    var onClosed: ((MirrorConnection) -> Void)?

    private let whoisQueue = DispatchQueue(label: "local.aiface.mirror-whois", attributes: .concurrent)
    private var listeners: [NWListener] = []
    private var addresses: [String] = []
    private var login = ""
    private var connections: [ObjectIdentifier: MirrorConnection] = [:]
    private var whois: [String: (login: String?, at: Date)] = [:]
    private var checking = 0
    private var stopped = true
    private var next: DispatchWorkItem?
    private var problem: String?

    func start() {
        queue.async {
            guard self.stopped else { return }
            self.stopped = false
            self.setUp()
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            next?.cancel()
            next = nil
            for l in listeners { l.cancel() }
            listeners.removeAll()
            addresses.removeAll()
            for c in connections.values { c.close("stopped") }
        }
    }

    var peers: [MirrorConnection] { queue.sync { Array(connections.values) } }

    /// Reads Tailscale's state, (re)listens when this Mac's addresses changed, and looks again
    /// in a minute (10 s while something is wrong).
    private func setUp() {
        guard !stopped else { return }
        switch Tailscale.status() {
        case .failure(let f):
            stopListening()
            report(Tailscale.text(f))
            later(10)
        case .success(let s):
            guard !s.ips.isEmpty, !s.login.isEmpty else {
                stopListening()
                report(Tailscale.text(.notRunning))
                later(10)
                return
            }
            login = s.login
            if s.ips.sorted() != addresses.sorted() || listeners.isEmpty {
                stopListening()
                listen(on: s.ips)
            }
            later(60)
        }
    }

    private func later(_ seconds: TimeInterval) {
        next?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.setUp() }
        next = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func report(_ text: String) {
        guard text != problem else { return }
        problem = text
        DispatchQueue.main.async { self.onProblem?(text) }
    }

    private func stopListening() {
        for l in listeners { l.cancel() }
        listeners.removeAll()
        addresses.removeAll()
    }

    /// A listener bound to one address (never "any address").
    static func listener(on ip: String, port: UInt16) throws -> NWListener {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        return try NWListener(using: params)
    }

    private func listen(on ips: [String]) {
        var failed = false
        for ip in ips where Tailscale.isTailscaleAddress(ip) {
            do {
                let l = try Self.listener(on: ip, port: MirrorWire.port)
                l.newConnectionHandler = { [weak self] c in self?.accept(c) }
                l.stateUpdateHandler = { [weak self] state in
                    guard let self, !self.stopped else { return }
                    if case .failed = state {
                        self.stopListening()
                        self.report(String(format: L("Could not listen on port %d: %@"), Int(MirrorWire.port), "\(state)"))
                        self.later(10)
                    }
                }
                l.start(queue: queue)
                listeners.append(l)
            } catch { failed = true }
        }
        addresses = listeners.isEmpty ? [] : ips
        if listeners.isEmpty || failed {
            report(String(format: L("Could not listen on port %d: %@"), Int(MirrorWire.port), ips.joined(separator: ", ")))
            if listeners.isEmpty { later(10) }
        } else {
            report("")
        }
    }

    static func address(_ endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        let text: String
        switch host {
        case .ipv4(let a): text = "\(a)"
        case .ipv6(let a): text = "\(a)"
        case .name(let n, _): text = n
        @unknown default: return nil
        }
        return text.split(separator: "%").first.map(String.init)
    }

    /// Only Tailscale peers, and only after `tailscale whois` named this Mac's own login.
    private func accept(_ c: NWConnection) {
        guard !stopped, let ip = Self.address(c.endpoint), Tailscale.isTailscaleAddress(ip),
              connections.count < Self.maxConnections, checking < 8 else { c.cancel(); return }
        if let known = whois[ip], Date().timeIntervalSince(known.at) < 60 {
            if let who = known.login, who == login { open(c, ip) } else { c.cancel() }
            return
        }
        checking += 1
        whoisQueue.async { [weak self] in
            let who = Tailscale.whois(ip)
            self?.queue.async {
                guard let self else { c.cancel(); return }
                self.checking -= 1
                self.whois[ip] = (who, Date())
                guard !self.stopped, let who, !self.login.isEmpty, who == self.login else { c.cancel(); return }
                self.open(c, ip)
            }
        }
    }

    private func open(_ nw: NWConnection, _ ip: String) {
        let c = MirrorConnection(nw, host: ip, queue: queue, accepts: Self.accepts)
        let key = ObjectIdentifier(c)
        connections[key] = c
        c.idleLimit = 15
        c.onMessage = { [weak self, weak c] kind, object, payload in
            guard let self, let c else { return }
            if kind == .hello {
                guard c.role == nil, let role = (object["role"] as? String).flatMap(MirrorConnection.Role.init),
                      role != .share else { c.close("bad hello"); return }
                c.role = role
                c.device = String((object["device"] as? String ?? ip).prefix(100))
                c.idleLimit = role == .ai ? 120 : 10   // the Python side does not ping
                self.onHello?(c, object)
                return
            }
            guard let role = c.role else { c.close("no hello"); return }
            if role == .ai && ![.aiCall, .ping].contains(kind) { c.close("not for ai"); return }
            self.onMessage?(c, kind, object, payload)
        }
        c.onClose = { [weak self, weak c] _ in
            guard let self else { return }
            self.connections[key] = nil
            if let c { self.onClosed?(c) }
        }
        queue.asyncAfter(deadline: .now() + 10) { [weak c] in
            if let c, c.role == nil { c.close("no hello") }
        }
        c.start()
    }
}

// MARK: Viewing Mac

/// Finds the sharing Macs on the tailnet and keeps one link to the one picked.
final class MirrorClient {
    static let accepts: Set<MirrorKind> = [.hello, .windows, .video, .unread, .state, .aiResult, .ping, .bye]
    static let backoff: [TimeInterval] = [1, 2, 5, 10]   // then every 10 s
    static let probeTime: TimeInterval = 4

    let queue = DispatchQueue(label: "local.aiface.mirror-client")
    var hello: () -> [String: Any] = { [:] }
    /// Main thread: the sharing Macs found (names) and the problem to show.
    var onPeers: (([String]) -> Void)?
    var onProblem: ((String) -> Void)?
    /// Client queue: linked (the connection, the peer and its hello), lost, a message.
    var onLinked: ((MirrorConnection, Tailscale.Peer, [String: Any]) -> Void)?
    var onLost: ((String) -> Void)?
    var onMessage: ((MirrorKind, [String: Any], Data) -> Void)?
    var onLatency: ((Int) -> Void)?

    private var preferred = ""
    private var active: MirrorConnection?
    private var activePeer = ""
    private var probes: [MirrorConnection] = []
    private var attempt = 0
    private var stopped = true
    private var searching = false
    private var next: DispatchWorkItem?

    func start(preferred: String) {
        queue.async {
            guard self.stopped else { return }
            self.stopped = false
            self.preferred = preferred
            self.discover()
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            next?.cancel()
            next = nil
            for p in probes { p.close("stopped") }
            probes.removeAll()
            active?.close("stopped")
            active = nil
        }
    }

    /// The Mac picked in the Mirroring tab: switch when linked to another one.
    func prefer(_ name: String) {
        queue.async {
            guard name != self.preferred else { return }
            self.preferred = name
            if let a = self.active, !name.isEmpty, self.activePeer != name { a.close("switching") }
        }
    }

    func send(_ kind: MirrorKind, json: [String: Any]) {
        queue.async { self.active?.send(kind, json: json) }
    }

    private func later() {
        guard !stopped else { return }
        let delay = Self.backoff[min(attempt, Self.backoff.count - 1)]
        attempt += 1
        next?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.discover() }
        next = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func problem(_ text: String) { DispatchQueue.main.async { self.onProblem?(text) } }

    private func discover() {
        guard !stopped, active == nil, !searching else { return }
        let status: Tailscale.Status
        switch Tailscale.status() {
        case .failure(let f): problem(Tailscale.text(f)); later(); return
        case .success(let s): status = s
        }
        // Only the user's own Macs: a node shared in from another account never gets the mirror's
        // input or the AIs' KakaoTalk calls, whatever it answers.
        let macs = status.peers.filter { $0.online && $0.os == "macOS" && !status.login.isEmpty && $0.login == status.login }
        guard !macs.isEmpty else {
            DispatchQueue.main.async { self.onPeers?([]) }
            problem(L("No other Mac of yours is online on Tailscale."))
            later()
            return
        }
        searching = true
        var found: [(Tailscale.Peer, MirrorConnection, [String: Any])] = []
        var left = macs.count
        for peer in macs {
            let nw = NWConnection(host: NWEndpoint.Host(peer.host), port: NWEndpoint.Port(rawValue: MirrorWire.port)!, using: .tcp)
            let c = MirrorConnection(nw, host: peer.host, queue: queue, accepts: Self.accepts)
            c.device = peer.name
            probes.append(c)
            var done = false
            let finish: ([String: Any]?) -> Void = { [weak self] hello in
                guard let self, !done else { return }
                done = true
                if let hello { found.append((peer, c, hello)) } else { c.close("not sharing") }
                left -= 1
                if left == 0 { self.decide(found) }
            }
            c.onReady = { [weak self, weak c] in c?.send(.hello, json: self?.hello() ?? [:]) }
            c.onMessage = { kind, object, _ in
                if kind == .hello { finish(object["role"] as? String == "share" ? object : nil) }
            }
            c.onClose = { _ in finish(nil) }
            queue.asyncAfter(deadline: .now() + Self.probeTime) { finish(nil) }
            c.start()
        }
    }

    private func decide(_ found: [(Tailscale.Peer, MirrorConnection, [String: Any])]) {
        searching = false
        probes.removeAll()
        let live = found.filter { !$0.1.isClosed }
        let names = live.map { $0.0.name }
        DispatchQueue.main.async { self.onPeers?(names) }
        guard !stopped, let pick = live.first(where: { $0.0.name == preferred }) ?? live.first else {
            for f in live { f.1.close("stopped") }
            if !stopped {
                problem(L("No Mac shares KakaoTalk: set the other Mac's role to Share."))
                later()
            }
            return
        }
        for f in live where f.1 !== pick.1 { f.1.close("not picked") }
        let (peer, c, hello) = pick
        active = c
        activePeer = peer.name
        attempt = 0
        c.idleLimit = 10
        c.device = String((hello["device"] as? String ?? peer.name).prefix(100))
        c.role = .share
        c.onMessage = { [weak self] kind, object, payload in
            if kind != .hello { self?.onMessage?(kind, object, payload) }
        }
        c.onLatency = { [weak self] ms in self?.onLatency?(ms) }
        c.onClose = { [weak self, weak c] reason in
            guard let self, let c, c === self.active else { return }
            self.active = nil
            self.onLost?(reason)
            self.later()
        }
        problem("")
        onLinked?(c, peer, hello)
        c.send(.keyframeRequest, json: ["id": 0])   // everything: windows, state, unread, a keyframe of each window
    }
}
