// Renders one timeline with the real 2D rig to PNG frames. Builds against any revision of the
// rig (only YoungilMotion(), step and frame are used), so run.sh can put two revisions side by side.
// Usage: compare <moods.json> <Youngil art folder> <out folder> <title> <fps>
import Cocoa

let args = CommandLine.arguments
let list = try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:args[1]))) as! [[String:Any]]
let moods = Dictionary(uniqueKeysWithValues:list.map { ($0["id"] as! String,framesOf($0)) })
let names = Dictionary(uniqueKeysWithValues:list.map { ($0["id"] as! String,$0["name_ko"] as? String ?? "") })
let rig = YoungilRender(art:YoungilArt(folder:URL(fileURLWithPath:args[2]))!)
let out = URL(fileURLWithPath:args[3]), title = args[4], fps = Double(args[5])!
let blue = NSColor(srgbRed:0.13,green:0.41,blue:1,alpha:1)
let timeline = [(0.0,"calm"),(16,"greeting"),(21,"thinking"),(27,"processing"),(32,"happy"),(37,"sad"),(46,"calm")]
let end = 54.0
let motion = YoungilMotion()
let strip = 28
// The app steps the rig at up to 30 Hz; keep that and keep every (30/fps)th frame.
let every = max(1, Int((30/fps).rounded()))
for step in 0..<Int(end*30) {
    let t = Double(step)/30
    let id = timeline.last(where:{ $0.0 <= t })!.1
    let p = motion.step(id,frames:moods[id]!,now:t)
    guard step % every == 0 else { continue }
    let n = step/every
    try autoreleasepool {
        let frame = rig.frame(p,cap:blue,now:t)!
        let image = NSImage(size:NSSize(width:240,height:240+strip),flipped:true) { _ in
            NSColor(white:0.1,alpha:1).setFill(); NSRect(x:0,y:0,width:240,height:240+strip).fill()
            let style: [NSAttributedString.Key:Any] = [.font:NSFont.boldSystemFont(ofSize:13),.foregroundColor:NSColor.white]
            (title as NSString).draw(at:NSPoint(x:8,y:6),withAttributes:style)
            let label = "\(names[id] ?? id) · \(String(format:"%04.1f",t)) s"
            let right: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:12,weight:.regular),
                                                       .foregroundColor:NSColor(white:0.75,alpha:1)]
            let size = (label as NSString).size(withAttributes:right)
            (label as NSString).draw(at:NSPoint(x:232-size.width,y:7),withAttributes:right)
            NSGraphicsContext.current!.cgContext.saveGState()
            NSGraphicsContext.current!.cgContext.translateBy(x:0,y:CGFloat(240+strip))
            NSGraphicsContext.current!.cgContext.scaleBy(x:1,y:-1)
            NSGraphicsContext.current!.cgContext.draw(frame,in:CGRect(x:0,y:0,width:240,height:240))
            NSGraphicsContext.current!.cgContext.restoreGState()
            return true
        }
        let rep = NSBitmapImageRep(cgImage:image.cgImage(forProposedRect:nil,context:nil,hints:nil)!)
        try rep.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(String(format:"%05d.png",n)))
    }
}
