import Foundation

/// Seeded SplitMix64, so a virtual clock replays the same life.
struct YoungilRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
    mutating func range(_ a: Double, _ b: Double) -> Double { a + (b-a)*next() }
    mutating func side() -> Double { next() < 0.5 ? -1 : 1 }
}

/// Smooth value noise in -1...1 with no period to spot.
func youngilNoise(_ t: Double, _ seed: UInt64) -> Double {
    func hash(_ n: Double) -> Double {
        var x = UInt64(bitPattern: Int64(n)) &* 0x9E3779B97F4A7C15 ^ seed &* 0xD1B54A32D192ED03
        x ^= x >> 29; x = x &* 0xBF58476D1CE4E5B9; x ^= x >> 32
        return Double(x >> 11) / Double(1 << 52) - 1
    }
    let i = t.rounded(.down), f = t-i, u = f*f*(3-2*f)
    return hash(i)*(1-u) + hash(i+1)*u
}

/// Anticipation (a small dip), action with a crisp overshoot, hold, settle. About -dip...1.15.
func youngilBeat(_ t: Double, _ a: Double, _ b: Double, _ h: Double, _ r: Double, dip: Double = 0.2) -> Double {
    func ease(_ u: Double) -> Double { u*u*(3-2*u) }
    if t <= 0 { return 0 }
    if t < a { return -dip*ease(t/a) }
    if t < a+b {
        let u = (t-a)/b-1, back = 1+3.15*u*u*u+2.15*u*u
        return -dip+(1+dip)*back
    }
    if t < a+b+h { return 1 }
    if t < a+b+h+r { return 1-ease((t-a-b-h)/r) }
    return 0
}

/// How Youngil stands while a mood group lasts. Moods add a face and a few overrides on top.
struct YoungilPosture {
    var sink = 0.0, tilt = 0.0, nod = 0.0, ear = 0.0, tail = 0.0
    var breath = 2.35, sway = 1.0, roam = 1.0, gazeY = 0.0, wag = 1.0, blinks = 1.0
    var gap = (8.0, 20.0)
    var entry: YoungilMove? = nil
    var fidgets: [(YoungilMove, Double)] = []
}

/// One short behaviour. Each starts and ends at the mood pose, so any can follow any.
enum YoungilMove: String, CaseIterable {
    case hop, wave, nod, shake, shrug, stretch, look, scratch, wag, yawn
    case stomp, clap, cheer, bounce, sigh, shiver, sway, tap, ear, peek

    /// Light moves leave the hands and body alone: safe over typing, reading and sleep.
    var light: Bool { [.nod, .shake, .look, .wag, .tap, .ear, .peek].contains(self) }

    var length: Double {
        switch self {
        case .hop: return 0.75
        case .wave: return 1.75
        case .nod: return 1.05
        case .shake: return 1.2
        case .shrug: return 1.35
        case .stretch: return 2.4
        case .look: return 2.6
        case .scratch: return 1.9
        case .wag: return 1.6
        case .yawn: return 2.3
        case .stomp: return 0.9
        case .clap: return 1.5
        case .cheer: return 1.15
        case .bounce: return 1.0
        case .sigh: return 2.4
        case .shiver: return 1.0
        case .sway: return 3.2
        case .tap: return 2.0
        case .ear: return 0.75
        case .peek: return 2.1
        }
    }

    /// Blends into the mood target. `side` picks the hand or direction.
    func apply(_ p: inout YoungilPose, _ t: Double, side s: Double) {
        /// Arc interpolation: sweeps outward around the torso/cheeks instead of cutting linearly through them.
        func reach(_ x: Double, _ y: Double, _ v: Double, hand: Double, arc: Double = 0.28) {
            let sx = hand < 0 ? p.lx : p.rx, sy = hand < 0 ? p.ly : p.ry
            let dx = x - sx, dy = y - sy
            let dist = hypot(dx, dy)
            let u = max(0, min(1, v))
            let bow = sin(Double.pi * u) * min(24, dist * arc)
            let nx = sx + dx * v + hand * bow
            let ny = sy + dy * v + 0.14 * bow
            if hand < 0 { p.lx = nx; p.ly = ny } else { p.rx = nx; p.ry = ny }
        }
        let fade = min(1, t/0.15, max(0, length-t)/0.25)
        switch self {
        case .hop:
            let v = youngilBeat(t,0.16,0.14,0.05,0.4,dip:0.4)
            let air = max(0, v)
            p.y -= 10*v
            // Feet lift with the body so the legs tuck rather than stretching mid-air.
            p.leftFoot += 10*air; p.rightFoot += 10*air
            p.squash += max(0, -v)*0.32 - air*0.10 + pulse(t-0.44,0.24)*0.12
            reach(p.lx-8, p.ly-16, air, hand:-1, arc:0.18); reach(p.rx+8, p.ry-16, air, hand:1, arc:0.18)
            p.tail -= 0.22*v
        case .wave:
            let v = youngilBeat(t,0.12,0.22,1.05,0.36)
            reach(120+s*64, 104+6*max(0,-v), v, hand:s, arc:0.30)
            let swing = sin(13*(t-0.34))*max(0,min(1,v))
            if s < 0 { p.lx += 8*swing } else { p.rx += 8*swing }
            p.smile += 4*v; p.lift += 3*v; p.gazeX += s*3*v; p.tilt -= s*0.05*v; p.lean -= s*0.03*v
        case .nod:
            p.nod += 7*pulse(t-0.08,0.42)+5*pulse(t-0.52,0.4)
            p.squash += 0.035*(pulse(t-0.08,0.42)+pulse(t-0.52,0.4))
        case .shake:
            p.turn += 6*sin(4*Double.pi*t/0.6)*fade; p.brow += 3*fade
        case .shrug:
            let v = youngilBeat(t,0.1,0.2,0.45,0.5)
            reach(120-54, 134, v, hand:-1, arc:0.24); reach(120+54, 134, v, hand:1, arc:0.24)
            p.y -= 3*v; p.squash -= 0.05*max(0,v); p.lift += 6*v; p.tilt += s*0.07*v; p.smile -= 4*v
        case .stretch:
            let v = youngilBeat(t,0.3,0.5,0.7,0.8)
            reach(52, 94, v, hand:-1, arc:0.34); reach(188, 94, v, hand:1, arc:0.34)
            p.y -= 4*v; p.squash -= 0.08*max(0,v); p.nod -= 3.5*v; p.open += 12*max(0,v)
            p.left *= 1-0.9*max(0,v); p.right *= 1-0.9*max(0,v)
            p.leftFoot += 3*max(0,v); p.rightFoot += 3*max(0,v)
        case .look:
            // The eyes go first; the head follows a beat later through its slower spring.
            let a = youngilBeat(t,0,0.12,0.75,0.2), b = youngilBeat(t-1.2,0,0.12,0.75,0.25)
            p.gazeX += 7*s*(a-b); p.turn += 4.2*s*(a-b); p.tilt += 0.04*s*(a-b)
        case .scratch:
            let v = youngilBeat(t,0.15,0.25,1.05,0.45)
            reach(120+s*58, 88, v, hand:s, arc:0.34)
            let rub = 4*sin(24*t)*max(0,min(1,v))
            if s < 0 { p.ly += rub } else { p.ry += rub }
            p.tilt += s*0.08*v; p.left *= 1-0.25*max(0,v); p.right *= 1-0.25*max(0,v); p.smile -= 3*v
        case .wag:
            p.tail += 0.36*sin(14*t)*fade; p.tilt += 0.025*sin(7*t)*fade; p.lean += 0.02*sin(7*t)*fade
        case .yawn:
            // The eyes widen and the head dips first, then the mouth opens wide.
            let v = youngilBeat(t,0.3,0.4,0.85,0.75), up = max(0,v)
            p.open += 26*up; p.width += 8*up; p.left *= 1-0.95*v; p.right *= 1-0.95*v
            p.nod -= 5*v; p.ear += 3*v; p.squash -= 0.04*up
            reach(120+s*16, 118, up, hand:s, arc:0.32)
        case .stomp:
            // Lift slowly, slam down fast; the body takes the hit on landing.
            let u = min(1, t/0.32), v = t < 0.32 ? u*u*(3-2*u) : max(0, 1-(t-0.32)/0.08)
            if s < 0 { p.leftFoot += 13*v } else { p.rightFoot += 13*v }
            let hit = pulse(t-0.4,0.24)
            p.y += 2.5*hit; p.squash += 0.12*hit - 0.03*v; p.brow -= 5*fade
        case .clap:
            let v = youngilBeat(t,0.1,0.18,0.9,0.32)
            let open = 6+12*abs(sin(Double.pi*3.3*max(0,t-0.28)))
            reach(120-open, 144, v, hand:-1, arc:0.20); reach(120+open, 144, v, hand:1, arc:0.20)
            p.smile += 5*v; p.nod += 2*v; p.squash += 0.03*max(0,v)
        case .cheer:
            let v = youngilBeat(t,0.16,0.16,0.4,0.43,dip:0.35)
            reach(120+s*62, 94, v, hand:s, arc:0.32)
            p.y -= 3*v; p.squash += max(0,-v)*0.24 - max(0,v)*0.08
            p.nod -= 3*v; p.smile += 5*v; p.lean -= s*0.03*v
        case .bounce:
            let b1 = pulse(t,0.36), b2 = pulse(t-0.42,0.36)
            let rise = b1 + b2
            p.y -= 5*rise
            p.squash += pulse(t-0.30,0.14)*0.09 + pulse(t-0.72,0.18)*0.09 - rise*0.07
        case .sigh:
            // Breathe in first (the dip lifts), then sag.
            let v = youngilBeat(t,0.5,0.45,0.6,0.85,dip:0.6)
            p.y += 3*v; p.squash += 0.08*v; p.nod += 3*v; p.ear += 3*v
            p.ly += 6*max(0,v); p.ry += 6*max(0,v)
            p.left *= 1-0.4*max(0,v); p.right *= 1-0.4*max(0,v)
        case .shiver:
            p.x += 2.2*sin(55*t)*fade; p.ear -= 2*fade; p.squash += 0.04*fade
        case .sway:
            let v = youngilBeat(t,0.25,0.6,1.5,0.85,dip:0.15)
            p.lean += s*0.11*v; p.x += s*4.8*v; p.tilt -= s*0.05*v
        case .tap:
            let lift = 5*max(0,sin(2*Double.pi*3*t))*fade
            if s < 0 { p.leftFoot += lift } else { p.rightFoot += lift }
        case .ear:
            p.ear += -6*pulse(t,0.24)+3*pulse(t-0.22,0.35)
        case .peek:
            let v = youngilBeat(t,0.12,0.3,1.1,0.55)
            p.gazeY -= 6*v; p.nod -= 3*v; p.tilt += s*0.08*v; p.squash -= 0.03*max(0,v)
        }
    }
}

enum YoungilBehavior {
    /// Mirrors the groups in core/aiface/moods.py (checked by test_youngil).
    static let groups: [String: [String]] = [
        "joy": ["happy", "excited", "playful", "laughing", "proud", "content", "triumph", "singing"],
        "love": ["greeting", "cheering", "farewell", "affectionate", "shy", "love", "smitten", "grateful",
                 "touched", "sympathy", "pleading"],
        "wonder": ["surprised", "curious", "awe", "eager", "idea", "realization", "shocked", "confused"],
        "stance": ["determined", "serious", "skeptical", "agree", "disagree"],
        "work": ["thinking", "focused", "listening", "talking", "processing", "on_it", "reading"],
        "rest": ["calm", "sleepy", "bored", "relieved", "goodnight", "sleeping", "waking", "dazed"],
        "sad": ["sad", "crying", "disappointed", "lonely", "rueful", "sulky", "exhausted", "nostalgic"],
        "oops": ["apologetic", "flustered", "awkward", "cringe", "facepalm", "shrug"],
        "tense": ["afraid", "worried", "nervous", "hopeful", "terrified"],
        "angry": ["angry", "furious", "annoyed", "disgusted", "contempt", "jealous"],
        "body": ["sick", "dizzy", "cold", "hot", "hungry", "knocked_out"],
    ]
    static let groupOf: [String: String] = {
        var map = [String: String]()
        for (g, ids) in groups { for id in ids { map[id] = g } }
        return map
    }()

    static let postures: [String: YoungilPosture] = [
        "joy": YoungilPosture(tail:-0.12, breath:2.6, sway:1.2, roam:1.1, wag:1.4, gap:(5,13), entry:.bounce,
                              fidgets:[(.bounce,3),(.wag,3),(.hop,2),(.cheer,2),(.clap,1),(.look,1),(.sway,2),(.tap,1)]),
        "love": YoungilPosture(tilt:0.04, tail:-0.08, breath:2.3, gap:(6,15), entry:.wag,
                               fidgets:[(.wag,3),(.sway,3),(.nod,2),(.peek,1),(.ear,2),(.bounce,1),(.look,1)]),
        "wonder": YoungilPosture(ear:-2, roam:1.4, gap:(5,13), entry:.look,
                                 fidgets:[(.look,4),(.peek,3),(.ear,2),(.tap,1),(.scratch,1),(.hop,1)]),
        "work": YoungilPosture(breath:2.2, sway:0.6, roam:0.6, gap:(7,18), entry:.nod,
                               fidgets:[(.nod,2),(.scratch,2),(.tap,3),(.ear,2),(.peek,1),(.stretch,1),(.look,1)]),
        "stance": YoungilPosture(sway:0.7, roam:0.7, gap:(7,18), entry:.nod,
                                 fidgets:[(.nod,2),(.sway,3),(.tap,2),(.look,1),(.ear,1)]),
        "rest": YoungilPosture(breath:1.9, roam:0.9, blinks:1.2, gap:(7,20), entry:.sway,
                               fidgets:[(.sway,3),(.yawn,1),(.stretch,1),(.look,2),(.ear,2),(.wag,1),(.sigh,1),(.scratch,1)]),
        "sad": YoungilPosture(sink:2, nod:2, ear:3, tail:0.12, breath:1.7, sway:0.6, roam:0.5, gazeY:3, wag:0.4,
                              blinks:1.3, gap:(9,22), entry:.sigh,
                              fidgets:[(.sigh,3),(.look,1),(.ear,1),(.sway,2),(.peek,1)]),
        "oops": YoungilPosture(tilt:0.03, roam:1.2, gap:(6,15), entry:.scratch,
                               fidgets:[(.scratch,3),(.look,2),(.shrug,1),(.ear,2),(.tap,1)]),
        "tense": YoungilPosture(sink:2, ear:3, tail:0.1, breath:3.1, roam:1.5, blinks:0.7, gap:(5,11), entry:.look,
                                fidgets:[(.look,3),(.shiver,2),(.ear,2),(.tap,2),(.peek,1)]),
        "angry": YoungilPosture(tail:-0.15, breath:3.0, roam:0.6, wag:1.6, gap:(6,15), entry:.stomp,
                                fidgets:[(.stomp,2),(.tap,3),(.wag,2),(.shake,1),(.sigh,1)]),
        "body": YoungilPosture(breath:2.4, roam:0.9, gap:(7,18),
                               fidgets:[(.sigh,1),(.look,2),(.scratch,1),(.ear,1),(.sway,1)]),
    ]

    static func posture(_ id: String) -> YoungilPosture { postures[groupOf[id] ?? "rest"] ?? YoungilPosture() }

    /// Moods whose own keyframes already play an entry beat.
    static let ownEntry: Set<String> = ["happy", "worried", "waking", "on_it", "facepalm", "greeting", "farewell",
        "surprised", "idea", "realization", "grateful", "agree", "disagree", "shrug", "apologetic", "disappointed",
        "relieved", "goodnight", "touched", "affectionate", "smitten", "furious", "listening", "playful", "sleeping",
        "processing", "reading", "knocked_out", "excited"]
    /// The hands mean something here (typing, reading, talking): only light moves.
    static let busy: Set<String> = ["processing", "reading", "talking", "listening", "focused", "thinking"]
    /// Eyes closed or out cold: only an ear twitch or a tail swish now and then.
    static let quiet: Set<String> = ["sleeping", "knocked_out"]

    static func fidgets(_ id: String) -> [(YoungilMove, Double)] {
        if quiet.contains(id) { return [(.ear,2),(.wag,1)] }
        let list = posture(id).fidgets
        return busy.contains(id) ? list.filter { $0.0.light } : list
    }

    /// How freely the eyes roam on their own: some moods aim the eyes themselves.
    static func roam(_ id: String) -> Double {
        if quiet.contains(id) { return 0 }
        if ["processing", "reading", "focused", "serious"].contains(id) { return 0.35 }
        return posture(id).roam
    }
}
