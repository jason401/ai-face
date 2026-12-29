// A sheet of Youngil's move library on the calm pose, each cell replaying one move.
// Usage: moves <moods.json> <Youngil art folder> <out folder>
import Cocoa

let args = CommandLine.arguments
let list = try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:args[1]))) as! [[String:Any]]
let calm = framesOf(list.first(where:{ $0["id"] as? String == "calm" })!)
let rig = YoungilRender(art:YoungilArt(folder:URL(fileURLWithPath:args[2]))!)
let out = URL(fileURLWithPath:args[3])
let blue = NSColor(srgbRed:0.13,green:0.41,blue:1,alpha:1)
let names: [YoungilMove:String] = [.hop:"깡충",.wave:"손 흔들기",.nod:"끄덕",.shake:"도리도리",.shrug:"으쓱",
    .stretch:"기지개",.look:"두리번",.scratch:"머리 긁기",.wag:"꼬리 흔들기",.yawn:"하품",.stomp:"발 구르기",
    .clap:"박수",.cheer:"주먹 불끈",.bounce:"통통",.sigh:"한숨",.shiver:"부르르",.sway:"몸 기울이기",
    .tap:"발 까딱",.ear:"귀 쫑긋",.peek:"올려다보기"]
let moves = YoungilMove.allCases
let rigs = moves.indices.map { YoungilMotion(seed:UInt64($0+1)) }
let cell = 160.0, label = 20.0, columns = 5, period = 4.0
let width = cell*Double(columns), height = (cell+label)*Double((moves.count+columns-1)/columns)
var poses = [YoungilPose](repeating:YoungilPose(), count:moves.count)
for step in 0..<Int((1+period)*30) {
    let t = Double(step)/30
    for (i,m) in moves.enumerated() {
        let local = t-0.5  // before calm's own entry beat at 0.8 s; the sheet starts at 1 s
        if local >= 0 && local.truncatingRemainder(dividingBy:period) < 0.5/30 {
            rigs[i].play(m, side:1, now:t)
        }
        poses[i] = rigs[i].step("calm",frames:calm,now:t)
    }
    guard step >= 30 && step % 2 == 0 else { continue }
    try autoreleasepool {
        let frames = poses.map { rig.frame($0,cap:blue,now:t)! }
        let image = NSImage(size:NSSize(width:width,height:height),flipped:true) { _ in
            NSColor(white:0.1,alpha:1).setFill(); NSRect(x:0,y:0,width:width,height:height).fill()
            let c = NSGraphicsContext.current!.cgContext
            for (i,m) in moves.enumerated() {
                let x = Double(i%columns)*cell, y = Double(i/columns)*(cell+label)
                let style: [NSAttributedString.Key:Any] = [.font:NSFont.boldSystemFont(ofSize:12),.foregroundColor:NSColor.white]
                let text = "\(names[m]!)  \(m.rawValue)" as NSString
                text.draw(at:NSPoint(x:x+8,y:y+3),withAttributes:style)
                c.saveGState(); c.translateBy(x:x,y:y+label+cell); c.scaleBy(x:1,y:-1)
                c.draw(frames[i],in:CGRect(x:0,y:0,width:cell,height:cell)); c.restoreGState()
            }
            return true
        }
        let rep = NSBitmapImageRep(cgImage:image.cgImage(forProposedRect:nil,context:nil,hints:nil)!)
        try rep.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(String(format:"%05d.png",(step-30)/2)))
    }
}
