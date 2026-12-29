import Foundation

/// Advance the rig every 30 Hz tick. Only the expensive drawing is decimated.
struct YoungilCadence {
    private var ticksSinceFrame = 0
    private var first = true

    mutating func due(interval: Int) -> Bool {
        ticksSinceFrame += 1
        guard first || ticksSinceFrame >= interval else { return false }
        first = false
        ticksSinceFrame = 0
        return true
    }
}

/// All positions are LCD pixels. Hands are screen-left and screen-right.
struct YoungilPose {
    var x = 0.0, y = 0.0, tilt = 0.0, nod = 0.0, turn = 0.0, lean = 0.0
    var lx = 88.0, ly = 179.0, rx = 152.0, ry = 179.0
    var leftFoot = 0.0, rightFoot = 0.0, stride = 0.0, kick = 0.0
    var ear = 0.0, tail = 0.0, keyboard = 0.0, behind = 0.0
    var gazeX = 0.0, gazeY = 0.0, left = 1.0, right = 1.0
    var smile = 16.0, open = 0.0, brow = 0.0, lift = 0.0, width = 66.0, slant = 0.0
    var jump = 0.0, squash = 0.0
    var eyes = Eye.normal, fx = 0
    mutating func hands(_ a: Double, _ b: Double, _ c: Double, _ d: Double) {
        lx = a; ly = b; rx = c; ry = d
    }
    mutating func pair(_ span: Double, _ height: Double) {
        hands(120-span,height,120+span,height)
    }
    // Overlapping action by mass: torso settles slowest, then head, hands, feet, face, eyelids. Tail trails last.
    typealias Channel = WritableKeyPath<Self, Double>
    static let channels: [(Double,[Channel])] = [
        (14,[\.x,\.y,\.lean,\.stride,\.squash]),
        (20,[\.tilt,\.nod,\.turn]),
        (26,[\.lx,\.ly,\.rx,\.ry,\.behind]),
        (32,[\.leftFoot,\.rightFoot,\.kick]),
        (18,[\.ear,\.keyboard]),
        (11,[\.tail]),
        (36,[\.gazeX,\.gazeY,\.smile,\.open,\.brow,\.lift,\.width,\.slant]),
        (60,[\.left,\.right])
    ]
}

/// Three layers, as in Muse, Cozmo and Live2D rigs: an autonomous layer that never stops
/// (breath, random blinks, saccades with the head following, sway, ears and tail reacting to the
/// body), the mood layer (group posture plus the mood's own pose), and short moves on top
/// (one entry beat, then fidgets at random gaps without repeating the last one).
final class YoungilMotion {
    private(set) var pose = YoungilPose()
    private var velocity = YoungilPose()
    private var last: Double?
    private var entered = 0.0
    private var launch: Double?
    private var eyeChange = -10.0
    private var nextEyes = Eye.normal
    private var nextBlink = 1.8, blink = -10.0, nextLook = 1.1
    private var double = false
    private var look = (x: 0.0, y: 0.0), head = (x: 0.0, y: 0.0)
    private var breathPhase = 0.0, wavePhase = 0.0, quickPhase = 0.0, tailPhase = 0.0
    private var lastFX = 0
    private var lastJump = 0.0
    private var rng: YoungilRandom
    private let seed: UInt64
    private var autonomous = false
    private var nextMove = 0.8
    private var moveStart = 0.0, moveSide = 1.0
    private(set) var playing: YoungilMove?
    private(set) var history = [YoungilMove]()
    private(set) var blinks = 0, doubles = 0
    private(set) var mood = ""
    private(set) var fast = true
    var renderInterval: Int {
        if fast { return 1 }
        if YoungilBehavior.quiet.contains(mood) { return 5 }
        if mood == "calm" && pose.fx == 0 { return 3 }
        return 2
    }
    private var origin = 0.0
    private var releaseAt = -1.0
    private let animator = FaceAnimator()

    init(seed: UInt64 = 0x59_6F_75_6E_67_69_6C) {
        self.seed = seed
        rng = YoungilRandom(seed:seed)
        for (_,keys) in YoungilPose.channels {
            for k in keys { velocity[keyPath:k] = 0 }
        }
    }

    private func pick(_ id: String) -> YoungilMove? {
        let table = YoungilBehavior.fidgets(id).filter { $0.0 != history.last }
        let total = table.reduce(0) { $0+$1.1 }
        guard total > 0 else { return nil }
        var r = rng.next()*total
        for (move,weight) in table {
            r -= weight
            if r < 0 { return move }
        }
        return table.last?.0
    }

    private func start(_ move: YoungilMove, _ now: Double) {
        playing = move; moveStart = now; moveSide = rng.side()
        history.append(move)
        if history.count > 32 { history.removeFirst(history.count-32) }
    }

    /// Plays one move now, as for a preview or a direct request.
    func play(_ move: YoungilMove, side: Double, now: Double) {
        start(move, now); moveSide = side
    }

    func step(_ id: String, frames: [Frame], now: Double, life: YoungilLife? = nil) -> YoungilPose {
        if last == nil { origin = now }
        let dt = min(0.25, max(0, now-(last ?? now)))
        last = now
        let clock = now-origin
        let posture = YoungilBehavior.posture(id)
        if id != mood || autonomous != (life != nil) {
            autonomous = life != nil
            if let start = launch, now < start { launch = nil }
            if id == "happy" && launch == nil { launch = now + (pose.keyboard > 0.1 ? 0.42 : 0.23) }
            if mood == "processing" { releaseAt = now }
            mood = id
            entered = now
            // A move left over from the last mood would fight the new pose and skip the entry beat.
            playing = nil
            let own = YoungilBehavior.ownEntry.contains(id) || posture.entry == nil
            nextMove = now + (own ? rng.range(posture.gap.0*0.5, posture.gap.1*0.5) : 0.8)
        }
        let t = now-entered
        // Drifting tempo: rhythmic moods keep their beat, but never an exact loop.
        let drift = youngilNoise(clock*0.3, seed)
        breathPhase += dt*posture.breath*(id == "sleeping" ? 0.84 : 1)*(1+0.12*drift)
        wavePhase += dt*5*(1+0.18*youngilNoise(clock*0.37, seed &+ 1))
        quickPhase += dt*13*(1+0.15*youngilNoise(clock*0.41, seed &+ 2))
        tailPhase += dt*2.1*(1+0.3*youngilNoise(clock*0.23, seed &+ 3))
        let swing = 0.8+0.2*youngilNoise(clock*0.19, seed &+ 4)
        animator.show(id, frames: frames, now: now)
        animator.step(now)
        var f = animator.pose
        if animator.emotion.isEmpty {
            f.v[P.left] = 100; f.v[P.right] = 100; f.eyes = Eye.normal
        }
        var target = YoungilPose()
        target.left = f.v[P.left]/100; target.right = f.v[P.right]/100
        target.gazeX = f.v[P.x]*0.38; target.gazeY = f.v[P.y]*0.4+posture.gazeY
        target.smile = f.v[P.smile]; target.open = f.v[P.open]
        target.width = f.v[P.width]; target.slant = f.v[P.tilt]
        target.brow = f.v[P.brow]; target.lift = f.v[P.lift]
        target.eyes = f.eyes; target.fx = f.fx
        // Group posture, then the mood's own pose (which may override it).
        let breath = sin(breathPhase)
        target.y = 1.4*breath+posture.sink
        target.squash = -0.025*breath
        target.tilt = posture.tilt; target.nod = posture.nod
        target.tail = posture.tail + posture.wag*(0.11*sin(tailPhase)+0.05*youngilNoise(clock*0.7, seed &+ 5))
        target.ear = breath*1.2+posture.ear
        target.lean = posture.sway*0.052*youngilNoise(clock*0.21, seed &+ 6)
        target.x = posture.sway*2.4*youngilNoise(clock*0.17, seed &+ 7)
        let flight = now - (launch ?? (now+5))
        if flight > 0.64 { launch = nil }
        target.act(id, t, flight: flight, keyboard: pose.keyboard, wave: swing*sin(wavePhase), quick: swing*sin(quickPhase))
        // Whole-body anticipation crouch, mid-air stretch, and landing squash for the happy jump.
        target.squash += pulse(flight+0.20,0.20)*0.14 - pulse(flight,0.42)*0.10 + pulse(flight-0.42,0.21)*0.13
        if id != "processing" && now-releaseAt < 0.10 && releaseAt >= 0 {
            target.keyboard = pose.keyboard
            target.hands(94,157,146,157)
        }
        if let life {
            if let move = life.next(now: now, busy: playing != nil, last: history.last) { start(move, now) }
            life.apply(&target, now: now)
        } else if playing == nil && now >= nextMove && launch == nil {
            let entry = t < 1.5 && !YoungilBehavior.ownEntry.contains(id) ? posture.entry : nil
            if let move = entry ?? pick(id) { start(move, now) }
            nextMove = .infinity
        }
        if let move = playing {
            let age = now-moveStart
            if age >= move.length {
                playing = nil
                nextMove = now + rng.range(posture.gap.0, posture.gap.1)
            } else {
                move.apply(&target, age, side: moveSide)
            }
        }
        // Weight shift toward the standing foot when one leg lifts (stomp, tap, kick, eager).
        let footDiff = target.leftFoot - target.rightFoot
        target.x += footDiff * 0.16
        target.lean += footDiff * 0.0028
        // Saccades: random targets, a third of them back to centre; the head follows late.
        if clock >= nextLook {
            look = rng.next() < 0.35 ? (0,0) : (rng.range(-5.5,5.5), rng.range(-2.5,2.5))
            nextLook = clock + rng.range(1.2,3.6)
        }
        // Scaled every frame, so a mood that holds the eyes still takes effect at once.
        let range = YoungilBehavior.roam(id), aim = (x: look.x*range, y: look.y*range)
        let follow = 1-exp(-dt/0.14)
        head.x += (aim.x-head.x)*follow; head.y += (aim.y-head.y)*follow
        target.gazeX += aim.x; target.gazeY += aim.y
        target.turn += 0.48*head.x; target.nod += 0.3*head.y; target.tilt += 0.005*head.x
        // Ears and tail lag behind the body.
        let rise = -velocity.y + (dt > 0 ? (pose.jump-lastJump)/dt : 0)
        target.ear += max(-4, min(4, 0.012*rise))
        target.tail += max(-0.12, min(0.12, 0.0015*rise))
        target.y = max(-20, min(22, target.y)); target.x = max(-10, min(10, target.x))
        target.squash = max(-0.16, min(0.18, target.squash))
        // Keyframes, moves and saccades add up: keep the pupil inside the eye white.
        target.gazeX = max(-9, min(9, target.gazeX)); target.gazeY = max(-8, min(8, target.gazeY))
        // Random blinks with the odd double blink.
        if clock >= nextBlink {
            blink = clock; blinks += 1
            if !double && rng.next() < 0.2 {
                double = true; doubles += 1
                nextBlink = clock + 0.28
            } else {
                double = false
                nextBlink = clock + rng.range(2.2,5.2)*posture.blinks
            }
        }
        if target.eyes != nextEyes {
            nextEyes = target.eyes; eyeChange = clock
        }
        let switchAge = clock-eyeChange
        if switchAge >= 0.055 { pose.eyes = nextEyes }
        let automatic = target.eyes == Eye.normal && min(target.left,target.right) > 0.65 &&
            !["reading","processing","focused","sleeping","on_it","happy"].contains(id)
        var lid = 1.0
        if automatic { lid = min(1,abs(clock-blink-0.08)/0.08) }
        if switchAge < 0.12 { lid = min(lid,abs(switchAge-0.06)/0.06) }
        target.left *= lid; target.right *= lid
        // Analytic critically damped spring. Never reset the velocity on an interruption.
        // Moves already carry their own ease/overshoot curve, so brighten action channels slightly to avoid double-damping.
        let moveBoost = playing != nil ? 1.25 : 1.0
        for (baseRate,keys) in YoungilPose.channels {
            let rate = (baseRate >= 20 && baseRate <= 32) ? baseRate * moveBoost : baseRate
            let decay = exp(-rate*dt)
            for k in keys {
                let delta = pose[keyPath:k] - target[keyPath:k]
                let speed = velocity[keyPath:k]
                let b = speed + rate*delta
                pose[keyPath:k] = target[keyPath:k] + (delta+b*dt)*decay
                velocity[keyPath:k] = (speed-rate*b*dt)*decay
            }
        }
        pose.fx = target.fx
        lastJump = pose.jump
        pose.jump = flight >= 0 && flight <= 0.42 ? 14*4*(flight/0.42)*(1-flight/0.42) : 0
        fast = t < 1.3 || launch != nil || playing != nil || switchAge < 0.22 || (automatic && clock-blink < 0.23) ||
            abs(target.ly-pose.ly) > 1.2 || abs(target.ry-pose.ry) > 1.2 ||
            abs(target.squash-pose.squash) > 0.015 ||
            abs(target.gazeX-pose.gazeX) > 0.7 || abs(target.gazeY-pose.gazeY) > 0.7 || abs(target.left-pose.left) > 0.08 ||
            abs(target.right-pose.right) > 0.08 || lastFX != pose.fx ||
            ["talking","processing","reading","nervous","cold","furious","terrified",
             "excited","laughing","cheering","eager","crying","rueful","flustered","hot","dizzy"].contains(id)
        lastFX = pose.fx
        return pose
    }
}

func pulse(_ time: Double, _ duration: Double) -> Double {
    guard time > 0 && time < duration else { return 0 }
    let v = sin(Double.pi*time/duration)
    return v*v
}
