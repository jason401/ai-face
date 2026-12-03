# Streaming v3: video on the board (plan)

Goal: pictures that change everywhere (video, a screen region with motion) at **30 fps
steady** on today's board (XIAO ESP32-S3, GC9A01 240×240, SPI 80 MHz, USB Serial/JTAG), and
60 fps for simple scenes where the numbers allow it. No hardware change. This file is the
shared plan for the v3 TODOs; each TODO fills in its row of "Measurements" and updates
"Decisions" when it changes one.

## Why v2 is slow (measured 2026-11-29)

A picture that changes everywhere is ~100 KB of raw RGB565 (201 visible 16×16 tiles), sent
as 7 commands of ≤16 KB, each waiting for the board to read, check, unpack and draw it
before "OK STREAM". Result: **1.9 fps, ~190 KB/s** (mandelbrot and noise test videos alike).
The Mac's Python tile diff took 22 ms/frame. The streaming test window reaches ~10 fps only
because its pictures change a few tiles.

## Budget per frame (measured, stages 1–2)

| Step | 30 fps budget 33 ms | Source of the number |
|---|---|---|
| USB receive, 10 KB JPEG | ~18 ms at 563 KB/s | measured Mac→board, IDF driver (stage 1) |
| JPEG decode 240×240, 4:2:0 | 8.3–12.6 ms for 8–19 KB pictures (mandelbrot); 19–23 ms for noise (26–48 KB) | measured, esp_new_jpeg block mode (stage 2) |
| SPI write 240×240 | 15.3 ms (11.5 ms is the bare 80 MHz wire time) | measured, `writePixels` BE in 15 strips (stage 2) |

- In sequence (receive, then decode, then write), 10 KB: 18 + 9.3 + 15.3 ≈ 43 ms → ~23 fps. Not enough.
- Receive in the background (USB interrupt fills a buffer while the board decodes): a frame
  takes max(receive, decode + write). Decode + write measured as one loop (16-row strips,
  each written right after it is decoded): **23.6–27.8 ms for 8–19 KB mandelbrot frames
  (36–42 fps)**, 24.5 ms at 10 KB; receiving the same frames takes 15–34 ms. At the 12 KB
  target: max(21, 25) ≈ 25 ms, **30 fps with ~8 ms to spare**. The spare shrinks as frames
  grow: at 18.8 KB receive alone takes 33.4 ms (decode + write ~27.8 ms), so 30 fps holds up
  to ~18.8 KB with nothing left over, and USB, not the board, is the limit there.
  **This is the 30 fps design (stages 1–6), unchanged by stage 2.**
- What does not fit: noise-like pictures. Decode + write is 34.3–38.0 ms (noise has no
  zero coefficients; decode 19–23 ms), ~1 ms over 1/30 s at the smallest (ffmpeg q 8, 26 KB), and
  those frames are 26–48 KB, so USB alone takes 47–85 ms (12–21 fps) anyway. The receive
  limit comes first; no decoder or LCD change gets noise to 30 fps. Ways to get closer:
  lower quality (the app's controller does this), decode and write overlapped (stage 7:
  max(decode, write) instead of the sum, ~19–23 ms for noise), a smaller picture.
- Decode and write overlapped with DMA in 16-row strips: the slowest step sets the rate.
  For 60 fps (16.7 ms): frames ≤ 9.4 KB (USB), decode 8.3 ms at 8.4 KB fits, and the LCD
  write has to come down from 15.3 ms toward the 11.5 ms wire time while the CPU decodes,
  i.e. `esp_lcd` with DMA (the Adafruit write keeps the CPU busy). Sequentially the same
  frames take 23.6 ms (~42 fps). Stage 7 also targets more headroom at 30 fps.

## What is already on this Mac (checked 2026-11-29)

Arduino ESP32 core 3.3.12 (`~/Library/Arduino15/packages/esp32/tools/esp32s3-libs/3.3.12`)
ships, for the S3, with nothing to install:
- `esp_new_jpeg` (`libesp_new_jpeg.a`, `include/espressif__esp_new_jpeg/include/esp_jpeg_dec.h`):
  output `JPEG_PIXEL_FORMAT_RGB565_LE/BE`, `block_enable` = 8 or 16 rows per call (width and
  height multiples of 8; 240 is), output buffer 16-byte aligned (`jpeg_calloc_align`).
  Baseline JPEG only. Version 1.0.2; it is linked into every sketch already (`-lesp_new_jpeg`).
  Stage 2 found on the board: it refuses ffmpeg's "4:4:4" (every component sampled 1×2,
  error -6 "Not supported JPEG format"); it decodes true 1×1 4:4:4 but its RGB565 output
  then takes the chroma of only the top-left pixel of each 2×2 (no better than 4:2:0); it
  logs errors with `ESP_LOG` (`E (…) JPEG_DEC: …`), which come out on the USB Serial/JTAG
  port; its own memory is 9028–9652 bytes and already in internal RAM.
- `esp_driver_usb_serial_jtag` (`driver/usb_serial_jtag.h`): ring-buffered receive.
- `esp_lcd` (`libesp_lcd.a`): SPI panel IO with DMA transfers.

Arduino's `HWCDC` (the `Serial` object, `cores/esp32/HWCDC.cpp`) moves every received byte
through a FreeRTOS queue in its interrupt and in `read()`, and drops the rest of a packet when
the queue is full. Its interrupt is allocated in `begin()`, i.e. on the core that calls
`setup()` (the same core as `loop()`). `HWCDC::end()` frees it.

Build: `core/aiface/flasher.py`, FQBN `esp32:esp32:XIAO_ESP32S3:PSRAM=opi` (USB Mode
Hardware CDC, CDC On Boot enabled).

## Protocol contract (fixed here so firmware, server and app can be built against it)

Firmware stays `FACE8` (HELLO unchanged). New board commands, all inside the existing
`STREAM:` family:

- `STREAM:CAPS` → `OK STREAM:CAPS:jpeg` (v3 firmware). Older firmware answers `ERR COMMAND`
  (its `STREAM:` parser drains and refuses): the Mac then uses the v2 tile path only.
- `STREAM:J:<seq>:<n>:<adler32>` + `n` bytes: one whole 240×240 baseline JPEG,
  `1 ≤ n ≤ 32768`, `seq` 0–65535 wrapping. The board reads all `n` bytes, checks the
  checksum and replies **as soon as the bytes are in, before decoding**:
  - `OK J:<seq>`: taken; it is decoded and drawn next. The Mac may send the next frame now.
  - `ERR DATA`: wrong length or checksum (bytes drained, like v2).
  - `ERR STREAM`: the stream screen is not showing.
  - A frame that fails to decode is skipped silently on the screen, counted in
    `STREAM:STATS` and the stream goes on.
- `STREAM:STATS` → `OK STREAM:STATS:<frames>:<dropped>:<rx_us>:<dec_us>:<lcd_us>` (for the
  benchmarks): JPEG frames drawn and skipped since the last `STREAM:ON`, and averages in µs
  over the last 32 drawn frames of: rx = header line read to last byte read (how long the
  board waited for the bytes; ~0 when the frame was already in the receive buffer), dec =
  decoder open + header + decode + close. In stages 3–6, lcd = the blocking SPI writes.
  From stage 7, lcd = the time outside the decoder spent submitting LCD transfers and waiting
  for DMA (including the last strip). DMA time that overlaps decode is already covered by
  `dec_us`. Together, `dec_us + lcd_us` gives the board's draw-stage wall time. Answered
  on any screen (the numbers of the last stream stay until the next `STREAM:ON`).
- Errors in detail (stage 3): a `STREAM:J` line that does not parse (or `seq` > 65535) →
  `ERR COMMAND` after draining, like v2; `n` = 0 or > 32768 → `ERR DATA` after draining;
  `STREAM:J` before the first `STREAM:ON` since boot (no buffer yet) → `ERR STREAM` after
  draining; on a stream screen whose `STREAM:ON` found no room for the JPEG buffers →
  `ERR MEMORY` after draining (`STREAM:ON` still says `OK STREAM` when the tile buffers fit;
  the Mac goes on with v2 tiles; every later `STREAM:ON` tries again). A frame the decoder
  refuses at the header (size, format, sampling) draws nothing, and so does one decoded in
  8-row blocks (4:4:4, 4:2:2, gray: only 4:2:0 gives 16 rows); both count as skipped. One
  that fails partway leaves the strips drawn so far (the checksum already rules out
  transfer errors, so only a broken encoder can cause this; holding a whole decoded picture
  means a 115 KB picture in PSRAM: +1.67 ms decode, +1.15 ms send per frame, stage 2).
- Flow control is the `OK J` itself: the board reads the next frame only after it has drawn
  the current one, so at most one frame waits in the USB receive buffer while one is decoded.
  Dropping old frames (latest wins) is the sender's job: the server and clients send their
  newest picture, never a queue.
- v2 tile commands (`STREAM:<x>:<y>:<w>:<h>:<enc>:<n>:<adler32>`) keep working unchanged.

Mac side (server, `core/aiface`):
- `POST /stream/frame` with `Content-Type: image/jpeg`: body ≤ 32768 bytes, must be baseline
  (SOF0) 240×240 with 3 components sampled 4:2:0 (Y 2×2, Cb and Cr 1×1; stage 2: the board
  refuses other layouts or drops their chroma); otherwise 400 without ending the stream. The reply comes when the board
  has **taken** the frame (`OK J`), not drawn it. Raw bodies (`application/octet-stream`,
  115200 bytes) keep the v1 tile path.
- After a JPEG frame the server forgets its last picture (`stream_last = None`), so the next
  raw picture goes whole and lossless (no JPEG traces left on still parts of the screen).
- `/stream/info`: `api: 2`, `formats: ["rgb565le", "jpeg"]` (`"jpeg"` only when the board
  answered `STREAM:CAPS`), `jpeg_max_bytes: 32768`. API version 1 clients keep working.
- `POST /stream/stats` exposes `STREAM:STATS` as JSON to the active stream owner.

Mac app (Swift):
- Screen lens and the streaming test window choose per frame: raw tiles when few tiles
  changed, JPEG when many did. Switch to JPEG after 2 frames with > 12% of the visible
  tiles changed and back to raw after 15 frames with < 6%.
- JPEG via ImageIO (`kCGImageDestinationLossyCompressionQuality`), baseline, aiming at
  ≤ 12 KiB per frame. Quality starts at 0.40 and moves by 0.05 per frame toward the target
  within 0.10–0.85. The 24 tiles wholly outside the display circle are filled black
  before encoding. ImageIO writes baseline 4:2:0 with restart markers (DRI).
  Pictures above 32768 bytes go as raw tiles.

## Stages (one TODO each, in order)

1. Measure Mac→board USB receive (bench sketch, no ack): `HWCDC` vs IDF driver.
2. Measure on the board: JPEG decode (esp_new_jpeg, full and block mode, 4:2:0 / 4:4:4)
   and LCD write time (Adafruit `drawRGBBitmap` vs `writePixels`), also while USB receives.
3. Firmware: `STREAM:CAPS`, `STREAM:J`, `STREAM:STATS`, receive path chosen in stage 1,
   strip decode + draw. Simulator tests.
4. Server: JPEG frames, capability probe, API v2 doc, Python tests.
5. App and tools: Swift JPEG + hybrid rule; `tools/stream_example.py --mjpeg` with ffmpeg
   MJPEG input and latest-wins.
6. On the board: flash, run the benchmarks, tune, record fps.
7. 60 fps: decode and LCD write overlapped with `esp_lcd` DMA (stream screen only).

## Decisions

- Board and wiring stay as they are. No Wi-Fi, no TinyUSB vendor interface (risk to the
  upload/reset path; only reconsider if stage 1 shows Serial/JTAG below 300 KB/s). Stage 1
  showed 563 KB/s, so it stays out. Whether it would get past the 563 KB/s seen below is not
  known; that question is only worth asking if 60 fps with frames > 9.4 KB is ever wanted
  (a later decision).
- **Receive path: the IDF `usb_serial_jtag` driver (mode b), not HWCDC** (stage 1,
  2026-11-29). Rule was: HWCDC if ≥ 600 KB/s and ≤ 10% slowdown of the work on the loop's
  core, else the driver. HWCDC loses bytes as soon as the Mac sends without pause (only
  ~59% of 1 MB arrived; it drains its queue at ~320 KB/s with the loop doing nothing else)
  and makes 12 ms of loop work take 17.9 ms (+50%). The driver took 1 MB without loss at
  563 KB/s, idle or busy, and slowed the core-1 work by 1.3%.
  - Measured: 563 KB/s is the loss-free receive rate of this setup (this board, this Mac,
    Serial/JTAG, IDF driver). Both paths and both Mac write sizes (64 KB, 1 MB) gave the same
    564 KB/s on the Mac side, receiver idle or busy, so it does not depend on the receive
    code we tried. Hypothesis, not checked: the limit is in the link (the 64-byte Serial/JTAG
    OUT FIFO NAKing until the CPU empties it, plus the Mac host controller's retry timing);
    other causes on the Mac side are not ruled out. Plan with 563 KB/s: 30 fps has room
    (18.8 KB per frame); 60 fps only for frames ≤ 9.4 KB.
  - For stage 3: the driver's interrupt is on the core of the task that calls
    `usb_serial_jtag_driver_install()` (core 0 in the bench); the loop (core 1) reads the
    ring buffer with `usb_serial_jtag_read_bytes()` and writes replies with
    `usb_serial_jtag_write_bytes()`. `Serial.end()` drives D−/D+ low and switches the USB pads
    off (the host sees a disconnect); the bench gives them back to the PHY
    (`UsbBench.ino`, `switch_to_b()`). With USB Mode Hardware CDC the core never calls
    `Serial.begin()` by itself, so the firmware can probably skip HWCDC and, from `setup()`,
    start a short task pinned to core 0 that installs the driver, without a re-enumeration
    (not tried on the board yet). Not the install call in `setup()` itself: that runs on
    core 1, so the interrupt would land on the loop's core, unlike what was measured.
- **Decoder: esp_new_jpeg block mode, RGB565 big-endian, 16 rows (one 4:2:0 MCU row) per
  call into a 7.5 KB internal-RAM strip, each strip written to the LCD right after it is
  decoded** (stage 2, 2026-11-29). Block mode costs +0.04 ms against a whole-picture decode
  into internal RAM and gives the same bytes; it needs 7.5 KB instead of 115 KB of internal
  RAM. A whole picture in PSRAM is 1.67 ms slower to decode and 1.15 ms slower to send.
  Decoding to LE costs the same as BE, but sending LE makes the SPI code swap every pixel.
- **LCD write: `startWrite()` + `setAddrWindow(0, y, 240, 16)` + `writePixels(strip, 3840,
  true, true)` per strip, one `endWrite()`**: 15.3 ms per picture. `drawRGBBitmap` (LE data)
  takes 22.2 ms and `writePixels` with LE data 21.9 ms. One `writePixels` of all 57600
  pixels takes 15.0 ms, so 15 address windows cost 0.23 ms. The 3.8 ms over the 11.5 ms wire
  time is the Arduino SPI driver filling the 64-byte FIFO by CPU; only DMA removes it
  (stage 7).
- **4:2:0 only.** The board refuses ffmpeg's 4:4:4 and throws away 3/4 of the chroma of a
  real 1×1 4:4:4 picture, which is also 1.8× bigger (20.7 vs 11.6 KB, same Pillow quality)
  and 1.8× slower to decode (16.9 vs 9.5 ms). The server contract above therefore refuses
  any sampling other than Y 2×2 / C 1×1 with 400 (ffmpeg 4:4:4 would otherwise reach the
  board and fail there).
- **Target JPEG size: ≤ 12 KB (app target, unchanged), hard limit 32768 bytes.** At 12 KB:
  receive 21 ms, decode ~9.7 ms, decode + write ~25 ms → 30 fps with room; 30 fps holds up
  to 18.8 KB (USB), 60 fps needs ≤ 9.4 KB (stage 7).
- For stage 3, checked on the board with the bench: installing the IDF driver from a short
  task pinned to core 0, started from `setup()` with no `Serial.begin()` at all, works
  without a re-enumeration (the board stays on the same port and answers at once). Decoder
  errors are printed on the same USB port (above): the firmware must silence them
  (`esp_log_level_set("JPEG_DEC", ESP_LOG_NONE)` or lower the global level) or the Mac
  sees stray lines between replies. USB receiving at 562 KB/s slows decoding on core 1 by
  0.9–1.4% only (table below).
- **Stage 3 firmware (2026-11-29).** The IDF driver is installed once in `setup()` by a
  short task pinned to core 0 (RX ring 40960 bytes, TX 4096), never switched at
  `STREAM:ON`. Arduino's `Serial` is a macro (`#define Serial HWCDCSerial` in the core's
  `HardwareSerial.h`), so the shim cannot take that name without `#undef`: it is a `Stream`
  subclass in `firmware/ESP32_Display/usb_port.h` named `Usb`, and every `Serial.` in the
  sketch became `Usb.` (photo upload, all commands, `EVT` lines). It reads the ring through a
  256-byte local buffer for `available()`/`read()` and straight into the caller's buffer for
  `readBytes()` (1 s timeout per piece, like `Stream`). When the Mac stops reading, one write
  waits 100 ms and later ones are dropped until the Mac sends again. If the install task
  cannot be created the driver is installed from `setup()` (core 1); if the driver itself
  fails, the shim calls `Serial.begin()` and passes everything to Arduino's HWCDC with the
  same buffer sizes, so the board still answers (slower, v2-like). Decoder logs are off
  (`esp_log_level_set("JPEG_DEC", ESP_LOG_NONE)`). The 32 KB JPEG buffer goes to internal RAM
  when at least 64 KB of it is free at the first `STREAM:ON`, else to PSRAM; the 7.5 KB strip
  is always internal, 16-byte aligned. adler32 now reduces once per 5552 bytes (same result,
  v2 tiles benefit too). Build (arduino-cli, the flasher's FQBN, `--warnings all`, no
  warnings): flash 540,114 bytes (16%, was 461,610: the decoder and driver are now linked
  in), static RAM 57,636 bytes (17%, was 56,740). Free heap with streaming on: to be read
  with `MEM` in stage 6.
- **Stage 5 app (2026-11-29).** `app/macos/StreamEncoder.swift`, used by the Streaming test
  window in both modes. The changed share is counted like the server: visible 16×16 tiles
  (201) whose RGB565 rows differ (`memcmp`) from the last picture *sent* (its RGB565, not the
  JPEG's decode). JPEG after 2 pictures in a row > 40%, raw after 15 in a row < 10% (start
  values above). JPEG only when `formats` of the `/stream/start` reply has `"jpeg"`; a 400 on
  a JPEG while the stream goes on (`ERR MEMORY`, a picture the server refuses) turns JPEG off
  until the next start. Quality in steps of 0.05 between 0.3 and 0.85, starting at 0.5 (the
  contract's value; the TODO said 0.6, which stage 2 measured at 15 KB): down when a picture
  is over 12 KB, up when it is under 9.6 KB (a 20% band so it does not swing every picture).
  Checked on this Mac: ImageIO writes baseline 4:2:0 with DRI up to quality 0.9 and 4:4:4 at
  1.0, with no ICC profile (~140 bytes of APP1/APP13 metadata). A JPEG over 32768 bytes goes
  as raw that picture. In JPEG mode a picture with no changed tile is not sent. The window's
  status line shows e.g. `24 fps · 280 KB/s · JPEG q0.55` or `raw tiles · no JPEG`. Capture
  and timer were capped at 30 fps through stage 6.
- **Stage 6 quality control (2026-11-29).** ImageIO starts at 0.40 and can go down to 0.10.
  The lower starting point reduces the time spent above the USB budget on the way to the
  target. Blacking out the 24 off-screen 16×16 tiles saves bytes and decode work. Each tile
  is one 4:2:0 MCU, so clipping follows the JPEG block boundaries. The 12 KiB target and
  0.05 steps remain. The raw sweep reached 69.33 fps for a 16-row noise band (4.62 KB/frame)
  and 21.80 fps for a 48-row band (16.91 KB/frame). Hybrid now enters JPEG at > 12%
  changed tiles (about 12 KiB of raw tiles before compression) and returns to raw at
  < 6%, keeping enough hysteresis for the rotating dot and intermediate changes.
- **Stage 7 LCD DMA.** The stream screen takes SPI2 from Arduino SPI and uses `esp_lcd`
  at 80 MHz. JPEG decode alternates two 240×16 RGB565 BE buffers (7.5 KiB each, internal
  DMA-capable RAM, 16-byte aligned). It decodes the next strip while SPI sends the last,
  then waits for the completion callback before changing CASET/RASET. The final strip
  completes before the firmware counts the frame as drawn. Raw tiles use the same panel
  IO and wait before ACK. On exit, the firmware releases DMA and restores Arduino SPI
  and the LCD rotation before drawing the next screen. [ESP-IDF SPI panel IO implementation](https://raw.githubusercontent.com/espressif/esp-idf/v5.5.2/components/esp_lcd/spi/esp_lcd_panel_io_spi.c)
- One loop task keeps decoding and drawing; "background receive" is the USB interrupt
  filling a receive buffer (≥ 40 KB, enough for one waiting frame). No second task that
  parses commands (photo upload commands read their payload inside the command handler).
- Tearing: the module has no TE pin. 사용자 육안 확인 필요.
- Video stays a stream: AI faces chosen meanwhile still show only after the stream ends.

## Measurements

Stage 1: `tools/stream_bench/usb_bench.py --app` (sketch `tools/stream_bench/UsbBench`): the
Mac sends 1 MB of pattern bytes without pause; busy = ~12 ms dummy work repeated on core 1
while bytes arrive, compared with the same work with no USB traffic.

| What | Result | Stage, date |
|---|---|---|
| v2 full-change video | 1.9 fps, ~190 KB/s, ~100 KB/frame | 2026-11-29 |
| JPEG size, ffmpeg mjpeg 4:2:0 q 8→4, 240×240 | mandelbrot 7.4–11.2 KB, noise 14.4–26.1 KB (stage 2's own test pictures are larger: see below) | 2026-11-29 |
| USB receive, HWCDC, no ack | **loses data**: 1 MB sent at 564 KB/s, 615 KB arrived (busy: 556 KB); drains ~320 KB/s idle, 287 KB/s busy; 12 ms loop work +50% (11.95 → 17.9 ms) | 1, 2026-11-29 |
| USB receive, IDF usb_serial_jtag driver | **563 KB/s, no loss** (1 MB, adler32 ok, 3+1 runs), same busy; core-1 work +1.3% (11.95 → 12.11 ms) | 1, 2026-11-29 |
| JPEG decode 240×240 (p50 / p99), block mode BE, 4:2:0 | mandelbrot 8.4 KB **8.35 / 8.43 ms**, 10.1 KB 9.27 / 9.35, 12.7 KB 10.50 / 10.61, ImageIO 0.7 19.0 KB 12.60 / 12.71; noise 26.4 KB 19.06 / 19.20, 33.6 KB 21.06 / 21.16 (all sets in the stage 2 table) | 2, 2026-11-29 |
| LCD write 240×240, 80 MHz (p50 / p99) | **writePixels BE, 15 strips: 15.26 / 15.28 ms**; one call 15.03; from PSRAM 16.41; writePixels LE 21.88; drawRGBBitmap 22.21 | 2, 2026-11-29 |
| Decode + write in one loop (block BE + writePixels per strip) | mandelbrot 8.4–19 KB 23.6–27.8 ms; noise 26–48 KB 34.3–38.0 ms | 2, 2026-11-29 |
| Decode while USB receives 562 KB/s | +0.9–1.4% (block 9.20 → 9.29 ms, PSRAM 10.83 → 10.96, decode + write 24.42 → 24.75; noise block 19.04 → 19.25), 2 MB received without loss | 2, 2026-11-29 |
| v3 fps, mandelbrot / noise / screen lens | 30 fps input: mandelbrot 240/240 at all three qualities, noise 900/900 at q22 (16.12 KB), raw dot 240/240. Max: mandelbrot 41.78–46.18 fps, noise 19.93–32.49 fps. Screen lens with local motion: 29.42 fps. | 6, 2026-11-29 |
| v3 60 fps attempt | Mandelbrot at 60 fps input: 58.67–59.49 fps (237–240/240). DMA max: mandelbrot 62.30–64.90 fps, gray noise 20.31–33.30 fps (240/240 in each run). | 7, 2026-11-29 |
| Local video (menu bar Video), 30 fps H.264 720p, 62 s | **1860/1860 frames drawn in 62.13 s = 29.94 fps**, dropped 0, ACK gap max 43 ms; with a 35 s pause 29.72 fps | video 4/4, 2026-11-29 |

### Stage 6 — complete streaming path on the board

Uploaded the v3 sketch through `POST /api` with `{"action":"firmware"}` on USB
`/dev/cu.usbmodem101`. After reconnect, `HELLO → OK FACE8` and `/stream/start`
advertised `["rgb565le", "jpeg"]`. `MEM` during a stream reported 8,388,608 bytes of
PSRAM and about 189,000 bytes of free heap. The controller ran the working-tree code
with temporary app data, and the installed app reclaimed the port after testing.

```sh
python3 tools/stream_bench/stream_fps.py --jpeg --quality 8 14 22 --frames 240
python3 tools/stream_bench/stream_fps.py --raw --scene dot --frames 240
```

FFmpeg 8.1.1 generated 240 frames per case from a mandelbrot zoom starting at 3 s and
grayscale noise (`geq=random(1)*255:128:128`). The paced path used `-re` at 30 fps with
one replaceable pending picture. The max path sent each frame as soon as the previous
USB ACK was received. JPEG fps uses the number of frames the board drew and wall time
through the final stats reply, including startup and the last draw. USB payload rates
use decimal KB (1000 bytes). The earlier v2 benchmark used 1024-byte units.
`rx/dec/lcd` are the board's last-32 JPEG means. In particular, `rx_us` measures the
remaining wait for incoming bytes after the board reads the header. It can be close to
zero when USB fills the ring during the previous draw.

| Scene | FFmpeg q | Feed | Drawn / input | fps | KB/frame | KB/s | rx / dec / lcd (µs) | ACK gap p99 (ms) |
|---|---:|---|---:|---:|---:|---:|---:|---:|
| mandelbrot | 8 | 30 fps | 240/240 | 29.88 | 7.62 | 227.6 | 10017 / 7420 / 15257 | 37.57 |
| mandelbrot | 8 | max | 240/240 | 41.78 | 7.62 | 318.3 | 44 / 7438 / 15338 | 24.67 |
| mandelbrot | 14 | 30 fps | 240/240 | 29.89 | 5.15 | 153.8 | 7369 / 6401 / 15253 | 38.56 |
| mandelbrot | 14 | max | 240/240 | 44.39 | 5.15 | 228.5 | 36 / 6384 / 15317 | 24.09 |
| mandelbrot | 22 | 30 fps | 240/240 | 29.91 | 3.60 | 107.6 | 5231 / 5749 / 15250 | 38.06 |
| mandelbrot | 22 | max | 240/240 | 46.18 | 3.60 | 166.2 | 32 / 5728 / 15295 | 22.81 |
| gray noise | 8 | 30 fps | 161/240 | 19.84 | 27.08 | 537.3 | 14429 / 19356 / 15433 | 51.52 |
| gray noise | 8 | max | 240/240 | 19.93 | 27.08 | 539.6 | 14460 / 19363 / 15432 | 51.79 |
| gray noise | 14 | 30 fps | 202/240 | 25.02 | 21.29 | 532.8 | 6710 / 16870 / 15432 | 40.97 |
| gray noise | 14 | max | 240/240 | 25.05 | 21.30 | 533.4 | 6736 / 16877 / 15434 | 41.33 |
| gray noise | 22 | 30 fps | 240/240 | 29.78 | 16.12 | 480.0 | 3391 / 14023 / 15417 | 37.82 |
| gray noise | 22 | max | 240/240 | 32.49 | 16.12 | 523.7 | 488 / 14030 / 15430 | 32.22 |
| rotating dot | raw | 30 fps | 240/240 | 29.96 | 0.06 | 1.7 | — | 38.89 |
| rotating dot | raw | max | 240/240 | 318.77 | 0.06 | 18.3 | — | 4.42 |

The matrix had zero USB transfer losses, oversized frames or decoder drops. At high
noise quality the sender superseded 79 frames at q8 and 38 at q14. The 27 KB/frame run
hit 540 KB/s, and decode plus LCD also exceeded 33.3 ms (34.8 ms). At 16.1 KB, decode
plus LCD came down to 29.5 ms and the board drew all 240 paced frames. The ACK p99 of
37–39 ms in the passing paced cases shows frame pacing jitter. The max raw dot row
counts partial screen updates and provides a regression check against the previous
drawing mode's ~10 fps. An exploratory q14 max run ended early once. Two subsequent
q14 max runs each drew 240/240, so the cause of the early stop remains unknown.
A separate 30 s run of gray noise at q22 drew 900/900 (29.93 fps; 482.5 KB/s,
`rx/dec/lcd = 3362/14006/15417 µs`; ACK gap p99 38.34 ms, max 40.76 ms).

The app's ImageIO encoder was also tested on 180 frames per case with the same USB
path. The q0.30 gray noise pair isolates the effect of filling off-screen tiles. With
the adjusted floor, the board drew all 180 paced gray and RGB noise frames.

| ImageIO input | Quality | KB/frame | Drawn at 30 fps input | Max fps | Max rx / dec / lcd (µs) |
|---|---:|---:|---:|---:|---:|
| gray noise, full square | 0.30 | 24.52 | 133/180 | 20.98 | 13967 / 17467 / 15424 |
| gray noise, clipped | 0.30 | 22.10 | 140/180 | 23.13 | 10741 / 16131 / 15422 |
| gray noise, clipped | 0.10 | 16.64 | 180/180 | 31.36 | 5099 / 12926 / 15413 |
| RGB noise, clipped | 0.10 | 15.47 | 180/180 | 31.47 | 3346 / 12201 / 15414 |
| mandelbrot, clipped | 0.50 | 10.77 | 180/180 | 39.56 | 57 / 8568 / 15381 |

**Screen lens:** a 480-screen-pixel crop of 60 fps local motion
(`testsrc2` with rotating hue in an AVPlayer window) ran at 15.31 actual updates/s
with the old hybrid thresholds. With the new thresholds it drew 354 JPEGs in
12.03 s (29.42 fps, no drops, 4.43 KB/frame, 130.4 KB/s,
`rx/dec/lcd = 6815/5646/15251 µs`). The streaming test's display now excludes
empty raw replies and transport losses from its fps count.

The YouTube check used a 480-pixel crop in a WebKit playback window. One 12 s
sample near 5:25 gave 27 changed raw updates and 29 drawn JPEGs (4.65 updates/s;
`rx/dec/lcd = 9807/6737/15260 µs`). In another sample the player clock advanced
12 s while the crop produced zero changes. The YouTube result is inconclusive
for sustained motion capture. [Blender's Big Buck Bunny video](https://www.youtube.com/watch?v=aqz-KE-bpKQ)

After each completed run the board ACKed `STREAM:OFF` and a follow-up `STREAM:PING`
returned `ERR STREAM`. The board's `PERF` reply showed the fire screen rendering both
before starting and after stopping. The installed app reconnected with `streaming: false`.

**Stage 7 decision:** worth trying for JPEGs under roughly 9 KB. When each frame's
draw was drained with a stats request before sending the next, measured `rx_us`
was 15.03 ms at 8.73 KB and 16.21 ms at 9.41 KB (last-32 means), leaving little
USB margin at 9.41 KB against the 16.7 ms budget. The 12 KiB app target and
the tested noise sizes exceed that budget.

### Stage 7 — LCD DMA on the board

Uploaded the DMA firmware through `POST /api {"action":"firmware"}` to
`/dev/cu.usbmodem101` and ran the working-tree controller with temporary app data.
`/stream/start` advertised RGB565 and JPEG. The max runs used the stage 6 sources and
sent 240 frames per case. The table uses last-32 board timing means and the final
drawn-frame count from `/stream/stats`. All max JPEG runs drew 240/240 frames, with
zero decoder drops, oversized frames or transfer losses.

```sh
python3 tools/stream_bench/stream_fps.py --jpeg --quality 8 14 22 --pace max --frames 240
python3 tools/stream_bench/stream_fps.py --jpeg --quality 22 --pace 30 --frames 240
python3 tools/stream_bench/stream_fps.py --jpeg --scene mandelbrot --quality 8 14 22 --pace 60 --frames 240
python3 tools/stream_bench/stream_fps.py --raw --scene dot --pace max --frames 240
```

| Scene | FFmpeg q | Feed | Drawn / input | fps | KB/frame | KB/s | rx / dec / lcd (µs) | ACK gap p99 (ms) |
|---|---:|---|---:|---:|---:|---:|---:|---:|
| mandelbrot | 8 | max | 240/240 | 62.30 | 7.62 | 474.5 | 43 / 7632 / 7520 | 17.25 |
| mandelbrot | 14 | max | 240/240 | 64.35 | 5.15 | 331.2 | 36 / 6577 / 8455 | 16.42 |
| mandelbrot | 22 | max | 240/240 | 64.90 | 3.60 | 233.5 | 31 / 5912 / 9043 | 15.62 |
| mandelbrot | 8 | 60 fps | 237/240 | 58.67 | 7.60 | 446.1 | 1098 / 7621 / 7505 | 19.39 |
| mandelbrot | 14 | 60 fps | 240/240 | 59.45 | 5.15 | 306.0 | 1231 / 6558 / 8432 | 20.02 |
| mandelbrot | 22 | 60 fps | 240/240 | 59.49 | 3.60 | 214.0 | 1406 / 5892 / 9002 | 20.12 |
| mandelbrot | 22 | 30 fps | 240/240 | 29.93 | 3.60 | 107.7 | 5186 / 5893 / 9008 | 40.51 |
| gray noise | 8 | max | 240/240 | 20.31 | 27.08 | 549.9 | 25809 / 19743 / 3288 | 50.84 |
| gray noise | 14 | max | 240/240 | 25.61 | 21.30 | 545.5 | 17829 / 17256 / 3298 | 40.71 |
| gray noise | 22 | max | 240/240 | 33.30 | 16.12 | 536.7 | 12107 / 14411 / 3288 | 31.96 |
| gray noise | 22 | 30 fps | 240/240 | 29.83 | 16.12 | 480.8 | 15171 / 14391 / 3255 | 37.25 |
| rotating dot | raw | max | 240/240 | 332.86 | 0.06 | 19.1 | — | 3.48 |

The 60 fps feed replays the same generated pictures at a 16.7 ms interval. The sender
superseded three q8 mandelbrot pictures. The completed paced runs had no decoder
drops or USB transfer losses. One earlier paced mandelbrot run ended when the board
left the stream at input 240. The 30 fps retry completed. The cause of the early exit
is unknown. The raw dot rate counts partial updates.

#### Lost replies (follow-up, 2026-11-29)

The early exit did not come back on the same board and firmware (1d83883): 15 repeats of
the q8 60 fps case (237–239 drawn each, none ended), 240 s of q8 at 60 fps through the
controller (14401/14401 drawn, no reply over 100 ms), and 90 s straight over the serial
port (5401 replies, none missing). So the cause stays unknown.

What would turn one lost `OK J` into an exit is known: the controller waited 3 s for a
reply, as long as the board's `STREAM_IDLE_MS`, so the board left the stream first. Now a
stream reply waits `stream.REPLY_TIMEOUT` (1.5 s); with the 0.4 s resync the next picture
reaches the board within about 2 s, the lost one counts as `lost`, and the stream goes on.
A candidate cause, not shown: `usb_serial_jtag_is_connected()` (used by `usb_port.h`
before each write) judges the host from SOF packets seen at FreeRTOS ticks, and a write
it calls "not connected" is dropped. The firmware is left as it is until a lost reply
is caught on the board.

A JPEG the controller refuses now says why (`reason` in the 400 reply): `jpeg_off` (no
JPEG on this board or stream: send raw) or `bad_jpeg` (only this picture). The Streaming
test window goes raw only on `jpeg_off` or three `bad_jpeg` in a row, and
`stream_example.py --mjpeg` skips a `bad_jpeg` picture instead of ending.

The draw stage for mandelbrot q8 fell from 22.78 to 15.15 ms (33%), and for gray
noise q22 from 29.46 to 17.70 ms (40%). The latter leaves 15.63 ms in the board's
33.33 ms draw budget. Noise throughput reached 537–550 KB/s, close to the 563 KB/s
USB receive benchmark. The faster draw leaves less time to receive the next frame
while busy, which raises `rx_us` in the noise runs. A 16.7 ms frame period still
allows only about 9.4 KB over USB, before protocol overhead.

The 60 fps input results qualify the higher cap. Screen Lens capture and the Streaming
test timer now use 60 fps. The numbers above measure the benchmark through the
controller. Live Screen Lens capture and ImageIO encoding add their own timing.

The board ACKed the face, clock, campfire and photo transitions via `/api` and
the subsequent `STREAM:OFF` return to each screen. The simulator checks the LCD
framebuffer after those transitions, including the exact stored photo pixels. The
installed controller reclaimed the board. Verifying the physical LCD picture and
tearing requires visual inspection. The module has no TE pin.

### Local video — menu bar playback on the board (2026-11-29)

Setup: Mac with Apple Silicon, XIAO ESP32-S3 + GC9A01 240×240 on `/dev/cu.usbmodem101`,
firmware from stage 7. The installed AI Face was quit and a copy of the staged build
(`tools/build_app.sh --stage`, 7475dd2 + this change) ran with `HOME=/tmp/aiface-video-qa/home`,
so the installed app's settings and history were not touched; `lsof /dev/cu.usbmodem101`
showed one owner before each run, and the installed app reclaimed the port after.
Playback ran through `tools/stream_bench/video_bench` (the app's own `VideoStream.swift`,
`VideoPlayer.swift`, `StreamEncoder.swift` and `API.swift`, without the menu bar; the
panel only calls `play`/`pause`/`resume`/`stop` on the same controller):

```sh
xcrun swiftc -O -o /tmp/video_bench app/macos/{API,StreamEncoder,VideoPlayer,VideoStream,YouTubeVideo}.swift \
    tools/stream_bench/video_bench/main.swift
ffmpeg -f lavfi -i mandelbrot=s=1280x720:rate=30 -t 62 -c:v libx264 -pix_fmt yuv420p /tmp/mandel.mp4
# with the test copy running under HOME=/tmp/aiface-video-qa/home:
HOME=/tmp/aiface-video-qa/home /tmp/video_bench /tmp/mandel.mp4 --seconds 64       # continuous
HOME=/tmp/aiface-video-qa/home /tmp/video_bench /tmp/mandel.mp4 --seconds 64 --pause-at 15 --pause-for 35
```

The bench exits 0 only when the board answered `/stream/stats` with its counts and then the
stop (so the board is back on its own screen).

The menu bar app logs the same line at Stop or the end of the file when started with
`AIFACE_VIDEO_STATS=1`. Source: the `ffmpeg` line above (SDR, 1860 frames, every frame
changes). Fit mode.

Three counts, kept apart: **board frames** = JPEG frames the board decoded and finished
writing to the LCD (`/stream/stats` `frames`, read just before the stop); **acked** = HTTP
`/stream/frame` replies with bytes taken (the controller's count; one picture behind or
ahead of the board's at the edges); **superseded** = frames from the player replaced by a
newer one before they were sent (Mac side, latest wins). fps = board frames / time in
the playing state.

| Run | Board frames | Played | fps (board) | Dropped | Acked / JPEG | Superseded | rx / dec / lcd (µs) | ACK gap max |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Continuous 62 s | 1860 | 62.13 s | **29.94** | 0 | 1859 / 1859 | 0 | 17266 / 9449 / 5938 | 43 ms |
| 15 s, pause 35 s, resume to end | 1846 | 62.12 s | **29.72** | 0 | 1846 / 1846 | 13 | 17274 / 9446 / 5940 | 92 ms |
| Portrait MOV 1920×1080 rotation −90°, Fill, 20 s | 599 / 600 | 20.46 s | 29.28 (incl. start) | 0 | 599 / 599 | 1 | 14921 / 7701 / 7342 | 159 ms at 0.5 s |

During the pause `/stream/info` showed `busy_by: "AI Face Video"` and `lease_left` 4.5 s
(keepalives), and after the end `streaming: false`. The 13 superseded frames came right
after the resume (the player catches up); no ACK gap over 100 ms.

Fixed by this measurement (numbers before → after, same file and board):
- **Start stall.** The encoder began raw and went JPEG after a few busy frames, so the
  first whole frame went raw (~115 KB, 0.11–0.23 s on the line) — the only stall of a
  62 s playback, and again after every still scene. Video now uses JPEG from the first
  frame (`StreamEncoder.reset(jpegOnly:)`; raw still when the board has no JPEG or
  refuses it). ACK gap max 113–225 ms → 43 ms; 1853 → 1860 frames.
- **25–26 fps after a resume.** The player polled the video output at 30 Hz; a resume
  restarts the timer at a new phase and near frame boundaries it missed up to 1 frame in
  6 (a 15.56 s run after resumes drew 405 frames, 26.0 fps). Polling at 60 Hz
  (`LocalVideoPlayer.pollRate`) sees every frame: 29.72 fps across a 35 s pause.
  `video_player_check` now checks 10 resumes of a 300-frame file for skipped frames.

Formats through the app's player (headless, 2.5 s each, 1280×720 unless noted):
H.264 24/30/60 fps (60 shows at 30), HEVC `hvc1` 8-bit, HEVC 10-bit HLG, ProRes 422,
MPEG-4 Part 2, Motion JPEG, AV1 and the rotated portrait MOV play at the source rate up
to 30 fps; HEVC 4K30 delivered 23.3 fps on the Mac side (not on the board). Refused with
the panel's message: HEVC `hev1` and VP9 (`unsupportedCodec`), MKV (`fileUnreadable`),
audio only (`noVideoTrack`), a truncated MP4 (`playbackFailed`).

Covered by the checks rather than on the board (`project_run test`: `video_player_check`,
`video_stream_check` and the server tests with a fake board): Fit/Fill and rotation
geometry, Stop/EOF stop requests, a busy board at start, the Streaming test window taking
over, the board leaving (swipe, unplug, lease), replacing the file mid-play.

Not verified here (needs a person at the board): tearing and visible stutter on the LCD
(no TE pin; the counters show no stall), the picture returning to the earlier screen after
Stop/EOF by eye (stage 6 checked `STREAM:OFF` returns over the protocol), a real swipe and
USB unplug during video, clicking the menu bar panel itself, and the Draw/Screen modes of
the Streaming test window with this build.

### Stage 2 — JPEG decoder and LCD timing

Stage 2: `tools/stream_bench/make_jpegs.sh` (30 frames each of a 240×240 mandelbrot zoom
from 3 s on and of gray noise, `geq=random(1)*255:128:128`), then
`tools/stream_bench/decode_bench.py --app` (sketch `tools/stream_bench/DecodeBench`). The Mac
sends each frame over the IDF driver path; the board decodes it 10 times per variant in
`loop()` on core 1 (CPU 240 MHz, input in internal RAM): 300 decodes per set and variant.
Times include `jpeg_dec_open`, header, decode and close (open + header + close ≈ 0.2 ms).
"Block" = block mode into a 240×16 internal strip; "full int." / "full PSRAM" = whole picture
into a 16-byte aligned 115200-byte buffer. Every frame was checked: block output equal to the
whole-picture output, PSRAM equal to internal; the first frame of each set read back from the
board matched ffmpeg's decode of the same file at 39.5–44.1 dB PSNR (4:2:0; differences are
IDCT/upsampling rounding). Decode, ms p50 / p99:

| Set (encoder, sampling, quality) | KB (median) | Block BE | Full int. BE | Full PSRAM BE | Block + LCD write |
|---|---|---|---|---|---|
| mandelbrot ffmpeg 4:2:0 q 8 | 8.4 | 8.35 / 8.43 | 8.31 / 8.36 | 9.98 / 10.04 | 23.57 / 23.65 |
| mandelbrot ffmpeg 4:2:0 q 6 | 10.1 | 9.27 / 9.35 | 9.23 / 9.30 | 10.90 / 10.98 | 24.49 / 24.58 |
| mandelbrot ffmpeg 4:2:0 q 4 | 12.7 | 10.50 / 10.61 | 10.46 / 10.57 | 12.13 / 12.23 | 25.72 / 25.83 |
| mandelbrot ffmpeg "4:4:4" (1×2) q 6 | 20.3 | refused (-6) | | | |
| mandelbrot ImageIO 0.4 | 9.3 | 8.36 / 8.42 | 8.31 / 8.37 | 9.98 / 10.05 | 23.59 / 23.65 |
| mandelbrot ImageIO 0.5 | 12.1 | 9.73 / 9.79 | 9.68 / 9.73 | 11.35 / 11.41 | 24.95 / 25.02 |
| mandelbrot ImageIO 0.6 | 15.2 | 11.13 / 11.23 | 11.08 / 11.18 | 12.75 / 12.85 | 26.36 / 26.46 |
| mandelbrot ImageIO 0.7 | 19.0 | 12.60 / 12.71 | 12.56 / 12.66 | 14.23 / 14.34 | 27.83 / 27.93 |
| mandelbrot Pillow 4:2:0 q 75 | 11.6 | 9.50 / 9.58 | 9.46 / 9.51 | 11.12 / 11.19 | 24.72 / 24.81 |
| mandelbrot Pillow 4:4:4 (1×1) q 75 | 20.7 | 16.92 / 17.02 ¹ | 16.84 / 16.95 | 19.15 / 19.26 | 32.34 / 32.45 |
| noise ffmpeg 4:2:0 q 8 | 26.4 | 19.06 / 19.20 | 19.01 / 19.16 | 20.69 / 20.83 | 34.28 / 34.42 |
| noise ffmpeg 4:2:0 q 6 | 29.5 | 20.03 / 20.16 | 19.98 / 20.09 | 21.66 / 21.80 | 35.25 / 35.38 |
| noise ffmpeg 4:2:0 q 4 | 33.6 | 21.06 / 21.16 | 21.02 / 21.09 | 22.69 / 22.82 | 36.28 / 36.37 |
| noise ffmpeg "4:4:4" (1×2) q 6 | 29.8 | refused (-6) | | | |
| noise ImageIO 0.4 | 28.9 | 19.32 / 19.42 | 19.27 / 19.38 | 20.95 / 21.06 | 34.54 / 34.65 |
| noise ImageIO 0.5 | 34.4 | 20.83 / 20.93 | 20.78 / 20.87 | 22.46 / 22.59 | 36.05 / 36.16 |
| noise ImageIO 0.6 | 40.4 | 21.91 / 21.99 | 21.86 / 21.93 | 23.55 / 23.66 | 37.14 / 37.21 |
| noise ImageIO 0.7 | 47.7 | 22.81 / 22.89 | 22.77 / 22.85 | 24.44 / 24.55 | 38.03 / 38.12 |
| noise Pillow 4:2:0 q 75 | 33.5 | 20.48 / 20.57 | 20.44 / 20.52 | 22.11 / 22.22 | 35.70 / 35.81 |
| noise Pillow 4:4:4 (1×1) q 75 | 34.2 | 23.65 / 23.74 ¹ | 23.58 / 23.67 | 25.89 / 26.00 | 39.07 / 39.17 |

¹ 8 rows per block call (30 calls). The decoded 4:4:4 mandelbrot is 19 dB from ffmpeg's
decode: luma matches (MSE 11), chroma matches only the top-left pixel of each 2×2 (MSE 7–12
against that, 330–380 against the full chroma). Gray noise has flat chroma, so it hides this.

Other variants measured (same runs, `/tmp/aiface-decode-bench-*.json` while it lasts): LE
output costs the same as BE (±0.02 ms); forcing the decoder's own memory into internal RAM
changes nothing (it is already there: 9028–9652 bytes, 0 bytes PSRAM). PSNR against the source
pictures (not the decoder's fault, the encoding's): mandelbrot 20–22 dB at every quality
(fine colored detail lost to 4:2:0), noise 26–35 dB.
