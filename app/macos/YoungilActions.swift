import Foundation

extension YoungilPose {
    /// The mood layer: a held pose and the mood's own entry beat over the group posture.
    /// `wave` and `quick` are drifting oscillators (about 5 and 13 rad/s), never an exact loop.
    mutating func act(_ id: String, _ t: Double, flight: Double, keyboard previous: Double,
                      wave: Double, quick: Double) {
        let bob = pulse(t,0.48)
        switch id {
        case "calm":
            smile = 17
            if t < 0.35 { left = 1; right = 1; eyes = Eye.normal }
        case "listening":
            tilt = -0.14; ear = -3; nod = 5*(pulse(t-0.16,0.38)+pulse(t-0.62,0.38))
            lx = 58; ly = 118+nod; gazeX = -3
        case "thinking":
            hands(110,141,101,162); tilt = 0.09; gazeY = -5; tail *= 0.24
        case "processing":
            keyboard = 1; nod = 4; tail *= 0.2; eyes = Eye.normal
            let cycle = t.truncatingRemainder(dividingBy:2.6)
            let typing = previous > 0.98 && cycle < 2.16
            let tap = typing ? sin(t*18) : 0
            gazeX = 2*wave; gazeY = cycle < 2.16 ? 6 : -1
            left = 0.85; right = 0.85; brow = -8; lift = 2; smile = -7
            let y = previous > 0.96 ? 168.0 : 159
            hands(94+3*wave,y+6*tap,146+2*quick,y-6*tap)
        case "happy":
            if flight > -0.13 && flight < 0.44 {
                pair(63,115); kick = 16; leftFoot = 17; tail = -0.45
                eyes = Eye.happy; open = 26; width = 96; smile = 23; fx = 257
            } else if flight >= 0.44 && flight < 0.64 { left = 0; right = 1; eyes = Eye.normal }
        case "worried":
            pair(9,159); gazeY = 5; brow = 7; lift = 6; smile = -16; open = 0
            ear = 5; eyes = Eye.normal; fx = FX_SWEAT
            if flight > 0 && flight < 0.37 { pair(56,124) }
        case "sleeping":
            y = 18+y/1.3; nod = 6; tilt = -0.13; ear += 6; tail = 0.16
            stride = 6; pair(19,196); left = 0; right = 0; eyes = Eye.normal; fx = FX_ZZZ
        case "waking":
            let stretch = pulse(t-0.15,2.0)
            pair(32+38*stretch,179-102*stretch); y = max(0,18-t*28)-4*stretch
            nod = -5*stretch; ear = 6-6*min(1,t); open = 21*stretch
            left = min(1,t*0.73); right = left; smile = 15*min(1,t/2)
        case "on_it":
            if t < 1.22 { rx = 164; ry = 61; tilt = 0.025; nod = 2*bob }
            right = 1-pulse(t-0.32,0.42); left = 1; eyes = Eye.normal
        case "facepalm":
            if t < 1.9 { rx = 127; ry = 86; nod = 6; tilt = 0.07 }
            left = t > 0.85 && t < 1.45 ? 0.61 : 0.03; right = 0; eyes = Eye.normal
            fx = FX_SWEAT
        case "talking":
            rx = 157+open*0.65; ry = 161-open*1.4; nod = 0.13*open; tilt = 0.035*wave
        case "reading":
            let line = t.truncatingRemainder(dividingBy:1.65)
            let scan = min(line/1.40,(1.65-line)/0.25)
            gazeX = 11*scan-5.5; gazeY = 4; nod = 4; tail *= 0.16
            rx = 101+scan*45; ry = 154; eyes = Eye.normal
        case "excited":
            let beat = t.truncatingRemainder(dividingBy:1.8)
            let bounce = pulse(beat,0.38)+pulse(beat-0.38,0.38)
            y -= bounce*7; tail = -0.46+0.16*quick; pair(43,154-bounce*29)
            leftFoot = 4*bounce; rightFoot = leftFoot
        case "playful":
            tilt = 0.12*wave; lx = 83; ly -= 25*bob; ry -= 25*pulse(t-0.48,0.48)
        case "laughing":
            pair(13,171); nod = 6*quick; y += 3*quick; tilt = 0.08*wave
        case "proud":
            pair(28,169); nod = -6; y -= 2; tilt = 0.04
        case "content":
            pair(11,172); y += 3*sin(t*1.8); left = 0.87; right = left
        case "triumph":
            pair(70,68); nod = -3; tail = -0.34; stride = 5
        case "singing":
            tilt = 0.14*wave; tail = -0.29*wave; rx = 145; ry = 144+6*wave
        case "greeting":
            if t < 0.88 { rx = 189+8*quick; ry = 100; nod = 5*bob }
        case "cheering":
            hands(93,139+14*wave,147,139-14*wave); y += 3*abs(wave)
        case "farewell":
            if t < 1.35 { rx = 185+13*sin(t*9.5); ry = 87; tilt = -0.08 }
        case "affectionate":
            tilt = 0.12; rx = 159; ry = 127; left = max(0,1-t); right = left
        case "shy":
            behind = 1; pair(19,168); stride = 3*wave; tilt = -0.09; gazeY = 4
        case "love":
            pair(6,157); eyes = Eye.heart; left = 1; right = 1; fx |= 17
        case "smitten":
            rx = 121; ry = 158-7*(pulse(t-0.26,0.32)+pulse(t-0.62,0.32)); gazeX = -5; tilt = 0.11
        case "grateful":
            pair(9,172); nod = 11*pulse(t,0.95)
        case "touched":
            if t < 1.6 { lx = 92+6*wave; ly = 121 }
        case "sympathy":
            nod = 3+4*sin(t*2.2); tilt = 0.09; rx = 134; ry = 157
        case "pleading":
            pair(10,150); gazeY = -5; nod = -2
        case "surprised":
            ear = -7*bob; pair(31+14*bob,179-46*bob); nod = -6*bob
        case "curious":
            tilt = 0.16*sin(t*2.5); ear = -4; turn = 4*wave
        case "awe":
            pair(57,147); gazeY = -6; nod = -4; tail = -0.23
        case "eager":
            y += 3*abs(wave); nod = 4; leftFoot = max(0,7*wave); rightFoot = max(0,-7*wave)
        case "idea":
            gazeY = -5; rx = 181; ry = t < 0.22 ? 149 : 103; tilt = -0.07
        case "realization":
            lx = 113; ly = 166; rx = 125; ry = 141+18*pulse(t-0.24,0.4)
        case "shocked":
            pair(47,141); x = -5; tilt = -0.09; nod = -6
        case "confused":
            hands(62,141+12*wave,178,141-12*wave); tilt = -0.12*wave
        case "determined":
            pair(29,166); stride = 4; turn = 3; nod = 3
        case "serious":
            pair(29,181); y = 0; gazeX = 0; tail = 0
        case "skeptical":
            hands(136,157,104,165); nod = -4; tilt = 0.1
        case "focused":
            nod = 6; pair(22,173); tail *= 0.1; gazeX = 0; gazeY = 2
        case "sleepy":
            nod = 4+5*sin(t*1.7); tilt = 0.12; ear = 5; rx = 128; ry = 133
        case "bored":
            lx = 95; ly = 139; tilt = -0.15; leftFoot = 4*abs(wave)
        case "relieved":
            ry = 154+19*min(t,1); rx = 127; y -= 5*pulse(t,1.25)
        case "goodnight":
            if t < 0.9 { rx = 183+7*quick; ry = 115 }
            else { tilt = -0.18; hands(79,134,97,141) }
        case "dazed":
            pair(35,187); gazeX = 0; tail = 0.2; turn = 2
        case "sad":
            y += 5; ear = 7; nod = 5; tail = 0.28; pair(30,185)
        case "crying":
            hands(95,129+12*wave,145,129-12*wave); y += 2*quick
        case "disappointed":
            pair(36,137+47*min(1,t)); nod = 6*min(1,t); ear = 4
        case "lonely":
            y += 17; tilt = -0.15; turn = -6; pair(14,186); stride = -3
        case "rueful":
            rx = 183; ry = 106+6*quick; tilt = 0.16
        case "apologetic":
            pair(9,177); nod = t < 1.2 ? 14 : 4; y += 4
        case "sulky":
            hands(135,165,105,157); turn = -6; tail = -0.4; tilt = -0.1
        case "exhausted":
            y += 16; nod = 10; ear = 6; pair(28,197); tail = 0.13
        case "afraid":
            x = -5; stride = 5; pair(42,132); rightFoot = 7*bob
        case "nervous":
            pair(10+3*quick,158); tail = 0.27*sin(t*18); eyes = Eye.normal
        case "flustered":
            pair(48+9*quick,127+4*wave); gazeX = 5*wave
        case "hopeful":
            pair(9,146); left = 1; right = 1; eyes = Eye.squeeze; nod = -3
        case "awkward":
            lx = 76; ly = 138; tilt = 0.1; gazeX = 5
        case "terrified":
            pair(54,84); y += 10; x = 5*sin(t*18); ear = 8
        case "cringe":
            pair(43,121); ear = 7; tilt = 0.13*quick*bob; nod = 8
        case "angry":
            pair(29,169); nod = 5; turn = 2; tail = -0.28
        case "furious":
            leftFoot = 17*pulse(t,0.46); x = 4*sin(t*17); pair(36,155); nod = 6
        case "annoyed":
            lx = 97; ly = 158; ry += 8*min(t,1); tilt = -0.06
        case "disgusted":
            rx = 184; ry = 135; turn = -6; tilt = -0.15
        case "contempt":
            x = 4; nod = -5; turn = 5; rx = 147; ry = 162
        case "jealous":
            hands(134,161,106,161); gazeX = -6; tail = 0.13+0.14*wave
        case "sick":
            pair(8,178); y += 5; nod = 8; tilt = -0.07
        case "dizzy":
            pair(54,146); x = 7*wave; tilt = 0.2*wave; eyes = Eye.spiral
        case "cold":
            hands(142,152,98,153); x = 5*quick; y += 2*quick; ear = 5
        case "hot":
            rx = 171+10*quick; ry = 128; y += 2*wave; ear = 3
        case "hungry":
            rx = 120+9*wave; ry = 174+6*cos(5*t); gazeX = 5*sin(t*2)
        case "knocked_out":
            y += 16; tilt = -0.22; pair(40,196); tail = 0.18; eyes = Eye.cross; left = 1; right = 1
        case "agree":
            nod = 9*(bob+pulse(t-0.5,0.48)); smile = 19
        case "disagree":
            turn = t < 1 ? 9*sin(4*Double.pi*t) : 0; y = 0
        case "shrug":
            let lift = pulse(t,1.2)
            pair(32+25*lift,179-50*lift); y -= 4*lift
        case "nostalgic":
            rx = 124; ry = 158; gazeX = 5; gazeY = -4; tilt = 0.1
            if t > 2.1 { eyes = Eye.calm }
        default:
            // A custom mood can also request the original hand gestures.
            if fx & FX_WAVE != 0 { rx = 186+8*wave; ry = 115 }
            if fx & FX_PRAY != 0 { pair(9,148) }
            if fx & FX_SALUTE != 0 { rx = 167; ry = 66 }
            if fx & FX_PALM != 0 { lx = 113; ly = 82 }
        }
    }
}
