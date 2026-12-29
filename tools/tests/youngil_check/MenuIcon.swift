import Cocoa

private func bitmap(_ w: Int, _ h: Int, draw: (CGContext) -> Void) -> CGImage {
    let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw(context)
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()!
}

func checkPortrait(_ image: CGImage, side: Int, matching plain: CGImage? = nil) {
    let size = side * 2
    func render(_ source: CGImage) -> [UInt8] {
        let preview = YoungilRender.preview(source, side: CGFloat(side), portrait: true)
        let raster = bitmap(size, size) { context in
            context.scaleBy(x: 2, y: 2)
            preview.draw(in: NSRect(origin: .zero, size: preview.size))
        }
        return Array(raster.dataProvider!.data! as Data)
    }
    let rgba = render(image)
    let center = (size/2 * size + size/2)*4
    precondition(rgba[3] == 0 && rgba[center+3] == 255)
    let warm = stride(from: 0, to: rgba.count, by: 4).filter { rgba[$0] > 100 }.count
    precondition(warm > size * size / 8, "empty portrait")
    if let plain { precondition(rgba == render(plain), "LCD ring visible in portrait") }
}

func checkMenuIcon(_ moods: [String: [Frame]], output: URL?) throws {
    let smile = YoungilMenuIcon.restingPose(now: 0)
    func icon(_ view: FaceView, _ pose: Pose, recording: Bool = false) -> CGImage {
        let image = YoungilMenuIcon.image(side: 24, view: view, pose: pose, now: 0)
        return bitmap(48, 48) { context in
            context.scaleBy(x: 2, y: 2)
            (recording ? withRecordingDot(image) : image).draw(in: NSRect(origin: .zero, size: image.size))
        }
    }
    func pixels(_ image: CGImage) -> [UInt8] {
        Array(image.dataProvider!.data! as Data)
    }
    let base = icon(FaceView(), smile)
    let rgba = pixels(base)
    let visible = (0..<(48 * 48)).filter { rgba[4 * $0 + 3] > 0 }
    let xs = visible.map { $0 % 48 }, ys = visible.map { $0 / 48 }
    precondition(xs.min() == 2 && xs.max() == 45 && ys.min() == 7 && ys.max() == 40)
    let cap = (12 * 48 + 16) * 4, eye = (26 * 48 + 19) * 4
    precondition(rgba[cap + 2] > 240 && rgba[cap] < 60 && rgba[eye + 1] > 170)
    precondition(pixels(icon(FaceView(), YoungilMenuIcon.restingPose(now: 3.8)))[eye + 48 * 4 + 1] < 100)
    let custom = FaceView(owner: "other", ringColor: .magenta)
    let tinted = pixels(icon(custom, smile))
    precondition(tinted[cap] > 200 && tinted[cap + 1] < 50)
    precondition(tinted[(24 * 48 * 4)...] == rgba[(24 * 48 * 4)...])
    var timer = custom
    timer.timerEnd = 45
    timer.timerTotal = 60
    timer.timerColor = 3
    let timed = pixels(icon(timer, smile))
    precondition(timed[cap] == tinted[cap] && timed != tinted)
    let recording = icon(FaceView(awake: true), smile, recording: true)
    let indicators = pixels(recording)
    let sun = (13 * 48 + 6) * 4, dot = (7 * 48 + 41) * 4
    precondition(indicators[sun] > 200 && indicators[sun+1] > 150)
    precondition(indicators[dot] > 200 && indicators[dot+1] < 120)
    let mono = icon(FaceView(mono: true, owner: "claude", ringColor: .magenta), smile)
    let gray = pixels(mono)
    for i in stride(from: 0, to: gray.count, by: 4) {
        precondition(gray[i] == gray[i+1] && gray[i] == gray[i+2])
    }
    precondition(gray != pixels(icon(FaceView(mono: true, owner: "gpt"), smile)))
    let expressions = moods.keys.sorted().map { id -> (String, CGImage) in
        let frame = moods[id]!.max { a, b in
            func score(_ f: Frame) -> Int {
                (f.v[F.fx] == 0 ? 0 : 2) + (f.v[F.eyes] == 0 ? 0 : 1) + (f.v[F.left] > 30 ? 1 : 0)
            }
            return score(a) < score(b)
        }!
        let sample = icon(FaceView(), poseOf(frame))
        precondition(pixels(sample)[cap + 2] > 240, id)
        return (id, sample)
    }
    print("Youngil menu 48x48, cap, blink, timer, mono and", expressions.count, "expressions OK")
    guard let output else { return }
    func save(_ image: CGImage, _ name: String) throws {
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
            .write(to: output.appendingPathComponent(name + ".png"))
    }
    try save(base, "menu-default")
    let states = [("User", base), ("Claude", icon(FaceView(owner: "claude"), smile)),
                  ("GPT", icon(FaceView(owner: "gpt"), smile)), ("Other", icon(FaceView(owner: "other"), smile)),
                  ("Timer", icon(timer, smile)), ("Awake + Rec", recording), ("Mono", mono)]
    // Always magnify the 2x raster, including its antialiasing.
    func sheet(_ samples: [(String, CGImage)], columns: Int, zoom: Int, compare: Bool) -> CGImage {
        let rows = (samples.count + columns - 1) / columns
        let size = 48 * zoom, w = max(146, size + 20), h = size + (compare ? 88 : 32)
        let total = h * rows * (compare ? 2 : 1)
        return bitmap(w * columns, total) { context in
            context.interpolationQuality = .none
            for (i, sample) in (compare ? samples + samples : samples).enumerated() {
                let x = (i % columns) * w, y = total - (i / columns + 1) * h
                let dark = compare ? i >= samples.count : (i / columns) % 2 == 1
                NSColor(white: dark ? 0.15 : 0.94, alpha: 1).setFill()
                context.fill(CGRect(x: x, y: y, width: w, height: h))
                context.draw(sample.1, in: CGRect(x: x + (w-size)/2, y: y+h-size, width: size, height: size))
                if compare { context.draw(sample.1, in: CGRect(x: x+w/2-24, y: y+32, width: 48, height: 48)) }
                let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15),
                    .foregroundColor: dark ? NSColor.white : NSColor.black]
                let label = sample.0 as NSString
                label.draw(at: pt(Double(x+w/2) - label.size(withAttributes: style).width/2, Double(y+9)), withAttributes: style)
            }
        }
    }
    try save(sheet(states, columns: 7, zoom: 4, compare: true), "menu-states")
    try save(sheet(expressions, columns: 6, zoom: 3, compare: false), "menu-expressions")
}
