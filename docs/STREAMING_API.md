# Streaming API (for other apps)

Other apps on this Mac can show their own pictures on the AI Face board: an animation from
a menu bar app, a status card from an AI app, a video. The app draws 240×240 pictures and
sends them to AI Face, which forwards only the changed parts over USB, or sends JPEG
pictures, which go to the board as they are. One app streams at a time. A working client: [`tools/stream_example.py`](../tools/stream_example.py).

API version 2 (`"api": 2` in `/stream/info`). Needs a board with the streaming firmware
(Settings → Board → Details → update the firmware once). Version 2 adds JPEG pictures
(see [JPEG pictures](#jpeg-pictures)); everything from version 1 works as before.

## Connecting

AI Face listens on `127.0.0.1` only, on a port that changes each time it starts. Read the
port and the token from

```
~/Library/Application Support/AI Face/controller.json   →  {"port": 53348, "token": "…", "pid": 123}
```

- Send requests to `http://127.0.0.1:<port>`. The `Host` header must be exactly
  `127.0.0.1:<port>`; `localhost` is refused (403).
- Every POST needs the header `X-ESP-Token: <token>`.
- Port and token are new after AI Face restarts: on 403 or a refused connection, read the
  file again.
- Sandboxed apps (Mac App Store) cannot read this file; this version is for apps without
  the sandbox.

## The flow

1. **Check**: `GET /stream/info` (no token). Is a board connected (`board`), does its
   firmware stream (`supported`: `true`, `false` or `null` = not asked yet), is someone else
   streaming (`busy_by`)?
2. **Start**: `POST /stream/start` with `{"app": "Cats in Menubar", "lease": 5}`. You get a
   `session`. If another app is streaming you get 409 with `busy_by`; try again later.
3. **Send pictures**: `POST /stream/frame` with the picture as the body and
   `X-Stream-Session: <session>`: raw pixels, or a JPEG with `Content-Type: image/jpeg`.
   Send the next one only after the reply (raw: the reply comes when the board has drawn
   it; JPEG: when the board has received it). Send your newest picture, not a queue of old
   ones.
4. **Stay alive**: every request of yours renews your lease. With nothing new to show, call
   `POST /stream/keepalive` (or send nothing and let the lease run out).
5. **Stop**: `POST /stream/stop`. The board returns to the screen it showed before, and a
   face an AI chose meanwhile appears.

The stream also ends without you: a swipe on the board, another screen chosen in AI Face,
the board unplugged, or your lease running out. Then replies say `"streaming": false`;
start again if you want the board back.

## Endpoints

| Request | Body | Reply |
|---|---|---|
| `GET /stream/info` | – | `{api: 2, board, supported, streaming, busy_by, lease_left, size: 240, format: "rgb565le", formats, jpeg_max_bytes: 32768, shape: "circle", frame_bytes: 115200}` |
| `POST /stream/start` | JSON `{"app": name, "lease": seconds}` | `{…info, session, app, lease, message}` |
| `POST /stream/frame` | 115200 bytes (any other `Content-Type`) | `{streaming, bytes, pieces, lost?, message}` |
| `POST /stream/frame` | `Content-Type: image/jpeg`, 1 to 32768 bytes | `{streaming, bytes, format: "jpeg", lost?, message}` |
| `POST /stream/keepalive` | empty | `{streaming, message}` |
| `POST /stream/stats` (diagnostics) | empty | `{frames, dropped, rx_us, dec_us, lcd_us}` for the active owner. JPEG counters since `STREAM:ON` and board timings averaged over the last 32 drawn JPEGs. Unsupported firmware returns 400. |
| `POST /stream/stop` | empty | `{streaming: false, message}` |

- `app`: 1 to 60 characters, shown to the user. `lease`: 1 to 600 seconds (default 5): how
  long the stream lives after your last request. Use a short lease for live content and a
  longer one to leave a single picture up (e.g. send one frame with `"lease": 30`).
- `bytes` / `pieces`: what went over USB for this picture (0 when nothing changed).
  `lost: true`: bytes were lost on the USB line; the next picture is sent whole (a lost JPEG
  is simply gone: send the next one).
- `formats`: the kinds of picture the connected board takes, `["rgb565le"]` or
  `["rgb565le", "jpeg"]`. `format` stays `"rgb565le"` for version 1 clients. Whether the
  board takes JPEG is known once a stream has started: check `formats` in the reply to
  `/stream/start`.
- `lcd_us` on DMA firmware measures LCD transfer submission and waits, including the
  last strip's completion. SPI time that overlaps JPEG decode is included in `dec_us`.
  Earlier firmware reports the time spent in blocking LCD writes as `lcd_us`.

Status codes: 200 OK; 400 bad request (wrong picture size, bad JSON, no board, old firmware,
a JPEG the board cannot draw or a board without JPEG;
a running stream is left alone, and `streaming` says whether it is still yours; for a JPEG
picture `reason` says what to do next, see below); 403 wrong
token or host; 409 another app streams (`busy_by`); 503 AI Face is installing an update.

## Pictures

- 240 × 240 pixels, rows top to bottom, each pixel RGB565 **little-endian** (2 bytes:
  `v = (r >> 3) << 11 | (g >> 2) << 5 | b >> 3`, low byte first). Exactly 115200 bytes.
- The screen is round (240 across): the corners are not shown, and the 16×16 tiles wholly
  outside the circle are never sent.
- Speed: only the changed 16×16 tiles go over USB, as raw pixels or color runs, whichever
  is smaller. Small changes (a moving sprite, a counter, text) run at the rate you send;
  pictures that change everywhere (video) are limited by USB and the board to a few frames
  per second. The Streaming test window (Settings → Board → Details) shows the real rate.
- ffmpeg writes this format directly:
  `ffmpeg -re -i in.mp4 -vf "scale=240:240:force_original_aspect_ratio=increase,crop=240:240" -pix_fmt rgb565le -f rawvideo - | python3 tools/stream_example.py --raw`

## JPEG pictures

Raw pictures are lossless and cheap when little changes; video, which changes everywhere,
goes much faster as JPEG (a 240×240 frame is usually 6 to 15 KB instead of 115200 bytes).
You may mix both in one stream, picture by picture.

- `POST /stream/frame` with `Content-Type: image/jpeg` and one whole JPEG file as the body.
  Only when `formats` contains `"jpeg"`; otherwise 400 with `"reason": "jpeg_off"` (older
  board firmware, or a board without memory for JPEG this stream: send raw pictures, the
  stream goes on).
- The JPEG must be **baseline** (not progressive), exactly **240 × 240**, at most
  **32768 bytes**, and color sampled **4:2:0** (recommended in every encoder, and the only
  layout the board draws: 4:4:4, 4:2:2 and grayscale are refused with 400). Restart markers
  are fine. AI Face checks the headers and that the body is one picture ending in its EOI
  (not two pictures in one request); a JPEG that fails these gets 400 with
  `"reason": "bad_jpeg"`. Only that picture is refused: the board keeps the picture before
  it, the stream goes on, and your next JPEG goes as usual. Do not end the stream or stop
  sending JPEG for one `bad_jpeg` (in a long video, skip the picture and go on).
- The reply comes as soon as the board has **received** the picture, before it decodes and
  draws it; the board draws it while your next picture is on its way. So send the next one
  right after the reply, and always your **newest** picture: drop the ones that came in
  meanwhile instead of queueing them (latest wins).
- After a JPEG the next raw picture is sent whole, so no JPEG traces stay on still parts of
  the screen.
- A broken picture (one that passes the header check but cannot be decoded) is not drawn,
  or only its top part, and the stream goes on.
- ffmpeg writes such JPEGs one after another to a pipe, and `tools/stream_example.py --mjpeg`
  cuts them apart (each picture starts with `FF D8` and ends with `FF D9`) and sends the
  newest one each time the board has taken the last:
  ```
  ffmpeg -re -i in.mp4 -vf "fps=30,scale=240:240:force_original_aspect_ratio=increase,crop=240:240" \
         -pix_fmt yuvj420p -c:v mjpeg -q:v 5 -f image2pipe - | python3 tools/stream_example.py --mjpeg
  ```
  `-pix_fmt yuvj420p` matters: for RGB input (pictures, screen captures) ffmpeg otherwise
  writes 4:4:4. Raise `-q:v` (lower quality) when pictures come out larger than 32768 bytes
  (the example skips those and says so once).
- A YouTube video, with [yt-dlp](https://github.com/yt-dlp/yt-dlp) giving ffmpeg the video's
  address (`-f 'best[height<=480]'`: one file with picture and sound, so `-g` prints one
  address). Downloading this way is a gray area under YouTube's terms of service: use it only
  for videos you may watch like this.
  ```
  ffmpeg -re -i "$(yt-dlp -g -f 'best[height<=480]' 'https://www.youtube.com/watch?v=…')" \
         -vf "fps=30,scale=240:240:force_original_aspect_ratio=increase,crop=240:240" \
         -pix_fmt yuvj420p -c:v mjpeg -q:v 5 -f image2pipe - | python3 tools/stream_example.py --mjpeg
  ```

### YouTube from the menu bar

Install the playback tools with `brew install yt-dlp ffmpeg deno`, then click the Video
button and paste a link to one recorded video. Choose **Local File…** in the same dialog to
play an MP4 or MOV file. AI Face looks for the tools in the standard
Homebrew locations, in `~/.local/bin`, or on its PATH. A supported Node runtime can be used
in place of Deno.

The Mac resolves the link with yt-dlp, decodes the picture with FFmpeg, and sends it through
the same board session as local video. Playback starts as the frames arrive. The video preview,
Pause/Resume, Stop, and Fit/Fill work from the menu bar. This source plays without sound.
It relays the media frames as received. Sponsorships recorded into the video remain in the picture.

## Who gets the board

- One app at a time. A second app gets 409 until the first stops or its lease runs out (a
  crashed app loses the board after its lease).
- The same app name starting again takes over its own stream (e.g. after it restarted).
- AI Face's own Streaming test window is the user's and always takes over. Nobody takes the
  board from it.
- AI Face's own video player streams like any other app, as `"AI Face Video"` with a session
  (`app/macos/VideoStream.swift`): a paused video keeps its last frame on the board with
  `/stream/keepalive`, Stop gives the board back, and the Streaming test window takes over
  from it like from any app (the video then ends; Play starts a new session).
- Faces an AI sets while an app streams show in the menu bar at once and on the board when
  it is back on the face screen.
- AI Face does not install an update while an app streams.

## Planned

- A token per app that only allows streaming, given after the user approves the app in AI
  Face (today the token in `controller.json` allows everything).
- Touch positions from the board, for apps that react to taps.
