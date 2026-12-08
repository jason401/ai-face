// Checks of the mirroring link, video and input rules without a second Mac (tests/test_mirror.py).
// Built with MirrorProtocol, MirrorLink, MirrorEncoder, MirrorInput, API and Deployment.
//   check           everything below; prints "mirror checks: OK"
//   serve <port>    a sharing Mac's link on 127.0.0.1:<port> that answers ai_call with an echo,
//                   for the Python side (mirror_access.forward); prints "serving" and runs 60 s
import CoreMedia
import Foundation
import Network
import VideoToolbox

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL (line \(line)): \(what)") }
}

/// Runs the main run loop until `done` or `seconds` pass.
func wait(_ seconds: TimeInterval, until done: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
}

func background<T>(_ body: @escaping () -> T) -> T {
    let out = Locked<T?>(nil)
    DispatchQueue.global().async { out.set(body()) }
    wait(30) { out.get != nil }
    return out.get!
}

func script(_ body: String) -> String {
    let path = NSTemporaryDirectory() + "fake-tailscale-\(UUID().uuidString).sh"
    try! ("#!/bin/sh\n" + body).write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o755)
    return path
}

// MARK: Tailscale

func checkTailscale() {
    let status = """
    {"BackendState":"Running","Self":{"HostName":"Younghun’s Mac mini","DNSName":"mini.tail.ts.net.","OS":"macOS",
     "TailscaleIPs":["100.98.120.78","fd7a:115c:a1e0::9f36:784f"],"UserID":3279983913073090,"Online":true},
     "User":{"3279983913073090":{"LoginName":"someone@example.com"}},
     "Peer":{"a":{"HostName":"localhost","DNSName":"iphone.tail.ts.net.","OS":"iOS","TailscaleIPs":["100.70.20.58"],"Online":true},
             "b":{"HostName":"Younghun’s MacBook Pro","OS":"macOS","TailscaleIPs":["fd7a:115c:a1e0::d501:b6e2","100.113.182.40"],"Online":true},
             "c":{"HostName":"Old Mac","OS":"macOS","TailscaleIPs":["100.100.1.1"],"Online":false},
             "d":{"HostName":"Odd","OS":"macOS","TailscaleIPs":["10.0.0.5"],"Online":true}}}
    """
    let s = Tailscale.parseStatus(Data(status.utf8))
    expect(s?.running == true, "running")
    expect(s?.login == "someone@example.com", "login from User[Self.UserID]")
    expect(s?.ips == ["100.98.120.78", "fd7a:115c:a1e0::9f36:784f"], "own addresses")
    expect(s?.peers.map(\.name) == ["iphone", "Old Mac", "Younghun’s MacBook Pro"], "peers without a Tailscale address are left out: \(s?.peers.map(\.name) ?? [])")
    expect(s?.peers.first { $0.name == "Younghun’s MacBook Pro" }?.host == "100.113.182.40", "IPv4 first")
    expect(Tailscale.parseStatus(Data("{\"BackendState\":\"Stopped\"}".utf8))?.running == false, "stopped")
    expect(Tailscale.parseWhois(Data("{\"UserProfile\":{\"LoginName\":\"a@b.c\"}}".utf8)) == "a@b.c", "whois login")
    expect(Tailscale.parseWhois(Data("{\"UserProfile\":{}}".utf8)) == nil, "whois without login")
    for ip in ["100.64.0.1", "100.127.255.254", "100.98.120.78", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ab12::9f36:784f"] {
        expect(Tailscale.isTailscaleAddress(ip), "\(ip) is Tailscale's")
    }
    for ip in ["0.0.0.0", "127.0.0.1", "100.63.255.255", "100.128.0.1", "192.168.1.2", "::", "::1", "fd7a:115c:a1e1::1", "fe80::1", "x"] {
        expect(!Tailscale.isTailscaleAddress(ip), "\(ip) is not Tailscale's")
    }

    // The CLI: missing, hanging (stopped after the time limit), answering.
    setenv("AIFACE_TAILSCALE", "/nonexistent/tailscale", 1)
    expect(background { Tailscale.status() } == .failure(.missing), "missing CLI")
    setenv("AIFACE_TAILSCALE", script("sleep 20\n"), 1)
    let started = Date()
    expect(background { Tailscale.run(["status", "--json"], timeout: 1) } == .failure(.failed), "hanging CLI")
    expect(Date().timeIntervalSince(started) < 4, "stopped after its time limit")
    setenv("AIFACE_TAILSCALE", script("[ \"$1\" = whois ] && echo '{\"UserProfile\":{\"LoginName\":\"x@y.z\"}}'\n"), 1)
    expect(background { Tailscale.whois("100.64.0.9") } == "x@y.z", "whois through the CLI")

    // The server never listens without Tailscale addresses (never on 0.0.0.0 or loopback).
    for (fake, what) in [("/nonexistent/tailscale", "no CLI"),
                         (script("echo '{\"BackendState\":\"Running\",\"Self\":{\"TailscaleIPs\":[\"127.0.0.1\",\"0.0.0.0\"],\"UserID\":1},\"User\":{\"1\":{\"LoginName\":\"a@b\"}}}'\n"), "no Tailscale address")] {
        setenv("AIFACE_TAILSCALE", fake, 1)
        let server = MirrorServer()
        var problem = ""
        server.onProblem = { problem = $0 }
        server.start()
        wait(8) { !problem.isEmpty }
        expect(!problem.isEmpty, "\(what): a problem is shown")
        let refused = Locked<Bool?>(nil)
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: MirrorWire.port)!, using: .tcp)
        c.stateUpdateHandler = { s in
            if case .ready = s { refused.set(false) }
            if case .waiting = s { refused.set(true) }
            if case .failed = s { refused.set(true) }
        }
        c.start(queue: .global())
        wait(5) { refused.get != nil }
        expect(refused.get == true, "\(what): nothing listens on 127.0.0.1:\(MirrorWire.port)")
        c.cancel()
        server.stop()
    }
    unsetenv("AIFACE_TAILSCALE")
}

// MARK: The connection

final class Pair {
    let server: NWListener
    var near: MirrorConnection!     // the client side
    var far: MirrorConnection?      // the server side
    var farClosed: String?
    var nearClosed: String?
    var farMessages: [(MirrorKind, [String: Any])] = []
    var nearMessages: [(MirrorKind, [String: Any])] = []
    let queue = DispatchQueue(label: "pair")
    let port: UInt16

    init(serverAccepts: Set<MirrorKind>, clientAccepts: Set<MirrorKind>) {
        var listener: NWListener?
        var p: UInt16 = 0
        for _ in 0..<20 where listener == nil {
            p = UInt16.random(in: 49_200...60_000)
            listener = try? MirrorServer.listener(on: "127.0.0.1", port: p)
        }
        server = listener!
        port = p
        let queue = self.queue
        server.newConnectionHandler = { [weak self] nw in
            let c = MirrorConnection(nw, host: "127.0.0.1", queue: queue, accepts: serverAccepts)
            c.onMessage = { [weak self] k, o, _ in DispatchQueue.main.async { self?.farMessages.append((k, o)) } }
            c.onClose = { [weak self] r in DispatchQueue.main.async { self?.farClosed = r } }
            c.start()
            DispatchQueue.main.async { self?.far = c }
        }
        var ready = false
        server.stateUpdateHandler = { s in if case .ready = s { DispatchQueue.main.async { ready = true } } }
        server.start(queue: queue)
        wait(5) { ready }
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        near = MirrorConnection(nw, host: "127.0.0.1", queue: queue, accepts: clientAccepts)
        near.onMessage = { [weak self] k, o, _ in DispatchQueue.main.async { self?.nearMessages.append((k, o)) } }
        near.onClose = { [weak self] r in DispatchQueue.main.async { self?.nearClosed = r } }
        var open = false
        near.onReady = { DispatchQueue.main.async { open = true } }
        near.start()
        wait(5) { open && far != nil }
    }

    func finish() {
        near.close("done")
        far?.close("done")
        server.cancel()
    }
}

func checkConnection() {
    // hello both ways, ping and latency
    do {
        let pair = Pair(serverAccepts: MirrorServer.accepts, clientAccepts: MirrorClient.accepts)
        let listenerPort = pair.server.port?.rawValue
        expect(listenerPort == pair.port, "the listener is bound to the port asked for (\(String(describing: listenerPort)))")
        var latency: Int?
        pair.near.onLatency = { ms in DispatchQueue.main.async { latency = ms } }
        pair.near.send(.hello, json: ["v": 1, "role": "view", "device": "test"])
        pair.far?.send(.hello, json: ["v": 1, "role": "share", "device": "mini"])
        wait(5) { !pair.farMessages.isEmpty && !pair.nearMessages.isEmpty && latency != nil }
        expect(pair.farMessages.first?.0 == .hello && pair.farMessages.first?.1["role"] as? String == "view", "server got the hello")
        expect(pair.nearMessages.first?.1["device"] as? String == "mini", "client got the hello")
        expect(latency != nil && latency! < 1000, "latency from the ping: \(String(describing: latency))")
        expect(pair.nearClosed == nil && pair.farClosed == nil, "still open")
        pair.near.close("done")
        wait(3) { pair.farClosed != nil }
        pair.finish()
        expect(pair.farClosed == "bye: done", "closing says bye: \(String(describing: pair.farClosed))")
    }
    // unknown kind
    do {
        let pair = Pair(serverAccepts: MirrorServer.accepts, clientAccepts: MirrorClient.accepts)
        var raw = Data([0, 0, 0, 3, 99])
        raw.append(contentsOf: [0x7b, 0x7d])
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: pair.port)!, using: .tcp)
        _ = nw
        pair.near.send(.hello, json: ["role": "view"])
        // A frame of kind 99 written by hand through a second, plain connection.
        let plain = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: pair.port)!, using: .tcp)
        var before = pair.far
        plain.stateUpdateHandler = { s in if case .ready = s { plain.send(content: raw, completion: .idempotent) } }
        plain.start(queue: .global())
        wait(5) { pair.far !== before && pair.farClosed != nil }
        expect(pair.farClosed == "unknown kind", "unknown kind closes: \(String(describing: pair.farClosed))")
        before = nil
        plain.cancel()
        pair.finish()
    }
    // a kind this side does not take, input floods, too many windows, oversize JSON
    let cases: [(String, (MirrorConnection) -> Void, Bool, String)] = [
        ("video to the sharing Mac", { $0.send(.video, payload: Data(repeating: 1, count: 64)) }, true, "unexpected kind 3"),
        ("input flood", { c in for i in 0...MirrorWire.maxInputsPerSecond + 10 { c.send(.input, json: ["id": 1, "type": "scroll", "dy": i]) } }, true, "too many inputs"),
        ("oversize JSON", { $0.send(.aiCall, json: ["id": 1, "text": String(repeating: "x", count: MirrorWire.maxJSON + 10)]) }, true, "frame too large"),
        ("bad JSON", { $0.send(.aiCall, payload: Data("[1,2".utf8)) }, true, "bad payload"),
    ]
    for (what, send, _, reason) in cases {
        let pair = Pair(serverAccepts: MirrorServer.accepts, clientAccepts: MirrorClient.accepts)
        send(pair.near)
        wait(5) { pair.farClosed != nil }
        expect(pair.farClosed == reason, "\(what) closes with \(reason): \(String(describing: pair.farClosed))")
        pair.finish()
    }
    do {
        let pair = Pair(serverAccepts: MirrorClient.accepts, clientAccepts: MirrorClient.accepts)
        let many = (0...MirrorWire.maxWindows).map { ["id": $0 + 1, "x": 0, "y": 0, "w": 10, "h": 10] }
        pair.near.send(.windows, json: ["windows": many])
        wait(5) { pair.farClosed != nil }
        expect(pair.farClosed == "too many windows", "more than \(MirrorWire.maxWindows) windows closes: \(String(describing: pair.farClosed))")
        pair.finish()
    }
    do {   // the parser itself: split anywhere, limits
        var p = MirrorWire.Parser()
        let a = MirrorWire.frame(.ping, json: ["t": 1]), b = MirrorWire.frame(.video, Data(repeating: 7, count: 1000))
        let all = a + b
        var got: [(MirrorKind, Data)] = []
        for i in stride(from: 0, to: all.count, by: 7) { got += (try? p.feed(all.subdata(in: i..<min(i + 7, all.count)))) ?? [] }
        expect(got.map(\.0) == [.ping, .video] && got[1].1.count == 1000, "frames split anywhere come out whole")
        var q = MirrorWire.Parser()
        var big = UInt32(MirrorWire.maxFrame + 2).bigEndian
        var head = Data(bytes: &big, count: 4)
        head.append(MirrorKind.video.rawValue)
        expect((try? q.feed(head)) == nil, "a frame over 8 MB is refused before it arrives")
    }
}

// MARK: Video

func pixelBuffer(_ w: Int, _ h: Int, shade: UInt8) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    let b = pb!
    CVPixelBufferLockBaseAddress(b, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let yRow = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    for r in 0..<h { for c in 0..<w { y[r * yRow + c] = (r / 20 + c / 20) % 2 == 0 ? shade : 235 - shade / 2 } }
    let uv = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self)
    let uvRow = CVPixelBufferGetBytesPerRowOfPlane(b, 1)
    for r in 0..<(h / 2) { for c in 0..<w { uv[r * uvRow + c] = 128 } }
    CVPixelBufferUnlockBaseAddress(b, [])
    return b
}

func checkVideo() {
    let (w, h) = (642, 401)   // odd height: the encoder makes it even
    guard let encoder = MirrorEncoder(width: w, height: h) else { expect(false, "encoder"); return }
    expect(encoder.width == 642 && encoder.height == 400, "even size")
    let packets = Locked<[Data]>([])
    encoder.onFrame = { data, key in packets.update { $0.append(MirrorVideo.packet(id: 77, keyframe: key, avcc: data)) } }
    for i in 0..<6 {
        if i == 4 { encoder.requestKeyframe() }
        encoder.encode(pixelBuffer(w, h, shade: UInt8(16 + i * 20)), time: CMTime(value: CMTimeValue(i), timescale: 30))
    }
    wait(10) { packets.get.count == 6 }
    let list = packets.get
    expect(list.count == 6, "six frames encoded: \(list.count)")
    let flags = list.compactMap { MirrorVideo.parse($0)?.flags }
    expect(flags.first == 3, "the first frame is a keyframe with parameter sets")
    expect(flags.count == 6 && flags[4] == 3, "a requested keyframe comes: \(flags)")
    expect(flags.filter { $0 == 0 }.count >= 3, "the others are not keyframes: \(flags)")
    expect(list.allSatisfy { MirrorVideo.parse($0)?.id == 77 }, "the window id travels")

    // Decoded the way the viewing Mac does: parameter sets from the frame, then VideoToolbox.
    var format: CMVideoFormatDescription?
    var decoded = 0
    var size = CGSize.zero
    var session: VTDecompressionSession?
    for p in list {
        guard let (_, _, avcc) = MirrorVideo.parse(p), let (sample, f) = MirrorVideo.sample(avcc, format: format) else {
            expect(false, "frame turns into a sample"); continue
        }
        if session == nil || f != format {
            format = f
            let dims = CMVideoFormatDescriptionGetDimensions(f)
            size = CGSize(width: Int(dims.width), height: Int(dims.height))
            VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil,
                                         imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        }
        guard let session else { continue }
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, image != nil { decoded += 1 }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
    }
    expect(size == CGSize(width: 642, height: 400), "decoded size \(size)")
    expect(decoded == 6, "all frames decode: \(decoded)")
    expect(MirrorVideo.units(Data([0, 0, 0, 9, 1, 2])) == nil, "a NAL length past the end is refused")
    expect(MirrorVideo.sample(Data([0, 0, 0, 2, 0x41, 0]), format: nil) == nil, "a frame before any parameter set is refused")
    encoder.invalidate()
}

// MARK: Input rules

func checkInput() {
    expect(MirrorInput.blocked(key: 12, mods: ["cmd"], kind: "chat"), "⌘Q")
    expect(MirrorInput.blocked(key: 4, mods: ["cmd"], kind: "chat"), "⌘H")
    expect(MirrorInput.blocked(key: 48, mods: ["cmd"], kind: "chat"), "⌘Tab")
    expect(MirrorInput.blocked(key: 49, mods: ["cmd"], kind: "chat"), "⌘Space")
    expect(MirrorInput.blocked(key: 53, mods: ["cmd", "opt"], kind: "chat"), "⌘⌥Esc")
    expect(MirrorInput.blocked(key: 13, mods: ["cmd"], kind: "main"), "⌘W on the main window")
    expect(MirrorInput.blocked(key: 122, mods: [], kind: "chat"), "F1")
    expect(MirrorInput.blocked(key: 300, mods: [], kind: "chat"), "not a key")
    for (key, mods) in [(36, Set<String>()), (51, []), (123, ["shift"]), (8, ["cmd"]), (9, ["cmd"]), (0, ["cmd"]), (53, []), (13, ["cmd"])] {
        expect(!MirrorInput.blocked(key: key, mods: mods, kind: "chat"), "key \(key) \(mods) goes")
    }
    let frame = CGRect(x: 2000, y: 100, width: 400, height: 600)
    expect(MirrorInput.point(["x": 10, "y": 20], in: frame) == CGPoint(x: 2010, y: 120), "window points to the screen")
    expect(MirrorInput.point(["x": 401, "y": 20], in: frame) == nil, "outside the window is dropped")
    expect(MirrorInput.point(["x": -5, "y": 20], in: frame) == nil, "left of the window is dropped")
    expect(MirrorInput.point(["x": 900, "y": -50], in: frame, clamp: true) == CGPoint(x: 2399, y: 101), "a drag outside stays on the edge")
    expect(MirrorInput.point(["x": "a", "y": 1], in: frame) == nil, "no number")
    expect(MirrorInput.flags(["cmd", "shift"]) == [.maskCommand, .maskShift], "modifier flags")
}

// MARK: Serve (for the Python side)

func serve(_ port: UInt16) {
    let queue = DispatchQueue(label: "serve")
    var keep: [MirrorConnection] = []
    let listener = try! MirrorServer.listener(on: "127.0.0.1", port: port)
    listener.newConnectionHandler = { nw in
        let c = MirrorConnection(nw, host: "127.0.0.1", queue: queue, accepts: MirrorServer.accepts)
        c.idleLimit = 120
        c.onMessage = { [unowned c] kind, o, _ in
            switch kind {
            case .hello:
                c.send(.hello, json: ["v": 1, "role": "share", "device": "check", "apps": ["kakao"], "allowed_ais": ["claude"], "state": "ready"])
                c.send(.ping, json: ["t": 1])   // the Python side skips what it does not wait for
            case .aiCall:
                let agent = o["agent"] as? String ?? ""
                if agent == "nobody" {
                    c.send(.aiResult, json: ["id": o["id"] ?? 0, "status": 403, "message": "not allowed here"])
                } else {
                    let args = (try? JSONSerialization.data(withJSONObject: o["args"] ?? [:], options: .sortedKeys)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    c.send(.aiResult, json: ["id": o["id"] ?? 0, "status": 200, "text": "\(o["tool"] ?? "") \(agent) \(args)"])
                }
            default: break
            }
        }
        c.start()
        keep.append(c)
    }
    listener.stateUpdateHandler = { s in
        if case .ready = s { print("serving"); fflush(stdout) }
        if case .failed(let e) = s { print("failed \(e)"); exit(1) }
    }
    listener.start(queue: queue)
    RunLoop.main.run(until: Date().addingTimeInterval(60))
}

let args = CommandLine.arguments.dropFirst()
if args.first == "serve", let p = args.dropFirst().first.flatMap(UInt16.init) {
    serve(p)
    exit(0)
}
checkTailscale()
checkConnection()
checkVideo()
checkInput()
if failures == 0 { print("mirror checks: OK") } else { print("mirror checks: \(failures) failed"); exit(1) }
