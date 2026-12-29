import Cocoa

/// Rig in top-left LCD coordinates. Each pose is drawn from back to front.
struct YoungilRender {
    let art: YoungilArt

    func frame(_ p: YoungilPose, cap: NSColor, now: Double) -> CGImage? {
        guard let c = CGContext(data: nil, width: 240, height: 240, bitsPerComponent: 8, bytesPerRow: 960,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.translateBy(x: 0, y: 240); c.scaleBy(x: 1, y: -1)
        c.setFillColor(NSColor.black.cgColor); c.fill(CGRect(x:0,y:0,width:240,height:240))
        c.interpolationQuality = .high
        c.setLineCap(.round); c.setLineJoin(.round)
        let fur = NSColor(srgbRed:0.85, green:0.42, blue:0.16, alpha:1)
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
        func curve(_ a: CGPoint, _ b: CGPoint, _ control: CGPoint, _ width: Double, _ color: NSColor = .black) {
            c.setStrokeColor(color.cgColor); c.setLineWidth(width)
            c.beginPath(); c.move(to:a); c.addQuadCurve(to:b,control:control); c.strokePath()
        }
        func limb(_ start: CGPoint, _ end: CGPoint, _ bend: CGPoint, _ width: Double) {
            curve(start,end,bend,width+5); curve(start,end,bend,width,fur)
        }
        let x = 120+p.x, dy = p.y+p.squash-p.jump
        let hy = 86+dy+p.nod, hx = x+p.turn
        c.saveGState()
        c.translateBy(x:x+15,y:182+dy); c.rotate(by:p.tail)
        sprite(art.tail,22,-13,52,49)
        c.restoreGState()
        for d in [-1.0,1.0] {
            let footX = 120+d*(17+p.stride) - (d < 0 ? p.kick : 0)
            let footY = 207-p.jump-(d < 0 ? p.leftFoot : p.rightFoot)
            limb(pt(x+d*13,177+dy),pt(footX,footY-2),pt(footX,186+dy),17)
            sprite(art.foot,footX,footY,d*36,23,d < 0 ? p.kick*0.025 : 0)
        }
        let keyboard = max(0,min(1,p.keyboard))
        func arms() {
            for d in [-1.0,1.0] {
                let handX = d < 0 ? p.lx : p.rx
                let handY = (d < 0 ? p.ly : p.ry) + (p.squash-p.jump)*(1-keyboard)
                let shoulder = pt(x+d*17,150+dy)
                let elbow = pt((shoulder.x+handX)/2+d*(6+min(19,abs(150-handY)*0.32)),
                               (shoulder.y+handY)/2+max(0,(150-handY)*0.26))
                limb(shoulder,pt(handX,handY),elbow,15)
                if keyboard < 0.98 {
                    c.saveGState(); c.setAlpha(1-keyboard)
                    sprite(art.foot,handX,handY,-d*26,23); c.restoreGState()
                }
                if keyboard > 0.02 {
                    c.saveGState(); c.setAlpha(keyboard)
                    sprite(art.fingers,handX,handY,-d*39,26); c.restoreGState()
                }
            }
        }
        // The upper body leans around the hips; the feet stay planted and the keyboard stays put.
        let lean = p.lean*(1-keyboard)
        func leaning(_ draw: () -> Void) {
            c.saveGState()
            c.translateBy(x:x,y:196+dy); c.rotate(by:lean); c.translateBy(x:-x,y:-196-dy)
            draw()
            c.restoreGState()
        }
        leaning {
            if p.behind > 0.5 { arms() }
            sprite(art.body,x,166+dy,63,61+p.squash)
            c.saveGState()
            c.translateBy(x:hx,y:hy); c.rotate(by:p.tilt)
            for d in [-1.0,1.0] {
                sprite(art.ear,d*60,20+p.ear, -d*50,60,d*p.ear*0.035)
            }
            sprite(art.head,0,0,118,128)
            sprite(art.cap,0,0,118,128,tint:cap)
            let pink = NSColor(srgbRed:1,green:0.32,blue:0.50,alpha:1)
            for d in [-1.0,1.0] {
                let ex = d*24, ey = 16.0, lid = d < 0 ? p.left : p.right
                if p.fx & FX_BLUSH != 0 { oval(ex+d*7,ey+14,14,6,pink.withAlphaComponent(0.48)) }
                let h = max(1.7,17*lid)
                switch p.eyes {
                case Eye.happy,Eye.calm:
                    let bend = (p.eyes == Eye.happy ? -1.0 : 1.0)*max(0.3,lid)
                    curve(pt(ex-13,ey-4*bend),pt(ex+13,ey-4*bend),pt(ex,ey+16*bend),4.2)
                case Eye.heart: sprite(art.heart,ex,ey,30,25*max(0.1,lid))
                case Eye.cross,Eye.squeeze:
                    let a = p.eyes == Eye.cross ? -d : d
                    for sign in [-1.0,1.0] {
                        let b = pt(ex-d*10,ey+sign*min(11,h))
                        let end = pt(ex+d*10,ey-sign*min(11,h))
                        let mid = pt(ex-a*10,ey)
                        curve(end,p.eyes == Eye.cross ? b : mid,p.eyes == Eye.cross ? pt(ex,ey) : mid,4)
                    }
                case Eye.dot: oval(ex,ey,10,min(10,2*h),.black)
                case Eye.star,Eye.spiral:
                    c.saveGState(); c.translateBy(x:ex,y:ey); c.scaleBy(x:1,y:max(0.1,lid))
                    c.setStrokeColor(NSColor.black.cgColor); c.setLineWidth(3)
                    c.beginPath()
                    let star = p.eyes == Eye.star
                    for i in 0...(star ? 10 : 64) {
                        let r = star ? (i%2 == 0 ? 15.0 : 6) : Double(i)*0.22
                        let a = star ? Double(i)*Double.pi/5-Double.pi/2 : Double(i)*0.2+now*4
                        let v = pt(r*cos(a),r*sin(a))
                        if i == 0 { c.move(to:v) } else { c.addLine(to:v) }
                    }
                    if star { c.setFillColor(NSColor.black.cgColor); c.fillPath() } else { c.strokePath() }
                    c.restoreGState()
                default:
                    let w = p.eyes == Eye.big ? 18.0 : 15.5
                    oval(ex,ey,w*2+1,h*2+1,.black)
                    if h > 2 {
                        let box = CGRect(x:ex-w+2,y:ey-h+2,width:w*2-4,height:h*2-4)
                        c.saveGState(); c.addEllipse(in:box); c.clip()
                        oval(ex,ey,40,40,.white)
                        let pupil = ex+p.gazeX-d*1.5, py = ey+p.gazeY
                        oval(pupil,py,17,23,.black); oval(pupil+2.8,py-6,4.2,4.2,.white)
                        c.restoreGState()
                    }
                }
                if p.lift > 0.25 || abs(p.brow) > 1 {
                    let y = ey-13-p.lift*0.72
                    c.saveGState(); c.setAlpha(min(1,max(p.lift,abs(p.brow))/2))
                    curve(pt(ex+d*13,y+p.brow*0.56),pt(ex-d*12,y-p.brow*0.56),pt(ex,y-2),3.4)
                    c.restoreGState()
                }
                if p.fx & FX_TEAR != 0 { oval(ex+d*6,ey+15+now.truncatingRemainder(dividingBy:1)*11,6,10,.systemBlue) }
            }
            let mouth = max(5,p.width*0.15), my = 38.0-p.smile*0.07
            if p.open > 4 {
                sprite(art.grin,0,my+1,max(12,mouth*2),min(23,5+p.open*0.7),-p.slant*0.025)
            } else {
                curve(pt(-mouth,my+p.slant*0.26),pt(mouth,my-p.slant*0.26),pt(0,my+p.smile*0.6),3.5)
            }
            if p.fx & FX_SWEAT != 0 { oval(46,-9+4*sin(now*5),8,13,.systemCyan) }
            c.restoreGState()
        }
        if keyboard > 0.005 {
            c.saveGState(); c.setAlpha(keyboard)
            sprite(art.keys,120,189+28*(1-keyboard),116,29); c.restoreGState()
        }
        if p.behind <= 0.5 { leaning { arms() } }
        effects(p.fx,c,now)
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
