// VRM characters for the 3D face: a .vrm (glTF binary, VRM 1.0 or 0.x) read directly, without
// Blender or USDZ, and posed on the CPU each frame: expressions = Σ weight × morph-target delta,
// the head and eyes = joint rotations with linear blend skinning. RealityKit only gets the
// finished vertices (UnlitMaterial, alpha cut). The mood's pose (FaceAnimator) becomes VRM
// expressions (VRMFace.expressions), so every mood, also new ones, has a face without a table
// per mood; Face3DLife's blinks, glances and head moves drive the blink, lookAt and neck/head.
//
// Sol ships with the app. The first pick of a sample character downloads its .vrm from the
// authors' repository (VRMStore), checked by SHA-256.
import Cocoa
import CryptoKit
import RealityKit
import simd

/// A VRM character of the 3D face, and where its file comes from.
struct VRMCharacter {
    enum Source {
        case bundled
        case download(url: URL, sha256: String)
        case local   // made on this Mac (tools/facefit), in VRMStore.directory
    }

    let file: String
    let source: Source
    let credit: String

    static func of(_ look: Face3DLook) -> VRMCharacter? {
        switch look {
        case .sol:
            return VRMCharacter(file: "Sol.vrm", source: .bundled, credit: "AI Face")
        case .vroid:
            return VRMCharacter(file: "VRM1_Constraint_Twist_Sample.vrm",
                                source: .download(
                                    url: URL(string: "https://raw.githubusercontent.com/pixiv/three-vrm/dev/packages/three-vrm/examples/models/VRM1_Constraint_Twist_Sample.vrm")!,
                                    sha256: "12c2b97e95e700783a6a550dc0eee2d7880aeedccef9ae67bc4c5a2f0f2631a2"),
                                credit: "VRoid sample (c) 2022 pixiv Inc.")
        case .seed:
            return VRMCharacter(file: "Seed-san.vrm",
                                source: .download(
                                    url: URL(string: "https://raw.githubusercontent.com/vrm-c/vrm-specification/master/samples/Seed-san/vrm/Seed-san.vrm")!,
                                    sha256: "624d0d554bc205bbdc33e22a68a2c3c20edebb3e573011ead8878a65e5329b23"),
                                credit: "Seed-san (c) VirtualCast, Inc.")
        case .mine:
            return VRMCharacter(file: "Mine.vrm", source: .local, credit: "Made from a photo on this Mac")
        default:
            return nil
        }
    }
}

/// Bundled characters live in the app. Downloaded characters live in Application Support.
enum VRMStore {
    static var directory: URL {
        if let dir = ProcessInfo.processInfo.environment["AIFACE_CHARACTERS_DIR"] { return URL(fileURLWithPath: dir) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AI Face/Characters")
    }
    static func file(_ c: VRMCharacter) -> URL {
        switch c.source {
        case .bundled:
            return (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent(c.file)
        case .download, .local:
            return directory.appendingPathComponent(c.file)
        }
    }
    static func ready(_ c: VRMCharacter) -> Bool { FileManager.default.fileExists(atPath: file(c).path) }
    /// When the file last changed: a character made again on this Mac is loaded again.
    static func stamp(_ c: VRMCharacter) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file(c).path))?[.modificationDate] as? Date
    }

    enum State: Equatable { case idle, downloading, failed(String) }
    private(set) static var states: [String: State] = [:]
    private static var failedAt: [String: Double] = [:]
    /// Posted on the main thread when a download starts or ends (Settings shows it).
    static let changed = Notification.Name("VRMStore.changed")

    static func state(_ c: VRMCharacter) -> State { states[c.file] ?? .idle }

    /// Downloads the character once (main thread). A failure waits a minute before it tries again.
    static func fetch(_ c: VRMCharacter) {
        guard case let .download(url, sha256) = c.source, !ready(c), state(c) != .downloading,
              Date.timeIntervalSinceReferenceDate - (failedAt[c.file] ?? -1e9) > 60 else { return }
        states[c.file] = .downloading
        NotificationCenter.default.post(name: changed, object: nil)
        URLSession.shared.downloadTask(with: url) { temp, response, error in
            var problem: String?
            if let error { problem = error.localizedDescription }
            else if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 { problem = "HTTP \(code)" }
            else if let temp {
                do {
                    let data = try Data(contentsOf: temp, options: .mappedIfSafe)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    if digest != sha256 { problem = "the file is not the expected one" }
                    else {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let part = directory.appendingPathComponent(c.file + ".part")
                        try? FileManager.default.removeItem(at: part)
                        try FileManager.default.moveItem(at: temp, to: part)
                        _ = try FileManager.default.replaceItemAt(file(c), withItemAt: part)
                    }
                } catch { problem = error.localizedDescription }
            } else { problem = "no file" }
            DispatchQueue.main.async {
                if let problem {
                    states[c.file] = .failed(problem)
                    failedAt[c.file] = Date.timeIntervalSinceReferenceDate
                } else { states[c.file] = .idle }
                NotificationCenter.default.post(name: changed, object: nil)
            }
        }.resume()
    }
}

struct VRMError: Error { let what: String }

/// A glTF binary: the JSON and the binary chunk.
final class GLB {
    let j: [String: Any]
    let bin: Data

    init(_ url: URL) throws {
        let d = try Data(contentsOf: url, options: .mappedIfSafe)
        func u32(_ o: Int) -> Int { Int(d.subdata(in: o..<o + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) }
        guard d.count > 28, u32(0) == 0x46546C67 else { throw VRMError(what: "not a glTF binary") }
        let jl = u32(12)
        guard 20 + jl + 8 <= d.count, let json = try JSONSerialization.jsonObject(with: d.subdata(in: 20..<20 + jl)) as? [String: Any]
        else { throw VRMError(what: "no JSON") }
        j = json
        let bo = 20 + jl
        bin = d.subdata(in: bo + 8..<min(d.count, bo + 8 + u32(bo)))
    }

    func arr(_ k: String) -> [[String: Any]] { j[k] as? [[String: Any]] ?? [] }

    /// An accessor as flat Floats (normalized integers scaled to 0…1, plain integers as they are).
    func floats(_ i: Int) -> [Float] {
        let a = arr("accessors")[i]
        let count = a["count"] as? Int ?? 0, ct = a["componentType"] as? Int ?? 5126
        let n = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16][a["type"] as? String ?? ""] ?? 1
        let norm = a["normalized"] as? Bool ?? false
        let size = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4][ct] ?? 4
        var out = [Float](repeating: 0, count: count * n)
        func read(_ raw: UnsafeRawBufferPointer, _ o: Int, _ ct: Int) -> Float {
            switch ct {
            case 5126: return raw.loadUnaligned(fromByteOffset: o, as: Float.self)
            case 5125: return Float(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))
            case 5123: let x = Float(raw.loadUnaligned(fromByteOffset: o, as: UInt16.self)); return norm ? x / 65535 : x
            case 5122: let x = Float(raw.loadUnaligned(fromByteOffset: o, as: Int16.self)); return norm ? max(x / 32767, -1) : x
            case 5121: let x = Float(raw.load(fromByteOffset: o, as: UInt8.self)); return norm ? x / 255 : x
            default: let x = Float(raw.load(fromByteOffset: o, as: Int8.self)); return norm ? max(x / 127, -1) : x
            }
        }
        bin.withUnsafeBytes { raw in
            if let bvi = a["bufferView"] as? Int {
                let bv = arr("bufferViews")[bvi]
                let base = (bv["byteOffset"] as? Int ?? 0) + (a["byteOffset"] as? Int ?? 0)
                let stride = bv["byteStride"] as? Int ?? size * n
                guard base + max(0, count - 1) * stride + n * size <= raw.count else { return }
                for e in 0..<count { for c in 0..<n { out[e * n + c] = read(raw, base + e * stride + c * size, ct) } }
            }
            if let sp = a["sparse"] as? [String: Any], let sc = sp["count"] as? Int,
               let si = sp["indices"] as? [String: Any], let sv = sp["values"] as? [String: Any],
               let ibi = si["bufferView"] as? Int, let vbi = sv["bufferView"] as? Int {
                let ibv = arr("bufferViews")[ibi], vbv = arr("bufferViews")[vbi]
                let io = (ibv["byteOffset"] as? Int ?? 0) + (si["byteOffset"] as? Int ?? 0)
                let vo = (vbv["byteOffset"] as? Int ?? 0) + (sv["byteOffset"] as? Int ?? 0)
                let ict = si["componentType"] as? Int ?? 5125, isz = [5121: 1, 5123: 2, 5125: 4][ict] ?? 4
                for k in 0..<sc {
                    let e = Int(read(raw, io + k * isz, ict))
                    guard e < count else { continue }
                    for c in 0..<n { out[e * n + c] = read(raw, vo + (k * n + c) * size, ct) }
                }
            }
        }
        return out
    }

    func image(_ i: Int) -> CGImage? {
        guard let bvi = arr("images")[i]["bufferView"] as? Int else { return nil }
        let bv = arr("bufferViews")[bvi]
        let o = bv["byteOffset"] as? Int ?? 0, l = bv["byteLength"] as? Int ?? 0
        guard o + l <= bin.count, let src = CGImageSourceCreateWithData(bin.subdata(in: o..<o + l) as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

/// What to show: VRM expression weights, raw morphs by name, gaze and head angles (degrees).
struct VRMPose {
    var expr: [String: Float] = [:]
    var morph: [String: Float] = [:]
    var gazeYaw: Float = 0, gazePitch: Float = 0        // + = the character's left / up
    var yaw: Float = 0, pitch: Float = 0, roll: Float = 0   // + = to the viewer's right / up / top to the viewer's left
}

/// The model: meshes, skins, expressions and lookAt of a .vrm.
@available(macOS 15.0, *)
final class VRMModel {
    struct Prim {
        var mesh: Int
        var pos: [SIMD3<Float>], nrm: [SIMD3<Float>], uv: [SIMD2<Float>], idx: [UInt32]
        var targets: [[SIMD3<Float>]]
        var joints: [SIMD4<Int32>], weights: [SIMD4<Float>]
        var material: Int
        var skin: Int?
    }
    struct Expression {
        var binds: [(mesh: Int, t: Int, w: Float)]
        var tex: [(mat: Int, scale: SIMD2<Float>, off: SIMD2<Float>)]
        var blink = "none", look = "none", mouth = "none"
        var binary = false
    }

    let g: GLB
    let vrm0: Bool
    private(set) var prims: [Prim] = []
    private(set) var local: [simd_float4x4] = [], parent: [Int] = []
    private(set) var ibm: [[simd_float4x4]] = [], skinJoints: [[Int]] = []
    private(set) var targetNames: [Int: [String]] = [:]
    private(set) var exprs: [String: Expression] = [:]
    private(set) var bones: [String: Int] = [:]
    private(set) var lookAtBone = true
    // lookAt range maps: (input max°, output at max). Bone type: degrees; expression type: weight.
    private(set) var lookH: (Float, Float) = (90, 10), lookUp: (Float, Float) = (90, 10), lookDown: (Float, Float) = (90, 10)

    init(_ url: URL) throws {
        g = try GLB(url)
        let ext = g.j["extensions"] as? [String: Any] ?? [:]
        guard ext["VRMC_vrm"] != nil || ext["VRM"] != nil else { throw VRMError(what: "not a VRM") }
        vrm0 = ext["VRMC_vrm"] == nil
        let nodes = g.arr("nodes")
        local = nodes.map(VRMModel.matrix)
        parent = Array(repeating: -1, count: nodes.count)
        for (i, n) in nodes.enumerated() { for c in n["children"] as? [Int] ?? [] where c < nodes.count { parent[c] = i } }
        for s in g.arr("skins") {
            let js = s["joints"] as? [Int] ?? []
            skinJoints.append(js)
            if let a = s["inverseBindMatrices"] as? Int {
                let f = g.floats(a)
                ibm.append((0..<js.count).map { k in
                    simd_float4x4(columns: (SIMD4(f[k * 16], f[k * 16 + 1], f[k * 16 + 2], f[k * 16 + 3]),
                                            SIMD4(f[k * 16 + 4], f[k * 16 + 5], f[k * 16 + 6], f[k * 16 + 7]),
                                            SIMD4(f[k * 16 + 8], f[k * 16 + 9], f[k * 16 + 10], f[k * 16 + 11]),
                                            SIMD4(f[k * 16 + 12], f[k * 16 + 13], f[k * 16 + 14], f[k * 16 + 15]))) })
            } else { ibm.append(Array(repeating: matrix_identity_float4x4, count: js.count)) }
        }
        var meshSkin: [Int: Int] = [:]
        for n in nodes { if let m = n["mesh"] as? Int, let s = n["skin"] as? Int { meshSkin[m] = s } }
        for (mi, m) in g.arr("meshes").enumerated() {
            let ps = m["primitives"] as? [[String: Any]] ?? []
            targetNames[mi] = (m["extras"] as? [String: Any])?["targetNames"] as? [String]
                ?? (ps.first?["extras"] as? [String: Any])?["targetNames"] as? [String] ?? []
            for p in ps {
                guard let at = p["attributes"] as? [String: Int], let pa = at["POSITION"] else { continue }
                func v3(_ a: Int) -> [SIMD3<Float>] { let f = g.floats(a); return (0..<f.count / 3).map { SIMD3(f[$0 * 3], f[$0 * 3 + 1], f[$0 * 3 + 2]) } }
                let pos = v3(pa)
                let nrm = at["NORMAL"].map(v3) ?? Array(repeating: SIMD3(0, 0, 1), count: pos.count)
                let uv = at["TEXCOORD_0"].map { a -> [SIMD2<Float>] in let f = g.floats(a); return (0..<f.count / 2).map { SIMD2(f[$0 * 2], f[$0 * 2 + 1]) } }
                    ?? Array(repeating: .zero, count: pos.count)
                let idx = (p["indices"] as? Int).map { g.floats($0).map { UInt32($0) } } ?? (0..<UInt32(pos.count)).map { $0 }
                let targets = (p["targets"] as? [[String: Int]] ?? []).map { t in t["POSITION"].map(v3) ?? Array(repeating: .zero, count: pos.count) }
                var joints: [SIMD4<Int32>] = [], weights: [SIMD4<Float>] = []
                if let ja = at["JOINTS_0"], let wa = at["WEIGHTS_0"] {
                    let jf = g.floats(ja), wf = g.floats(wa)
                    joints = (0..<pos.count).map { SIMD4(Int32(jf[$0 * 4]), Int32(jf[$0 * 4 + 1]), Int32(jf[$0 * 4 + 2]), Int32(jf[$0 * 4 + 3])) }
                    weights = (0..<pos.count).map { SIMD4(wf[$0 * 4], wf[$0 * 4 + 1], wf[$0 * 4 + 2], wf[$0 * 4 + 3]) }
                }
                guard nrm.count == pos.count, uv.count == pos.count, idx.allSatisfy({ Int($0) < pos.count }) else { continue }
                prims.append(Prim(mesh: mi, pos: pos, nrm: nrm, uv: uv, idx: idx, targets: targets.filter { $0.count == pos.count },
                                  joints: joints, weights: weights, material: p["material"] as? Int ?? 0, skin: meshSkin[mi]))
            }
        }
        if let v = ext["VRMC_vrm"] as? [String: Any] {
            for (k, b) in (v["humanoid"] as? [String: Any])?["humanBones"] as? [String: [String: Any]] ?? [:] { bones[k] = b["node"] as? Int }
            if let la = v["lookAt"] as? [String: Any] {
                lookAtBone = (la["type"] as? String ?? "bone") == "bone"
                func range(_ k: String) -> (Float, Float) {
                    let r = la[k] as? [String: Any] ?? [:]
                    return (Float(r["inputMaxValue"] as? Double ?? 90), Float(r["outputScale"] as? Double ?? 10))
                }
                lookH = range("rangeMapHorizontalOuter"); lookUp = range("rangeMapVerticalUp"); lookDown = range("rangeMapVerticalDown")
            }
            let ex = v["expressions"] as? [String: Any] ?? [:]
            for group in ["preset", "custom"] {
                for (name, e) in ex[group] as? [String: [String: Any]] ?? [:] {
                    let binds = (e["morphTargetBinds"] as? [[String: Any]] ?? []).compactMap { b -> (mesh: Int, t: Int, w: Float)? in
                        guard let node = b["node"] as? Int, node < nodes.count, let m = nodes[node]["mesh"] as? Int, let t = b["index"] as? Int else { return nil }
                        return (m, t, Float(b["weight"] as? Double ?? 1))
                    }
                    let tex = (e["textureTransformBinds"] as? [[String: Any]] ?? []).compactMap { b -> (mat: Int, scale: SIMD2<Float>, off: SIMD2<Float>)? in
                        guard let mat = b["material"] as? Int else { return nil }
                        let s = (b["scale"] as? [Double] ?? [1, 1]).map(Float.init), o = (b["offset"] as? [Double] ?? [0, 0]).map(Float.init)
                        return (mat, SIMD2(s[0], s[1]), SIMD2(o[0], o[1]))
                    }
                    exprs[name] = Expression(binds: binds, tex: tex, blink: e["overrideBlink"] as? String ?? "none",
                                             look: e["overrideLookAt"] as? String ?? "none", mouth: e["overrideMouth"] as? String ?? "none",
                                             binary: e["isBinary"] as? Bool ?? false)
                }
            }
        } else if let v = ext["VRM"] as? [String: Any] {
            for b in (v["humanoid"] as? [String: Any])?["humanBones"] as? [[String: Any]] ?? [] {
                if let name = b["bone"] as? String { bones[name] = b["node"] as? Int }
            }
            lookAtBone = ((v["firstPerson"] as? [String: Any])?["lookAtTypeName"] as? String ?? "Bone") == "Bone"
            let names = ["joy": "happy", "angry": "angry", "sorrow": "sad", "fun": "relaxed", "surprised": "surprised",
                         "a": "aa", "i": "ih", "u": "ou", "e": "ee", "o": "oh", "blink": "blink", "blink_l": "blinkLeft",
                         "blink_r": "blinkRight", "lookup": "lookUp", "lookdown": "lookDown", "lookleft": "lookLeft",
                         "lookright": "lookRight", "neutral": "neutral"]
            for gr in ((v["blendShapeMaster"] as? [String: Any])?["blendShapeGroups"] as? [[String: Any]]) ?? [] {
                let preset = gr["presetName"] as? String ?? "unknown"
                let name = names[preset] ?? (gr["name"] as? String ?? preset)
                let binds = (gr["binds"] as? [[String: Any]] ?? []).compactMap { b -> (mesh: Int, t: Int, w: Float)? in
                    guard let m = b["mesh"] as? Int, let t = b["index"] as? Int else { return nil }
                    return (m, t, Float(b["weight"] as? Double ?? 100) / 100)
                }
                exprs[name] = Expression(binds: binds, tex: [], binary: gr["isBinary"] as? Bool ?? false)
            }
        }
    }

    static func matrix(_ n: [String: Any]) -> simd_float4x4 {
        if let m = n["matrix"] as? [Double], m.count == 16 {
            let f = m.map(Float.init)
            return simd_float4x4(columns: (SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                                           SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15])))
        }
        let t = (n["translation"] as? [Double] ?? [0, 0, 0]).map(Float.init)
        let r = (n["rotation"] as? [Double] ?? [0, 0, 0, 1]).map(Float.init)
        let s = (n["scale"] as? [Double] ?? [1, 1, 1]).map(Float.init)
        var m = simd_float4x4(simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3]))
        m.columns.0 *= s[0]; m.columns.1 *= s[1]; m.columns.2 *= s[2]
        m.columns.3 = SIMD4(t[0], t[1], t[2], 1)
        return m
    }

    func mapped(_ v: Float, _ r: (Float, Float)) -> Float { min(abs(v), r.0) / r.0 * r.1 * (v < 0 ? -1 : 1) }

    /// The joints' world matrices: the neck and head share the head turn, the eye joints the gaze.
    func worlds(_ p: VRMPose) -> [simd_float4x4] {
        let deg = Float.pi / 180
        // VRM 0.x faces -Z: the same turn seen from the front is the turn conjugated by a half turn.
        let flip = simd_quatf(angle: vrm0 ? .pi : 0, axis: [0, 1, 0])
        func front(_ q: simd_quatf) -> simd_quatf { flip.inverse * q * flip }
        var over: [Int: simd_quatf] = [:]
        let head = front(simd_quatf(angle: p.yaw * deg, axis: [0, 1, 0]) * simd_quatf(angle: -p.pitch * deg, axis: [1, 0, 0])
                         * simd_quatf(angle: p.roll * deg, axis: [0, 0, 1]))
        let still = simd_quatf(angle: 0, axis: [0, 1, 0])
        if let n = bones["neck"], let h = bones["head"] {
            over[n] = simd_slerp(still, head, 0.35)
            over[h] = simd_slerp(still, head, 0.65)
        } else if let h = bones["head"] { over[h] = head }
        if lookAtBone {
            let gp = mapped(p.gazePitch, p.gazePitch > 0 ? lookUp : lookDown)
            let eye = front(simd_quatf(angle: mapped(p.gazeYaw, lookH) * deg, axis: [0, 1, 0]) * simd_quatf(angle: -gp * deg, axis: [1, 0, 0]))
            for k in ["leftEye", "rightEye"] { if let e = bones[k] { over[e] = eye } }
        }
        var w = [simd_float4x4?](repeating: nil, count: local.count)
        func world(_ i: Int) -> simd_float4x4 {
            if let x = w[i] { return x }
            var m = (parent[i] >= 0 ? world(parent[i]) : matrix_identity_float4x4) * local[i]
            if let q = over[i] {   // about the joint's own origin, in world axes
                let c = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
                var t = matrix_identity_float4x4; t.columns.3 = SIMD4(c, 1)
                var ti = matrix_identity_float4x4; ti.columns.3 = SIMD4(-c, 1)
                m = t * simd_float4x4(q) * ti * m
            }
            w[i] = m
            return m
        }
        return (0..<local.count).map(world)
    }

    /// Morph weights per mesh after VRM's override rules (e.g. happy blocks the blink), and the
    /// texture transforms per material.
    func weights(_ p: VRMPose) -> (w: [Int: [Float]], tex: [Int: (SIMD2<Float>, SIMD2<Float>)]) {
        var w: [Int: [Float]] = [:]
        for pr in prims where !pr.targets.isEmpty { w[pr.mesh] = Array(repeating: 0, count: max(pr.targets.count, targetNames[pr.mesh]?.count ?? 0)) }
        var e = p.expr
        if !lookAtBone {   // gaze by expressions
            e["lookLeft", default: 0] += max(0, mapped(p.gazeYaw, lookH)); e["lookRight", default: 0] += max(0, -mapped(p.gazeYaw, lookH))
            e["lookUp", default: 0] += max(0, mapped(p.gazePitch, lookUp)); e["lookDown", default: 0] += max(0, -mapped(p.gazePitch, lookDown))
        }
        func amount(_ x: Expression, _ v: Float) -> Float { x.binary ? (v > 0.5 ? 1 : 0) : min(1, v) }
        var blinkK: Float = 1, lookK: Float = 1, mouthK: Float = 1
        for (name, v) in e where v > 0 {
            guard let x = exprs[name] else { continue }
            let f = amount(x, v)
            if x.blink == "block" { blinkK = 0 } else if x.blink == "blend" { blinkK = min(blinkK, 1 - f) }
            if x.look == "block" { lookK = 0 } else if x.look == "blend" { lookK = min(lookK, 1 - f) }
            if x.mouth == "block" { mouthK = 0 } else if x.mouth == "blend" { mouthK = min(mouthK, 1 - f) }
        }
        var tex: [Int: (SIMD2<Float>, SIMD2<Float>)] = [:]
        for (name, v) in e where v > 0 {
            guard let x = exprs[name] else { continue }
            var f = amount(x, v)
            if name.hasPrefix("blink") { f *= blinkK }
            if name.hasPrefix("look") { f *= lookK }
            if ["aa", "ih", "ou", "ee", "oh"].contains(name) { f *= mouthK }
            for b in x.binds where w[b.mesh] != nil && b.t < w[b.mesh]!.count { w[b.mesh]![b.t] += b.w * f }
            for t in x.tex where f > 0.5 { tex[t.mat] = (t.scale, t.off) }   // eye swaps: whole or not at all
        }
        for (name, v) in p.morph where v > 0 {
            for (m, names) in targetNames where w[m] != nil {
                if let i = names.firstIndex(where: { $0 == name || $0.hasSuffix("." + name) }), i < w[m]!.count { w[m]![i] += v }
            }
        }
        return (w, tex)
    }

    func hasMorph(_ name: String) -> Bool {
        targetNames.values.contains { $0.contains { $0 == name || $0.hasSuffix("." + name) } }
    }

    /// Posed vertices of every primitive (metres, model space).
    func meshes(_ p: VRMPose) throws -> [MeshResource] {
        let W = worlds(p)
        let (mw, tex) = weights(p)
        let joints = skinJoints.indices.map { s in zip(skinJoints[s], ibm[s]).map { W[$0.0] * $0.1 } }
        return try prims.map { pr in
            var pos = pr.pos
            if let ws = mw[pr.mesh] {
                for (t, wt) in ws.enumerated() where wt != 0 && t < pr.targets.count {
                    let d = pr.targets[t]
                    for i in 0..<pos.count { pos[i] += d[i] * wt }
                }
            }
            var nrm = pr.nrm
            if let s = pr.skin, !pr.joints.isEmpty {
                let jm = joints[s]
                for i in 0..<pos.count {
                    let jj = pr.joints[i], ww = pr.weights[i]
                    let m = jm[Int(jj.x)] * ww.x + jm[Int(jj.y)] * ww.y + jm[Int(jj.z)] * ww.z + jm[Int(jj.w)] * ww.w
                    let v = m * SIMD4(pos[i], 1); pos[i] = SIMD3(v.x, v.y, v.z)
                    let n = m * SIMD4(nrm[i], 0); nrm[i] = simd_normalize(SIMD3(n.x, n.y, n.z) + 1e-9)
                }
            }
            var uv = pr.uv
            if let (s, o) = tex[pr.material] { uv = uv.map { $0 * s + o } }
            var d = MeshDescriptor(name: "vrm")
            d.positions = MeshBuffer(pos)
            d.normals = MeshBuffer(nrm)
            d.textureCoordinates = MeshBuffer(uv.map { SIMD2($0.x, 1 - $0.y) })
            d.primitives = .triangles(pr.idx)
            return try MeshResource.generate(from: [d])
        }
    }

    /// Where the head is at rest: the box of the vertices that move mostly with the head joint
    /// (face and skull, not the hair on its own joints), in model space.
    func headBox() -> (lo: SIMD3<Float>, hi: SIMD3<Float>)? {
        guard let head = bones["head"] else { return nil }
        let W = worlds(VRMPose())
        var lo = SIMD3<Float>(repeating: 1e9), hi = SIMD3<Float>(repeating: -1e9)
        for pr in prims {
            guard let s = pr.skin, !pr.joints.isEmpty else { continue }
            let jm = zip(skinJoints[s], ibm[s]).map { W[$0.0] * $0.1 }
            guard let hk = skinJoints[s].firstIndex(of: head) else { continue }
            for i in 0..<pr.pos.count {
                let jj = pr.joints[i], ww = pr.weights[i]
                var onHead: Float = 0
                for k in 0..<4 where Int(jj[k]) == hk { onHead += ww[k] }
                guard onHead > 0.6 else { continue }
                let m = jm[Int(jj.x)] * ww.x + jm[Int(jj.y)] * ww.y + jm[Int(jj.z)] * ww.z + jm[Int(jj.w)] * ww.w
                let v = m * SIMD4(pr.pos[i], 1)
                lo = simd_min(lo, SIMD3(v.x, v.y, v.z)); hi = simd_max(hi, SIMD3(v.x, v.y, v.z))
            }
        }
        return lo.x < hi.x ? (lo, hi) : nil
    }

    /// The primitives to show: all but those that reach above the head joint without moving
    /// with the neck, the head or a joint under them (a prop on the back beside the head).
    func nearHead() -> Set<Int> {
        guard let head = bones["head"] else { return Set(prims.indices) }
        let headY = worlds(VRMPose())[head].columns.3.y
        let top = bones["neck"] ?? head
        var under = Set<Int>()
        for i in local.indices {
            var j = i
            while j >= 0 { if j == top { under.insert(i); break }; j = parent[j] }
        }
        var out = Set<Int>()
        for (k, pr) in prims.enumerated() {
            guard let s = pr.skin, !pr.joints.isEmpty else { out.insert(k); continue }
            let js = skinJoints[s]
            let onNeck = pr.joints.indices.contains { i in
                (0..<4).contains { c in pr.weights[i][c] > 0.3 && Int(pr.joints[i][c]) < js.count && under.contains(js[Int(pr.joints[i][c])]) }
            }
            if onNeck || !pr.pos.contains(where: { $0.y > headY }) { out.insert(k) }
        }
        return out
    }

    /// Unlit materials with the base color texture; alpha-cut where the texture has alpha (VRoid
    /// face parts are cut-out quads even when marked opaque).
    func materials() throws -> [RealityKit.Material] {
        let texs = g.arr("textures")
        var cache: [Int: (TextureResource, Bool)] = [:]
        return try g.arr("materials").map { m -> RealityKit.Material in
            let pbr = m["pbrMetallicRoughness"] as? [String: Any] ?? [:]
            let f = (pbr["baseColorFactor"] as? [Double] ?? [1, 1, 1, 1]).map { CGFloat($0) } + [1, 1, 1, 1]
            let tint = NSColor(srgbRed: f[0], green: f[1], blue: f[2], alpha: 1)
            var u = UnlitMaterial(color: tint)
            var cutout = (m["alphaMode"] as? String ?? "OPAQUE") != "OPAQUE"
            if let t = (pbr["baseColorTexture"] as? [String: Any])?["index"] as? Int, t < texs.count, let src = texs[t]["source"] as? Int {
                if cache[src] == nil, let cg = g.image(src) {
                    cache[src] = (try TextureResource(image: cg, options: .init(semantic: .color)), VRMModel.hasAlpha(cg))
                }
                if let (texture, alpha) = cache[src] {
                    u.color = .init(tint: tint, texture: .init(texture))
                    cutout = cutout || alpha
                }
            }
            if cutout {
                u.blending = .transparent(opacity: .init(floatLiteral: 1))
                u.opacityThreshold = Float(m["alphaCutoff"] as? Double ?? 0.5)
            }
            if m["doubleSided"] as? Bool ?? false { u.faceCulling = .none }
            return u
        }
    }

    static func hasAlpha(_ cg: CGImage) -> Bool {
        guard ![.none, .noneSkipLast, .noneSkipFirst].contains(cg.alphaInfo) else { return false }
        let w = 64, h = 64
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return stride(from: 3, to: px.count, by: 4).contains { px[$0] < 250 }
    }
}

/// A VRM character on the 3D face's stage: the model's entities, framed on the head, posed
/// from the mood's pose and Face3DLife's motion.
@available(macOS 15.0, *)
@MainActor
final class VRMFace {
    let model: VRMModel
    let root = Entity()
    private let entities: [ModelEntity]
    private var smooth: [String: Float] = [:]
    private var last: Double?
    private static var loaded: [String: VRMModel] = [:]   // parsed once per launch

    /// Moods whose face is mostly surprise; the pose alone (an open mouth) does not tell them
    /// from talking.
    nonisolated static let surprise: [String: Float] = ["surprised": 1, "shocked": 1, "awe": 0.7, "realization": 0.6, "terrified": 0.8,
                                            "afraid": 0.4, "idea": 0.35, "curious": 0.25, "waking": 0.3, "eager": 0.2]

    init(_ c: VRMCharacter) throws {
        let url = VRMStore.file(c)
        let key = c.file + "@\(VRMStore.stamp(c)?.timeIntervalSinceReferenceDate ?? 0)"
        if let m = VRMFace.loaded[key] { model = m } else {
            model = try VRMModel(url)
            VRMFace.loaded[key] = model
        }
        let materials = try model.materials()
        entities = model.prims.map { pr in
            ModelEntity(mesh: .generateBox(size: 0.001), materials: [materials.isEmpty ? UnlitMaterial() : materials[min(pr.material, materials.count - 1)]])
        }
        // Only what is on the neck and head (and the body around the neck): props on the back
        // (Seed-san's robot arm) stay out of the picture.
        let shown = model.nearHead()
        for (i, e) in entities.enumerated() where shown.contains(i) { root.addChild(e) }
        // The head (face, skull and the hair on it) about 225 px tall before the stage's 0.8, its middle a little above the screen's.
        if let (lo, hi) = model.headBox() {
            let size = max(hi.y - lo.y, hi.x - lo.x)
            let scale = 225 / size
            root.scale = SIMD3(repeating: scale)
            root.position = SIMD3(-(lo.x + hi.x) / 2, -(lo.y + hi.y) / 2 + size * 0.06, 0) * scale
        }
        if model.vrm0 { root.orientation = simd_quatf(angle: .pi, axis: [0, 1, 0]) }
        try update(VRMPose())
    }

    func update(_ p: VRMPose) throws {
        for (e, m) in zip(entities, try model.meshes(p)) { e.model?.mesh = m }
    }

    /// The mood's pose (blink and gaze of the motion already in it) as VRM expressions, eased
    /// over ~0.1 s; the motion turns the neck and head.
    func pose(_ p: Pose, motion m: Face3DMotion, mood: String, now: Double) -> VRMPose {
        let target = VRMFace.expressions(p, mood: mood, model: model)
        let dt = last.map { min(0.5, max(0, now - $0)) } ?? 1
        last = now
        let k = Float(1 - exp(-dt / 0.1))
        var out = VRMPose()
        for name in Set(smooth.keys).union(target.expr.keys) {
            let goal = target.expr[name] ?? 0
            let v = name.hasPrefix("blink") ? goal : (smooth[name] ?? 0) + (goal - (smooth[name] ?? 0)) * k   // blinks are already timed
            smooth[name] = v
            if v > 0.002 { out.expr[name] = v }
        }
        out.morph = target.morph
        out.gazeYaw = target.gazeYaw
        out.gazePitch = target.gazePitch
        out.yaw = Float(m.yaw)
        out.pitch = -Float(m.pitch)
        out.roll = Float(m.roll)
        return out
    }

    /// The 2D face's pose in VRM terms. The smile, brows and mouth set the five emotions and the
    /// mouth; the eyes' openness the blinks (left in the drawing is the character's right);
    /// special eyes use the model's own shapes when it has them (`model` nil: presets only).
    nonisolated static func expressions(_ p: Pose, mood: String, model: VRMModel?) -> VRMPose {
        func clamp(_ x: Double) -> Float { Float(max(0, min(1, x))) }
        let s = p.v[P.smile], b = p.v[P.brow], o = p.v[P.open]
        var e: [String: Float] = [:], morph: [String: Float] = [:]
        func use(_ names: [String], _ v: Float) {   // the first shape the model has
            guard v > 0, let model else { return }
            if let n = names.first(where: model.hasMorph) { morph[n] = max(morph[n] ?? 0, v) }
        }
        let happy = p.eyes == Eye.happy ? 1 : clamp((s - 20) / 8) * 0.6
        e["happy"] = happy
        e["relaxed"] = p.eyes == Eye.calm ? 0.9 : clamp((s - 8) / 10) * 0.35 * (1 - happy)
        let frown = clamp(-s / 22)   // a frown is anger under lowered brows, sorrow otherwise
        e["angry"] = min(1, clamp(-b / 9) * 0.6 + (b < 0 ? frown * 0.5 : 0))
        e["sad"] = min(1, clamp(b / 9) * 0.6 + (b < 0 ? 0 : frown * 0.7))
        e["surprised"] = max(VRMFace.surprise[mood] ?? 0, clamp((o - 10) / 16) * (s < 8 ? 0.6 : 0.2))
        e[mood == "singing" ? "oh" : "aa"] = clamp(o / 24) * 0.9

        var right = 1 - clamp(p.v[P.left] / 100), left = 1 - clamp(p.v[P.right] / 100)
        switch p.eyes {
        case Eye.happy, Eye.calm: right = 0; left = 0   // the emotion shapes the eyes
        case Eye.cross, Eye.squeeze: right = 1; left = 1
            use(["eye_close"], 0.3)
        case Eye.star: use(["eye_star"], 1)
        case Eye.dot: use(["eye_black_small", "Fcl_EYE_Spread"], 0.7); use(["eye_no_hilight", "Fcl_EYE_HighlightHide"], 1)
        case Eye.spiral: use(["eye_no_hilight", "Fcl_EYE_HighlightHide"], 1); use(["eye_black_small", "Fcl_EYE_Spread"], 0.4)
        case Eye.big: use(["eye_open", "Fcl_EYE_Surprised"], 0.6)
        case Eye.heart: use(["eye_black_big", "Fcl_EYE_Spread"], 0.3)
        default: break
        }
        if min(left, right) > 0.02 { e["blink"] = min(left, right) }
        if right - left > 0.02 { e["blinkRight"] = right - left }
        if left - right > 0.02 { e["blinkLeft"] = left - right }
        if p.fx & FX_BLUSH != 0 && p.eyes != Eye.calm { use(["cheek"], 1) }   // calm eyes may swap the cheeks' texture too
        use(["eye_brow_up", "Fcl_BRW_Surprised"], clamp(p.v[P.lift] / 10) * 0.8)

        // Gaze: the drawing moves the eyes by up to ~10 px; + x is the viewer's right (the
        // character's left), + y down.
        var out = VRMPose(expr: e.filter { $0.value > 0 }, morph: morph)
        out.gazeYaw = Float(p.v[P.x]) * 2.4
        out.gazePitch = -Float(p.v[P.y]) * 2.4
        return out
    }
}
