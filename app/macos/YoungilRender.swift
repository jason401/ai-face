import Cocoa

/// 2.5D chibi rig in top-left 240x240 LCD coordinates.
/// Preserves cute chibi proportions (plump 118x126 head anchored at the neck pivot so it never detaches,
/// compact 63x60 pear torso, plump curved 2-bone IK limbs with C1 continuous stretch/blending, crisp outlined
/// rotated paws, 2-pass seamless shoulders behind the chin, raised arms layered cleanly between ears and cheeks,
/// volume-preserving squash, 2.5D head parallax, soft chin & ground shadows).
final class YoungilRender {
    let art: YoungilArt
    // Main thread only, shared by board, panel and picker. The preview and in-flight
    // image usually have their own backing store. makeImage() snapshots stay immutable
    // even when a consumer keeps one longer than a full turn of the ring.
    private var canvases = [CGContext?](repeating: nil, count: 3)
    private var index = 0

    init(art: YoungilArt) { self.art = art }

    private func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = max(0.0, min(1.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// C1-continuous 2-bone IK with a 3D pole vector projected to 2D (never flips or snaps).
    /// Soft reach clamp has unit slope at `maxReach`; `curveSlack` ramps in smoothly so chibi limbs stay soft.
    private func solveIK2(root: CGPoint, target: CGPoint, l1: Double, l2: Double,
                          pole: (Double, Double, Double), maxStretch: Double = 0.14,
                          curveSlack: Double = 0.05) -> (joint: CGPoint, end: CGPoint) {
        let dx = target.x - root.x, dy = target.y - root.y
        let rawDist = hypot(dx, dy)
        let maxReach = (l1 + l2) * 0.995
        let minReach = max(4.0, abs(l1 - l2) + 4.0)
        let dist: Double
        if rawDist > maxReach {
            let over = rawDist - maxReach
            let span = max(1.0, (l1 + l2) * maxStretch)
            // C1 at over = 0: d/d(over) [span * (1 - exp(-over / span))] = 1.
            dist = maxReach + span * (1.0 - exp(-over / span))
        } else if rawDist < minReach {
            dist = minReach
        } else {
            dist = rawDist
        }
        let ux = rawDist > 1e-4 ? dx / rawDist : 0
        let uy = rawDist > 1e-4 ? dy / rawDist : 1
        let end = pt(root.x + ux * dist, root.y + uy * dist)
        // Smooth slack ramp so elbow curvature never jumps at rawDist == maxReach.
        let slackRamp = smoothstep(0.75, 1.15, rawDist / maxReach)
        let baseStretch = dist > maxReach ? dist / maxReach : 1.0
        let stretch = baseStretch * (1.0 + curveSlack * slackRamp)
        let a = l1 * stretch, b = l2 * stretch
        let cosA = max(-1.0, min(1.0, (a*a + dist*dist - b*b) / (2 * a * dist)))
        let sinA = sqrt(max(0.0, 1.0 - cosA * cosA))
        let dotPU = pole.0 * ux + pole.1 * uy
        let bx = pole.0 - dotPU * ux, by = pole.1 - dotPU * uy, bz = pole.2
        let blen = sqrt(bx*bx + by*by + bz*bz)
        let nx = bx / blen, ny = by / blen
        let joint = pt(root.x + (ux * cosA + nx * sinA) * a,
                       root.y + (uy * cosA + ny * sinA) * a)
        return (joint, end)
    }

    /// Exact de Casteljau split of quadratic Bezier (p0, pc, p2) at t in [0, 1].
    private func splitQuad(_ p0: CGPoint, _ pc: CGPoint, _ p2: CGPoint, _ t: Double)
        -> (first: (CGPoint, CGPoint, CGPoint), second: (CGPoint, CGPoint, CGPoint)) {
        func mix(_ a: CGPoint, _ b: CGPoint, _ u: Double) -> CGPoint {
            pt(a.x + (b.x - a.x) * u, a.y + (b.y - a.y) * u)
        }
        let q0 = mix(p0, pc, t)
        let q1 = mix(pc, p2, t)
        let m = mix(q0, q1, t)
        return ((p0, q0, m), (m, q1, p2))
    }

    /// Advance a separate rig at the live cadence. Skipping straight to the still would
    /// miss eye switches, intermediate keyframes and the lead-in to each gesture.
    func pickerFrame(_ id: String, frames: [Frame], cap: NSColor, closeUp: Bool = false) -> CGImage? {
        let motion = YoungilMotion()
        let tick: Int
        switch id {
        case "happy": tick = 13    // apex
        case "surprised", "furious": tick = 9    // first reaction
        case "waking": tick = 36   // full stretch
        default:
            // Let slow expressions like dazed reach their first pose before the first blink.
            let moveMS = frames.first?.v[F.move] ?? 0
            tick = max(20, min(48, moveMS * 30 / 1000 + 3))
        }
        for i in 0...tick {
            _ = motion.step(id, frames: frames, now: Double(i) / 30)
        }
        return frame(motion.pose, cap: cap, now: Double(tick) / 30, closeUp: closeUp)
    }

    /// Circular preview for the 56 pt panel and 40 pt expression picker.
    static func preview(_ image: CGImage, side: CGFloat) -> NSImage {
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(ovalIn: rect).addClip()
            NSGraphicsContext.current?.cgContext.interpolationQuality = .high
            NSGraphicsContext.current?.cgContext.draw(image, in: rect)
            return true
        }
    }

    func frame(_ p: YoungilPose, cap: NSColor, now: Double, closeUp: Bool = false) -> CGImage? {
        if canvases[index] == nil {
            canvases[index] = CGContext(data: nil, width: 240, height: 240, bitsPerComponent: 8, bytesPerRow: 960,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        guard let c = canvases[index] else { return nil }
        index = (index + 1) % canvases.count
        c.saveGState()
        defer { c.restoreGState() }
        c.beginPath()
        c.translateBy(x: 0, y: 240); c.scaleBy(x: 1, y: -1)
        c.setFillColor(NSColor.black.cgColor); c.fill(CGRect(x:0,y:0,width:240,height:240))
        c.interpolationQuality = .high
        c.setLineCap(.round); c.setLineJoin(.round)

        // Native 240x240 upper-body close-up camera: same 1.38x framing as the popover,
        // clipped to the circular LCD with gentle jump follow so the cap stays inside the glass.
        c.saveGState()
        if closeUp {
            c.addEllipse(in: CGRect(x: 1, y: 1, width: 238, height: 238))
            c.clip()
            let camScale = 240.0 / 174.0
            let camCenterY = 96.0 - p.jump * 0.35
            c.translateBy(x: 120.0, y: 120.0)
            c.scaleBy(x: camScale, y: camScale)
            c.translateBy(x: -120.0, y: -camCenterY)
        }

        let fur = NSColor(srgbRed:0.847, green:0.420, blue:0.169, alpha:1) // matches Parts.png (216, 107, 43)

        func sprite(_ image: CGImage, _ x: Double, _ y: Double, _ w: Double, _ h: Double,
                    _ angle: Double = 0, tint: NSColor? = nil) {
            c.saveGState()
            c.translateBy(x:x,y:y); c.rotate(by:angle); c.scaleBy(x:w < 0 ? -1 : 1,y:-1)
            let box = CGRect(x:-abs(w)/2,y:-h/2,width:abs(w),height:h)
            if let tint {
                c.clip(to:box,mask:image); c.setFillColor(tint.cgColor); c.fill(box)
            } else { c.draw(image,in:box) }
            c.restoreGState()
        }
        func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ color: NSColor) {
            c.setFillColor(color.cgColor)
            c.fillEllipse(in:CGRect(x:x-w/2,y:y-h/2,width:w,height:h))
        }
        func curve(_ a: CGPoint, _ b: CGPoint, _ control: CGPoint, _ width: Double,
                   _ color: NSColor = .black, lineCap: CGLineCap = .round) {
            c.setStrokeColor(color.cgColor); c.setLineWidth(width); c.setLineCap(lineCap)
            c.beginPath(); c.move(to:a); c.addQuadCurve(to:b,control:control); c.strokePath()
            c.setLineCap(.round)
        }

        // Core chibi rig metrics: plump 118x126 head snugly anchored at neck pivot over plump 63x60 pear torso.
        let x = 120.0 + p.x
        let sq = max(-0.16, min(0.18, p.squash))
        let scaleY = 1.0 - sq
        let scaleX = 1.0 / scaleY
        let dy = p.y - p.jump
        let groundY = 207.5
        let hipPivotY = 196.0 + dy
        let keyboard = max(0.0, min(1.0, p.keyboard))
        let lean = p.lean * (1.0 - keyboard)

        // Subtle warm ground pad under feet that shrinks and fades on jump (low-contrast on #000 LCD).
        let airFactor = max(0.0, min(1.0, (p.jump + max(0.0, -p.y) * 0.5) / 16.0))
        let shadowScale = 1.0 - 0.35 * airFactor
        let shadowAlpha = 0.14 * (1.0 - 0.60 * airFactor)
        let padColor = NSColor(srgbRed: 0.36, green: 0.28, blue: 0.24, alpha: shadowAlpha)
        oval(x, 216.5, 62 * shadowScale, 8.5 * shadowScale, padColor.withAlphaComponent(shadowAlpha * 0.45))
        oval(x, 216.5, 42 * shadowScale, 5.5 * shadowScale, padColor)

        // 2-bone IK for short plump chibi legs (smooth curved knees, ankle plantarflexion on lift/jump).
        struct LegIK {
            let d: Double
            let hip, knee, ankle, foot: CGPoint
            let angle: Double
        }
        let legs: [LegIK] = [-1.0, 1.0].map { d in
            let lift = d < 0 ? p.leftFoot : p.rightFoot
            let kick = d < 0 ? p.kick : 0.0
            let air = max(0.0, min(1.0, (p.jump + lift) / 10.0))
            let footFollow = 0.55 + 0.45 * air
            let footX = 120.0 + p.x * footFollow + d * (16.5 + p.stride) - kick
            let footY = groundY - p.jump - lift
            let hip = pt(x + d * 12.5, 185.0 + dy + sq * 3.0)
            let ankleTarget = pt(footX, footY - 3.5)
            let ik = solveIK2(root: hip, target: ankleTarget, l1: 10.5, l2: 10.5,
                              pole: (d * 0.25, -0.22, 0.94), maxStretch: 0.18, curveSlack: 0.02)
            let toeDrop = d * (min(0.26, lift * 0.022) + min(0.22, p.jump * 0.018))
            let kickAngle = d < 0 ? kick * 0.024 : 0.0
            return LegIK(d: d, hip: hip, knee: ik.joint, ankle: ik.end,
                         foot: pt(ik.end.x, ik.end.y + 3.5), angle: toeDrop + kickAngle)
        }

        // Upper-body transform: leans around hips with volume-preserving squash-stretch.
        func upperBody(_ draw: () -> Void) {
            c.saveGState()
            c.translateBy(x: x, y: hipPivotY)
            c.rotate(by: lean)
            c.scaleBy(x: scaleX, y: scaleY)
            c.translateBy(x: -x, y: -hipPivotY)
            draw()
            c.restoreGState()
        }

        // Torso & neck anchor in upperBody local space (head is anchored to neckY so chin never detaches).
        let bodyCenterY = 166.5 + dy
        let neckY = 144.0 + dy
        let neckX = x + p.turn * 0.32
        let headCenterY = neckY - 56.5 + p.nod * 0.68

        // Five arm layers with continuously blended IK poles/stretch/cheek-clearance:
        // - side: hanging beside the belly (2-pass seamless shoulder + crisp armpit separation)
        // - typing: curving down beside the belly to the desk keyboard behind the chin
        // - belly: crossing over the belly (shoulder tucked cleanly behind chin)
        // - raised: waving/cheering/stretching beside the head (unbroken curve in front of ears, behind cheeks)
        // - face: touching chin/mouth/eye/forehead or clapping high (smooth forearm in front of the face)
        enum ArmLayer { case side, typing, belly, raised, face }
        struct ArmIK {
            let d: Double
            let shoulder, elbow, wrist: CGPoint
            let handAngle: Double
            let layer: ArmLayer
        }
        let arms: [ArmIK] = [-1.0, 1.0].map { d in
            var rawX = (d < 0 ? p.lx : p.rx) + p.x * (1.0 - keyboard)
            var rawY = (d < 0 ? p.ly : p.ry) + (p.y - p.jump) * (1.0 - keyboard)
            if closeUp {
                // Keep typing paws aligned with the raised close-up desk keyboard.
                rawY -= 20.0 * keyboard
                // Softly tuck very wide raised gestures (wave, triumph, stretch) inside the 1.28" circle.
                let wide = abs(rawX - 120.0)
                let raiseHint = smoothstep(156.0, 126.0, rawY) * (1.0 - smoothstep(0.02, 0.15, keyboard))
                if wide > 62.0 && raiseHint > 0.001 {
                    let tucked = 62.0 + (wide - 62.0) * 0.45
                    let targetX = 120.0 + (rawX < 120.0 ? -tucked : tucked)
                    rawX += (targetX - rawX) * raiseHint
                }
            }
            let clampedY = min(206.0, rawY)
            let riseAboveShoulder = max(0.0, (150.5 + dy) - clampedY)
            let shoulderLift = min(7.5, riseAboveShoulder * 0.11)
            let shoulder = pt(x + d * (16.0 - shoulderLift * 0.12), 150.5 + dy - shoulderLift)
            // Continuous 0...1 weights prevent any single-frame pole, stretch, or cheek-push jump.
            let nonKey = 1.0 - smoothstep(0.02, 0.15, keyboard)
            let raiseW = smoothstep(156.0, 126.0, clampedY) * nonKey
            let centerW = smoothstep(46.0, 22.0, abs(rawX - neckX))
            let deepCenterW = smoothstep(26.0, 10.0, abs(rawX - neckX))
            let sideRaiseW = raiseW * (1.0 - centerW)
            let faceW = raiseW * centerW
            let baseW = max(0.0, 1.0 - sideRaiseW - faceW)
            let poleX = d * (baseW * (0.42 + 0.30 * raiseW) + sideRaiseW * 0.88 + faceW * (0.86 + 0.10 * deepCenterW))
            let poleY = baseW * 0.16 * (1.0 - raiseW) + sideRaiseW * 0.32 + faceW * 0.18
            let poleZ = -(baseW * (0.88 - 0.30 * raiseW) + sideRaiseW * 0.35 + faceW * (0.40 - 0.18 * deepCenterW))
            let maxStretch = 0.14 + 0.56 * raiseW + 0.24 * sideRaiseW
            let curveSlack = 0.04 + 0.02 * sideRaiseW + (0.05 + 0.05 * deepCenterW) * faceW
            let ik = solveIK2(root: shoulder, target: pt(rawX, clampedY), l1: 18.0, l2: 17.5,
                              pole: (poleX, poleY, poleZ), maxStretch: maxStretch, curveSlack: curveSlack)
            var elbow = ik.joint
            var wrist = ik.end
            // Smooth cheek clearance for side-raised arms so the paw stays clearly visible in front of the ear.
            let clearW = sideRaiseW * smoothstep(144.0, 120.0, wrist.y)
            if clearW > 0.001 {
                let dyCheek = (wrist.y - (headCenterY + 14.0)) / 36.0
                let cheekProfile = max(0.0, 1.0 - dyCheek * dyCheek)
                let cheekMinX = neckX + d * (52.0 + 16.0 * cheekProfile)
                let deficit = max(0.0, d * (cheekMinX - wrist.x))
                if deficit > 0 {
                    let push = d * deficit * clearW
                    wrist = pt(wrist.x + push, wrist.y)
                    elbow = pt(elbow.x + push * 0.65, elbow.y + 4.0 * clearW)
                }
            }
            let foreAngle = atan2(wrist.y - elbow.y, wrist.x - elbow.x) - Double.pi / 2
            let layer: ArmLayer
            if keyboard > 0.05 {
                layer = .typing
            } else if clampedY < 149.0 && abs(rawX - neckX) < 35.0 {
                layer = .face
            } else if clampedY < 146.0 {
                layer = .raised
            } else if abs(wrist.x - x) < 28.0 && wrist.y > 134.0 {
                layer = .belly
            } else {
                layer = .side
            }
            return ArmIK(d: d, shoulder: shoulder, elbow: elbow, wrist: wrist,
                         handAngle: foreAngle, layer: layer)
        }

        // Crisp outlined dedicated hand sprite from Parts.png, aligned smoothly to the forearm tangent.
        func drawPaw(_ arm: ArmIK) {
            if keyboard < 0.98 {
                let tip = pt(arm.wrist.x + cos(arm.handAngle + Double.pi/2) * 2.0,
                             arm.wrist.y + sin(arm.handAngle + Double.pi/2) * 2.0)
                c.saveGState(); c.setAlpha(1 - keyboard)
                sprite(art.hand, tip.x, tip.y, -arm.d * 24.5, 21.5, arm.handAngle)
                c.restoreGState()
            }
        }
        func drawTypingFingers(_ arm: ArmIK) {
            if keyboard > 0.02 {
                let scale = closeUp ? 0.84 : 1.0
                c.saveGState(); c.setAlpha(keyboard)
                sprite(art.fingers, arm.wrist.x, arm.wrist.y, -arm.d * 38.0 * scale, 25.0 * scale)
                c.restoreGState()
            }
        }

        let armOutline = 19.2
        let armFur = 14.2

        // 1. Tail inside upper-body hierarchy (anchored to lower back, follows lean and squash).
        upperBody {
            c.saveGState()
            c.translateBy(x: x + 15.0, y: 182.0 + dy)
            c.rotate(by: p.tail)
            sprite(art.tail, 22, -13, 51, 48)
            c.restoreGState()
        }

        // 2. Short plump curved chibi legs & rotated feet.
        for leg in legs {
            curve(leg.hip, leg.ankle, leg.knee, 20.5, .black)
        }
        for leg in legs {
            curve(leg.hip, leg.ankle, leg.knee, 15.5, fur)
            sprite(art.foot, leg.foot.x, leg.foot.y, leg.d * 35.0, 22.5, leg.angle)
        }

        // 3. Upper body: 2-pass seamless shoulder outline behind chin + crisp inner arm separation + ears + raised arms + head.
        upperBody {
            // Arms tucked behind the back (e.g. shy).
            if p.behind > 0.5 {
                for arm in arms {
                    curve(arm.shoulder, arm.wrist, arm.elbow, armOutline, .black)
                }
                for arm in arms {
                    curve(arm.shoulder, arm.wrist, arm.elbow, armFur, fur)
                    drawPaw(arm)
                }
            }

            // Pass 1 (unified silhouette): torso outline + side/typing/face upper-arm outlines.
            sprite(art.body, x, bodyCenterY, 63, 60)
            if p.behind <= 0.5 {
                for arm in arms {
                    switch arm.layer {
                    case .side, .typing:
                        curve(arm.shoulder, arm.wrist, arm.elbow, armOutline, .black)
                    case .face:
                        let (upper, _) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.45)
                        curve(upper.0, upper.2, upper.1, armOutline, .black)
                    case .belly, .raised:
                        break
                    }
                }
            }

            // Pass 2 (unified interior fur fill): erases internal shoulder seams cleanly.
            sprite(art.bodyInner, x, bodyCenterY, 63, 60)
            if p.behind <= 0.5 {
                for arm in arms {
                    switch arm.layer {
                    case .side, .typing:
                        // Crisp armpit/inner-arm separation below the shoulder (butt cap leaves zero dot at shoulder).
                        let (_, lower) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.30)
                        curve(lower.0, lower.2, lower.1, armOutline, .black, lineCap: .butt)
                        curve(arm.shoulder, arm.wrist, arm.elbow, armFur, fur)
                        drawPaw(arm)
                    case .belly:
                        // Arms crossing over belly: seamless shoulder under chin + crisp outline below shoulder.
                        curve(pt(arm.shoulder.x + 1.2, arm.shoulder.y + 2.0),
                              pt(arm.wrist.x + 1.2, arm.wrist.y + 2.0),
                              pt(arm.elbow.x + 1.2, arm.elbow.y + 2.0),
                              14.0, NSColor.black.withAlphaComponent(0.12))
                        let (_, fore) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.12)
                        curve(fore.0, fore.2, fore.1, armOutline, .black, lineCap: .butt)
                        curve(arm.shoulder, arm.wrist, arm.elbow, armFur, fur)
                        drawPaw(arm)
                    case .face:
                        let (upper, _) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.45)
                        curve(upper.0, upper.2, upper.1, armFur, fur)
                    case .raised:
                        break
                    }
                }
            }

            // Soft cast shadow from the chin onto the upper chest (clipped cleanly to torso interior).
            c.saveGState()
            c.translateBy(x: x, y: bodyCenterY); c.scaleBy(x: 1, y: -1)
            c.clip(to: CGRect(x: -31.5, y: -30.0, width: 63, height: 60), mask: art.bodyInner)
            c.scaleBy(x: 1, y: -1); c.translateBy(x: -x, y: -bodyCenterY)
            let chinShadowY = bodyCenterY - 21.5 + max(-2.5, min(3.5, p.nod * 0.4))
            let chinAlpha = max(0.08, min(0.28, 0.20 + p.nod * 0.012))
            let umber = NSColor(srgbRed:0.36, green:0.13, blue:0.03, alpha:1)
            oval(neckX, chinShadowY + 1.0, 48, 13, umber.withAlphaComponent(chinAlpha * 0.45))
            oval(neckX, chinShadowY - 1.5, 38, 9, umber.withAlphaComponent(chinAlpha * 0.72))
            c.restoreGState()

            // Head transform helper (anchored at neck pivot inside upperBody so chin never detaches).
            let headSqInvX = pow(scaleX, -0.55), headSqInvY = pow(scaleY, -0.55)
            func inHeadSpace(_ draw: () -> Void) {
                c.saveGState()
                c.translateBy(x: neckX, y: neckY)
                c.scaleBy(x: headSqInvX, y: headSqInvY)
                c.rotate(by: p.tilt)
                c.translateBy(x: 0, y: headCenterY - neckY)
                draw()
                c.restoreGState()
            }

            let tx = max(-10.0, min(10.0, p.turn))
            let ty = max(-8.0, min(8.0, p.nod * 0.35))
            let headW = 118.0, headH = 126.0

            // 4a. Head Depth Layer 1 (back): ears move opposite to yaw and foreshorten slightly.
            inHeadSpace {
                for d in [-1.0, 1.0] {
                    let earScaleX = 1.0 - d * max(-0.20, min(0.20, tx * 0.020))
                    let earX = d * 59.0 - tx * 0.55
                    let earY = 19.5 + p.ear - ty * 0.32
                    sprite(art.ear, earX, earY, -d * 50.0 * earScaleX, 59.0, d * p.ear * 0.035)
                }
            }

            // 4b. Raised arms (wave, cheer, happy, stretch, scratch, triumph, waking, shrug):
            //     unbroken curve in front of ears and behind cheeks; outline starts just past shoulder so no ring shows on chest.
            if p.behind <= 0.5 {
                for arm in arms where arm.layer == .raised {
                    let (_, outSub) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.14)
                    curve(outSub.0, outSub.2, outSub.1, armOutline, .black, lineCap: .butt)
                }
                for arm in arms where arm.layer == .raised {
                    curve(arm.shoulder, arm.wrist, arm.elbow, armFur, fur)
                    drawPaw(arm)
                }
            }

            // 4c. Head Depth Layers 2–5: skull, 2.5D sliding face mask, linework & cap, big cute glossy eyes & mouth.
            inHeadSpace {
                sprite(art.headSkull, 0, 0, headW, headH)

                c.saveGState()
                c.scaleBy(x: 1, y: -1)
                c.clip(to: CGRect(x: -headW/2, y: -headH/2, width: headW, height: headH), mask: art.headInterior)
                c.scaleBy(x: 1, y: -1)
                sprite(art.faceMask, tx * 0.42, ty * 0.25, headW, headH)
                c.restoreGState()

                sprite(art.headLines, 0, 0, headW, headH)
                sprite(art.cap, 0, 0, headW, headH, tint: cap)

                let fx = tx * 0.70, fy = ty * 0.42
                let pink = NSColor(srgbRed:1,green:0.32,blue:0.50,alpha:1)
                let warmCheek = NSColor(srgbRed:0.98,green:0.46,blue:0.42,alpha:0.14)
                for d in [-1.0, 1.0] {
                    let persp = 1.0 - d * max(-0.14, min(0.14, tx * 0.013))
                    let ex = fx + d * 23.8 * (1.0 - d * tx * 0.005)
                    let ey = 15.5 + fy
                    let lid = d < 0 ? p.left : p.right
                    if p.fx & FX_BLUSH != 0 {
                        oval(ex + d*7.0, ey + 14.0, 14.5 * persp, 6.2, pink.withAlphaComponent(0.50))
                    } else {
                        oval(ex + d*7.5, ey + 14.5, 11.5 * persp, 5.0, warmCheek)
                    }
                    let h = max(1.7, 17.0 * lid)
                    switch p.eyes {
                    case Eye.happy, Eye.calm:
                        let bend = (p.eyes == Eye.happy ? -1.0 : 1.0) * max(0.3, lid)
                        curve(pt(ex - 13.0*persp, ey - 4.0*bend), pt(ex + 13.0*persp, ey - 4.0*bend), pt(ex, ey + 16.0*bend), 4.2)
                    case Eye.heart:
                        sprite(art.heart, ex, ey, 30.0 * persp, 25.0 * max(0.1, lid))
                    case Eye.cross, Eye.squeeze:
                        let a = p.eyes == Eye.cross ? -d : d
                        for sign in [-1.0, 1.0] {
                            let b = pt(ex - d*10.0*persp, ey + sign*min(11.0, h))
                            let end = pt(ex + d*10.0*persp, ey - sign*min(11.0, h))
                            let mid = pt(ex - a*10.0*persp, ey)
                            curve(end, p.eyes == Eye.cross ? b : mid, p.eyes == Eye.cross ? pt(ex, ey) : mid, 4.0)
                        }
                    case Eye.dot:
                        oval(ex, ey, 10.0 * persp, min(10.0, 2*h), .black)
                    case Eye.star, Eye.spiral:
                        c.saveGState(); c.translateBy(x: ex, y: ey); c.scaleBy(x: persp, y: max(0.1, lid))
                        c.setStrokeColor(NSColor.black.cgColor); c.setLineWidth(3)
                        c.beginPath()
                        let star = p.eyes == Eye.star
                        for i in 0...(star ? 10 : 64) {
                            let r = star ? (i%2 == 0 ? 15.0 : 6.0) : Double(i)*0.22
                            let a = star ? Double(i)*Double.pi/5 - Double.pi/2 : Double(i)*0.2 + now*4
                            let v = pt(r*cos(a), r*sin(a))
                            if i == 0 { c.move(to: v) } else { c.addLine(to: v) }
                        }
                        if star { c.setFillColor(NSColor.black.cgColor); c.fillPath() } else { c.strokePath() }
                        c.restoreGState()
                    default:
                        let w = (p.eyes == Eye.big ? 18.0 : 15.6) * persp
                        oval(ex, ey, w*2+1, h*2+1, .black)
                        if h > 2 {
                            let box = CGRect(x: ex-w+2, y: ey-h+2, width: w*2-4, height: h*2-4)
                            c.saveGState(); c.addEllipse(in: box); c.clip()
                            oval(ex, ey, 42, 42, .white)
                            let pupil = ex + p.gazeX*persp - d*1.4, py = ey + p.gazeY
                            oval(pupil, py, 17.0*persp, 22.8, .black)
                            oval(pupil + 2.8*persp, py - 5.8, 4.4*persp, 4.4, .white)
                            oval(pupil - 2.6*persp, py + 4.8, 2.0*persp, 2.0, NSColor.white.withAlphaComponent(0.75))
                            c.restoreGState()
                        }
                    }
                    if p.lift > 0.25 || abs(p.brow) > 1 {
                        let y = ey - 13.0 - p.lift*0.72
                        c.saveGState(); c.setAlpha(min(1, max(p.lift, abs(p.brow))/2))
                        curve(pt(ex + d*13.0*persp, y + p.brow*0.56), pt(ex - d*12.0*persp, y - p.brow*0.56), pt(ex, y-2), 3.4)
                        c.restoreGState()
                    }
                    if p.fx & FX_TEAR != 0 { oval(ex + d*6.0, ey + 15.0 + now.truncatingRemainder(dividingBy:1)*11.0, 6.0, 10.0, .systemBlue) }
                }
                let mouth = max(5.0, p.width * 0.148), my = 37.5 + fy - p.smile * 0.068
                if p.open > 4 {
                    sprite(art.grin, fx, my + 1, max(12.0, mouth*2), min(23, 5.0 + p.open*0.70), -p.slant*0.025)
                } else {
                    curve(pt(fx - mouth, my + p.slant*0.26), pt(fx + mouth, my - p.slant*0.26), pt(fx, my + p.smile*0.58), 3.5)
                }
                if p.fx & FX_SWEAT != 0 { oval(45 + tx*0.35, -9 + 4.0*sin(now*5), 8.0, 13.0, .systemCyan) }
            }
        }

        // 5. Desk keyboard (world-fixed) + typing fingers over keys.
        if keyboard > 0.005 {
            let keyY = closeUp ? 160.0 : 189.0
            let keyW = closeUp ? 92.0 : 116.0
            let keyH = closeUp ? 23.0 : 29.0
            c.saveGState(); c.setAlpha(keyboard)
            sprite(art.keys, 120, keyY + 28*(1-keyboard), keyW, keyH); c.restoreGState()
            if p.behind <= 0.5 {
                upperBody {
                    for arm in arms { drawTypingFingers(arm) }
                }
            }
        }

        // 6. Face-touching forearms (yawn, facepalm, touched, crying, thinking, clap):
        //    outline and fur start together so no un-outlined fur ever crosses the chin.
        if p.behind <= 0.5 {
            upperBody {
                for arm in arms where arm.layer == .face {
                    let (_, fore) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.28)
                    let (_, bridge) = splitQuad(arm.shoulder, arm.elbow, arm.wrist, 0.25)
                    curve(pt(fore.0.x + 1.4, fore.0.y + 2.2),
                          pt(fore.2.x + 1.4, fore.2.y + 2.2),
                          pt(fore.1.x + 1.4, fore.1.y + 2.2),
                          14.5, NSColor.black.withAlphaComponent(0.14))
                    curve(fore.0, fore.2, fore.1, armOutline, .black, lineCap: .butt)
                    curve(bridge.0, bridge.2, bridge.1, armFur, fur)
                    drawPaw(arm)
                }
            }
        }

        c.restoreGState()   // leave close-up camera so effects stay crisp inside the 240x240 LCD
        effects(p.fx, c, now)
        return c.makeImage()
    }

    private func effects(_ fx: Int, _ c: CGContext, _ now: Double) {
        // Existing FACE8 effect bits. The four gesture bits are played by the rig.
        let labels = [(FX_ZZZ,"zZ"),(16,"♥"),(32,"💢"),(64,"?"),(128,"!"),(256,"✦"),(512,"♪"),(FX_BULB,"💡")]
        guard labels.contains(where:{ fx & $0.0 != 0 }) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext:c,flipped:true)
        var index = 0
        for (flag,label) in labels where fx & flag != 0 {
            let color: NSColor = flag == 16 ? .systemPink : .systemYellow
            let point = pt(index%2 == 0 ? 176 : 42,39+sin(now*4)*3+Double(index/2)*19)
            (label as NSString).draw(at:point,withAttributes:[.font:NSFont.boldSystemFont(ofSize:19),.foregroundColor:color])
            index += 1
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}
