// What makes the 3D face look alive between and during the AI's expressions (Face3D.swift):
// breathing, a slow sway that never repeats, blinks at random intervals (sometimes twice), the
// eyes glancing around, and now and then a small action (looking aside, a curious tilt, a nod,
// a look up, a sigh, a happy hop). The expression itself comes from the mood's frames
// (FaceAnimator); this only moves the head and the eyes on top of it. A new mood cancels the
// action at once and greets the change with a nod, or a shiver for upset moods.
import Foundation

/// The head and eyes on top of the mood's pose. Degrees for the turn, LCD pixels for the rest.
struct Face3DMotion: Equatable {
    var yaw = 0.0       // + turns to the viewer's right
    var pitch = 0.0     // + looks down
    var roll = 0.0      // + tips the top to the viewer's left
    var rise = 0.0      // + up
    var breath = 0.0    // -1…1
    var gazeX = 0.0     // added to the eyes (pose x / y)
    var gazeY = 0.0
    var blink = 0.0     // 0 open … 1 shut
    var fast = false    // something moves quickly now: the full frame rate
}

final class Face3DLife {
    enum Action: CaseIterable { case lookAside, tilt, nod, lookUp, sigh, hop }

    /// Moods that rest: no actions, a drooping head, slow deep breaths.
    static let resting: Set<String> = ["sleepy", "sleeping", "goodnight", "exhausted", "bored", "dazed", "knocked_out"]
    static let lively: Set<String> = ["excited", "laughing", "cheering", "triumph", "singing", "playful", "happy", "eager"]
    static let shivers: Set<String> = ["angry", "furious", "annoyed", "disgusted", "jealous", "shocked", "terrified",
                                       "afraid", "cold", "cringe", "nervous", "sick", "dizzy"]

    private var rng: RandomNumberGenerator
    private let phases: [Double]
    private var mood = ""
    private var moodAt = -100.0
    private var reaction: (start: Double, shiver: Bool)?
    private var nextBlink: Double
    private var blinkAt = -100.0
    private var doubleBlink = false
    private var nextGlance: Double
    private var gazeFrom = (x: 0.0, y: 0.0), gazeTo = (x: 0.0, y: 0.0), glanceAt = -100.0
    private var nextAction: Double
    private(set) var action: (kind: Action, start: Double, side: Double)?

    static let blinkLength = 0.16, glanceLength = 0.09, reactionLength = 0.7

    init(rng: RandomNumberGenerator = SystemRandomNumberGenerator(), now: Double) {
        self.rng = rng
        var r = rng
        phases = (0..<6).map { _ in Double.random(in: 0..<(2 * .pi), using: &r) }
        nextBlink = now + Double.random(in: 1...3, using: &r)
        nextGlance = now + Double.random(in: 1...2.5, using: &r)
        nextAction = now + Double.random(in: 6...12, using: &r)
        self.rng = r
    }

    private func random(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &rng) }

    /// A new mood: the action stops, the eyes come back, and the head greets the change.
    func moodChanged(_ id: String, at now: Double) {
        guard id != mood else { return }
        let first = mood.isEmpty
        mood = id
        moodAt = now
        action = nil
        nextAction = now + random(5...10)
        gazeFrom = gaze(now)
        gazeTo = (0, 0)
        glanceAt = now
        nextGlance = now + random(1.5...3)
        if !first { reaction = (now, Face3DLife.shivers.contains(id)) }
    }

    /// The motion at `now` for the mood's current pose (blinks only when the eyes are open and
    /// plain: a mood's own closed or special eyes stay as they are).
    func step(_ now: Double, pose: Pose) -> Face3DMotion {
        var m = Face3DMotion()
        let resting = Face3DLife.resting.contains(mood)
        let t = now

        // Breathing, and a sway made of incommensurate sines (it does not visibly repeat).
        let breathRate = resting ? 0.16 : 0.24
        m.breath = sin(2 * .pi * breathRate * t + phases[0])
        let sway = resting ? 0.5 : 1.0
        m.yaw = sway * (5 * sin(2 * .pi * 0.083 * t + phases[1]) + 2 * sin(2 * .pi * 0.29 * t + phases[2]))
        m.pitch = sway * 2.5 * sin(2 * .pi * 0.13 * t + phases[3]) + (resting ? 9 + 1.5 * m.breath : 0)
        m.roll = sway * 1.8 * sin(2 * .pi * 0.061 * t + phases[4])
        m.rise = (resting ? 1.8 : 1.0) * m.breath

        // Glances: the eyes jump to a new spot (or back to the middle), the head follows a little.
        if !resting && t >= nextGlance {
            gazeFrom = gaze(t)
            gazeTo = random(0...1) < 0.35 ? (0, 0) : (random(-9...9), random(-4...4))
            glanceAt = t
            nextGlance = t + random(0.8...3.5)
        }
        let g = gaze(t)
        m.gazeX = g.x
        m.gazeY = g.y
        m.yaw += g.x * 0.45
        m.pitch += g.y * 0.5
        if t - glanceAt < Face3DLife.glanceLength { m.fast = true }

        // Blinks: every 2–6 s, one in six a double blink.
        let plainEyes = pose.eyes == Eye.normal || pose.eyes == Eye.big
        if t >= nextBlink {
            blinkAt = t
            doubleBlink = random(0...1) < 1.0 / 6
            nextBlink = t + random(2...6)
        }
        let since = t - blinkAt, b = Face3DLife.blinkLength
        if plainEyes && !resting && min(pose.v[P.left], pose.v[P.right]) > 25 {
            if since < b { m.blink = sin(since / b * .pi) }
            else if doubleBlink && since > b + 0.08 && since < 2 * b + 0.08 { m.blink = sin((since - b - 0.08) / b * .pi) }
        }
        if m.blink > 0 { m.fast = true }

        // Now and then an action, once the mood has settled.
        if !resting && action == nil && t >= nextAction && t - moodAt > 3 {
            let kinds: [Action] = Face3DLife.lively.contains(mood) ? Action.allCases : Action.allCases.filter { $0 != .hop }
            action = (kinds[Int(random(0...Double(kinds.count) - 0.001))], t, random(0...1) < 0.5 ? -1 : 1)
        }
        if let a = action {
            let d = t - a.start
            if d >= Face3DLife.length(a.kind) {
                action = nil
                nextAction = t + random(6...16)
            } else {
                Face3DLife.apply(a.kind, d, side: a.side, to: &m)
                m.fast = true
            }
        }

        // The greeting of a new mood.
        if let r = reaction {
            let d = t - r.start
            if d >= Face3DLife.reactionLength {
                reaction = nil
            } else {
                let decay = 1 - d / Face3DLife.reactionLength
                if r.shiver { m.yaw += 3 * sin(d * 2 * .pi * 9) * decay }
                else { m.pitch += 7 * sin(d / Face3DLife.reactionLength * .pi) }
                m.fast = true
            }
        }
        return m
    }

    private func gaze(_ t: Double) -> (x: Double, y: Double) {
        let k = smoothStep((t - glanceAt) / Face3DLife.glanceLength)
        return (gazeFrom.x + (gazeTo.x - gazeFrom.x) * k, gazeFrom.y + (gazeTo.y - gazeFrom.y) * k)
    }

    static func length(_ kind: Action) -> Double {
        switch kind {
        case .lookAside: return 2.6
        case .tilt: return 2.4
        case .nod: return 1.1
        case .lookUp: return 2.2
        case .sigh: return 2.6
        case .hop: return 0.9
        }
    }

    /// In, hold, out: 0…1…0 over `length`, with `ease` seconds at each end.
    static func envelope(_ d: Double, _ length: Double, ease: Double) -> Double {
        smoothStep(d / ease) * smoothStep((length - d) / ease)
    }

    private static func apply(_ kind: Action, _ d: Double, side s: Double, to m: inout Face3DMotion) {
        let e = envelope(d, length(kind), ease: 0.45)
        switch kind {
        case .lookAside:   // a look to one side, eyes first
            m.yaw += 22 * s * e
            m.gazeX += 9 * s * envelope(d, length(kind), ease: 0.15)
        case .tilt:        // curious
            m.roll += 11 * s * e
            m.pitch -= 2 * e
        case .nod:         // two small nods
            m.pitch += 6 * max(0, sin(d / length(kind) * 2 * .pi * 2 - .pi / 2) + 1) / 2 * envelope(d, length(kind), ease: 0.2)
        case .lookUp:      // thinking about something
            m.pitch -= 11 * e
            m.gazeY -= 4 * envelope(d, length(kind), ease: 0.15)
            m.yaw += 6 * s * e
        case .sigh:        // up with a breath in, then down
            let k = d / length(kind)
            m.rise += 3 * sin(k * .pi) * (k < 0.5 ? 1 : -0.4)
            m.pitch += 5 * smoothStep((k - 0.4) / 0.3) * e
        case .hop:         // two little hops
            m.rise += 6 * abs(sin(d / length(kind) * 2 * .pi))
        }
    }
}

func smoothStep(_ t: Double) -> Double {
    let c = max(0, min(1, t))
    return c * c * (3 - 2 * c)
}
