# Board streaming design and measurements

The round 240×240 display accepts RGB565 tiles and, on supported firmware, full JPEG frames. This page describes how those paths work and records representative board measurements. Use [Streaming API](STREAMING_API.md) for the current client contract.

## Firmware

- **Raw RGB565.** The server diffs 16×16 tiles and sends only changes within the visible circle. This suits text, counters and small animations. When most tiles change, USB transfer and command acknowledgments dominate.
- **JPEG.** The board accepts a whole 240×240 baseline 4:2:0 JPEG, up to 32 KiB. It acknowledges receipt before decoding, allowing the host to send the next frame while the board draws the current one.
- **LCD transfers.** The decoder works in row strips. Firmware with SPI DMA overlaps decoding and LCD writes where it can. Frame size, image detail, USB throughput and LCD work all affect the rate.
- **Recovery.** The host can use raw frames if the board reports no JPEG support. A refused or lost JPEG can be followed by the next frame. When returning to raw mode after JPEG, the first raw frame refreshes the screen.

## Mac app

The built-in drawing test, Screen mode, video player and virtual monitor use the same board streaming service. The app prefers JPEG for busy frames when the board advertises it. The server accepts the current frame and the app keeps the newest frame while it waits for an acknowledgment. Live playback can drop late frames instead of building up a queue. Small changes can use raw tiles. The board is shared by one source at a time.

See the [user guide](USER_GUIDE.md#optional-board-and-firmware) for modes and controls and the [API](STREAMING_API.md#jpeg-pictures) for frame formatting and fallback.

## Board measurements

These runs used a Seeed XIAO ESP32-S3 and GC9A01 240×240 display. Counts and rates describe the measured content and firmware.

| Input | Result |
| --- | --- |
| Full-frame changing raw tiles, pre-JPEG path | 1.9 fps at about 190 KB/s. |
| Synthetic Mandelbrot, JPEG, 30 fps input | All 240 frames drawn at each of three tested quality settings. |
| Grayscale noise, JPEG, 30 fps input | All 900 frames drawn at the tested lower-quality setting, averaging 16.12 KB per frame. |
| Screen region with localized motion | 29.42 fps in the board test. |
| Synthetic Mandelbrot, JPEG with SPI DMA, 60 fps input | 58.67–59.49 fps across the tested settings. |

### Local video

A generated 720p H.264 clip at 30 fps sent **1,860 of 1,860 frames** to the LCD, or **29.94 fps** over 62.13 seconds. The playback benchmark exercised the app’s video controller and stream encoder through the physical board. Rates vary with the source codec, resolution, scene and host. The measurement applies to that local file. YouTube and virtual monitor modes have separate capture and decode paths.

Developer tools are under [tools/stream_bench](../tools/stream_bench). Use generated images or video for benchmarks. Run the firmware benches only on a disposable test setup: some replace the sketch temporarily.
