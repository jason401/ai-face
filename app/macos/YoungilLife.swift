import Foundation

struct YoungilActivity {
    let idle: Double
    let locked: Bool
    var header: String { locked ? "locked" : String(Int(idle)) }
}

/// One instance for both displays. Polling detects edges even while the
/// sleeping LCD is off and there is no animation timer running.
final class YoungilLife {
    private var rng: YoungilRandom
    private var previous: YoungilActivity?
    private var activeSince: Double?
    private var attentionAfter = 0.0
    private var reaction: (moves: [YoungilMove], until: Double)?
    private var hour = 12
    private var quiet = false
    private var idle = 0.0
    private var queue = [YoungilMove]()
    private var nextMove = 0.0
    private var started = false

    init(seed: UInt64) { rng = YoungilRandom(seed: seed) }

    func cancel() {
        started = false
        queue.removeAll()
        reaction = nil
    }

    func observe(_ sample: YoungilActivity?, available: Bool, now: Double, hour: Int) {
        self.hour = hour
        let old = previous
        previous = sample
        idle = sample?.locked == true ? .infinity : sample?.idle ?? 0
        if sample == nil || idle >= 60 {
            activeSince = nil
        } else if activeSince == nil {
            activeSince = now
        }
        quiet = now - (activeSince ?? now) >= 1200
        guard available else { cancel(); return }
        guard let sample, !sample.locked, let old else { return }
        if old.locked || (idle < 3 && old.idle >= 180) {
            // Allow the 15 s stream retry plus the board handshake. A new
            // command or dedicated screen still cancels the greeting immediately.
            reaction = ([.stretch, .wave], now + 30)
            attentionAfter = now + 60
        } else if idle < 3 && old.idle >= 15 && now >= attentionAfter && rng.next() < 0.35 {
            reaction = ([.ear], now + 2)
            attentionAfter = now + 60
        }
    }

    // Separate from the public expression catalog. A happy idle moment
    // should not trigger the AI's success jump, effects or history.
    enum Mood: CaseIterable {
        case calm, curious, happy, bored, playful, daydreaming

        var weight: Double {
            switch self {
            case .calm: return 40
            case .curious: return 20
            case .happy: return 15
            case .bored, .daydreaming: return 10
            case .playful: return 5
            }
        }

        var following: [Mood] {
            switch self {
            case .calm: return [.curious, .happy, .bored, .daydreaming]
            case .curious: return [.happy, .calm, .playful]
            case .happy: return [.playful, .calm, .curious]
            case .bored: return [.curious, .daydreaming]
            case .playful: return [.calm, .happy]
            case .daydreaming: return [.calm, .curious, .bored]
            }
        }

        var small: [YoungilMove] {
            switch self {
            case .calm: return [.sway, .look, .ear, .wag, .scratch, .stretch, .sigh, .yawn]
            case .curious: return [.ear, .look, .peek, .nod]
            case .happy: return [.wag, .sway, .nod, .ear]
            case .bored: return [.tap, .sigh, .scratch, .yawn]
            case .playful: return [.tap, .wag, .peek, .ear]
            case .daydreaming: return [.peek, .sway, .ear, .sigh]
            }
        }
    }

    private(set) var mood = Mood.calm
    private var nextMood = 0.0
    private var absence = 0

    private func chooseMood() -> Mood {
        let options = mood.following.map { ($0, weight($0)) }
        var draw = rng.next() * options.reduce(0.0) { $0 + $1.1 }
        for (candidate, chance) in options {
            draw -= chance
            if draw < 0 { return candidate }
        }
        return .calm
    }

    private func updateMood(_ now: Double) {
        let stage = idle >= 300 ? 2 : idle >= 180 ? 1 : 0
        guard stage != absence || now >= nextMood else { return }
        let old = absence
        absence = stage
        switch stage {
        case 1: mood = .curious
        case 2: mood = mood == .bored ? .daydreaming : .bored
        default: mood = old > 0 ? .calm : chooseMood()
        }
        nextMood = now + rng.range(30, 180)
    }

    // The rig's existing spring channels ease these offsets in and out.
    func apply(_ p: inout YoungilPose, now: Double) {
        switch mood {
        case .calm: break
        case .curious:
            p.tilt += 0.10
            p.ear -= 3
            p.lift += 4
            p.nod -= 1.5
        case .happy:
            p.smile += 6
            p.open += 7
            p.y -= 1.2 * sin(now * 3)
            p.tail -= 0.1
        case .bored:
            p.left *= 0.74
            p.right *= 0.74
            p.smile -= 13
            p.nod += 3
            p.ear += 2
        case .playful:
            p.smile += 5
            p.tilt += 0.085 * sin(now * 2)
            p.tail += 0.15 * sin(now * 4)
            p.lean += 0.03 * sin(now * 2)
        case .daydreaming:
            p.gazeY -= 4
            p.nod -= 2
            p.tilt -= 0.07
            p.left *= 0.88
            p.right *= 0.88
        }
    }

    private var nextSequence = 0.0
    private var nextBig = 0.0
    private var lastTick: Double?
    private(set) var sequences = 0
    private(set) var bigMoves = 0
    private(set) var rareMoves = 0

    private func sequence() -> [YoungilMove] {
        switch mood {
        case .calm: return rng.next() < 0.5 ? [.stretch, .sway, .wag] : [.look, .ear, .peek]
        case .curious: return [.look, .ear, .peek, .nod]
        case .happy: return [.wag, .nod, .sway]
        case .bored: return [.tap, .sigh, .scratch]
        case .playful: return [.ear, .peek, .wave]
        case .daydreaming: return [.peek, .sigh, .sway]
        }
    }

    // A sequence occupies the fidget slot. Schedule from actual playback,
    // never drain a backlog after the panel reopens or the Mac wakes.
    func next(now: Double, busy: Bool, last: YoungilMove?) -> YoungilMove? {
        let reset = !started || now - (lastTick ?? now) > 5
        lastTick = now
        if reset {
            started = true
            queue.removeAll()
            mood = .calm
            absence = 0
            nextMood = now + rng.range(30, 180)
            nextMove = now + 0.8
            nextSequence = now + rng.range(45, 120)
            nextBig = now + rng.range(180, 480)
            nextRare = now + rng.range(900, 2400)
        }
        updateMood(now)
        if let pending = reaction, pending.until >= now {
            queue = pending.moves
            reaction = nil
            nextMove = now
            nextSequence = now + rng.range(45, 120)
        } else {
            reaction = nil
            guard !busy else { return nil }
        }
        if queue.isEmpty {
            if now >= nextRare && energetic && now >= nextBig {
                queue = [.peek, .shake, .clap, .cheer]
                rareMoves += 1
                nextRare = now + rng.range(900, 2400)
                nextBig = now + rng.range(180, 480)
            } else if now >= nextBig && energetic {
                queue = [.bounce, .hop, .wag]
                bigMoves += 1
                nextBig = now + rng.range(180, 480)
            } else if now >= nextSequence {
                queue = sequence()
            } else if now >= nextMove {
                let options = mood.small.filter { $0 != last }
                queue = [options[Int(rng.next() * Double(options.count))]]
            } else {
                return nil
            }
            if queue.count > 1 {
                sequences += 1
                nextSequence = now + rng.range(45, 120)
                if queue.first == last { queue.removeFirst() }
            }
        } else if now < nextMove {
            return nil
        }
        let move = queue.removeFirst()
        nextMove = now + move.length + (queue.isEmpty ? rng.range(7, 20) : 0.12)
        return move
    }

    private var nextRare = 0.0
    private var energetic: Bool {
        !quiet && idle < 180 && (6..<21).contains(hour) && mood != .bored && mood != .daydreaming
    }

    private func weight(_ candidate: Mood) -> Double {
        let base = candidate.weight
        if quiet { return base * (candidate == .calm ? 3 : 0.6) }
        switch hour {
        case 6..<9: return base * (candidate == .happy ? 2 : 1)
        case 9..<12: return base * (candidate == .curious ? 2 : 1)
        case 12..<14: return base * (candidate == .calm ? 1.5 : 1)
        case 14..<17: return base * (candidate == .daydreaming ? 2 : 1)
        case 17..<21: return base * (candidate == .playful ? 3 : 1)
        case 21..<24: return base * (candidate == .calm ? 2 : 1)
        default: return base * ([.calm, .daydreaming].contains(candidate) ? 3 : 0.5)
        }
    }
}
