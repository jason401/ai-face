import Foundation

/// All positions are LCD pixels. Hands are screen-left and screen-right.
struct YoungilPose {
    var x = 0.0, y = 0.0, tilt = 0.0, nod = 0.0, turn = 0.0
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
    // A sharper response for eyes than for the torso. Tail settles last.
    typealias Channel = WritableKeyPath<Self, Double>
    static let channels: [(Double,[Channel])] = [
        (19,[\.x,\.y,\.tilt,\.nod,\.turn,\.leftFoot,\.rightFoot,\.stride,\.kick]),
        (24,[\.lx,\.ly,\.rx,\.ry,\.behind]), (18,[\.ear,\.keyboard]), (11,[\.tail]),
        (36,[\.gazeX,\.gazeY,\.smile,\.open,\.brow,\.lift,\.width,\.slant]), (60,[\.left,\.right])
    ]
}

final class YoungilMotion {
    private(set) var pose = YoungilPose()
    private var velocity = YoungilPose()
    private var last: Double?
    private var entered = 0.0
    private var launch: Double?
    private var eyeChange = -10.0
    private var nextEyes = Eye.normal
    private var nextBlink = 1.8, blink = -10.0, nextLook = 1.1
    private var glance = 0.0
    private var lastFX = 0
    private(set) var mood = ""
    private(set) var fast = true
    private var origin = 0.0
    private var releaseAt = -1.0
    private let animator = FaceAnimator()

    init() {
        for (_,keys) in YoungilPose.channels {
            for k in keys { velocity[keyPath:k] = 0 }
        }
    }

    func step(_ id: String, frames: [Frame], now: Double) -> YoungilPose {
        if last == nil { origin = now }
        let dt = min(0.25, max(0, now-(last ?? now)))
        last = now
        let clock = now-origin
        if id != mood {
            if let start = launch, now < start { launch = nil }
            if id == "happy" && launch == nil { launch = now + (pose.keyboard > 0.1 ? 0.42 : 0.23) }
            if mood == "processing" { releaseAt = now }
            mood = id
            entered = now
        }
        let t = now-entered
        animator.show(id, frames: frames, now: now)
        animator.step(now)
        var f = animator.pose
        if animator.emotion.isEmpty {
            f.v[P.left] = 100; f.v[P.right] = 100; f.eyes = Eye.normal
        }
        var target = YoungilPose()
        target.left = f.v[P.left]/100; target.right = f.v[P.right]/100
        target.gazeX = f.v[P.x]*0.38; target.gazeY = f.v[P.y]*0.4
        target.smile = f.v[P.smile]; target.open = f.v[P.open]
        target.width = f.v[P.width]; target.slant = f.v[P.tilt]
        target.brow = f.v[P.brow]; target.lift = f.v[P.lift]
        target.eyes = f.eyes; target.fx = f.fx
        let breath = sin(clock * (id == "sleeping" ? 1.45 : 2.35))
        target.y = 1.3*breath
        target.tail = 0.14*sin(clock*2.1) + 0.05*sin(clock*3.6)
        target.ear = breath*1.2
        let flight = now - (launch ?? (now+5))
        if flight > 0.64 { launch = nil }
        target.act(id, t, flight: flight, keyboard: pose.keyboard)
        if id != "processing" && now-releaseAt < 0.10 && releaseAt >= 0 {
            target.keyboard = pose.keyboard
            target.hands(94,157,146,157)
        }
        if clock >= nextBlink {
            blink = clock
            nextBlink = clock + 3.6 + 1.1*sin(clock*1.85)
        }
        if clock >= nextLook {
            glance = 3.8*sin(clock*2.9)
            nextLook = clock + 2.1 + 0.7*cos(clock*3.6)
        }
        if id == "calm" { target.gazeX += glance }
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
        for (rate,keys) in YoungilPose.channels {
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
        pose.jump = flight >= 0 && flight <= 0.42 ? 14*4*(flight/0.42)*(1-flight/0.42) : 0
        pose.squash = pulse(flight+0.20,0.20)*6 + pulse(flight-0.42,0.21)*5
        fast = t < 1.3 || launch != nil || switchAge < 0.22 || clock-blink < 0.23 ||
            abs(target.ly-pose.ly) > 1.2 || abs(target.ry-pose.ry) > 1.2 ||
            abs(target.gazeX-pose.gazeX) > 0.7 || abs(target.left-pose.left) > 0.08 ||
            abs(target.right-pose.right) > 0.08 || lastFX != pose.fx ||
            ["talking","processing","reading","nervous","cold","furious","terrified"].contains(id)
        lastFX = pose.fx
        return pose
    }
}

func pulse(_ time: Double, _ duration: Double) -> Double {
    guard time > 0 && time < duration else { return 0 }
    let v = sin(Double.pi*time/duration)
    return v*v
}
