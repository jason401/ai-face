// Renders VRM characters the way the 3D face frames them (VRMFace on the same stage and camera
// as Face3DRenderer) but at any size, for tools/facefit: the calibration renders that MediaPipe
// measures and the previews of a fitted character. Next to each PNG, <png>.json tells where the
// model's scene points land on it. The board's ring and effects are not drawn.
// Run: facefit_render <jobs.json>, jobs = [{"vrm": path, "out": png, "size": 512,
//                                          "expr": {"happy": 1}, "yaw": 0, "pitch": 0}]
import Cocoa
import Metal
import RealityKit

struct Job: Decodable {
    let vrm: String
    let out: String
    var size: Int?
    var expr: [String: Float]?
    var yaw: Float?
    var pitch: Float?
}

@available(macOS 15.0, *)
@MainActor
func render(_ job: Job, device: MTLDevice, ci: CIContext) throws {
    let url = URL(fileURLWithPath: job.vrm)
    setenv("AIFACE_CHARACTERS_DIR", url.deletingLastPathComponent().path, 1)
    let face = try VRMFace(VRMCharacter(file: url.lastPathComponent, source: .local, credit: ""))
    let renderer = try RealityRenderer()
    renderer.cameraSettings.colorBackground = .color(CGColor(srgbRed: 0.42, green: 0.45, blue: 0.55, alpha: 1))
    renderer.cameraSettings.isToneMappingEnabled = false
    let camera = PerspectiveCamera()
    camera.camera.fieldOfViewInDegrees = 20
    camera.position = [0, 0, 120 / tan(10 * .pi / 180)]
    renderer.entities.append(camera)
    renderer.activeCamera = camera
    let world = Entity()
    world.addChild(face.root)
    world.scale = SIMD3(repeating: Face3DLook.sol.scale)
    world.position = [0, -Face3DLook.sol.drop, 0]
    renderer.entities.append(world)
    var p = VRMPose()
    p.expr = job.expr ?? [:]
    p.yaw = job.yaw ?? 0
    p.pitch = job.pitch ?? 0
    try face.update(p)

    let n = job.size ?? 512
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: n, height: n, mipmapped: false)
    td.usage = [.renderTarget, .shaderRead]
    td.storageMode = .shared
    guard let target = device.makeTexture(descriptor: td) else { throw VRMError(what: "no texture") }
    let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: target))
    var finished = false
    try renderer.updateAndRender(deltaTime: 1.0 / 30, cameraOutput: output, onComplete: { _ in DispatchQueue.main.async { finished = true } })
    let start = CFAbsoluteTimeGetCurrent()
    while !finished && CFAbsoluteTimeGetCurrent() - start < 20 { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
    guard finished else { throw VRMError(what: "render timed out") }
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let raw = CIImage(mtlTexture: target, options: [.colorSpace: srgb])?.oriented(.downMirrored),
          let cg = ci.createCGImage(raw, from: raw.extent, format: .RGBA8, colorSpace: srgb),
          let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    else { throw VRMError(what: "no picture") }
    try png.write(to: URL(fileURLWithPath: job.out))
    // How a point of the model's scene lands on the picture (facefit projects mesh vertices).
    let frame: [String: Any] = ["rootScale": face.root.scale.x, "rootPosition": [face.root.position.x, face.root.position.y, face.root.position.z],
                                "worldScale": world.scale.x, "worldPosition": [world.position.x, world.position.y, world.position.z],
                                "cameraZ": camera.position.z, "fov": camera.camera.fieldOfViewInDegrees, "size": n]
    try JSONSerialization.data(withJSONObject: frame).write(to: URL(fileURLWithPath: job.out + ".json"))
}

guard CommandLine.arguments.count == 2, let data = FileManager.default.contents(atPath: CommandLine.arguments[1]),
      let jobs = try? JSONDecoder().decode([Job].self, from: data) else {
    print("usage: facefit_render <jobs.json>")
    exit(2)
}
guard #available(macOS 15.0, *), let device = MTLCreateSystemDefaultDevice() else { print("needs macOS 15 and a GPU"); exit(1) }
let ci = CIContext(mtlDevice: device)
var failed = 0
for job in jobs {
    do { try MainActor.assumeIsolated { try render(job, device: device, ci: ci) } }
    catch { print("FAIL \(job.out): \(error)"); failed += 1 }
}
print("rendered \(jobs.count - failed)/\(jobs.count)")
exit(failed == 0 ? 0 : 1)
