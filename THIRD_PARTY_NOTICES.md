# Third-party components and asset provenance

The project's MIT license covers material the project owns; it does not replace any third-party license. No vendored third-party library implementation or font file was found in the tracked tree. This inventory describes referenced dependencies, not a complete bill of materials for a future compiled distribution.

## Desktop app and development tools

| Component | Use | License / source |
| --- | --- | --- |
| Python 3 | External runtime; app code uses the standard library | [PSF license and bundled notices](https://docs.python.org/3/license.html) |
| Apple Cocoa, SwiftUI, ServiceManagement, EventKit | macOS system frameworks; not copied into this repository | Apple platform / SDK terms; not relicensed under MIT |
| Pillow | Optional icon and face-preview generation | [MIT-CMU](https://github.com/python-pillow/Pillow/blob/main/LICENSE) |

Python, SDKs and Pillow are not bundled library distributions in this source tree. If a later installer embeds a runtime or its dependencies, retain the notices for the exact versions and their transitive dependencies. The current app uses externally installed Python.

## Ported code: kakaotalk-ax

`app/macos/KakaoRows.swift`, `KakaoAX.swift`, `Kakao.swift` and `tools/tests/kakao_check/main.swift` port the
KakaoTalk accessibility reading rules and test fixtures of [kakaotalk-ax](https://github.com/HyunSeob/kakaotalk-ax)
(commit f94b185, `src/macos_rows.rs`, `src/ax_core.rs`, `src/macos_live.rs`, `src/macos_ax_logic.rs`,
`tests/message_rows.rs`) from Rust to Swift. Its license:

```text
MIT License

Copyright (c) 2026 HyunSeob Lee

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Optional transcription and video tools

The setup command for Transcribe installs whisper.cpp and downloads the speech and voice activity models on the user’s Mac, or, when Cohere Transcribe 2 is chosen as the model, downloads a pinned CrispASR release and the Cohere Transcribe 2 GGUF model (both checked by SHA-256). YouTube playback uses separately installed executables. These optional tools and models are outside the source installation archive.

| Component | Use | Upstream license or source |
| --- | --- | --- |
| whisper.cpp | Local speech-to-text executable | [MIT license](https://github.com/ggml-org/whisper.cpp/blob/master/LICENSE) |
| Whisper large-v3-turbo, quantized GGML model | Transcribe speech model | [OpenAI Whisper license](https://github.com/openai/whisper/blob/main/LICENSE) and [GGML distribution](https://huggingface.co/ggerganov/whisper.cpp) |
| Silero VAD | Detects speech in captured audio | [MIT license](https://github.com/snakers4/silero-vad/blob/master/LICENSE) and [GGML distribution](https://huggingface.co/ggml-org/whisper-vad) |
| CrispASR (macOS arm64 release) | Local speech-to-text server for Cohere Transcribe 2 | [MIT license](https://github.com/CrispStrobe/CrispASR/blob/main/LICENSE); its bundled notices ship as `THIRD_PARTY_NOTICES.txt` in the installed folder |
| Cohere Transcribe 2, Q8_0 GGUF model | Optional Transcribe speech model | [Apache License 2.0](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) and [GGUF distribution](https://huggingface.co/cstr/cohere-transcribe-2.0-GGUF) |
| yt-dlp | Resolves public YouTube media | [Upstream license and distribution notes](https://github.com/yt-dlp/yt-dlp#license) |
| FFmpeg | Decodes YouTube video | [FFmpeg license terms](https://ffmpeg.org/legal.html), which depend on build configuration |
| Deno or Node.js | Optional JavaScript runtime used by yt-dlp | [Deno source and notices](https://github.com/denoland/deno) or [Node.js license and notices](https://github.com/nodejs/node/blob/main/LICENSE) |

## Optional 3D face characters

Picking a VRM character for the 3D face downloads its model once from the authors' repository into `~/Library/Application Support/AI Face/Characters`, checked by SHA-256. The models are not in this repository or the app.

| Character | File | License / source |
| --- | --- | --- |
| VRoid sample | `VRM1_Constraint_Twist_Sample.vrm`, (c) 2022 pixiv Inc. | [VRM Public License 1.0](https://vrm.dev/licenses/1.0/) as set in the model (redistribution and modification allowed, credit not required); [pixiv/three-vrm](https://github.com/pixiv/three-vrm/tree/dev/packages/three-vrm/examples/models) |
| Seed-san | `Seed-san.vrm`, (c) VirtualCast, Inc. | [VRM Public License 1.0](https://vrm.dev/licenses/1.0/) as set in the model (redistribution and modification allowed, **credit required**); [vrm-c/vrm-specification](https://github.com/vrm-c/vrm-specification/tree/master/samples/Seed-san) |

Open-Meteo supplies weather and geocoding data over the network. See [weather data attribution](docs/USER_GUIDE.md#weather-aware-campfire).

## Fonts and images

- `tools/make_icon.py` procedurally draws `app/macos/Resources/AppIcon.png`; no downloaded icon or photo input is referenced.
- `tools/make_preview.py` renders the project firmware into `docs/faces-en.png` and `docs/faces-ko.png`. These are expression preview sheets, not screenshots of personal conversations or mail.
- The preview script uses **DejaVu Sans** ([Bitstream Vera / DejaVu notices](https://dejavu-fonts.github.io/License.html)) and **Noto Sans CJK** ([SIL Open Font License 1.1](https://github.com/notofonts/noto-cjk/blob/main/Sans/LICENSE)). Only rasterized output is tracked; font binaries are not included. Do not relicense or bundle the font software as MIT. Noto's OFL explicitly excludes documents created using the fonts from its font-license requirement.

## Optional ESP32 firmware

These dependencies are installed separately by the Arduino toolchain. They are not included as library source or compiled firmware in the tracked repository.

| Component | Upstream license / notice |
| --- | --- |
| Adafruit GFX | [BSD notice](https://github.com/adafruit/Adafruit-GFX-Library/blob/master/license.txt), copyright Adafruit Industries |
| Adafruit GC9A01A | [BSD statement](https://github.com/adafruit/Adafruit_GC9A01A/blob/main/README.md) and [source notice](https://github.com/adafruit/Adafruit_GC9A01A/blob/main/Adafruit_GC9A01A.cpp); Limor Fried/Ladyada for Adafruit Industries, GC9A01A adaptation by Phil “PaintYourDragon” Burgess |
| Adafruit BusIO (transitive dependency) | [MIT](https://github.com/adafruit/Adafruit_BusIO/blob/master/LICENSE) |
| Arduino-ESP32 core | [LGPL-2.1-or-later declaration](https://github.com/espressif/arduino-esp32/blob/master/package.json); included SDK components have their own notices |

Keeping project-owned sources MIT does not remove the firmware dependencies' obligations. Before publishing compiled `.bin` files, inventory the exact core, ESP-IDF, libraries and transitive components; provide their required notices, corresponding source and any relinking materials required by the applicable licenses. GitHub Releases distribute source installation packages.

Claude, ChatGPT, Codex, Apple and other product names remain their owners' trademarks. This project is not affiliated with or endorsed by those companies.
