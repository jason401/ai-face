import Cocoa

let args = CommandLine.arguments
let list = try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:args[1]))) as! [[String:Any]]
let moods = Dictionary(uniqueKeysWithValues:list.map { ($0["id"] as! String,framesOf($0)) })
let art = YoungilArt(folder:URL(fileURLWithPath:args[2]))!
let rig = YoungilRender(art:art)
let blue = NSColor(srgbRed:0.13,green:0.41,blue:1,alpha:1)
let demo = YoungilMotion()
// The optional LCD probe requests the newest sample only after the last ACK.
if args.contains("--pipe") {
    let encoder = StreamEncoder()
    var cadence = YoungilCadence()
    encoder.reset(jpegAllowed:true,jpegOnly:true)
    while let line = readLine(), let t = Double(line) {
        autoreleasepool {
            let schedule = [(0.0,"calm"),(2.0,"listening"),(3.4,"thinking"),(4.8,"processing"),
                            (7.3,"happy"),(7.93,"worried"),(9.3,"calm")]
            let id = schedule.last(where:{ $0.0 <= t })!.1
            let p = demo.step(id,frames:moods[id]!,now:t)
            let rate = String(30 / demo.renderInterval) + " "
            guard cadence.due(interval: demo.renderInterval) else {
                FileHandle.standardOutput.write(Data((rate + "\n").utf8))
                return
            }
            let cap: NSColor = t > 4.8 && t < 6.1 ? .systemCyan : blue
            let image = rig.frame(p,cap:cap,now:t)!
            let payload = try! encoder.nextImage(image)
            precondition(payload == nil || payload?.contentType == "image/jpeg")
            let output = rate + (payload?.body.base64EncodedString() ?? "") + "\n"
            FileHandle.standardOutput.write(Data(output.utf8))
        }
    }
    exit(0)
}
try checkMenuIcon(moods, output: args.count > 3 ? URL(fileURLWithPath: args[3]) : nil)

// A slow sender/preview can retain a snapshot beyond several canvas rotations.
let held = rig.frame(YoungilPose(), cap: blue, now: 0)!
let before = StreamEncoder.rgb565(held)!
for i in 1...9 {
    _ = rig.frame(YoungilPose(), cap: .red, now: Double(i), closeUp: true)!
}
precondition(StreamEncoder.rgb565(held) == before)
precondition(StreamEncoder.rgb565(rig.frame(YoungilPose(), cap: blue, now: 0)!) == before)

// Fixed virtual time, no USB or sleeps. Time the whole motion -> JPEG path, including
// skipped ticks. CPU time is diagnostic only, never a pass/fail criterion.
for scenario in ["calm", "sleeping", "thinking", "processing", "autonomous"] {
    let life = scenario == "autonomous" ? YoungilLife(seed: 7) : nil
    let id = life == nil ? scenario : "calm"
    let motion = YoungilMotion(seed: 7)
    let encoder = StreamEncoder()
    encoder.reset(jpegAllowed: true, jpegOnly: true)
    let frames = moods[id]!
    var cadence = YoungilCadence()
    var rendered = 0, sent = 0
    let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    for tick in 0..<900 {
        autoreleasepool {
            let now = Double(tick)/30
            let pose = motion.step(id, frames: frames, now: now, life: life)
            let due = cadence.due(interval: motion.renderInterval)
            if motion.fast { precondition(due) }
            guard due else { return }
            let image = rig.frame(pose, cap: blue, now: now)!
            rendered += 1
            if let payload = try! encoder.nextImage(image) {
                precondition(payload.contentType == "image/jpeg")
                encoder.taken(lost: false)
                sent += 1
            }
        }
    }
    let ms = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1e6
    precondition(sent > 0 && (id == "processing" ? rendered == 900 : rendered < 800))
    print("Youngil 30s", scenario, "renders", rendered, "JPEGs", sent, "CPU ms", Int(ms))
}

var samples = 0
let sequence = ["calm","listening","thinking","processing","happy","worried","calm"]
var elapsed = 0.0
for id in sequence {
    let count = id == "happy" ? 19 : id == "processing" ? 75 : 42
    for tick in 0..<count {
        try autoreleasepool {
            let p = demo.step(id,frames:moods[id]!,now:elapsed)
            let cap: NSColor = id == "processing" && tick < 40 ? .systemCyan : blue
            let image = rig.frame(p,cap:cap,now:elapsed)!
            let closeUpImage = rig.frame(p,cap:cap,now:elapsed,closeUp:true)!
            if id == "happy" && tick == count-1 { precondition(p.jump > 12) }
            if id == "worried" && tick == 0 { precondition(p.jump > 12 && p.fx == FX_SWEAT) }
            if id == "worried" && tick == 25 { precondition(p.jump == 0 && p.keyboard < 0.01) }
            if id == "processing" && tick == 50 { precondition(p.keyboard > 0.99 && p.gazeY > 3) }
            if args.count > 3 {
                let out = URL(fileURLWithPath:args[3])
                try StreamEncoder.jpeg(image,quality:0.8)!.write(to:out.appendingPathComponent("\(samples).jpg"))
                if tick == min(18,count-1) || (id == "processing" && tick == 50) {
                    let suffix = (id == "processing" && tick == 50) ? "-typing" : ""
                    try NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(id+suffix+".png"))
                    try NSBitmapImageRep(cgImage:closeUpImage).representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(id+suffix+"-closeup.png"))
                }
            }
            samples += 1
            elapsed += 1.0/30
        }
    }
}
print("Youngil core OK",samples)

let hard = YoungilMotion()
for (i,id) in ["sleeping","listening","waking","processing","on_it","facepalm","reading","talking"].enumerated() {
    var p = YoungilPose()
    for n in 0...30 {
        p = hard.step(id,frames:moods[id]!,now:Double(i)+Double(n)/30)
        precondition(p.ry.isFinite && p.ly.isFinite)
    }
    switch id {
    case "on_it": precondition(abs(p.rx-164) < 2 && abs(p.ry-61) < 2 && p.keyboard < 0.01)
    case "sleeping": precondition(p.left < 0.05 && p.y > 15)
    case "listening": precondition(p.y < 3 && abs(p.lx-58) < 2)
    case "facepalm": precondition(abs(p.ry-86) < 2)
    case "waking": precondition(p.ry < 110)
    case "reading": precondition(p.gazeY > 3)
    default: break
    }
}
print("Youngil 12 OK")

// Exercise upgrades in an isolated preferences domain.
let suite = "local.aiface.test."+UUID().uuidString
let defaults = UserDefaults(suiteName:suite)!
defer { defaults.removePersistentDomain(forName:suite) }
func resolve() -> String { YoungilPreference.resolve(defaults) }
for old in [nil, "classic", "youngil"] as [String?] {
    for threeD in [false, true] {
        defaults.removePersistentDomain(forName:suite)
        defaults.set(old, forKey:YoungilPreference.key)
        defaults.set(threeD, forKey:"face3dOn")
        let expected = threeD ? (old ?? "classic") : "youngil"
        precondition(resolve() == expected && defaults.bool(forKey:"face3dOn") == threeD)
        defaults.set(false, forKey:"face3dOn")
        precondition(resolve() == expected)
        for pick in ["classic","youngil"] {
            defaults.set(pick, forKey:YoungilPreference.key)
            precondition(resolve() == pick)
        }
    }
}
precondition(!YoungilPreference.resolveCloseUp(defaults))
defaults.set(true, forKey: YoungilPreference.closeUpKey)
precondition(YoungilPreference.resolveCloseUp(defaults))
print("Youngil migration OK")

// At a retarget instant no joint can teleport, even on a second interruption.
func checkJoints(_ a: YoungilPose, _ b: YoungilPose, instant: Bool) {
    for (_,keys) in YoungilPose.channels {
        for k in keys {
            let d = abs(a[keyPath:k]-b[keyPath:k])
            precondition(d.isFinite && d < (instant ? 0.00001 : 42))
        }
    }
    precondition((0...14.001).contains(b.jump))
    precondition(abs(b.jump-a.jump) < (instant ? 0.00001 : 5))
}
var pairs = 0
let ids = moods.keys.sorted()
precondition(ids.count == 78)
for a in ids {
    for b in ids {
        let m = YoungilMotion()
        _ = m.step(a,frames:moods[a]!,now:0)
        var before = m.step(a,frames:moods[a]!,now:0.44)
        let changed = m.step(b,frames:moods[b]!,now:0.44)
        checkJoints(before,changed,instant:true)
        for i in 1...20 {
            let time = 0.44+Double(i)/30
            let current = m.step(b,frames:moods[b]!,now:time)
            checkJoints(before,current,instant:false)
            if i == 5 && a == "happy" { precondition(current.jump > 0) }
            before = current
        }
        if a == b {
            if b == "happy" { precondition(before.jump == 0) }
        } else { pairs += 1 }
        let interrupted = m.step("calm",frames:moods["calm"]!,now:0.44+20.0/30)
        checkJoints(before,interrupted,instant:true)
    }
}
precondition(pairs == 6006)
print("Youngil pairs", pairs, "repeated", ids.count)

func inspect(_ image: CGImage, _ id: String) {
    precondition(image.width == 240 && image.height == 240)
    let bytes = image.dataProvider!.data!
    let data = CFDataGetBytePtr(bytes)!
    var lit = 0, outside = 0
    for y in 0..<240 {
        for x in 0..<240 {
            let i = y*image.bytesPerRow+x*4
            if max(data[i],data[i+1],data[i+2]) < 56 { continue }
            lit += 1
            if (x-120)*(x-120)+(y-120)*(y-120) >= 120*120 { outside += 1 }
        }
    }
    precondition(lit > 9000 && outside == 0,"\(id) lit=\(lit) outside=\(outside)")
}
// Compare picker stills with an independent 30 Hz playback, including delayed eye changes.
let beats = ["happy": 13, "waking": 36, "processing": 20, "love": 20, "dazed": 48, "triumph": 20]
for id in ids {
    autoreleasepool {
        let frames = moods[id]!
        let still = rig.pickerFrame(id, frames: frames, cap: blue, closeUp: false)!
        let closeStill = rig.pickerFrame(id, frames: frames, cap: blue, closeUp: true)!
        inspect(still, id)
        inspect(closeStill, id + " closeUp")
        if let tick = beats[id] {
            let playback = YoungilMotion()
            for n in 0...tick { _ = playback.step(id, frames: frames, now: Double(n)/30) }
            let reference = rig.frame(playback.pose, cap: blue, now: Double(tick)/30, closeUp: false)!
            let closeRef = rig.frame(playback.pose, cap: blue, now: Double(tick)/30, closeUp: true)!
            precondition(StreamEncoder.rgb565(still) == StreamEncoder.rgb565(reference), id)
            precondition(StreamEncoder.rgb565(closeStill) == StreamEncoder.rgb565(closeRef), id + " closeUp")
            if args.count > 3 {
                let out = URL(fileURLWithPath: args[3])
                try? NSBitmapImageRep(cgImage: closeStill).representation(using: .png, properties: [:])?
                    .write(to: out.appendingPathComponent("beat-\(id)-closeup.png"))
            }
        }
        checkPortrait(still, side: 56)
        checkPortrait(closeStill, side: 40)
        checkPortrait(closeStill, side: 56)
    }
}
// Changing the owner's color must recolor the cap, never the 117–119 px LCD rim.
// Compare both renders so the close-up can still touch the rim at the bottom.
var capAreas = [Int]()
for closeUp in [false, true] {
    let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    let a = rig.frame(YoungilPose(), cap: blue, now: 0, closeUp: closeUp)!
    let b = rig.frame(YoungilPose(), cap: red, now: 0, closeUp: closeUp)!
    let first = Array(a.dataProvider!.data! as Data)
    let second = Array(b.dataProvider!.data! as Data)
    var changed = 0
    for y in 0..<240 {
        for x in 0..<240 {
            let i = y * a.bytesPerRow + x * 4
            if first[i] == second[i] && first[i+2] == second[i+2] { continue }
            precondition(y < 100 && (x-120)*(x-120)+(y-120)*(y-120) < 117*117,
                         "owner color outside cap at \(x),\(y), closeUp=\(closeUp)")
            changed += 1
        }
    }
    capAreas.append(changed)
}
precondition(capAreas[0] > 500 && capAreas[1] > capAreas[0] * 3 / 2, "cap must enlarge in close-up")
print("Youngil 78 picker stills, full/close-up framing and ring-free LCD OK")
let live = YoungilMotion()
var clock = 0.0
for id in ids {
    for n in 0..<92 {
        let action = n < 72 ? id : "calm"
        let p = live.step(action,frames:moods[action]!,now:clock)
        if [4,13,31,66,76,91].contains(n) {
            autoreleasepool {
                inspect(rig.frame(p,cap:blue,now:clock)!,id)
                inspect(rig.frame(p,cap:blue,now:clock,closeUp:true)!,id + " closeUp")
            }
        }
        clock += 1.0/30
    }
}
for i in 0..<108000 {
    let id = ids[(i/39*17)%ids.count]
    let p = live.step(id,frames:moods[id]!,now:clock)
    precondition(p.x.isFinite && p.y.isFinite && abs(p.x) < 12 && abs(p.y) < 25)
    clock += 1.0/30
}
print("Youngil 468 poses in both framings + 1 virtual hour OK")

// Three minutes of one mood: it keeps moving. Fidgets vary and never repeat back to back,
// blinks come at random gaps with the odd double blink, and every pose stays on screen.
for id in ["calm","processing","sad","sleeping"] {
    let idle = YoungilMotion(seed:7)
    var still = 0.0, previous = YoungilPose()
    for n in 0..<(30*180) {
        let t = Double(n)/30
        let p = idle.step(id,frames:moods[id]!,now:t)
        if id == "processing", let move = idle.playing { precondition(move.light,"\(move) over typing") }
        if id == "sleeping", let move = idle.playing { precondition([.ear,.wag].contains(move)) }
        let body = abs(p.ly-previous.ly) + abs(p.ry-previous.ry) + abs(p.y-previous.y) + abs(p.nod-previous.nod)
        let moved = body + abs(p.gazeX-previous.gazeX) + abs(p.tail-previous.tail)*40 + abs(p.left-previous.left)*10
        still = moved < 0.02 ? still+1.0/30 : 0
        if id != "sleeping" { precondition(still < 6,"\(id) frozen at \(t)") }
        previous = p
        if n % 37 == 0 { autoreleasepool { inspect(rig.frame(p,cap:blue,now:t)!,id) } }
    }
    let played = idle.history
    precondition(played.count >= 6 && Set(played).count >= (id == "sleeping" ? 2 : 3),"\(id) \(played)")
    precondition(zip(played,played.dropFirst()).allSatisfy { $0 != $1 },"\(id) \(played)")
    if id == "calm" { precondition(idle.blinks > 30 && idle.doubles > 2,"blinks \(idle.blinks) \(idle.doubles)") }
    print("Youngil", id, played.count, "moves", Set(played).count, "kinds", idle.blinks, "blinks", idle.doubles, "double")
}

// Real scheduler and rig, virtual poll clock. Exercise the no-tick interval
// when sleep turns the display off, and cancellation even by a manual calm.
do {
    let life = YoungilLife(seed: 42)
    let rig = YoungilMotion(seed: 42)
    func observe(_ time: Double, _ idle: Double, locked: Bool = false, available: Bool = true) {
        life.observe(YoungilActivity(idle: idle, locked: locked), available: available, now: time, hour: 10)
    }
    func tick(_ t: Double) {
        _ = rig.step("calm", frames: moods["calm"]!, now: t, life: life)
    }
    observe(0, 0)
    tick(0)
    observe(180, 180)
    tick(180)
    precondition(life.mood == .curious)
    observe(300, 300)
    tick(300)
    precondition(life.mood == .bored)
    observe(1200, 1200, available: false)
    observe(1500, 0)
    for n in 0...150 {
        // First frame after a failed stream retry and USB handshake.
        if n % 30 == 0 { observe(1517 + Double(n)/30, 0) }
        tick(1517 + Double(n)/30)
    }
    precondition(rig.history == [.stretch, .wave])
    observe(1523, 0, locked: true, available: false)
    observe(1524, 0)
    tick(1524)
    precondition(rig.playing == .stretch)
    life.cancel()
    _ = rig.step("calm", frames: moods["calm"]!, now: 1524.1)
    precondition(rig.playing == nil)
    observe(1525, 0)
    tick(1525)
    tick(1526)
    _ = rig.step("processing", frames: moods["processing"]!, now: 1526.1)
    precondition(rig.playing == nil && rig.mood == "processing")
    precondition(rig.history.filter { $0 == .wave }.count == 1)
    print("Youngil absence, return, unlock, manual calm and AI preemption OK")
}

do {
    let life = YoungilLife(seed: 7)
    let motion = YoungilMotion(seed: 7)
    var seen = Set<YoungilLife.Mood>()
    var cadence = YoungilCadence()
    var draws = 0
    let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    for n in 0..<108000 {
        let now = Double(n)/30
        if n % 30 == 0 {
            // Periodic short breaks avoid the sustained-focus suppression.
            let idle = Double((n / 30) % 75)
            life.observe(YoungilActivity(idle: idle, locked: false), available: true, now: now, hour: 18)
        }
        let p = motion.step("calm", frames: moods["calm"]!, now: now, life: life)
        precondition(p.x.isFinite && p.y.isFinite && abs(p.x) < 12 && abs(p.y) < 25)
        seen.insert(life.mood)
        if cadence.due(interval: motion.renderInterval) { draws += 1 }
        else { precondition(!motion.fast) }
    }
    let ms = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1e6
    precondition(seen.count == 6 && (20...95).contains(life.sequences))
    precondition((1...20).contains(life.bigMoves) && (1...4).contains(life.rareMoves))
    precondition(draws < 81000)
    print("Youngil 1h autonomous", seen.count, "moods", life.sequences, "sequences",
          life.bigMoves, "big", life.rareMoves, "rare", draws, "draws, motion CPU ms", Int(ms))
    for hour in [2, 10] {
        let focused = YoungilLife(seed: 1)
        for n in 0...3600 {
            let now = Double(n)
            focused.observe(YoungilActivity(idle: 0, locked: false), available: true, now: now, hour: hour)
            let count = focused.bigMoves + focused.rareMoves
            _ = focused.next(now: now, busy: false, last: nil)
            if hour == 2 || n >= 1200 { precondition(count == focused.bigMoves + focused.rareMoves) }
        }
    }
}
