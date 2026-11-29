// Encode PNG frames to JPEG with ImageIO, the encoder the AI Face app will use for
// streaming v3 (docs/STREAMING_V3.md). Called by make_jpegs.sh:
//   swift imageio_jpeg.swift <quality 0..1> <out dir> <in.png>...
// Writes <out dir>/<same name>.jpg. No progressive flag: ImageIO writes baseline by default.
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 4, let quality = Double(args[1]) else {
    FileHandle.standardError.write("usage: imageio_jpeg.swift <quality> <out dir> <in.png>...\n".data(using: .utf8)!)
    exit(2)
}
let outDir = URL(fileURLWithPath: args[2], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
for path in args[3...] {
    let input = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(input as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        FileHandle.standardError.write("cannot read \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    let output = outDir.appendingPathComponent(input.deletingPathExtension().lastPathComponent + ".jpg")
    guard let dest = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        exit(1)
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        FileHandle.standardError.write("cannot write \(output.path)\n".data(using: .utf8)!)
        exit(1)
    }
}
