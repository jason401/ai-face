// Checks of the 3D face (tests/test_face3d.py): Face3DLife's idle motion with a seeded random
// source, then (macOS 15+) real offscreen renders of a few moods with Face3DRenderer, the VRM
// characters if AIFACE_CHARACTERS_DIR has them, and the mapping of poses to VRM expressions.
// Run: face3d_check <moods.json> [<folder for PNGs>]
import Cocoa

var failures = 0
func check(_ ok: Bool, _ what: String) {
    if !ok { print("FAIL:", what); failures += 1 }
}

/// SplitMix64: the same numbers every run.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

var openEyes = Pose()
openEyes.v[P.left] = 60
openEyes.v[P.right] = 60
openEyes.v[P.width] = 40
var shut = openEyes
shut.v[P.left] = 0
shut.v[P.right] = 0

/// 60 s at 30 Hz: blink onsets, actions started, the largest motion, and every motion.
func run(_ mood: String, _ pose: Pose, seed: UInt64) -> (blinks: Int, actions: Int, maxTurn: Double, maxGaze: Double, motions: [Face3DMotion]) {
    let life = Face3DLife(rng: Seeded(state: seed), now: 0)
    life.moodChanged(mood, at: 0)
    var blinks = 0, actions = 0, wasBlinking = false, hadAction = false, maxTurn = 0.0, maxGaze = 0.0
    var motions: [Face3DMotion] = []
    for i in 0..<1800 {
        let m = life.step(Double(i) / 30, pose: pose)
        if m.blink > 0 && !wasBlinking { blinks += 1 }
        wasBlinking = m.blink > 0
        if life.action != nil && !hadAction { actions += 1 }
        hadAction = life.action != nil
        maxTurn = max(maxTurn, abs(m.yaw), abs(m.pitch), abs(m.roll))
        maxGaze = max(maxGaze, abs(m.gazeX), abs(m.gazeY))
        motions.append(m)
    }
    return (blinks, actions, maxTurn, maxGaze, motions)
}

let neutral = run("content", openEyes, seed: 1)
check((8...40).contains(neutral.blinks), "blinks in a minute: \(neutral.blinks)")
check(neutral.actions >= 2, "actions in a minute: \(neutral.actions)")
check(neutral.maxTurn < 40 && neutral.maxGaze <= 20, "motion stays small: turn \(neutral.maxTurn), gaze \(neutral.maxGaze)")
check(neutral.motions.contains { !$0.fast } && neutral.motions.contains { $0.fast }, "both frame rates used")
check(run("content", shut, seed: 1).blinks == 0, "no blinks over the mood's closed eyes")
let asleep = run("sleeping", openEyes, seed: 1)
check(asleep.blinks == 0 && asleep.actions == 0, "a resting mood stays still: \(asleep.blinks) blinks, \(asleep.actions) actions")
check(asleep.motions.allSatisfy { $0.pitch > 3 }, "a resting mood droops")
let other = run("content", openEyes, seed: 2)
check(other.motions.map(\.yaw) != neutral.motions.map(\.yaw), "another seed moves differently")
check(run("happy", openEyes, seed: 3).actions >= 2, "lively moods act too")

// A new mood stops the action at once and greets the change.
do {
    let life = Face3DLife(rng: Seeded(state: 5), now: 0)
    life.moodChanged("content", at: 0)
    var t = 0.0
    while life.action == nil && t < 120 { _ = life.step(t, pose: openEyes); t += 1.0 / 30 }
    check(life.action != nil, "an action within two minutes")
    let before = life.step(t, pose: openEyes)
    life.moodChanged("surprised", at: t)
    check(life.action == nil, "a new mood cancels the action")
    let greet = life.step(t + 0.35, pose: openEyes)
    check(greet.fast && greet.pitch != before.pitch, "a new mood is greeted with a nod")
    life.moodChanged("angry", at: t + 1)
    let a = life.step(t + 1.05, pose: openEyes), b = life.step(t + 1.1, pose: openEyes)
    check(a.fast && abs(a.yaw - b.yaw) > 0.5, "an upset mood is greeted with a shiver")
}

// Renders (macOS 15+).
let args = CommandLine.arguments
if #available(macOS 15.0, *), args.count > 1 {
    let list = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1]))) as! [[String: Any]]
    var moods: [String: [String: Any]] = [:]
    for m in list { if let id = m["id"] as? String { moods[id] = m } }
    let out = args.count > 2 ? URL(fileURLWithPath: args[2]) : nil
    MainActor.assumeIsolated {
        let renderer = try! Face3DRenderer(look: .round)
        var view = FaceView()
        view.owner = "claude"
        var times: [Double] = []
        for (i, id) in ["happy", "love", "crying", "idea", "surprised", "sleeping"].enumerated() {
            guard let mood = moods[id], let frame = framesOf(mood).last else { check(false, "no mood \(id)"); continue }
            var motion = Face3DMotion()
            motion.yaw = i == 1 ? 20 : 0   // one turned
            let start = CFAbsoluteTimeGetCurrent()
            var image: CGImage?, finished = false
            renderer.render(poseOf(frame), motion: motion, view: view, now: 0) { image = $0; finished = true }
            while !finished && CFAbsoluteTimeGetCurrent() - start < 10 { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
            times.append(CFAbsoluteTimeGetCurrent() - start)
            guard let image, image.width == 240, image.height == 240 else { check(false, "\(id): no 240x240 picture"); continue }
            let rep = NSBitmapImageRep(cgImage: image)
            func color(_ x: Int, _ y: Int) -> NSColor { rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)! }
            check(color(70, 150).brightnessComponent > 0.5, "\(id): the head is lit")
            check(color(2, 2).brightnessComponent < 0.1, "\(id): the corner is black")
            let ring = color(120, 3)   // Claude's orange ring at the top
            check(ring.redComponent > 0.8 && ring.blueComponent < 0.3, "\(id): the owner ring is drawn")
            if let out {
                try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(id).png"))
            }
        }
        // The same drawing again needs no new mesh.
        let before = renderer.rebuilds
        var finished = false
        renderer.render(poseOf(framesOf(moods["sleeping"]!).last!), motion: Face3DMotion(), view: view, now: 0) { _ in finished = true }
        while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        check(renderer.rebuilds == before, "an unchanged face reuses its mesh")
        // Youngil, the monkey: brown fur at the sides, the peach mask in the middle, the cap on top.
        let monkey = try! Face3DRenderer(look: .youngil)
        var picture: CGImage?
        finished = false
        monkey.render(poseOf(framesOf(moods["happy"]!).last!), motion: Face3DMotion(), view: view, now: 0) { picture = $0; finished = true }
        while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        if let picture {
            let rep = NSBitmapImageRep(cgImage: picture)
            func color(_ x: Int, _ y: Int) -> NSColor { rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)! }
            let mask = color(120, 140), cap = color(120, 50), cheek = color(62, 150)
            check(mask.redComponent > 0.6 && mask.redComponent > mask.blueComponent + 0.15, "youngil: a peach face")
            check(cap.blueComponent > cap.redComponent + 0.2, "youngil: a blue cap")
            check(cheek.redComponent > cheek.blueComponent && cheek.brightnessComponent < mask.brightnessComponent, "youngil: brown fur")
            if let out { try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("youngil-happy.png")) }
        } else { check(false, "youngil: no picture") }
        let warm = times.dropFirst()
        print(String(format: "3D renders: first %.0f ms, then %.1f ms on average", times.first! * 1000, warm.reduce(0, +) / Double(warm.count) * 1000))

        // Sol comes from the test bundle. Downloadable samples require local fixtures.
        for look in [Face3DLook.sol, .vroid, .seed] {
            let c = look.vrm!
            if case .download = c.source {
                guard ProcessInfo.processInfo.environment["AIFACE_CHARACTERS_DIR"] != nil, VRMStore.ready(c) else {
                    print("vrm \(look.rawValue): not downloaded, skipped")
                    continue
                }
            } else {
                check(VRMStore.ready(c), "vrm \(look.rawValue): bundled model exists")
            }
            let vrm = try! Face3DRenderer(look: look)
            var picture: CGImage?, spent: [Double] = []
            for (i, id) in ["happy", "laughing", "surprised", "sad"].enumerated() {
                let pose = poseOf(framesOf(moods[id]!).last!)
                for k in 0..<4 {
                    let start = Date()
                    finished = false
                    vrm.render(pose, motion: Face3DMotion(), view: view, now: Double(i) + Double(k) * 0.05, mood: id) { picture = $0; finished = true }
                    while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
                    spent.append(Date().timeIntervalSince(start))
                }
            }
            guard let picture else { check(false, "vrm \(look.rawValue): no picture"); continue }
            let rep = NSBitmapImageRep(cgImage: picture)
            let skin = rep.colorAt(x: 120, y: 150)!.usingColorSpace(.sRGB)!, back = rep.colorAt(x: 12, y: 120)!.usingColorSpace(.sRGB)!
            check(skin.redComponent > 0.6 && skin.redComponent > skin.blueComponent + 0.1, "vrm \(look.rawValue): a face in the middle")
            check(back.blueComponent > back.redComponent, "vrm \(look.rawValue): the slate backdrop at the side")
            let average = spent.dropFirst().reduce(0, +) / Double(spent.count - 1)
            check(average < 0.05, "vrm \(look.rawValue): a frame in under 50 ms")
            print(String(format: "vrm %@: %.1f ms per frame", look.rawValue, average * 1000))
            if let out { try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("vrm-\(look.rawValue)-sad.png")) }
        }
    }
}

// "My character" (tools/facefit's Mine.vrm, here a copy of Sol): waits like a download until the
// file is there, draws once it is, and is loaded again when the file is made again.
if #available(macOS 15.0, *) {
    MainActor.assumeIsolated {
        let saved = ProcessInfo.processInfo.environment["AIFACE_CHARACTERS_DIR"]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("face3d-mine-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("AIFACE_CHARACTERS_DIR", dir.path, 1)
        defer {
            try? FileManager.default.removeItem(at: dir)
            if let saved { setenv("AIFACE_CHARACTERS_DIR", saved, 1) } else { unsetenv("AIFACE_CHARACTERS_DIR") }
        }
        let mine = Face3DLook.mine.vrm!
        do { _ = try Face3DRenderer(look: .mine); check(false, "mine: no file, yet a renderer") }
        catch Face3DError.notDownloaded {} catch { check(false, "mine: \(error)") }
        let file = VRMStore.file(mine)
        try? FileManager.default.copyItem(at: Bundle.main.resourceURL!.appendingPathComponent("Sol.vrm"), to: file)
        guard let r = try? Face3DRenderer(look: .mine) else { check(false, "mine: not drawn from its file"); return }
        check(!r.stale, "mine: fresh after loading")
        let view = FaceView()
        var picture: CGImage?, finished = false
        r.render(openEyes, motion: Face3DMotion(), view: view, now: 0) { picture = $0; finished = true }
        while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        if let picture {
            let skin = NSBitmapImageRep(cgImage: picture).colorAt(x: 120, y: 150)!.usingColorSpace(.sRGB)!
            check(skin.redComponent > 0.6 && skin.redComponent > skin.blueComponent + 0.1, "mine: a face in the middle")
        } else { check(false, "mine: no picture") }
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        check(r.stale, "mine: made again, so loaded again")
    }
}

// The mood's pose in VRM terms (no model needed).
if #available(macOS 15.0, *) {
    MainActor.assumeIsolated {
        func pose(_ s: Double, brow: Double = 0, open: Double = 0, eyes: Int = Eye.normal, left: Double = 100, right: Double = 100) -> Pose {
            var p = Pose()
            p.v[P.smile] = s; p.v[P.brow] = brow; p.v[P.open] = open; p.v[P.left] = left; p.v[P.right] = right
            p.eyes = eyes
            return p
        }
        func expr(_ p: Pose, _ mood: String = "") -> [String: Float] { VRMFace.expressions(p, mood: mood, model: nil).expr }
        let laughing = expr(pose(26, open: 20, eyes: Eye.happy))
        check((laughing["happy"] ?? 0) > 0.9 && (laughing["aa"] ?? 0) > 0.5 && laughing["blink"] == nil, "vrm: laughing is happy with an open mouth")
        let angry = expr(pose(-22, brow: -8.5, left: 30, right: 30))
        check((angry["angry"] ?? 0) > 0.7 && (angry["sad"] ?? 0) < 0.2, "vrm: angry")
        let sad = expr(pose(-22, brow: 7.5))
        check((sad["sad"] ?? 0) > 0.7 && angry["angry"] != nil && sad["angry"] == nil, "vrm: sad")
        check(expr(pose(18, left: 0, right: 0))["blink"] == 1, "vrm: shut eyes blink")
        let wink = expr(pose(24, left: 0, right: 100))
        check(wink["blinkRight"] == 1 && wink["blink"] == nil && wink["blinkLeft"] == nil, "vrm: the drawing's left eye is the character's right")
        check((expr(pose(0, open: 20), "surprised")["surprised"] ?? 0) > 0.9, "vrm: surprised")
        check((expr(pose(10, open: 20), "talking")["surprised"] ?? 0) < 0.3, "vrm: talking is not surprise")
        check(expr(pose(-3, open: 18), "singing")["oh"] != nil, "vrm: singing rounds the mouth")
        var look = pose(18)
        look.v[P.x] = 9
        look.v[P.y] = 4
        let gaze = VRMFace.expressions(look, mood: "", model: nil)
        check(gaze.gazeYaw > 15 && gaze.gazePitch < -5, "vrm: eyes to the viewer's right are the character's left, + y looks down")
    }
}

if failures > 0 { exit(1) }
print("face3d: OK")
