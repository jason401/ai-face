// The supplied GPT sheet has black negative space and a peach expression strip.
// Key the parts once, keeping a narrow black contour. Coordinates are in the
// source PNG (top left origin). No generation, disk access or masking per frame.
import Cocoa

final class YoungilArt {
    static let shared = Bundle.main.resourceURL.flatMap {
        YoungilArt(folder: $0.appendingPathComponent("Youngil"))
    }
    let head, headSkull, headInterior, headLines, faceMask, cap, ear, body, bodyInner, tail, foot, hand, handInner, keys, fingers, heart, grin: CGImage

    init?(folder: URL) {
        func read(_ name: String) -> CGImage? {
            guard let src = CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let sheet = read("Parts.png"), sheet.width == 1254, sheet.height == 1254,
              let typing = read("Typing.png"), typing.width == 240, typing.height == 240 else { return nil }

        func cut(_ source: CGImage, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ border: Int,
                 keep: (Int, Int, Int, Int, Int) -> Bool) -> CGImage {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(source.cropping(to: CGRect(x: x, y: y, width: w, height: h))!,
                     in: CGRect(x: 0, y: 0, width: w, height: h))
            let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
            var mask = [UInt8](repeating: 0, count: w*h)
            for j in 0..<h {
                for i in 0..<w {
                    let k = (j*w+i)*4
                    if keep(i+x,j+y,Int(data[k]),Int(data[k+1]),Int(data[k+2])) { mask[j*w+i] = 255 }
                    else { data[k] = 0; data[k+1] = 0; data[k+2] = 0 }
                }
            }
            // Separable dilation, including the black outline where the part crosses another part.
            if border > 0 {
                for horizontal in [true,false] {
                    var next = mask
                    let step = horizontal ? 1 : w
                    for k in 0..<mask.count where mask[k] == 0 {
                        let v = horizontal ? k % w : k / w
                        let end = horizontal ? w : h
                        for d in 1...border where (v >= d && mask[k-d*step] > 0) || (v+d < end && mask[k+d*step] > 0) {
                            next[k] = 255
                            break
                        }
                    }
                    mask = next
                }
            }
            for k in mask.indices { data[4*k+3] = mask[k] }
            return ctx.makeImage()!
        }
        func warm(_ x: Int, _ y: Int, _ r: Int, _ g: Int, _ b: Int) -> Bool { r > 36 && r > b }
        func face(_ x: Int, _ y: Int, _ r: Int, _ g: Int, _ b: Int) -> Bool {
            // Separate ears at the dark seam around the cheeks.
            let u = Double(x-625)/256, v = Double(y-390)/216
            return y < 290 || u*u + v*v < 1.02
        }
        let headImage = cut(sheet,350,14,550,606,11) { x,y,r,g,b in
            face(x,y,r,g,b) && max(r,b) > 32
        }
        head = headImage
        // 2.5D head layers: uniform brown skull, anti-aliased peach face mask, interior clip, and crisp top linework/tuft.
        func makeHeadLayers(_ src: CGImage) -> (CGImage, CGImage, CGImage, CGImage) {
            let x = 350, y = 14, w = 550, h = 606
            func makeCtx() -> CGContext {
                CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            }
            let skullCtx = makeCtx(), maskCtx = makeCtx(), clipCtx = makeCtx(), lineCtx = makeCtx()
            skullCtx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
            let sp = skullCtx.data!.assumingMemoryBound(to: UInt8.self)
            let mp = maskCtx.data!.assumingMemoryBound(to: UInt8.self)
            let cp = clipCtx.data!.assumingMemoryBound(to: UInt8.self)
            let lp = lineCtx.data!.assumingMemoryBound(to: UInt8.self)
            for j in 0..<h {
                let sy = j + y
                for i in 0..<w {
                    let sx = i + x
                    let k = (j * w + i) * 4
                    let r = Int(sp[k]), g = Int(sp[k+1]), b = Int(sp[k+2]), a = Int(sp[k+3])
                    guard a > 0 else { continue }
                    let isBlue = b > r + 25 && b > g + 22
                    let isBlack = max(r, max(g, b)) <= 52
                    let isTuft = sy < 262 && sx > 525 && sx < 725 && !isBlue && !isBlack && r > 120 && b < 90
                    if isBlack || isBlue || isTuft {
                        lp[k] = sp[k]; lp[k+1] = sp[k+1]; lp[k+2] = sp[k+2]; lp[k+3] = sp[k+3]
                    }
                    if sy >= 240 && !isBlue && !isBlack && !isTuft && face(sx, sy, r, g, b) {
                        cp[k] = 255; cp[k+1] = 255; cp[k+2] = 255; cp[k+3] = 255
                    }
                    // Peach face region (and its smooth AA edge against the brown fur): extract to faceMask, fill skull with fur.
                    if sy >= 248 && r > 180 && r > b && b > 52 && face(sx, sy, r, g, b) {
                        let t = min(1.0, max(0.0, Double(b - 52) / 104.0))
                        let aa = UInt8((t * 255.0).rounded())
                        mp[k] = UInt8((254.0 * t).rounded())
                        mp[k+1] = UInt8((201.0 * t).rounded())
                        mp[k+2] = UInt8((163.0 * t).rounded())
                        mp[k+3] = aa
                        sp[k] = 218; sp[k+1] = 110; sp[k+2] = 44; sp[k+3] = 255
                    }
                }
            }
            return (skullCtx.makeImage()!, clipCtx.makeImage()!, lineCtx.makeImage()!, maskCtx.makeImage()!)
        }
        (headSkull, headInterior, headLines, faceMask) = makeHeadLayers(headImage)
        cap = cut(sheet,350,14,550,606,0) { _,_,r,g,b in b > r + 25 && b > g + 22 }
        ear = cut(sheet,219,280,208,284,12) { x,y,r,g,b in
            !face(x,y,r,g,b) && warm(x,y,r,g,b)
        }
        body = cut(sheet,44,661,252,273,12,keep:warm)
        bodyInner = cut(sheet,44,661,252,273,0,keep:warm)
        tail = cut(sheet,730,659,262,252,11,keep:warm)
        foot = cut(sheet,532,800,156,109,11) { _,_,r,g,_ in r > 165 && g > 140 }
        hand = cut(sheet,336,804,116,102,12) { _,_,r,g,b in r > 180 && g > 140 && b > 100 }
        handInner = cut(sheet,336,804,116,102,0) { _,_,r,g,b in r > 180 && g > 140 && b > 100 }
        heart = cut(sheet,1032,712,192,176,7) { _,_,r,_,_ in r > 50 }
        grin = cut(sheet,1018,1030,172,156,17) { _,_,r,g,b in r > 170 && g < 120 && b > 55 }
        keys = cut(typing,62,175,116,29,2) { _,_,r,g,b in abs(r-b) < 36 && g > 44 }
        fingers = cut(typing,73,156,44,30,2) { x,y,r,g,b in
            r > 165 && g > 145 && r > b+42 && y <= 181 && (y > 161 || (x > 80 && x < 107))
        }
    }
}
