// The 3D face, drawn offscreen at the board's 240x240 with RealityKit (macOS 15+): a round white
// head with two ears and a tuft, and on it the face of the 2D drawing (drawFaceFeatures in
// Face.swift) inflated into relief: strokes become round tubes, filled shapes cushions. So every
// mood and special eye (hearts, spirals, stars, tears…) is 3D without a model per mood. White
// strokes turn glossy black on the white head; colored moods keep their color.
//
// The features' mesh is rebuilt only when the drawing changes; the head turning, the breathing
// and the hops are only a transform. Effects off the face (waving hand, light bulb, praying
// hands…) and the ring are drawn flat over the picture afterwards. A VRM character
// (Face3DVRM.swift) takes the head's and the features' place.
import Cocoa
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import RealityKit

@available(macOS 15.0, *)
@MainActor
final class Face3DRenderer {
    static let n = 240                // the board's pixels; also the mesh grid
    static let ss = 2                 // the 2D drawing is made at 480x480 for clean edges
    static let headRadius: Float = 112

    private let renderer: RealityRenderer
    private let target: MTLTexture
    private let output: RealityRenderer.CameraOutput
    private let ci: CIContext
    private let world = Entity(), pivot = Entity()
    private var features: ModelEntity?
    private var vrm: VRMFace?
    private var featuresKey = ""
    private var rendering = false
    private(set) var rebuilds = 0
    let look: Face3DLook
    private let stamp: Date?
    /// The character's file changed since this renderer loaded it (Mine made again).
    nonisolated var stale: Bool { look.vrm.flatMap(VRMStore.stamp) != stamp }

    /// A VRM character that is not downloaded yet throws `.notDownloaded` (and starts the
    /// download) before anything heavy is made.
    init(look: Face3DLook = .current) throws {
        self.look = look
        if let c = look.vrm, !VRMStore.ready(c) {   // Mine before tools/facefit made it: the same wait
            VRMStore.fetch(c)
            throw Face3DError.notDownloaded
        }
        stamp = look.vrm.flatMap(VRMStore.stamp)
        guard let device = MTLCreateSystemDefaultDevice() else { throw Face3DError.noGPU }
        renderer = try RealityRenderer()
        // VRM: unlit colors as painted, on a dark slate so dark hair stays apart from the bezel.
        renderer.cameraSettings.colorBackground = .color(look.vrm == nil ? CGColor(gray: 0, alpha: 1)
                                                                          : CGColor(srgbRed: 0.42, green: 0.45, blue: 0.55, alpha: 1))
        renderer.cameraSettings.isToneMappingEnabled = look.vrm == nil
        renderer.lighting.resource = try Face3DRenderer.studio()
        renderer.lighting.intensityExponent = 2.4
        let camera = PerspectiveCamera()
        camera.camera.fieldOfViewInDegrees = 20
        camera.position = [0, 0, 120 / tan(10 * .pi / 180)]   // 1 unit = 1 LCD pixel at the head's front
        renderer.entities.append(camera)
        renderer.activeCamera = camera
        let key = DirectionalLight()
        key.light.intensity = 6000
        key.look(at: .zero, from: [-200, 260, 400], relativeTo: nil)
        renderer.entities.append(key)
        renderer.entities.append(world)
        world.addChild(pivot)

        if let c = look.vrm {
            let face = try VRMFace(c)
            pivot.addChild(face.root)
            vrm = face
        } else if look == .youngil {
            try Youngil.build(on: pivot, radius: Face3DRenderer.headRadius)
            let fill = DirectionalLight()   // fur is dark: light its shadow side too
            fill.light.intensity = 2600
            fill.look(at: .zero, from: [320, 40, 300], relativeTo: nil)
            renderer.entities.append(fill)
        } else {
            var skin = PhysicallyBasedMaterial()
            skin.baseColor = .init(tint: NSColor(white: 0.93, alpha: 1))
            skin.roughness = 0.42
            skin.clearcoat = .init(floatLiteral: 0.4)
            skin.clearcoatRoughness = 0.3
            let r = Face3DRenderer.headRadius
            pivot.addChild(ModelEntity(mesh: .generateSphere(radius: r), materials: [skin]))
            for side: Float in [-1, 1] {
                let ear = ModelEntity(mesh: .generateSphere(radius: 30), materials: [skin])
                ear.position = [side * 104, 4, -18]
                ear.scale = [0.55, 1, 1]
                pivot.addChild(ear)
            }
            let tuft = ModelEntity(mesh: .generateSphere(radius: 26), materials: [skin])
            tuft.position = [6, r - 2, 4]
            tuft.scale = [1.1, 0.8, 1]
            pivot.addChild(tuft)
        }

        let n = Face3DRenderer.n
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: n, height: n, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: td) else { throw Face3DError.noGPU }
        target = texture
        output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        ci = CIContext(mtlDevice: device)
    }

    /// One picture of `pose` (the mood's, from FaceAnimator) moved by `motion`, with `view`'s
    /// ring; `done` on the main thread (nil if the GPU failed). One render at a time: a call while
    /// one runs is answered nil at once.
    /// `mood` is the mood's id (VRM characters tell surprise from talking by it).
    func render(_ pose: Pose, motion m: Face3DMotion, view: FaceView, now: Double, mood: String = "",
                done: @escaping (CGImage?) -> Void) {
        guard !rendering else { return done(nil) }
        var p = pose
        p.v[P.left] *= 1 - m.blink
        p.v[P.right] *= 1 - m.blink
        p.v[P.x] += m.gazeX
        p.v[P.y] += m.gazeY
        if let vrm {   // the neck and head joints turn, not the stage
            do { try vrm.update(vrm.pose(p, motion: m, mood: mood, now: now)) } catch { return done(nil) }
        } else {
            do { try updateFeatures(p, now: now, mono: view.mono) } catch { return done(nil) }
            let deg = Float.pi / 180
            pivot.orientation = simd_quatf(angle: Float(m.yaw) * deg, axis: [0, 1, 0])
                * simd_quatf(angle: Float(m.pitch) * deg, axis: [1, 0, 0])
                * simd_quatf(angle: Float(m.roll) * deg, axis: [0, 0, 1])
        }
        let s = look.scale * (1 + 0.012 * Float(m.breath))
        world.scale = SIMD3(repeating: s)
        world.position = [0, -look.drop + Float(m.rise), 0]

        rendering = true
        do {
            try renderer.updateAndRender(deltaTime: 1.0 / 30, cameraOutput: output, onComplete: { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.rendering = false
                    done(self.picture(p, motion: m, view: view, now: now))
                }
            })
        } catch {
            rendering = false
            done(nil)
        }
    }

    /// The rendered texture with a soft glow, then the flat effects and the ring over it.
    private func picture(_ p: Pose, motion m: Face3DMotion, view: FaceView, now: Double) -> CGImage? {
        let n = Face3DRenderer.n
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let raw = CIImage(mtlTexture: target, options: [.colorSpace: srgb])?.oriented(.downMirrored) else { return nil }
        let bloom = CIFilter.bloom()
        bloom.inputImage = raw
        bloom.radius = 5
        bloom.intensity = 0.08
        guard let glowing = bloom.outputImage?.cropped(to: raw.extent),
              let rendered = ci.createCGImage(glowing, from: raw.extent, format: .BGRA8, colorSpace: srgb),
              let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(rendered, in: CGRect(x: 0, y: 0, width: n, height: n))
        ctx.translateBy(x: 0, y: CGFloat(n))
        ctx.scaleBy(x: 1, y: -1)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        MONO = view.mono
        if p.fx & Face3DRenderer.flatEffects != 0 {   // where the head is now, without its turn
            NSGraphicsContext.saveGraphicsState()
            let k = CGFloat(look.scale), lift = CGFloat(look.drop - Float(m.rise))
            let t = NSAffineTransform()
            t.translateX(by: 120 + CGFloat(m.yaw) * 1.5, yBy: 120 + lift + CGFloat(m.pitch) * 1.5)
            t.scale(by: k)
            t.translateX(by: -120, yBy: -120)
            t.concat()
            drawExtraEffects(p, now)
            NSGraphicsContext.restoreGraphicsState()
        }
        drawFaceRing(view, now: now, owned: true, width: 6, inset: 1)   // same as the board's own ring
        MONO = false
        NSGraphicsContext.current = previous
        return ctx.makeImage()
    }

    static let flatEffects = FX_WAVE | FX_BULB | FX_PRAY | FX_SALUTE | FX_PALM
    /// Features that move by themselves (they change with time, not only with the pose).
    static func animated(_ p: Pose) -> Bool {
        p.fx & (FX_TEAR | FX_SWEAT) != 0 || p.v[P.shake] > 0.5 || p.eyes == Eye.spiral
    }

    /// The features' mesh for `p`, kept while the drawing stays the same (half-pixel steps).
    private func updateFeatures(_ p: Pose, now: Double, mono: Bool) throws {
        let key = p.v.map { String(Int(($0 * 2).rounded())) }.joined(separator: ",")
            + "|\(p.eyes)|\(p.fx & ~Face3DRenderer.flatEffects)|\(p.rgb.map { Int($0) })|\(mono)"
        guard key != featuresKey || Face3DRenderer.animated(p) else { return }
        featuresKey = key
        MONO = mono
        let drawing = Face3DRenderer.draw2D(p, now, look: look)
        MONO = false
        let (h, rgb) = Face3DRenderer.inflate(drawing)
        let entity = try Face3DRenderer.featuresEntity(h, rgb, look: look)
        features?.removeFromParent()
        pivot.addChild(entity)
        features = entity
        rebuilds += 1
    }

    // MARK: - From the 2D drawing to relief

    /// The face's own features (no ring, no flat effects) at 480x480, y down, transparent elsewhere.
    static func draw2D(_ p: Pose, _ now: Double, look: Face3DLook = .round) -> CGImage {
        let w = n * ss
        let ctx = CGContext(data: nil, width: w, height: w, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(w))
        ctx.scaleBy(x: CGFloat(ss), y: -CGFloat(ss))
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        if look == .youngil { Youngil.drawUnder(p) }
        drawFaceFeatures(p, now)
        NSGraphicsContext.current = previous
        return ctx.makeImage()!
    }

    /// Height from the distance to the shape's edge: h = √(R² − (R − d)²), capped at R, so strokes
    /// are round tubes and fills cushions. Also the drawing's colors on the 240 grid.
    static func inflate(_ img: CGImage) -> (h: [Float], rgb: [SIMD3<Float>]) {
        let w = n * ss
        var px = [UInt8](repeating: 0, count: w * w * 4)
        let ctx = CGContext(data: &px, width: w, height: w, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: w))
        // Two-pass chamfer distance inside the shapes, in drawing pixels.
        var d = [Float](repeating: 0, count: w * w)
        for i in 0..<w * w { d[i] = px[i * 4 + 3] > 127 ? 1e6 : 0 }
        for y in 0..<w { for x in 0..<w where d[y * w + x] > 0 {
            var v = d[y * w + x]
            if x > 0 { v = min(v, d[y * w + x - 1] + 1) } else { v = 1 }
            if y > 0 { v = min(v, d[(y - 1) * w + x] + 1) } else { v = 1 }
            if x > 0 && y > 0 { v = min(v, d[(y - 1) * w + x - 1] + 1.414) }
            if x < w - 1 && y > 0 { v = min(v, d[(y - 1) * w + x + 1] + 1.414) }
            d[y * w + x] = v
        } }
        for y in stride(from: w - 1, through: 0, by: -1) { for x in stride(from: w - 1, through: 0, by: -1) where d[y * w + x] > 0 {
            var v = d[y * w + x]
            if x < w - 1 { v = min(v, d[y * w + x + 1] + 1) }
            if y < w - 1 { v = min(v, d[(y + 1) * w + x] + 1) }
            if x < w - 1 && y < w - 1 { v = min(v, d[(y + 1) * w + x + 1] + 1.414) }
            if x > 0 && y < w - 1 { v = min(v, d[(y + 1) * w + x - 1] + 1.414) }
            d[y * w + x] = v
        } }
        let radius: Float = 6
        var h = [Float](repeating: 0, count: n * n), rgb = [SIMD3<Float>](repeating: .zero, count: n * n)
        for y in 0..<n { for x in 0..<n {
            var dd: Float = 0, c = SIMD3<Float>.zero, a: Float = 0
            for sy in 0..<ss { for sx in 0..<ss {
                let i = (y * ss + sy) * w + x * ss + sx
                dd += d[i]
                let al = Float(px[i * 4 + 3]) / 255
                a += al
                c += SIMD3(Float(px[i * 4]), Float(px[i * 4 + 1]), Float(px[i * 4 + 2])) / 255
            } }
            let t = min(dd / Float(ss * ss) / Float(ss), radius)
            h[y * n + x] = sqrt(max(0, radius * radius - (radius - t) * (radius - t)))
            rgb[y * n + x] = a > 0 ? c / a : .zero   // un-premultiplied
        } }
        for _ in 0..<2 {   // smooth the chamfer's terraces
            var g = h
            for y in 1..<n - 1 { for x in 1..<n - 1 where h[y * n + x] > 0 {
                var sum: Float = 0
                for dy in -1...1 { for dx in -1...1 { sum += h[(y + dy) * n + x + dx] } }
                g[y * n + x] = sum / 9
            } }
            h = g
        }
        return (h, rgb)
    }

    /// The relief as a mesh lying on the head's surface (only the cells that touch a shape),
    /// colored by the drawing.
    static func featuresEntity(_ h: [Float], _ rgb: [SIMD3<Float>], look: Face3DLook = .round) throws -> ModelEntity {
        var positions: [SIMD3<Float>] = [], uv: [SIMD2<Float>] = [], indices: [UInt32] = []
        var map = [Int32](repeating: -1, count: n * n)
        let r = headRadius
        func vertex(_ x: Int, _ y: Int) -> UInt32 {
            let i = y * n + x
            if map[i] < 0 {
                map[i] = Int32(positions.count)
                let X = Float(x) - 120, Y = 120 - Float(y)
                let surface = sqrt(max(0, r * r - X * X - Y * Y)) + look.bump(X, Y) + 0.8
                positions.append([X, Y, surface + h[i] * 1.3])
                uv.append([(Float(x) + 0.5) / Float(n), 1 - (Float(y) + 0.5) / Float(n)])
            }
            return UInt32(map[i])
        }
        for y in 0..<n - 1 { for x in 0..<n - 1 {
            if h[y * n + x] + h[y * n + x + 1] + h[(y + 1) * n + x] + h[(y + 1) * n + x + 1] <= 0 { continue }
            let a = vertex(x, y), b = vertex(x + 1, y), c = vertex(x, y + 1), d = vertex(x + 1, y + 1)
            indices += [a, c, b, b, c, d]
        } }
        var desc = MeshDescriptor(name: "face")
        desc.positions = MeshBuffer(positions)
        desc.textureCoordinates = MeshBuffer(uv)
        desc.primitives = .triangles(indices)   // RealityKit makes smooth normals
        let mesh = try MeshResource.generate(from: [desc])

        var bytes = [UInt8](repeating: 0, count: n * n * 4)
        for i in 0..<n * n {
            var c = rgb[i]
            if c.x > 0.85 && c.y > 0.85 && c.z > 0.85 { c = [0.04, 0.04, 0.05] }   // white strokes: glossy black
            bytes[i * 4] = UInt8(min(255, c.x * 255))
            bytes[i * 4 + 1] = UInt8(min(255, c.y * 255))
            bytes[i * 4 + 2] = UInt8(min(255, c.z * 255))
            bytes[i * 4 + 3] = 255
        }
        let image = CGContext(data: &bytes, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        let texture = try TextureResource(image: image, options: .init(semantic: .color))
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: .white, texture: .init(texture))
        m.roughness = 0.18
        m.metallic = .init(floatLiteral: 0)
        m.clearcoat = .init(floatLiteral: 1)
        m.clearcoatRoughness = 0.05
        return ModelEntity(mesh: mesh, materials: [m])
    }

    /// A dark studio: one big softbox up front-left and a rim strip, for the glossy highlights.
    static func studio() throws -> EnvironmentResource {
        let w = 512, h = 256
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let u = Double(x) / Double(w), v = Double(y) / Double(h)
            var l = 0.03
            if abs(u - 0.62) < 0.10 && v > 0.12 && v < 0.38 { l = 1.0 }
            if abs(u - 0.35) < 0.02 && v > 0.25 && v < 0.65 { l = max(l, 0.5) }
            let b = UInt8(l * 255), i = (y * w + x) * 4
            px[i] = b; px[i + 1] = b; px[i + 2] = b; px[i + 3] = 255
        } }
        let image = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        return try EnvironmentResource(equirectangular: image)
    }
}

enum Face3DError: Error { case noGPU, notDownloaded }
