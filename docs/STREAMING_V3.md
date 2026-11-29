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

## Budget per frame (estimates until measured)

| Step | 30 fps budget 33 ms | Source of the number |
|---|---|---|
| USB receive, 10 KB JPEG | ~13 ms at 0.77 MB/s | someone else's board→PC measurement; Mac→board unmeasured |
| JPEG decode 240×240 | ~11–13 ms | esp_new_jpeg 320×240 benchmark scaled by pixel count |
| SPI write 240×240 | 11.5 ms | 115200 B × 8 / 80 MHz, command overhead extra |

- In sequence: ~36 ms → ~27 fps. Not enough.
- Receive in the background (USB interrupt fills a buffer while the board decodes): decode +
  write ≈ 24 ms → ~40 fps. **This is the 30 fps design (stages 1–6).**
- Decode and write overlapped with DMA in 16-row strips: the slowest step (USB) sets the
  rate, ~13 ms → 60 fps with ~4 ms to spare. **Stage 7, only if stage 6 shows headroom.**

## What is already on this Mac (checked 2026-11-29)

Arduino ESP32 core 3.3.12 (`~/Library/Arduino15/packages/esp32/tools/esp32s3-libs/3.3.12`)
ships, for the S3, with nothing to install:
- `esp_new_jpeg` (`libesp_new_jpeg.a`, `include/espressif__esp_new_jpeg/include/esp_jpeg_dec.h`):
  output `JPEG_PIXEL_FORMAT_RGB565_LE/BE`, `block_enable` = 8 or 16 rows per call (width and
  height multiples of 8; 240 is), output buffer 16-byte aligned (`jpeg_calloc_align`).
  Baseline JPEG only.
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
- `STREAM:STATS` → `OK STREAM:STATS:<frames>:<dropped>:<rx_us>:<dec_us>:<lcd_us>` (averages
  of the last 32 frames in µs; for the benchmarks).
- Flow control is the `OK J` itself: the board reads the next frame only after it has drawn
  the current one, so at most one frame waits in the USB receive buffer while one is decoded.
  Dropping old frames (latest wins) is the sender's job: the server and clients send their
  newest picture, never a queue.
- v2 tile commands (`STREAM:<x>:<y>:<w>:<h>:<enc>:<n>:<adler32>`) keep working unchanged.

Mac side (server, `core/aiface`):
- `POST /stream/frame` with `Content-Type: image/jpeg`: body ≤ 32768 bytes, must be baseline
  (SOF0) 240×240; otherwise 400 without ending the stream. The reply comes when the board
  has **taken** the frame (`OK J`), not drawn it. Raw bodies (`application/octet-stream`,
  115200 bytes) keep the v1 tile path.
- After a JPEG frame the server forgets its last picture (`stream_last = None`), so the next
  raw picture goes whole and lossless (no JPEG traces left on still parts of the screen).
- `/stream/info`: `api: 2`, `formats: ["rgb565le", "jpeg"]` (`"jpeg"` only when the board
  answered `STREAM:CAPS`), `jpeg_max_bytes: 32768`. API version 1 clients keep working.

Mac app (Swift):
- Screen lens and the streaming test window choose per frame: raw tiles when few tiles
  changed, JPEG when many did. Start values: JPEG after 2 frames with > 40% of the visible
  tiles changed, back to raw after 15 frames with < 10%. Stage 6 tunes them.
- JPEG via ImageIO (`kCGImageDestinationLossyCompressionQuality`), baseline, aiming at
  ≤ 12 KB per frame: quality starts at 0.6 and moves by 0.05 per frame toward the target.

## Stages (one TODO each, in order)

1. Measure Mac→board USB receive (bench sketch, no ack): `HWCDC` vs IDF driver.
2. Measure on the board: JPEG decode (esp_new_jpeg, full and block mode, 4:2:0 / 4:4:4)
   and LCD write time (Adafruit `drawRGBBitmap` vs `writePixels`), also while USB receives.
3. Firmware: `STREAM:CAPS`, `STREAM:J`, `STREAM:STATS`, receive path chosen in stage 1,
   strip decode + draw. Simulator tests.
4. Server: JPEG frames, capability probe, API v2 doc, Python tests.
5. App and tools: Swift JPEG + hybrid rule; `tools/stream_example.py --jpeg` with ffmpeg
   MJPEG input and latest-wins.
6. On the board: flash, run the benchmarks, tune, record fps.
7. 60 fps: decode and LCD write overlapped with `esp_lcd` DMA (stream screen only).

## Decisions

- Board and wiring stay as they are. No Wi-Fi, no TinyUSB vendor interface (risk to the
  upload/reset path; only reconsider if stage 1 shows Serial/JTAG below 300 KB/s).
- One loop task keeps decoding and drawing; "background receive" is the USB interrupt
  filling a receive buffer (≥ 40 KB, enough for one waiting frame). No second task that
  parses commands (photo upload commands read their payload inside the command handler).
- Tearing: the module has no TE pin. Checked by eye in stage 6; not fixable in software.
- Video stays a stream: AI faces chosen meanwhile still show only after the stream ends.

## Measurements

| What | Result | Stage, date |
|---|---|---|
| v2 full-change video | 1.9 fps, ~190 KB/s, ~100 KB/frame | 2026-11-29 |
| JPEG size, ffmpeg mjpeg 4:2:0 q 8→4, 240×240 | mandelbrot 7.4–11.2 KB, noise 14.4–26.1 KB | 2026-11-29 |
| USB receive, HWCDC, no ack | – | 1 |
| USB receive, IDF usb_serial_jtag driver | – | 1 |
| JPEG decode 240×240 (p50 / p99) | – | 2 |
| LCD write 240×240 | – | 2 |
| v3 fps, mandelbrot / noise / screen lens | – | 6 |
| v3 60 fps attempt | – | 7 |
