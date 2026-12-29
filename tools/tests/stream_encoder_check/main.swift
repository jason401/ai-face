// Checks of app/macos/StreamEncoder.swift without a board (tests/test_stream_app.py):
//   check <out dir>   writes every JPEG it would send to <out dir> (the test reads them back
//                     with the server's jpeg_info) and prints "stream encoder: OK".
import CoreGraphics
import Foundation
import ImageIO

let n = StreamEncoder.n
let outDir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory(), isDirectory: true)
var written = 0

/// A picture as the window makes it: RGBA pixels drawn by `color`, as a CGImage and as RGB565.
func picture(_ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> (image: CGImage, rgb565: Data) {
    var rgba = [UInt8](repeating: 255, count: n * n * 4)
    var out = [UInt8](repeating: 0, count: n * n * 2)
    for y in 0..<n {
        for x in 0..<n {
            let (r, g, b) = color(x, y), i = y * n + x
            rgba[i * 4] = r; rgba[i * 4 + 1] = g; rgba[i * 4 + 2] = b
            let v = (UInt16(r) >> 3) << 11 | (UInt16(g) >> 2) << 5 | UInt16(b) >> 3
            out[i * 2] = UInt8(v & 255); out[i * 2 + 1] = UInt8(v >> 8)
        }
    }
    let ctx = CGContext(data: &rgba, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    return (ctx.makeImage()!, Data(out))
}

/// Moving rings (like a video: every tile changes), finer with `detail`.
func moving(_ t: Int, detail: Int = 1) -> (image: CGImage, rgb565: Data) {
    picture { x, y in
        let d = (x - 120) * (x - 120) + (y - 120) * (y - 120)
        return (UInt8((d * detail / 40 + t * 9) & 255), UInt8((x * detail + t * 5) & 255), UInt8((y * 2 + t * 3) & 255))
    }
}

/// Color noise: the worst case for JPEG.
func noise(_ seed: Int) -> (image: CGImage, rgb565: Data) {
    var s = UInt32(truncatingIfNeeded: seed &* 2654435761 &+ 1)
    return picture { _, _ in
        s = s &* 1664525 &+ 1013904223
        return (UInt8(s >> 24), UInt8((s >> 16) & 255), UInt8((s >> 8) & 255))
    }
}

/// One picture through the encoder: "raw", "jpeg" or "none"; JPEGs are saved for the test.
func send(_ e: StreamEncoder, _ p: (image: CGImage, rgb565: Data)) -> String {
    guard let out = e.next(p.rgb565, image: { p.image }) else { return "none" }
    if out.contentType == "image/jpeg" {
        precondition(out.body.count <= StreamEncoder.jpegMax, "JPEG over the board's limit")
        precondition(e.sentQuality != nil, "a JPEG went: the status shows its quality")
        written += 1
        try! out.body.write(to: outDir.appendingPathComponent(String(format: "%04d.jpg", written)))
        return "jpeg"
    }
    precondition(out.contentType == "application/octet-stream" && out.body == p.rgb565, "raw is the picture itself")
    precondition(e.sentQuality == nil, "raw went (also in JPEG mode): the status says raw")
    return "raw"
}

// The visible tiles are the server's (stream.VISIBLE has 201).
precondition(StreamEncoder.visible.count == 201, "visible tiles: \(StreamEncoder.visible.count)")
let flat = picture { _, _ in (10, 20, 30) }
precondition(StreamEncoder.changedShare(nil, flat.rgb565) == 1)
precondition(StreamEncoder.changedShare(flat.rgb565, flat.rgb565) == 0)
var dot = flat.rgb565
dot[(120 * n + 120) * 2] ^= 0xFF                 // one pixel in the middle
precondition(abs(StreamEncoder.changedShare(flat.rgb565, dot) - 1.0 / 201) < 1e-9)
var corner = flat.rgb565
corner[0] ^= 0xFF                                // (0, 0): off the round screen
precondition(StreamEncoder.changedShare(flat.rgb565, corner) == 0)

// The image-only path uses the same visible mask, and only suppresses duplicates
// until a loss, refusal, oversized frame or a new session.
do {
    let live = StreamEncoder()
    live.reset(jpegAllowed: true, jpegOnly: true)
    let first = try live.nextImage(flat.image)!
    precondition(first.contentType == "image/jpeg")
    try first.body.write(to: outDir.appendingPathComponent("image-only.jpg"))
    live.taken(lost: false)
    let outside = picture { x, y in x < 8 && y < 8 ? (255, 0, 0) : (10, 20, 30) }
    precondition(try! live.nextImage(outside.image) == nil)
    let inside = picture { x, y in x == 120 && y == 120 ? (255, 0, 0) : (10, 20, 30) }
    precondition(try! live.nextImage(inside.image)?.contentType == "image/jpeg")
    live.taken(lost: true)
    precondition(try! live.nextImage(inside.image) != nil)
    live.reset(jpegAllowed: true, jpegOnly: true)
    for _ in 0..<StreamEncoder.maxRefused {
        precondition(try! live.nextImage(inside.image)?.contentType == "image/jpeg")
        live.refused()
    }
    precondition(try! live.nextImage(inside.image)?.body == StreamEncoder.rgb565(inside.image))
    live.reset(jpegAllowed: false)
    precondition(try! live.nextImage(flat.image)?.body == StreamEncoder.rgb565(flat.image))
    live.reset(jpegAllowed: true, jpegOnly: true)
    for i in 1...12 { _ = try live.nextImage(picture { _, _ in (UInt8(i*10), 0, 0) }.image) }
    let noisy = noise(10).image
    precondition(try! live.nextImage(noisy)?.body == StreamEncoder.rgb565(noisy))
    precondition(try! live.nextImage(flat.image)?.contentType == "image/jpeg")
}

// Without JPEG on the board: always raw, however much changes.
let e = StreamEncoder()
e.reset(jpegAllowed: false)
for t in 0..<10 { precondition(send(e, moving(t)) == "raw") }

// With JPEG: the first picture (all new) does not count; two more past the threshold switch to JPEG.
e.reset(jpegAllowed: true)
precondition(send(e, moving(0)) == "raw" && !e.jpeg)
precondition(send(e, moving(1)) == "raw" && !e.jpeg)
precondition(send(e, moving(2)) == "jpeg" && e.jpeg)
for t in 3..<20 { precondition(send(e, moving(t)) == "jpeg") }
// Still: nothing to send in JPEG mode; after 15 calm pictures raw again (sent whole by the server).
for k in 1..<15 { precondition(send(e, moving(19)) == "none" && e.jpeg, "calm \(k)") }
precondition(send(e, moving(19)) == "raw" && !e.jpeg)
// A small change stays raw.
var small = moving(19).rgb565
small[(100 * n + 100) * 2] ^= 0xFF
for _ in 0..<5 { precondition(send(e, (moving(19).image, small)) == "raw") }

// The 48-row sweep case is already slower than 30 fps on the board in raw mode.
func band(_ t: Int) -> (image: CGImage, rgb565: Data) {
    picture { x, y in y < 48 ? (UInt8((x + t * 40) & 255), 80, 150) : (0, 0, 0) }
}
e.reset(jpegAllowed: true)
precondition(send(e, band(0)) == "raw")
precondition(send(e, band(1)) == "raw")
precondition(send(e, band(2)) == "jpeg")

// Video (jpegOnly): JPEG from the first picture, still stretches send nothing and stay JPEG;
// raw only without JPEG or after the board refused it.
e.reset(jpegAllowed: true, jpegOnly: true)
precondition(send(e, moving(0)) == "jpeg" && e.jpeg)
for t in 1..<5 { precondition(send(e, moving(t)) == "jpeg") }
for k in 0..<30 { precondition(send(e, moving(4)) == "none" && e.jpeg, "video calm \(k)") }
precondition(send(e, moving(5)) == "jpeg")
precondition(send(e, (moving(5).image, { var d = moving(5).rgb565; d[(100 * n + 100) * 2] ^= 0xFF; return d }())) == "jpeg")
e.refuseJPEG()
precondition(send(e, moving(6)) == "raw" && !e.jpeg && !e.jpegOnly)
e.reset(jpegAllowed: false, jpegOnly: true)
precondition(send(e, moving(0)) == "raw" && !e.jpegOnly)

// One busy picture between still ones does not switch.
e.reset(jpegAllowed: true)
precondition(send(e, flat) == "raw")
precondition(send(e, moving(3)) == "raw")
precondition(send(e, moving(3)) == "raw" && !e.jpeg)

// Rate control: fine detail pushes the quality down step by step, never below the floor; flat
// pictures push it back up to 0.85 at most. Every JPEG stays within the board's limit.
e.reset(jpegAllowed: true)
precondition(e.quality == StreamEncoder.initialQuality)
var qualities: [Int] = []
for t in 0..<20 {
    let before = e.quality
    if send(e, moving(t, detail: 7)) == "jpeg" { precondition(e.sentQuality == before, "shown: the quality used") }
    qualities.append(e.quality)
}
precondition(qualities.last! < StreamEncoder.initialQuality && qualities.last! >= StreamEncoder.qualities.lowerBound, "down: \(qualities)")
precondition(zip(qualities, qualities.dropFirst()).allSatisfy { abs($0 - $1) <= StreamEncoder.step }, "steps: \(qualities)")
for t in 0..<40 {   // gentle pictures that still change everywhere: the quality climbs
    _ = send(e, picture { x, y in (UInt8((x + t) & 255), UInt8((y + t) & 255), 128) })
}
precondition(e.jpeg && e.quality == StreamEncoder.qualities.upperBound, "up: \(e.quality)")

// Color noise stays within the JPEG limit from the first JPEG and ends at the quality floor.
e.reset(jpegAllowed: true)
var kinds: [String] = []
for t in 0..<14 { kinds.append(send(e, noise(t))) }
precondition(e.jpeg && e.quality == StreamEncoder.qualities.lowerBound, "noise quality \(e.quality)")
precondition(kinds.dropFirst(2).allSatisfy { $0 == "jpeg" }, "noise: \(kinds)")

// Encoding a solid red square only blacks out tiles outside the circle.
let redJPEG = StreamEncoder.jpeg(picture { _, _ in (255, 0, 0) }.image, quality: 0.4)!
let decoded = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(redJPEG as CFData, nil)!, 0, nil)!
var decodedPixels = [UInt8](repeating: 0, count: n * n * 4)
let decodedContext = CGContext(data: &decodedPixels, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
decodedContext.draw(decoded, in: CGRect(x: 0, y: 0, width: n, height: n))
precondition(decodedPixels[0..<3].allSatisfy { $0 < 10 }, "the corner tile is black")
precondition(decodedPixels[(120 * n + 120) * 4] > 240, "the center tile is still red")

// The board refused a JPEG: raw until the next stream.
e.reset(jpegAllowed: true)
_ = send(e, moving(0))
_ = send(e, moving(1))
precondition(send(e, moving(2)) == "jpeg")
e.refuseJPEG()
for t in 3..<6 { precondition(send(e, moving(t)) == "raw" && !e.jpeg) }

// One picture refused ("bad_jpeg"): JPEG goes on, and the same picture goes again (the board
// still shows the one before). A lost picture too. Refused three times in a row: raw.
e.reset(jpegAllowed: true)
_ = send(e, moving(0))
_ = send(e, moving(1))
precondition(send(e, moving(2)) == "jpeg")
e.refused()
precondition(send(e, moving(2)) == "jpeg" && e.jpeg, "a refused picture goes again")
e.taken(lost: false)
precondition(send(e, moving(2)) == "none")
e.taken(lost: true)
precondition(send(e, moving(2)) == "jpeg", "a lost picture goes again")
e.taken(lost: false)
for t in 3..<(3 + StreamEncoder.maxRefused - 1) {
    precondition(send(e, moving(t)) == "jpeg")
    e.refused()
}
e.taken(lost: false)   // one taken in between: the count starts over
for t in 10..<(10 + StreamEncoder.maxRefused) {
    precondition(send(e, moving(t)) == "jpeg" && e.jpegAllowed, "refusal \(t)")
    e.refused()
}
precondition(!e.jpegAllowed && send(e, moving(20)) == "raw")

// Every quality in the range gives the layout the board draws (the test checks the files).
for q in stride(from: StreamEncoder.qualities.lowerBound, through: StreamEncoder.qualities.upperBound, by: StreamEncoder.step) {
    let data = StreamEncoder.jpeg(moving(q).image, quality: Double(q) / 100)!
    written += 1
    try! data.write(to: outDir.appendingPathComponent(String(format: "%04d.jpg", written)))
}
print("stream encoder: OK (\(written) JPEGs)")
