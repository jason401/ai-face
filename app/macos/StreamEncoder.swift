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
    static let qualities = 30...85         // in hundredths; ImageIO writes 4:4:4 at 1.0 (checked up to 0.9)
    static let step = 5
    static let toJPEG = (frames: 2, share: 0.40)    // this many pictures in a row with more changed: JPEG
    static let toRaw = (frames: 15, share: 0.10)    // this many in a row with less changed: raw again

    /// Tiles with any pixel on the round screen (240 across), as stream.VISIBLE on the server.
    static let visible: [(x: Int, y: Int)] = stride(from: 0, to: n, by: tile).flatMap { ty in
        stride(from: 0, to: n, by: tile).compactMap { tx -> (x: Int, y: Int)? in
            let r = Double(n) / 2
            let nx = min(max(r, Double(tx)), Double(tx + tile)), ny = min(max(r, Double(ty)), Double(ty + tile))
            return (nx - r) * (nx - r) + (ny - r) * (ny - r) < r * r ? (tx, ty) : nil
        }
    }

    /// Whether the board takes JPEG (`formats` of /stream/start). Off: always raw.
    private(set) var jpegAllowed = false
    private(set) var jpeg = false          // the mode: JPEG pictures now
    private(set) var quality = 50          // hundredths; starts at 0.5 (stage 2: 0.5 made ~12 KB)
    /// How the last picture sent went: the quality it was encoded at, nil when it went raw
    /// (also in JPEG mode, for a picture too big as JPEG).
    private(set) var sentQuality: Int?
    private var last: Data?                // the last picture sent, as RGB565 (not the JPEG's decode)
    private var busy = 0, calm = 0

    /// A new stream: nothing sent yet, raw first.
    func reset(jpegAllowed: Bool) {
        self.jpegAllowed = jpegAllowed
        jpeg = false
        quality = 50
        sentQuality = nil
        last = nil
        busy = 0
        calm = 0
    }

    /// The board refused a JPEG (no memory for it this stream, or a picture it cannot draw).
    func refuseJPEG() {
        jpegAllowed = false
        jpeg = false
        sentQuality = nil
        busy = 0
        calm = 0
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
        if jpegAllowed && last != nil {   // the first picture of a stream is all new: it does not count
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
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality,
                                        kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false]]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
