// The 3D face's characters. "Round" is the white head (ears and a tuft). "Youngil" (영일) is a
// cartoon monkey: brown fur, a peach face mask with a muzzle, big round ears, white eyes and a
// blue cap worn backwards. Both wear the same expressions: the 2D drawing inflated into relief
// (Face3DRender.swift), lying on the character's face surface. Sol, VRoid and Seed-san are VRM
// models (Face3DVRM.swift) whose own expressions follow the mood. "Mine" is Sol fitted to the user's
// photo on this Mac by tools/facefit.
import Cocoa
import RealityKit

enum Face3DLook: String, CaseIterable {
    case round, youngil, vroid, seed, sol, mine   // mine: made from the user's photo (tools/facefit)

    static let key = "face3dLook"
    static var current: Face3DLook {
        get { Face3DLook(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .round }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// How large the head is drawn, leaving room for the ring (and the monkey's ears).
    var scale: Float {
        switch self {
        case .round: 0.78
        case .youngil: 0.66
        case .sol, .mine: 0.82
        case .vroid, .seed: 0.8
        }
    }
    var drop: Float { self == .youngil ? 6 : vrm != nil ? 2 : 8 }
    var vrm: VRMCharacter? { VRMCharacter.of(self) }

    /// Extra height of the face over the head sphere at (X, Y): the monkey's muzzle.
    func bump(_ X: Float, _ Y: Float) -> Float {
        guard self == .youngil else { return 0 }
        let u = X / 66, v = (Y + 30) / 50
        let q = max(0, 1 - u * u - v * v)
        return 15 * q * q.squareRoot() + (Face3DLook.inMask(X, Y) ? 1.2 : 0)
    }

    /// The monkey's peach mask: two rounds around the eyes and the muzzle under them.
    static func inMask(_ X: Float, _ Y: Float) -> Bool {
        func circle(_ cx: Float, _ cy: Float, _ r: Float) -> Bool { (X - cx) * (X - cx) + (Y - cy) * (Y - cy) < r * r }
        let u = X / 64, v = (Y + 28) / 50
        return circle(-38, 30, 42) || circle(38, 30, 42) || u * u + v * v < 1
    }
}

@available(macOS 15.0, *)
@MainActor
enum Youngil {
    static let fur = NSColor(srgbRed: 0.56, green: 0.35, blue: 0.19, alpha: 1)
    static let skin = NSColor(srgbRed: 0.93, green: 0.73, blue: 0.55, alpha: 1)
    static let cap = NSColor(srgbRed: 0.24, green: 0.42, blue: 0.74, alpha: 1)

    static func material(_ color: NSColor, rough: Float, coat: Float = 0) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: color)
        m.roughness = .init(floatLiteral: rough)
        m.clearcoat = .init(floatLiteral: coat)
        m.clearcoatRoughness = 0.4
        return m
    }

    /// The head, cheeks, ears, face mask and cap, added to `pivot` (head radius `r`).
    static func build(on pivot: Entity, radius r: Float) throws {
        let furM = material(fur, rough: 0.9), skinM = material(skin, rough: 0.6, coat: 0.15)
        let capM = material(cap, rough: 0.55, coat: 0.2)
        pivot.addChild(ModelEntity(mesh: .generateSphere(radius: r), materials: [furM]))
        for side: Float in [-1, 1] {
            let cheek = ModelEntity(mesh: .generateSphere(radius: 40), materials: [furM])   // fur puffs at the jaw
            cheek.position = [side * 78, -36, 34]
            cheek.scale = [1, 0.9, 0.8]
            pivot.addChild(cheek)

            let ear = Entity()
            ear.position = [side * 118, 14, -4]
            ear.orientation = simd_quatf(angle: side * 0.35, axis: [0, 1, 0])
            let outer = ModelEntity(mesh: .generateSphere(radius: 40), materials: [furM])
            outer.scale = [1, 1, 0.4]
            let inner = ModelEntity(mesh: .generateSphere(radius: 29), materials: [skinM])
            inner.scale = [1, 1, 0.3]
            inner.position = [side * 2, -2, 8]
            ear.addChild(outer)
            ear.addChild(inner)
            pivot.addChild(ear)
        }
        pivot.addChild(try maskEntity(radius: r, material: skinM))

        // The cap, worn backwards: a dome tilted back, a band, the brim behind, a button on top.
        let tilt: Float = 0.38
        let capped = Entity()
        capped.orientation = simd_quatf(angle: -tilt, axis: [1, 0, 0])
        capped.addChild(ModelEntity(mesh: try dome(radius: r + 4, angle: 1.25), materials: [capM]))
        let button = ModelEntity(mesh: .generateSphere(radius: 8), materials: [capM])
        button.position = [0, r + 5, 0]
        button.scale = [1, 0.6, 1]
        capped.addChild(button)
        let brim = ModelEntity(mesh: .generateBox(width: 96, height: 7, depth: 62, cornerRadius: 3), materials: [capM])
        brim.position = [0, cos(1.25) * (r + 4) + 4, -sin(1.25) * (r + 4) - 22]
        brim.orientation = simd_quatf(angle: -0.25, axis: [1, 0, 0])
        capped.addChild(brim)
        pivot.addChild(capped)
    }

    /// The mask as a thin skin over the head and muzzle, on the 240 grid like the features.
    static func maskEntity(radius r: Float, material: PhysicallyBasedMaterial) throws -> ModelEntity {
        let n = Face3DRenderer.n
        var positions: [SIMD3<Float>] = [], indices: [UInt32] = []
        var map = [Int32](repeating: -1, count: n * n)
        func vertex(_ x: Int, _ y: Int) -> UInt32 {
            let i = y * n + x
            if map[i] < 0 {
                map[i] = Int32(positions.count)
                let X = Float(x) - 120, Y = 120 - Float(y)
                positions.append([X, Y, sqrt(max(0, r * r - X * X - Y * Y)) + Face3DLook.youngil.bump(X, Y) - 0.4])
            }
            return UInt32(map[i])
        }
        func inside(_ x: Int, _ y: Int) -> Bool { Face3DLook.inMask(Float(x) - 120, 120 - Float(y)) }
        for y in 0..<n - 1 { for x in 0..<n - 1 {
            guard inside(x, y) || inside(x + 1, y) || inside(x, y + 1) || inside(x + 1, y + 1) else { continue }
            let a = vertex(x, y), b = vertex(x + 1, y), c = vertex(x, y + 1), d = vertex(x + 1, y + 1)
            indices += [a, c, b, b, c, d]
        } }
        var desc = MeshDescriptor(name: "mask")
        desc.positions = MeshBuffer(positions)
        desc.primitives = .triangles(indices)
        return ModelEntity(mesh: try MeshResource.generate(from: [desc]), materials: [material])
    }

    /// A sphere's top, from the pole down to `angle` (radians).
    static func dome(radius R: Float, angle: Float) throws -> MeshResource {
        let rings = 24, segs = 64
        var positions: [SIMD3<Float>] = [], indices: [UInt32] = []
        for i in 0...rings {
            let t = angle * Float(i) / Float(rings)
            for j in 0...segs {
                let p = 2 * Float.pi * Float(j) / Float(segs)
                positions.append([R * sin(t) * cos(p), R * cos(t), R * sin(t) * sin(p)])
            }
        }
        for i in 0..<rings { for j in 0..<segs {
            let a = UInt32(i * (segs + 1) + j), b = a + 1, c = a + UInt32(segs + 1), d = c + 1
            indices += [a, b, c, b, d, c]
        } }
        var desc = MeshDescriptor(name: "cap")
        desc.positions = MeshBuffer(positions)
        desc.primitives = .triangles(indices)
        return try MeshResource.generate(from: [desc])
    }

    /// Drawn under the expression's features: white eyes around open eyes, and the nostrils.
    static func drawUnder(_ p: Pose) {
        let ey = 90 + p.v[P.y], ex = [80 + p.v[P.x], 160 + p.v[P.x]]
        rgb(214, 211, 204).setFill()   // under the white-to-black cutoff: stays white
        if p.eyes == Eye.normal || p.eyes == Eye.big {
            for e in 0..<2 {
                let open = p.v[P.left + e]
                guard open >= 20 else { continue }
                let h = p.eyes == Eye.big ? 22 : max(3, 17 * open / 100) + 9
                NSBezierPath(ovalIn: NSRect(x: ex[e] - 22, y: ey - h, width: 44, height: h * 2)).fill()
            }
        }
        rgb(95, 55, 35).setFill()
        let nx = 120 + p.v[P.x] * 0.3
        for d in [-7.0, 7.0] {
            NSBezierPath(ovalIn: NSRect(x: nx + d - 3.5, y: 118, width: 7, height: 5)).fill()
        }
    }
}
