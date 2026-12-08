// Mirroring: the KakaoTalk windows of the sharing Mac (the Mac mini) shown on the viewing Mac (the
// MacBook) over Tailscale. This file is the contract both sides and core/aiface/mirror_access.py
// share: the wire format, the message kinds, the limits, this Mac's settings and the state file
// the Python server reads. See docs/MIRRORING.md.
//
// Wire: one TCP connection (Network.framework) to MirrorWire.port on the sharing Mac's Tailscale
// address. Every message is a frame: 4-byte big-endian length of what follows, 1-byte kind, then
// the payload (UTF-8 JSON, except video). An unknown kind or a frame over the limit ends the
// connection. The sharing Mac accepts only Tailscale peers whose `tailscale whois` names the same
// login as its own.
import Foundation

enum MirrorKind: UInt8, CaseIterable {
    case hello = 1          // JSON {v, role: share|view|ai, device, apps, allowed_ais, state}
    case windows = 2        // JSON {windows: [{id, title, kind: main|chat|menu, x, y, w, h, z, focused}]}
    case video = 3          // binary: 4-byte window id, 1-byte flags (1 keyframe, 2 parameter sets), H.264 (AVCC)
    case keyframeRequest = 4 // JSON {id}
    case input = 5          // JSON {id, type: click|scroll|key|text|close|resize, ...}
    case unread = 6         // JSON {total, rooms: [{name, unread, preview?}]}
    case state = 7          // JSON {state: KakaoState.Value.code, version}
    case aiCall = 8         // JSON {id, agent, tool: status|chats|read|search, args}
    case aiResult = 9       // JSON {id, status: 200|400|403, text?, json?, message?}
    case ping = 10          // JSON {t}
    case bye = 11           // JSON {reason}
}

enum MirrorWire {
    static let port: UInt16 = 47_823
    static let version = 1
    static let maxFrame = 8 << 20       // a keyframe of a large window fits
    static let maxJSON = 256 << 10
    static let maxWindows = 24
    static let maxInputsPerSecond = 240

    static func frame(_ kind: MirrorKind, _ payload: Data) -> Data {
        var length = UInt32(payload.count + 1).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(kind.rawValue)
        out.append(payload)
        return out
    }

    static func frame(_ kind: MirrorKind, json: [String: Any]) -> Data {
        frame(kind, (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8))
    }

    static func object(_ payload: Data) throws -> [String: Any] {
        guard payload.count <= maxJSON, let o = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw MirrorWireError.badPayload
        }
        return o
    }

    /// Splits a byte stream into frames; throws on a frame over the limit or an unknown kind
    /// (the connection is then closed).
    struct Parser {
        private var buffer = Data()

        mutating func feed(_ data: Data) throws -> [(MirrorKind, Data)] {
            buffer.append(data)
            var out: [(MirrorKind, Data)] = []
            while buffer.count >= 5 {
                let b = [UInt8](buffer.prefix(4))
                let length = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
                guard length >= 1, length <= maxFrame + 1 else { throw MirrorWireError.tooLarge }
                guard buffer.count >= 4 + length else { break }
                let start = buffer.startIndex
                guard let kind = MirrorKind(rawValue: buffer[start + 4]) else { throw MirrorWireError.unknownKind }
                if kind != .video && length - 1 > maxJSON { throw MirrorWireError.tooLarge }
                out.append((kind, Data(buffer[(start + 5)..<(start + 4 + length)])))
                buffer = Data(buffer[(start + 4 + length)...])
            }
            return out
        }
    }
}

enum MirrorWireError: Error { case tooLarge, unknownKind, badPayload }

/// This Mac's mirroring choices: settings.json "mirror", written by the server's mirror_settings
/// action and never synced to other Macs.
struct MirrorConfig: Equatable {
    enum Role: String { case off, share, view }
    var role: Role = .off
    var kakao = true            // KakaoTalk is the app to mirror (the only one so far)
    var keepDisplayOn = true    // sharing Mac: no display sleep while someone watches
    var notify = true           // viewing Mac: new message notifications
    var notifyPreview = true    // ... with the text
    var peer = ""               // viewing Mac: the sharing Mac picked when there are several

    init() {}

    init(json: [String: Any]) {
        role = Role(rawValue: json["role"] as? String ?? "off") ?? .off
        let apps = json["apps"] as? [String: Any] ?? [:]
        kakao = apps["kakao"] as? Bool ?? true
        keepDisplayOn = json["keep_display_on"] as? Bool ?? true
        notify = json["notify"] as? Bool ?? true
        notifyPreview = json["notify_preview"] as? Bool ?? true
        peer = json["peer"] as? String ?? ""
    }

    static var settingsURL: URL { Deployment.support.appendingPathComponent("settings.json") }

    static func load() -> MirrorConfig {
        guard !API.preview, let data = try? Data(contentsOf: settingsURL),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mirror = all["mirror"] as? [String: Any] else { return MirrorConfig() }
        return MirrorConfig(json: mirror)
    }

    var json: [String: Any] {
        ["role": role.rawValue, "apps": ["kakao": kakao], "keep_display_on": keepDisplayOn, "notify": notify,
         "notify_preview": notifyPreview, "peer": peer]
    }
}

/// What the Python server needs from the running mirror, written as mirror-state.json next to
/// settings.json: the viewing Mac's link (to pass the AIs' KakaoTalk calls on) and, on the
/// sharing Mac, the last time someone used the mirror (KakaoLock: no AI changes the screen then).
enum MirrorStateFile {
    static var url: URL { Deployment.support.appendingPathComponent("mirror-state.json") }

    /// fields: role, connected, peer {name, host, port}, allowed_ais, kakao_state, last_input, viewers.
    static func write(_ fields: [String: Any]) {
        var out = fields
        out["updated"] = Date().timeIntervalSince1970
        guard let data = try? JSONSerialization.data(withJSONObject: out) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func remove() { try? FileManager.default.removeItem(at: url) }
}
