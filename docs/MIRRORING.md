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

Details both sides keep:
- The sharing Mac answers a `hello` with its own; the viewing Mac then sends `keyframe_request {id: 0}`,
  which means "everything again": `state`, `windows`, `unread` and a keyframe of every window. A viewer
  that cannot decode a frame asks for that window's keyframe (`{id}`), at most once a second.
- `video`: the H.264 is AVCC with 4-byte NAL lengths. A frame with flag 2 starts with the SPS and PPS
  as NAL units of their own, so it decodes without anything sent before. Only frames whose content
  changed are captured (ScreenCaptureKit's complete frames), so a still window costs nothing.
  A viewer whose link is full skips that window's frames until a keyframe can go.
- `windows`: `x, y, w, h` in points of the sharing Mac's screen (top-left origin), `z` 0 = frontmost,
  `kind` main (KakaoTalk's main window, by its accessibility identifier), chat, or menu (a window above
  the normal level: context menus, pop-ups). Only windows of KakaoTalk's own process that are on screen
  and at least 40×20 pt; a normal-level window only when it is one of KakaoTalk's accessibility windows.
  While a window is captured, KakaoTalk opens a 66×20 pt window titled "Window" that is not one
  (macOS 27, KakaoTalk 26.10): shared, it showed as a small extra window with a tiny copy of the
  captured one. It is left out also when accessibility does not answer (title "Window", at most 100×40 pt).
- `input` (points from the window's top-left corner):
  `click {x, y, button: left|right, phase: down|drag|up|click, count}` · `scroll {x, y, dx, dy}` (pixels) ·
  `key {key: virtual key code, mods: [cmd, shift, opt, ctrl]}` · `text {text}` (finished text) ·
  `close {}` (chat windows) · `resize {w, h}`. ⌘Q/H/M/Tab/Space/\`, ⌘⌥Esc, the function keys and ⌘W on
  the main window are dropped. Keys and text go only when that window has KakaoTalk's focus (it is
  raised first); text goes into the focused field through accessibility when it takes it, otherwise as
  keyboard events with `CGEventKeyboardSetUnicodeString`.
- `ping {t}` (ms since 1970) is answered with `ping {t, echo: true}`; the echo gives the latency. 10 s
  without a byte ends a link (120 s for `role: ai`, which does not ping).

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

## Viewing Mac

The windows open from the panel card (Open) or a notification and keep their places here; menus sit
over the window they belong to. Closing a chat window closes it on the sharing Mac; closing the main
window (or ⌘W in it) only hides the mirror here. Korean is composed here (the syllable being composed
shows in a small bubble) and only finished text is sent, so the sharing Mac's input source never
matters. New messages: the unread counts rising (not while a mirror window is in front) become
notifications; macOS asks once for permission the first time there is one.

## Sharing Mac

Capture runs only while a viewing Mac is linked and KakaoTalk is ready. While someone views, KakaoTalk's
windows move to "AI Face Mirroring", a HiDPI virtual display, when macOS makes one at 2x (nothing else
covers them there, and a Mac mini without a monitor still draws them); they go back to the main display a
minute after the last viewer left (`AIFACE_MIRROR_NO_DISPLAY=1` turns this off). Keep the display on holds
a display-sleep assertion while a viewer is linked. `tailscale` runs with a 5 s limit off the main
thread; status is read again every minute (every 10 s while it fails) and the listeners follow this Mac's
Tailscale addresses.

## Tests

`tests/test_mirror.py` builds `tools/tests/mirror_check` (Tailscale parsing, the CLI's time limit, no
listener without a Tailscale address, a loopback link with hello/ping/limits, an H.264 encode→decode
round trip, the input rules) and has `mirror_access.forward` talk to the Swift link.

## What the viewing Mac shows when something is wrong

The last picture dimmed and one line: link lost (reconnecting) · the Mac is locked · KakaoTalk is not
running · logged out · a permission prompt is open · not responding. It recovers by itself.
