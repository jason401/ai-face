// The supplied GPT sheet has black negative space and a peach expression strip.
// Key the parts once, keeping a narrow black contour. Coordinates are in the
// source PNG (top left origin). No generation, disk access or masking per frame.
import Cocoa

final class YoungilArt {
    static let shared = Bundle.main.resourceURL.flatMap {
        YoungilArt(folder: $0.appendingPathComponent("Youngil"))
    }
    let head, cap, ear, body, tail, foot, keys, fingers, heart, grin: CGImage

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
        head = cut(sheet,350,14,550,606,11) { x,y,r,g,b in
            face(x,y,r,g,b) && max(r,b) > 32
        }
        cap = cut(sheet,350,14,550,606,0) { _,_,r,g,b in b > r + 25 && b > g + 22 }
        ear = cut(sheet,219,280,208,284,12) { x,y,r,g,b in
            !face(x,y,r,g,b) && warm(x,y,r,g,b)
        }
        body = cut(sheet,44,661,252,273,12,keep:warm)
        tail = cut(sheet,730,659,262,252,11,keep:warm)
        foot = cut(sheet,532,800,156,109,11) { _,_,r,g,_ in r > 165 && g > 140 }
        heart = cut(sheet,1032,712,192,176,7) { _,_,r,_,_ in r > 50 }
        grin = cut(sheet,1018,1030,172,156,17) { _,_,r,g,b in r > 170 && g < 120 && b > 55 }
        keys = cut(typing,62,175,116,29,2) { _,_,r,g,b in abs(r-b) < 36 && g > 44 }
        fingers = cut(typing,73,156,44,30,2) { x,y,r,g,b in
            r > 165 && g > 145 && r > b+42 && y <= 181 && (y > 161 || (x > 80 && x < 107))
        }
    }
}
