// How each streamed picture goes to the board (docs/STREAMING_V3.md, "Mac app"): raw RGB565,
// of which the server sends only the changed 16x16 tiles, while little changes, and one whole
// JPEG per picture while most of the screen changes (video, scrolling). Used by the Streaming
// test window in both modes (drawing and Screen lens).
import CoreGraphics
import Foundation
import ImageIO

final class StreamEncoder {
    static let n = 240, tile = 16
    static let target = 12 * 1024          // bytes per JPEG the quality aims at (30 fps with room)
    static let jpegMax = 32768             // the board's limit; bigger pictures go raw
    static let qualities = 10...85         // in hundredths; low end keeps noisy frames within the USB budget
    static let initialQuality = 40         // high-entropy frames can exceed the hard limit at 0.5
    static let step = 5
    static let toJPEG = (frames: 2, share: 0.12)   // more than ~12 KiB of uncompressed tiles
    static let toRaw = (frames: 15, share: 0.06)   // sustained small changes return to raw
    static let maxRefused = 3              // JPEGs refused in a row before this stream goes raw

    /// Tiles with any pixel on the round screen (240 across), as stream.VISIBLE on the server.
    static let visible: [(x: Int, y: Int)] = stride(from: 0, to: n, by: tile).flatMap { ty in
        stride(from: 0, to: n, by: tile).compactMap { tx -> (x: Int, y: Int)? in
            let r = Double(n) / 2
            let nx = min(max(r, Double(tx)), Double(tx + tile)), ny = min(max(r, Double(ty)), Double(ty + tile))
            return (nx - r) * (nx - r) + (ny - r) * (ny - r) < r * r ? (tx, ty) : nil
        }
    }
    private static let jpegTiles = visible.map { CGRect(x: $0.x, y: $0.y, width: tile, height: tile) }

    /// Whether the board takes JPEG (`formats` of /stream/start). Off: always raw.
    private(set) var jpegAllowed = false
    private(set) var jpeg = false          // the mode: JPEG pictures now
    /// Video: JPEG from the first picture and never back to raw for calm stretches. A raw
    /// picture of a whole moving frame takes ~0.2 s on the line (measured: the only stall of a
    /// 62 s playback), and in hybrid mode one goes at the start and after every still scene.
    private(set) var jpegOnly = false
    private(set) var quality = StreamEncoder.initialQuality
    /// How the last picture sent went: the quality it was encoded at, nil when it went raw
    /// (also in JPEG mode, for a picture too big as JPEG).
    private(set) var sentQuality: Int?
    private var last: Data?                // the last picture sent, as RGB565 (not the JPEG's decode)
    private var busy = 0, calm = 0, refusals = 0

    /// A new stream: nothing sent yet, raw first (JPEG first with `jpegOnly`).
    func reset(jpegAllowed: Bool, jpegOnly: Bool = false) {
        self.jpegAllowed = jpegAllowed
        self.jpegOnly = jpegOnly && jpegAllowed
        jpeg = self.jpegOnly
        quality = StreamEncoder.initialQuality
        sentQuality = nil
        last = nil
        busy = 0
        calm = 0
        refusals = 0
    }

    /// The board takes no JPEG this stream (reason "jpeg_off": older firmware, or no memory
    /// for it): raw from now on.
    func refuseJPEG() {
        jpegAllowed = false
        jpegOnly = false
        jpeg = false
        sentQuality = nil
        busy = 0
        calm = 0
    }

    /// The server refused this one JPEG (reason "bad_jpeg"): the board still shows the picture
    /// before it, so the next one goes whole. Several in a row: this encoder's JPEGs do not
    /// suit the board, raw from now on.
    func refused() {
        last = nil
        refusals += 1
        if refusals >= StreamEncoder.maxRefused { refuseJPEG() }
    }

    /// The picture was taken. `lost`: its bytes broke on the line and the board did not draw
    /// it, so the next one goes whole (even if it is the same picture).
    func taken(lost: Bool) {
        refusals = 0
        if lost { last = nil }
    }

    /// The share of visible tiles in which `new` differs from `old` (1 without `old`).
    static func changedShare(_ old: Data?, _ new: Data) -> Double {
        guard let old, old.count == new.count, new.count == n * n * 2 else { return 1 }
        let row = tile * 2
        let changed = old.withUnsafeBytes { a in
            new.withUnsafeBytes { b in
                visible.reduce(0) { count, t in
                    for y in t.y..<(t.y + tile) where memcmp(a.baseAddress! + (y * n + t.x) * 2,
                                                             b.baseAddress! + (y * n + t.x) * 2, row) != 0 {
                        return count + 1
                    }
                    return count
                }
            }
        }
        return Double(changed) / Double(visible.count)
    }

    /// What to send for one picture: `rgb565` (240x240, little-endian) and the same picture as
    /// `image` (made only when a JPEG is wanted). nil when there is nothing to send (JPEG mode
    /// and not one tile changed: the board already shows it).
    func next(_ rgb565: Data, image: () -> CGImage?) -> (body: Data, contentType: String)? {
        let share = StreamEncoder.changedShare(last, rgb565)
        if jpegAllowed && !jpegOnly && last != nil {   // the first picture of a stream is all new: it does not count
            busy = share > StreamEncoder.toJPEG.share ? busy + 1 : 0
            calm = share < StreamEncoder.toRaw.share ? calm + 1 : 0
            if !jpeg && busy >= StreamEncoder.toJPEG.frames {
                jpeg = true
                calm = 0
            } else if jpeg && calm >= StreamEncoder.toRaw.frames {
                jpeg = false
                busy = 0
            }
        }
        if jpeg {
            if share == 0 { return nil }
            let used = quality
            if let picture = image(), let data = StreamEncoder.jpeg(picture, quality: Double(used) / 100) {
                adjust(data.count)
                if data.count <= StreamEncoder.jpegMax {
                    last = rgb565
                    sentQuality = used
                    return (data, "image/jpeg")
                }
            }   // too big even now (noise) or not encoded: this one goes raw
        }
        last = rgb565
        sentQuality = nil
        return (rgb565, "application/octet-stream")
    }

    /// One step toward the target size: lower when over it, higher when well under it (a band
    /// of 20% so the quality does not swing every picture).
    private func adjust(_ size: Int) {
        if size > StreamEncoder.target {
            quality -= StreamEncoder.step
        } else if size < StreamEncoder.target * 8 / 10 {
            quality += StreamEncoder.step
        }
        quality = min(max(quality, StreamEncoder.qualities.lowerBound), StreamEncoder.qualities.upperBound)
    }

    /// Baseline JPEG (ImageIO writes 4:2:0 with restart markers below quality 1.0), nil on failure.
    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        // A 16x16 tile is also one 4:2:0 MCU. Make the tiles wholly outside the round
        // screen black so their detail costs no USB bandwidth.
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8,
                                      bytesPerRow: n * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: n, height: n)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(bounds)
        context.clip(to: jpegTiles)
        context.draw(image, in: bounds)
        guard let visibleImage = context.makeImage() else { return nil }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality,
                                        kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false]]
        CGImageDestinationAddImage(dest, visibleImage, options as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// The board's pixel format: 240x240 RGB565, little-endian.
    static func rgb565(_ image: CGImage) -> Data? {
        let n = 240
        var bgra = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &bgra, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        var out = [UInt8](repeating: 0, count: n * n * 2)
        for i in 0..<(n * n) {
            let b = UInt16(bgra[i * 4]) >> 3, g = UInt16(bgra[i * 4 + 1]) >> 2, r = UInt16(bgra[i * 4 + 2]) >> 3
            let v = (r << 11) | (g << 5) | b
            out[i * 2] = UInt8(v & 255)
            out[i * 2 + 1] = UInt8(v >> 8)
        }
        return Data(out)
    }
}
