import Cocoa
import CoreMedia

/// One live rig for the panel and board. A dedicated low-priority lease keeps
/// the ordinary video controls (including Play again) entirely independent.
enum Youngil2D {
    static var choice = YoungilPreference.classic
    static var menuIcon: Bool { choice == YoungilPreference.youngil }
    static var enabled: Bool { menuIcon && !Face3D.wanted }
    static let stream = VideoStreamController(makeSource: { _ in YoungilSource() }, appName:"AI Face Youngil")
    static let motion = YoungilMotion(seed:UInt64(Date().timeIntervalSince1970))
    private static var retry = 0.0
    private static var showFailure = false
    private static var current = "calm"
    private static var owner = "user"
    private static var colorKey: String?
    private static var revision = -1
    private static var frames = [Frame]()
    private static var timedPhoto: CGImage?
    private static let fire = Campfire()
    private static var renderer: YoungilRender? { YoungilArt.shared.map(YoungilRender.init) }

    static func install() {
        guard !API.preview else { return }
        choice = YoungilPreference.resolve(.standard,support:Deployment.support)
        stream.onStateChange = { state in
            guard case .finished(_,let reason) = state else { return }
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

    static func update(_ v: [String:Any], now: Double) {
        // Ignore the entire stale snapshot, including the saver photo and lease decision.
        guard (v["revision"] as? Int ?? 0) >= revision else { return }
        receive(v)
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

    static func sample(_ now: Double) -> CGImage? {
        if let timedPhoto { return timedPhoto }
        let pose = motion.step(current,frames:frames,now:now)
        let cap: NSColor
        if let key = colorKey { cap = AppRingColors.shared.color(for:key) }
        else if owner == "user" { cap = YoungilMenuIcon.blue }
        else { cap = ownerColor(owner) }
        return renderer?.frame(pose,cap:cap,now:now)
    }

    /// Portrait crop for compact circular previews (56x56 popover, 40x40 face picker): 1.38x zoom on head + upper torso.
    static let portraitCrop = CGRect(x: 33, y: 9, width: 174, height: 174)

    static func preview(side: CGFloat, id: String? = nil, mood: [String:Any]? = nil, portrait: Bool = true) -> NSImage? {
        let image: CGImage?
        let isCharacter: Bool
        if let id, let mood {
            let rig = YoungilMotion(), list = framesOf(mood)
            _ = rig.step(id,frames:list,now:0)
            let pose = rig.step(id,frames:list,now:id == "happy" ? 0.44 : 0.65)
            image = renderer?.frame(pose,cap:YoungilMenuIcon.blue,now:0.65)
            isCharacter = true
        } else {
            image = stream.previewImage ?? sample(ProcessInfo.processInfo.systemUptime)
            isCharacter = timedPhoto == nil
        }
        guard let image else { return nil }
        let framed = (portrait && isCharacter) ? (image.cropping(to: portraitCrop) ?? image) : image
        return NSImage(size:NSSize(width:side,height:side),flipped:false) { rect in
            NSBezierPath(ovalIn:rect).addClip()
            NSGraphicsContext.current?.cgContext.interpolationQuality = .high
            NSGraphicsContext.current?.cgContext.draw(framed,in:rect)
            return true
        }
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
    private var sequence: UInt64 = 0
    private var skip = false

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
        skip.toggle()
        // Keep full 30 fps while JPEG streaming is active; halve idle frames only on raw-only boards.
        if skip && !Youngil2D.motion.fast && !Youngil2D.stream.fullRateTarget && sequence > 0 { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let image = Youngil2D.sample(now), let pixels = StreamEncoder.rgb565(image) else {
            onError?(.playbackFailed(L("Youngil artwork unavailable. Choose Classic in Appearance.")))
            return
        }
        sequence &+= 1
        onFrame?(VideoFrame(image:image,rgb565:pixels,presentationTime:CMTime(seconds:now,preferredTimescale:600),
                            scaleMode:.fit,sequence:sequence))
    }
}
