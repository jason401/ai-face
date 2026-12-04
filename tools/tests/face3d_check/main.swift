// Checks of the 3D face (tests/test_face3d.py): Face3DLife's idle motion with a seeded random
// source, then (macOS 15+) real offscreen renders of a few moods with Face3DRenderer.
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
    }
}

if failures > 0 { exit(1) }
print("face3d: OK")
