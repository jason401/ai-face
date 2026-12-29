# AI Face

**A little face for your AI.** AI Face is a free, open-source macOS menu bar app with 78 animated expressions. Choose a face yourself or let a connected AI choose one through local MCP. An optional 240×240 round ESP32 display brings the face, a clock, a campfire and more to your desk.

[Download](https://github.com/jason401/ai-face/releases/latest) · [Install](docs/INSTALL_RELEASE.md) · [User guide](docs/USER_GUIDE.md) · [What's new](docs/WHATS_NEW.md) · [Streaming API](docs/STREAMING_API.md)

## Get started

1. Get `AI-Face-2.2.0-source.zip` from the [latest GitHub release](https://github.com/jason401/ai-face/releases/latest).
2. On macOS 13 or later, install Xcode Command Line Tools with `xcode-select --install` if needed. Extract the ZIP, then double-click **Install AI Face.command**. The installer downloads the tagged source, builds AI Face and signs it locally on your Mac. See the [installation guide](docs/INSTALL_RELEASE.md) for macOS prompts and upgrading from 2.1.0.
3. Open the menu bar face and choose **Settings → AI** to connect Claude desktop, Claude Code, Codex or AI Illuminati. Follow the instruction next to **Registered** for that app. On a new Mac, enable **ai-face** once in **AI Illuminati → Settings → MCP**. For other local MCP apps, use **Connect another app…**. See the [user guide](docs/USER_GUIDE.md#ai-connections).

The GitHub download is the starting point. Once installed, choose **Settings → General → Updates** to check for and install a newer build on the **Stable** channel. **Beta (main, for testing)** follows development. This README describes the main branch and marks features that currently require Beta.

## What you can do on the Mac

- **Youngil (Beta).** New and upgrading 2D installations start with Youngil. The panel and JPEG-streaming LCD share an animated character that explores, naps and greets you when you return. The menu bar shows his head. Choose **Settings → Appearance → 2D character** to switch back to Classic. The one-time switch leaves 3D users and subsequent choices alone. [How it works](docs/YOUNGIL.md)

- **Use the face.** Pick from 78 animated expressions, choose a color or monochrome menu bar display, and use the panel to start a timer or manage shared folders. Click the color dot next to an app in **Settings → AI → Connected apps** to choose its color for Youngil’s cap or the Classic ring.
- **See expression history.** Browse day, week, month or year. Optionally combine history across your Macs using iCloud Drive. History records the time, expression and who picked it.
- **Transcribe a meeting or call.** On macOS 14.2 or later, turn system audio and microphone input into Markdown on your Mac after everyone agrees. See [Transcribe setup](docs/USER_GUIDE.md#transcribe-text-only).
- **Choose what connected AIs can access.** Like Notion's or Google's MCP servers: each connected app has its own revocable key, and which AI may use which tool is set in that app. In AI Face, Calendar, Mail, Messages, WhatsApp and KakaoTalk, shared folders and saved transcripts each have one switch and their own choices; calendar writing has its own switch, and so have mail writing (off, drafts only, or send from the accounts and apps you pick, with fixed limits) and mail organizing (mark, move, archive, Trash, never deleting for good; logged and undoable).
- **Keep a MacBook awake for a limited time.** Optional setup enables manual and authorized AI requests with a deadline and battery and temperature safeguards.

The interface supports English and Korean.

## What you can show on the round display

Use a Seeed XIAO ESP32S3 and GC9A01 round SPI LCD. A compatible CST816 touch panel adds swipes between the face, campfire and clock. See [board setup and firmware](docs/USER_GUIDE.md#optional-board-and-firmware).

| Mode | What it shows |
| --- | --- |
| Face, clock and photos | AI or manual expressions, ten clock designs and your selected photos or slideshow. |
| Weather-aware campfire | Daylight, clouds, rain, snow, fog and wind based on a selected city. |
| Local video | Play compatible MP4/MOV files from the panel. Choose Fit or Fill. Optional sound plays on the Mac. |
| Screen capture | Send a movable screen region from the built-in Streaming test. Requires macOS Screen Recording permission. |
| YouTube video **(Beta)** | Paste a link to a public recording or supported HLS livestream. Optional sound plays on the Mac. Requires playback tools. |
| 3D face | A 3D head with the current expression, rendered on the Mac and streamed to the board; it blinks, glances and moves by itself between expressions. Pick the round face, Youngil (a cartoon monkey) or a VRM anime character (VRoid sample, Seed-san), downloaded on first use. Requires macOS 15. |
| Other apps | Send frames from same-Mac apps through the [local Streaming API](docs/STREAMING_API.md). |

Update the board firmware from **Settings → Appearance → Board → Details… → Update firmware** to enable newer streaming features. JPEG-capable firmware improves video throughput. The [user guide](docs/USER_GUIDE.md#local-video) covers file formats, playback controls and YouTube setup.

![Firmware-rendered previews of weather scenes in the round campfire display](docs/images/campfire-weather.png)

## Privacy and permissions

- AI Face needs macOS permissions only for features that use them. On Beta, **Settings → General → Permissions** lists the relevant permissions and opens their System Settings pages.
- Transcribe processes audio on the Mac and saves text to `~/Meetings` by default. It keeps audio in memory and creates no audio file. You can choose a different destination.
- Messages is read-only and requires **Full Disk Access** for AI Face, which also applies to its child processes. Contacts is optional for displaying names. You can hide chats and use the default masking for common codes and links. See [Messages permissions and limits](docs/USER_GUIDE.md#messages-read-only).
- KakaoTalk reading is read-only, off by default and uses **Accessibility** for AI Face; it reads what KakaoTalk shows, never its data files. Mirroring (Settings → Mirroring, off by default) connects only Macs on your own Tailscale account. See [KakaoTalk](docs/USER_GUIDE.md#kakaotalk-read-only) and [Mirroring](docs/MIRRORING.md).
- Content returned by an optional MCP tool becomes part of the connected AI conversation. The AI provider's data handling applies to that conversation.
- Settings, photos and expression history are stored under `~/Library/Application Support/AI Face/`. iCloud Drive history sync is opt-in and includes the Mac’s network name for the device list. Weather lookups send the selected city's coordinates to [Open-Meteo](https://open-meteo.com/). YouTube playback contacts YouTube.
- The app server listens on `127.0.0.1`. Writes and access to optional data integrations require a runtime token. Some local reads, including photos and expression history, are available to other processes on the Mac. Keep the server on the local machine.

## Build from source

For development, clone the repository and run the following from its root:

```sh
zsh tools/setup_signing.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests
bash tools/firmware_sim/run.sh
zsh tools/build_app.sh --stage
```

The staged build uses the **AI Face Local Signing** identity in your login keychain. Keep its private key on your Mac. See [release maintenance](docs/RELEASING.md) for source packaging and release verification.

## Expression gallery

[English preview](docs/faces-en.png) · [Korean preview](docs/faces-ko.png) · [Ten board clock designs](docs/images/clock-designs.png)

<details>
<summary>Show the expression gallery</summary>

![78 expression previews rendered from the firmware](docs/faces-en.png)

</details>

## License

Copyright © 2026 jason401. Project-owned material is available under the [MIT License](LICENSE). External components retain their own licenses. See [third-party notices](THIRD_PARTY_NOTICES.md).

Developed with assistance from Claude and ChatGPT/Codex for implementation, testing and documentation.
