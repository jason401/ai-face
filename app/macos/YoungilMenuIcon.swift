import Cocoa

/// Menu bar artwork in a 48-unit square, with y increasing downwards.
/// The outermost stroke spans x = 2...46 and y = 7...41.
enum YoungilMenuIcon {
    private static let head = NSRect(x: 9, y: 16.5, width: 30, height: 24)
    static let blue = NSColor(srgbRed: 36 / 255, green: 107 / 255, blue: 1, alpha: 1)

    static func image(side: CGFloat, view: FaceView, pose: Pose, now: Double,
                      offset: NSPoint = .zero) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            let previous = MONO
            MONO = view.mono
            defer { MONO = previous }
            let scale = side / 48
            let canvas = NSAffineTransform()
            // Keep the full ears in frame during a horizontal shake.
            let margin = (view.awake ? 1 : 2) * scale
            canvas.translateX(by: min(2 * scale, max(-margin, offset.x)),
                              yBy: max(-7 * scale, offset.y))
            canvas.scale(by: scale)
            canvas.concat()
            let cap = view.ringColor ?? (view.owner == "user" ? blue : ownerColor(view.owner))
            drawHead(cap: view.mono ? NSColor(white: 0.72, alpha: 1) : cap)

            // Position the existing 240-unit expression around the eye line.
            NSGraphicsContext.saveGraphicsState()
            let features = NSAffineTransform()
            features.translateX(by: head.midX, yBy: 26.5)
            features.scale(by: head.width / 240)
            features.translateX(by: -120, yBy: -90)
            features.concat()
            drawFaceFeatures(pose, now, compact: true)
            NSGraphicsContext.restoreGraphicsState()

            // Fit the gestures and progress ring to the ellipse, including the hands at the chin.
            NSGraphicsContext.saveGraphicsState()
            let overlay = NSAffineTransform()
            overlay.translateX(by: head.minX, yBy: head.minY)
            overlay.scaleX(by: head.width / 240, yBy: head.height / 240)
            overlay.concat()
            drawExtraEffects(pose, now)
            if view.timerEnd > 0 || view.mono {
                var border = view
                border.awake = false
                drawFaceRing(border, now: now, owned: view.mono, width: 17)
            }
            NSGraphicsContext.restoreGraphicsState()
            if view.awake { // Recording uses the opposite corner.
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 1, y: 8, width: 10, height: 10)).fill()
                rgb(255, 200, 60).setFill()
                NSBezierPath(ovalIn: NSRect(x: 2.5, y: 9.5, width: 7, height: 7)).fill()
            }
            return true
        }
    }

    static func restingPose(now: Double) -> Pose {
        var pose = Pose()
        let blink = min(1, abs(now.truncatingRemainder(dividingBy: 4) - 3.8) / 0.1)
        pose.v[P.left] = 100 * blink
        pose.v[P.right] = 100 * blink
        pose.v[P.width] = 56
        pose.v[P.smile] = 14
        pose.rgb = [94, 222, 101]
        return pose
    }

    private static func drawHead(cap: NSColor) {
        let black = NSColor(white: 0.055, alpha: 1)
        let edge = NSColor(white: 0.51, alpha: 1)
        func paint(_ path: NSBezierPath, _ color: NSColor, width: CGFloat = 1) {
            color.setFill()
            path.fill()
            edge.setStroke()
            path.lineWidth = width
            path.lineJoinStyle = .round
            path.stroke()
        }
        for x in [2.5, 33.5] {
            paint(NSBezierPath(ovalIn: NSRect(x: x, y: 23, width: 12, height: 14)), black)
        }

        // Intersect the dome with the actual head ellipse at the top of the ears.
        // The face covers the closing chord, leaving one continuous curved seam.
        let y = 23.0
        let dy = (y - head.midY) / (head.height / 2)
        let dx = head.width / 2 * sqrt(1 - dy * dy)
        let left = head.midX - dx, right = head.midX + dx
        let dome = NSBezierPath()
        dome.move(to: pt(left, y))
        dome.curve(to: pt(24, 7.5), controlPoint1: pt(left, 14), controlPoint2: pt(16, 7.5))
        dome.curve(to: pt(right, y), controlPoint1: pt(32, 7.5), controlPoint2: pt(right, 14))
        paint(dome, cap)

        let opening = NSBezierPath()
        opening.move(to: pt(20, 14.5))
        opening.curve(to: pt(28, 14.5), controlPoint1: pt(20.5, 10.5), controlPoint2: pt(27.5, 10.5))
        paint(opening, black, width: 0.8)
        let strap = NSRect(x: 19, y: 14, width: 10, height: 2.7)
        paint(NSBezierPath(roundedRect: strap, xRadius: 1.3, yRadius: 1.3), cap, width: 0.8)
        paint(NSBezierPath(ovalIn: head), black)
    }
}
