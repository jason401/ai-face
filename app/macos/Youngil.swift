import Cocoa

/// One live rig for the panel and board. A dedicated low-priority lease keeps
/// the ordinary video controls (including Play again) entirely independent.
enum Youngil2D {
    static var choice = YoungilPreference.classic
    private(set) static var closeUp = false
    static var menuIcon: Bool { choice == YoungilPreference.youngil }
    static var enabled: Bool { menuIcon && !(Face3D.supported && Face3D.wanted) }
    static let stream = VideoStreamController(makeSource: { _ in YoungilSource() }, appName:"AI Face Youngil")
    static let motion = YoungilMotion(seed:UInt64(Date().timeIntervalSince1970))
    private static let life = YoungilLife(seed: UInt64.random(in: 1...UInt64.max))
    private static var autonomous = false
    private static var retry = 0.0
    private static var showFailure = false
    private static var current = "calm"
    private static var owner = "user"
    private static var colorKey: String?
    private static var revision = -1
    private static var frames = [Frame]()
    // Share the source's latest character with the panel, independently of USB acknowledgements.
    private static var latestCharacter: CGImage?
    static var panelVisible = false
    private static var timedPhoto: CGImage? {
        didSet { if timedPhoto != nil { latestCharacter = nil } }
    }
    private static let fire = Campfire()
    private static let renderer = YoungilArt.shared.map(YoungilRender.init)

    // Once per /view poll, never per frame. Only the aggregate age leaves this process.
    static func sampleActivity() -> YoungilActivity? {
        guard enabled, !API.preview else { return nil }
        let events: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown,
                                     .rightMouseDown, .otherMouseDown, .scrollWheel,
                                     .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let age = events.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min()
        guard let age, age.isFinite, age >= 0 else { return nil }
        return YoungilActivity(idle: min(age, 604800), locked: MirrorInput.screenLocked)
    }

    static func install() {
        guard !API.preview else { return }
        choice = YoungilPreference.resolve(.standard)
        closeUp = YoungilPreference.resolveCloseUp(.standard)
        stream.onStateChange = { state in
            guard case .finished(_,let reason) = state else { return }
            latestCharacter = nil
            let wait: Double
            switch reason {
            case .failed: wait = 15
            case .busy, .takenOver: wait = 3
            default: wait = 1
            }
            retry = Date.timeIntervalSinceReferenceDate + wait
        }
        stream.onFrameReply = { reply in
            guard let event = reply["avatar"] as? [String:Any],
                  let serial = event["revision"] as? Int, serial > revision else { return }
            receive(event)
        }
    }

    static func receive(_ v: [String: Any]) {
        let serial = v["revision"] as? Int ?? 0
        guard serial >= revision else { return }
        revision = serial
        // In-band expression replies don't include "resting". Preempt a
        // sequence immediately, including on a direct request for calm.
        autonomous = v["resting"] as? Bool == true && v["kind"] as? String == "face"
            && v["avatar_allowed"] as? Bool == true && v["install_pending"] as? Bool != true
        if !autonomous { life.cancel() }
        if v["kind"] as? String != "photo" { timedPhoto = nil }
        let id = v["resting"] as? Bool == true ? "calm" : v["emotion"] as? String ?? ""
        guard !id.isEmpty else { return }
        owner = v["owner"] as? String ?? "user"
        colorKey = v["app_color_key"] as? String
        if current != id || frames.isEmpty {
            current = id
            frames = Face3D.moods[id].map(framesOf) ?? []
        }
    }

    static func update(_ v: [String:Any], now: Double, activity: YoungilActivity?) {
        // Ignore the entire stale snapshot, including the saver photo and lease decision.
        guard (v["revision"] as? Int ?? 0) >= revision else { return }
        receive(v)
        if !enabled || VideoStreamController.shared.state.active { autonomous = false }
        life.observe(enabled ? activity : nil, available: autonomous,
                     now: ProcessInfo.processInfo.systemUptime, hour: Calendar.current.component(.hour, from: Date()))
        showFailure = v["board"] as? Bool == true && v["avatar_supported"] as? Bool != false
        guard enabled, v["board"] as? Bool == true, v["avatar_allowed"] as? Bool == true,
              v["install_pending"] as? Bool != true, !VideoStreamController.shared.state.active,
              YoungilArt.shared != nil else {
            stream.stop()
            return
        }
        if v["kind"] as? String == "photo", let photo = Face3D.view.photo {
            var view = Face3D.view
            view.mono = false
            view.awake = false
            view.photo = photo
            let still = renderFace(side:240,inset:0,view:view,pose:Pose(),fire:fire,now:now)
            let pixels = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:240,pixelsHigh:240,bitsPerSample:8,
                                          samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
                                          bytesPerRow:0,bitsPerPixel:0)
            if let pixels, let graphics = NSGraphicsContext(bitmapImageRep:pixels) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = graphics
                still.draw(in:CGRect(x:0,y:0,width:240,height:240))
                NSGraphicsContext.restoreGraphicsState()
                timedPhoto = pixels.cgImage
            }
        }
        if !stream.state.active && now >= retry {
            stream.play(URL(string:"aiface-youngil:board")!)
        }
    }

    static var error: String? {
        guard enabled else { return nil }
        if YoungilArt.shared == nil { return L("Youngil artwork unavailable. Choose Classic in Appearance.") }
        if showFailure, case .finished(_, .failed(let message)) = stream.state { return message }
        return nil
    }

    static func setCloseUp(_ on: Bool) {
        guard !API.preview, closeUp != on else { return }
        closeUp = on
        latestCharacter = nil
        UserDefaults.standard.set(on, forKey: YoungilPreference.closeUpKey)
    }

    fileprivate static func advance(_ now: Double) -> Int {
        if timedPhoto != nil { return 5 }
        _ = motion.step(current, frames: frames, now: now, life: autonomous ? life : nil)
        return latestCharacter == nil ? 1 : motion.renderInterval
    }

    fileprivate static func render(_ now: Double, forBoard: Bool = false) -> CGImage? {
        if let timedPhoto { return timedPhoto }
        let cap: NSColor
        if let key = colorKey { cap = AppRingColors.shared.color(for:key) }
        else if owner == "user" { cap = YoungilMenuIcon.blue }
        else { cap = ownerColor(owner) }
        let image = renderer?.frame(motion.pose, cap: cap, now: now, closeUp: closeUp)
        if forBoard { latestCharacter = image }
        return image
    }

    static func preview(side: CGFloat, id: String, mood: [String:Any]) -> NSImage? {
        guard let image = renderer?.pickerFrame(id, frames: framesOf(mood), cap: YoungilMenuIcon.blue, closeUp: true) else { return nil }
        return YoungilRender.preview(image, side: side)
    }

    static func preview(side: CGFloat) -> NSImage? {
        let now = ProcessInfo.processInfo.systemUptime
        // The source has no running tick while starting or paused. Ignore a held
        // board image then, and let the panel advance the same rig independently.
        if case .playing = stream.state {
            if let latestCharacter { return YoungilRender.preview(latestCharacter, side: side) }
        } else {
            _ = advance(now)
        }
        guard let image = render(now) else { return nil }
        return YoungilRender.preview(image, side: side)
    }
}

private final class YoungilSource: VideoFrameSource {
    var onFrame: ((VideoFrame) -> Void)?
    var onEnd: ((URL) -> Void)?
    var onError: ((VideoPlayerError) -> Void)?
    var scaleMode: VideoScaleMode = .fit
    var isMuted = true
    private var timer: Timer?
    private var paused = false
    private var cadence = YoungilCadence()

    func open(_ url: URL, autoPlay: Bool) {
        paused = !autoPlay
        let timer = Timer(timeInterval:1/30.0,repeats:true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer,forMode:.common)
        self.timer = timer
        tick()
    }
    func stop() { timer?.invalidate(); timer = nil }
    func pause() { paused = true }
    func resume() { paused = false }
    private func tick() {
        guard !paused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let interval = Youngil2D.advance(now)
        let due = cadence.due(interval: interval)
        if Youngil2D.panelVisible {
            // The popover needs every tick, even while USB is stalled. Share its snapshot.
            guard let image = draw(now), due else { return }
            Youngil2D.stream.offerImage(from: self) { image }
        } else if due {
            Youngil2D.stream.offerImage(from: self) { [weak self] in
                self?.draw(ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    private func draw(_ now: Double) -> CGImage? {
        let image = Youngil2D.render(now, forBoard: true)
        if image == nil { onError?(.playbackFailed(L("Youngil artwork unavailable. Choose Classic in Appearance."))) }
        return image
    }
}
