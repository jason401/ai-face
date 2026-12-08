# Mirroring (KakaoTalk on the other Mac)

The KakaoTalk windows of one Mac (the **sharing Mac**, the always-on Mac mini) are shown on another Mac
(the **viewing Mac**, the MacBook) and used from there: clicks, scrolling and typing go back. Both run the
same AI Face; each Mac picks its role in Settings → Mirroring (Off by default · Share · View). Nothing is
installed besides AI Face; the Macs reach each other over the Tailscale they already have.

## Rules that must stay true

- Role Off (the default): no mirroring code runs, no permission is asked, no port is opened.
- The role lives only in that Mac's `settings.json` (`mirror`), never synced.
- The sharing Mac listens only on its Tailscale address (100.x / fd7a:115c:a1e0::/48) and accepts a peer
  only when `tailscale whois <peer ip>` names the same login as `tailscale status --json` Self.
- Input goes into KakaoTalk only: right before every event, the frontmost app must be KakaoTalk and the
  point must be inside a KakaoTalk window; otherwise the event is dropped.
- AIs never change KakaoTalk's screen while the mirror is in use (KakaoLock): the sharing Mac writes
  `last_input` to `mirror-state.json`; within 30 s of it `kakao_access.py` does not open rooms.
- KakaoTalk problems (not installed, quit, locked, logged out, not responding, a permission prompt) are
  shown, never fixed by AI Face; the user fixes them over macOS Screen Sharing. AI Face itself never
  stops or hangs because of them: capture, encoding, the link and AX checks run off the main thread and
  each stops alone.
- No password or KakaoTalk login is ever asked for or stored.

## Wire (MirrorProtocol.swift)

One TCP connection to port 47823. Frame: 4-byte big-endian length of what follows, 1-byte kind, payload.
Payloads are UTF-8 JSON (at most 256 KB) except `video` (at most 8 MB). Unknown kind or oversize → close.

| kind | from | payload |
|---|---|---|
| 1 hello | both | `{v: 1, role: share\|view\|ai, device, apps: ["kakao"], allowed_ais: [...], state}` |
| 2 windows | share | `{windows: [{id, title, kind: main\|chat\|menu, x, y, w, h, z, focused}]}` |
| 3 video | share | 4-byte window id, 1-byte flags (1 keyframe, 2 parameter sets), H.264 AVCC |
| 4 keyframe_request | view | `{id}` |
| 5 input | view | `{id, type: click\|scroll\|key\|text\|close\|resize, ...}` |
| 6 unread | share | `{total, rooms: [{name, unread, preview?}]}` |
| 7 state | share | `{state: KakaoState code, version}` |
| 8 ai_call | view / ai | `{id, agent, tool: status\|chats\|read\|search, args}` |
| 9 ai_result | share | `{id, status: 200\|400\|403, text? , message?}` |
| 10 ping | both | `{t}` |
| 11 bye | both | `{reason}` |

`ai_call` on the sharing Mac runs through its own server with its own settings:
`status` → `GET /kakao/ai_status?agent=A`, `chats` → `/kakao/chats?agent=A&limit=&unread=1`,
`read` → `/kakao/read?agent=A&room=&limit=`, `search` → `/kakao/search?agent=A&q=&limit=` (token header
`X-ESP-Token`). HTTP 200 `{text}` becomes `{status: 200, text}`; an error `{message}` keeps its status.
`allowed_ais` in the sharing Mac's hello: `kakao.on` and the AIs switched on in its `kakao.apps`.
The viewing Mac's Python (`mirror_access.forward`) opens its own short connection with `role: ai`.

## State file (`~/Library/Application Support/AI Face/mirror-state.json`)

Written by the app (`MirrorStateFile.write`), read by the Python server; older than 120 s counts as none.
- sharing Mac: `{role: "share", viewers, last_input, updated}`
- viewing Mac: `{role: "view", connected, peer: {name, host, port}, allowed_ais, kakao_state, updated}`

## Parts

| Mac | part | does |
|---|---|---|
| both | `MirrorController` | starts the host or the viewer from the role; nothing for Off |
| both | `MirrorLink` | Network.framework server (share) / client (view), framing, ping, reconnect 1·2·5·10 s then every 10 s; `tailscale` CLI for status/whois |
| share | `KakaoState` | KakaoTalk's state from macOS notifications + an AX check off the main thread |
| share | `MirrorHost` | tracks KakaoTalk's windows (AX observer + `SCShareableContent` every second), one ScreenCaptureKit stream per window, stops while not ready |
| share | `MirrorEncoder` | VideoToolbox H.264, real time, no frame reordering, unchanged frames not sent |
| share | `MirrorInput` | CGEvents into KakaoTalk only (checked before each event), finished text with `CGEventKeyboardSetUnicodeString` |
| share | `VirtualDisplay` | KakaoTalk's windows on a display of their own ("AI Face Mirroring") when that works |
| share | `KakaoUnread` | the room list's unread counts every 3 s (never marks read), sent as `unread` |
| view | `MirrorViewer` | one window per KakaoTalk window, `AVSampleBufferDisplayLayer`, Korean input composed here (`NSTextInputClient`) |
| view | panel card | "Mac mini KakaoTalk" in the menu bar panel: link, unread badge, Open |

## What the viewing Mac shows when something is wrong

The last picture dimmed and one line: link lost (reconnecting) · the Mac is locked · KakaoTalk is not
running · logged out · a permission prompt is open · not responding. It recovers by itself.
