# What's new in AI Face

Changes since the [v2.2.0 source installation release](https://github.com/jason401/ai-face/releases/tag/v2.2.0). Install from GitHub Releases, then update from **Settings → General → Updates**.

## Available on Beta (main)

- **AI permissions like Notion and Google.** Settings → AI → **Connected apps**: each app gets its own key, and Disconnect stops it from its next request. Which AI may use which tool is now set in each app (Codex and Claude Code get matching rules when you connect); AI Face keeps one switch per feature, the data choices and the rules no AI can break. The per-AI checkboxes are gone; calendar writing is one switch. Old per-AI limits carry over, so updating never widens access. A disconnected app shows AI Face as failed with the reason, and the settings files holding a key are readable only by you. See [AI connections](USER_GUIDE.md#ai-connections).
- **Any local MCP app, the same way.** Claude desktop, Codex, Claude Code and AI Illuminati have their own Connect button (AI Illuminati gets the same `mcpServers` entry as Claude desktop); every other app uses **Connect another app…** (key in `env`, sky blue ring). Existing connections keep their key.
- **Mail: all mailboxes and writing.** Settings → AI → Mail → **Read all mailboxes** (off by default) lets AIs read Sent, Drafts, Archive, Junk, Trash, folders, Gmail labels and archived Gmail mail when they ask for them (one line per message with all its labels; ids stay the same after a restart). **AI may write** (off by default): **Drafts only** opens a Mail compose window you send yourself; **Send** lets the apps and accounts you pick send, with limits AI Face always keeps (10 recipients, no bcc or attachments, 10 an hour), a notification and a log per send. See [Mail](USER_GUIDE.md#mail).
- **Mail: organizing.** **AI may organize mail** (off by default) lets the apps and accounts you pick mark mail read or flagged, move it to another mailbox or Gmail label, archive it or move it to Trash (never deleted for good), at most 20 emails a call and 100 an hour, each call logged with a notification and an **Undo**. The copy Exchange keeps in Drafts of every email AI Face writes now goes to Deleted Items (logged, undoable). See [Mail](USER_GUIDE.md#mail).
- **WhatsApp for the AIs (read only).** Settings → AI → WhatsApp, off by default, used like Messages. See [WhatsApp](USER_GUIDE.md#whatsapp-read-only).
- **KakaoTalk for the AIs (read only).** Settings → AI → KakaoTalk lets the AIs you pick read the room list and open rooms through Accessibility, with per-room switches (Turn all on / off, and new rooms closed to the AIs if you choose), group and code masking, and an off-by-default switch for opening closed rooms. See [KakaoTalk](USER_GUIDE.md#kakaotalk-read-only).
- **Mirroring.** A new Settings tab: one Mac shares its KakaoTalk windows, another views and uses them over Tailscale. Off by default. See [Mirroring](MIRRORING.md).
- **YouTube on the board.** The same Video button handles local files and YouTube links. Paste a single public video URL with ⌘V or **Paste Link**. Long links wrap. Play recorded videos and supported public HLS livestreams. The speaker button controls playback sound on the Mac. You need yt-dlp, FFmpeg and a supported JavaScript runtime. See [setup and limits](USER_GUIDE.md#youtube-video).
- **Youngil by default.** This update switches 2D users to Youngil once. To keep Classic, select it again in Settings → Appearance → 2D character. 3D settings stay unchanged. Youngil now plays between commands, sleeps with Mac inactivity and waves when you return.
- **Youngil framing.** Click the person icon below Video to switch between full body and an upper-body close-up on the LCD and panel. Youngil’s cap alone shows which app picked the expression.
- **3D face.** Turn on **Settings → Appearance → 3D face** to keep a 3D face on the board. Expressions change smoothly, and between them it breathes, blinks, glances around and now and then looks aside, tilts or nods by itself. It stays on until you turn it off. Requires macOS 15. See [3D face](USER_GUIDE.md#3d-face). The board monitor (virtual display) is removed.
- **Centralized macOS permissions.** The General tab lists permissions used by screen capture, Transcribe, Calendar, Mail, Messages and folders, with controls for opening the corresponding System Settings page.

## Available through the Stable in-app update

### Menu bar and updates

- A single hover or click panel brings together the expression picker, timer, clock, campfire, Transcribe and shared folders. Drag a folder anywhere to reveal the drop panel. Click to pin the full panel.
- **Settings** and **Quit** share the bottom row. The available update or installation progress appears directly above them. A failed installation offers a retry.
- **Stable** is the default update channel. **Beta (main, for testing)** follows development. Once you choose to install, AI Face prepares the update while you work and waits to replace the app while a supported activity is active.

### Transcribe, Messages and AI controls

- **Transcribe** turns system audio and microphone input into time-stamped Markdown on the Mac. It needs macOS 14.2 or later and everyone’s agreement. Audio stays in memory. Choose the save folder and open it from the app. Optionally let selected AIs list, search and read the saved transcripts.
- **Messages** lets selected AIs list, read and search Messages (iMessage, SMS and RCS) on this Mac. Full Disk Access is required and Contacts is optional for name lookup. It supports hidden chats, an option to omit groups, and default masking for common verification codes and links. See [permissions and limits](USER_GUIDE.md#messages-read-only).
- **AI settings** give Calendar, Mail, Messages, shared folders and transcripts their own access switches and detailed controls. Keep awake appears in the panel once it is set up.
- **Mail** reuses a recent inbox listing in memory, refreshes it in the background under the documented conditions, and bounds the wait for a message body.

### Round display

- **Local video** plays compatible MP4 and MOV files. Pause, resume, stop, and choose Fit or Fill from the menu bar. Sound can play on the Mac.
- **Screen mode** in the Streaming test window captures the area inside a movable, resizable ring. It can follow the pointer. The test window also includes a drawing pad.
- **Streaming API v2** supports JPEG frames alongside the existing raw RGB565 format. Apps take turns using a session and lease. See the [API guide](STREAMING_API.md) and [firmware measurements](STREAMING_V3.md).
- **Campfire weather** reduces background polling and reuses render colors.

### History

- Optional **iCloud Drive sync** combines expression history from your Macs using the same account. View All devices, This Mac or an individual device. Your Mac can keep recording offline.
- The history chart comes before the owner breakdown. Large counts stay on one line, and the Stance category uses silver to distinguish it from Calm & rest.

Features involving the round display require compatible hardware and firmware. See [board setup](USER_GUIDE.md#optional-board-and-firmware).
