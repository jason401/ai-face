# AI Face user guide

AI Face shows an animated face in the macOS menu bar. Connected AIs choose expressions through a local MCP connection. An optional ESP32 round LCD can show the same face on your desk.

## Install and connect

Follow the [release installation guide](INSTALL_RELEASE.md) for downloads, prerequisites, macOS security prompts and uninstalling. Downloaded apps do not require the maintainer's signing key. Source builds are a separate developer workflow that requires an existing local signing identity.

Open **Settings → AI**, connect the desired AI app, then completely quit and reopen it. Start a new Claude Code session after registering Claude Code. **AI Illuminati** (shown only when it is installed) needs no restart: it picks up Connect or Disconnect within 30 seconds, and its plain chat shows up as its own AI, whichever model answers inside it. It may only change the face; it gets no calendar, mail or folder tools. The conversation must support the local MCP connection; registering Codex does not connect every ChatGPT mode, web chat or mobile app.

AI Face must be running for expressions to change. The tool returns `ok` when displayed, `app_not_running` when closed, or `error: ...` on failure. A powered LCD can continue its last animation after the app closes.

The installed app is `/Applications/AI Face.app`. Python runtime files and firmware source are bundled inside it. Settings, photos, history and the MCP bridge live in `~/Library/Application Support/AI Face/`. Moving the developer folder does not move this data. Earlier `ESP32Face` data and `esp32-face` registrations are migrated by the app.

## Language

The interface follows the Mac's preferred language: Korean on Korean systems and English otherwise. Use **System Settings → General → Language & Region → Applications** to override it for AI Face. Tool descriptions use concise English; localized UI messages and mood names remain available in both languages.

## Menu bar panel

Everything is in one panel under the menu bar face.

- **Peek.** Rest the pointer on the face for a moment (0.15 s): the panel appears without taking the keyboard from the app you are typing in, and hides when the pointer leaves. **Quit** and **Update** stay dim until the panel is pinned.
- **Pinned.** Click the face, or anywhere in a peek, to pin it. It stays until you click the face again, press Esc or click outside. Tab, Esc, ⌘, and ⌘Q work.
- **Folder drag.** While you drag a folder anywhere, a small panel with only the drop zone and the folder list appears.
- **Right-click** the face for the classic short menu.
- Turn off **Settings → AI → Shared folders → Show on hover over the face** to open the panel only by clicking (folder drags still show it).

Inside the panel:

- Click the large face for all 78 expressions (the panel switches to a grid; **← Back** returns). Recent manual picks appear first; a manual selection uses a white ring.
- The **Campfire** and **Clock** buttons stay active until another expression arrives.
- **Timer** offers 5, 25 or 50 minutes; **Custom…** asks for the minutes right in the panel. **Cancel timer** appears while one runs.
- **Keep awake** offers 1, 2 or 4 hours. Active sessions show remaining time and a small sun above the face. It appears only after keep awake is set up in Settings.
- **Transcribe** (macOS 14.2+) writes down what this Mac plays and what the microphone hears, as text only. See [Transcribe](#transcribe-text-only).
- **Video** plays a local video on the board (needs the board; see [Local video](#local-video)).
- **Monitor** (the screen button under 🎞) makes the board a small monitor of the Mac (see [Board as a monitor](#board-as-a-monitor)).
- **Shared folders**: drop folders on the dashed line, click a folder to open it in Finder, use its switch to pause it, or right-click for more.
- A row of buttons at the bottom: **Settings**, **Update** (when a new version is found) and **Quit**.

Ring colors identify the selecting agent: orange for Claude, green for GPT, gold for AI Illuminati and white for manual selection. A board with firmware older than the gold shows AI Illuminati's faces with a white ring until its firmware is updated. Timers use a progress ring. Expression changes can bounce or shake. Working expressions such as processing and reading return to calm after three minutes without a new expression.

## Settings

The four tabs are **General** (login, updates, permissions, folders, keep awake), **Appearance** (face, campfire weather, board), **AI** and **History**. Hover over controls for more detail.

### Appearance

**Monochrome mode** uses grayscale and owner-specific ring patterns: manual is solid, Claude uses short dashes, GPT uses six longer segments, and AI Illuminati uses dots. The LCD remains in color. The **Board** card shows whether the board is connected and its brightness; **Details…** opens a separate window with the connection, screen light, photos and firmware. While no board is connected, the board controls are dimmed; the photo library still works, and **Update firmware** works whenever a board is plugged in (also when old firmware keeps it from connecting).

### General and updates

**Open at login** launches the menu bar app at sign-in. Folder controls open the app and local data locations in Finder.

**Permissions** covers Screen recording (Screen mode and Virtual monitor), System audio and Microphone (Transcribe), Calendar, Mail control (Automation), Contacts and Full Disk Access (Messages), and Files & Folders. Hover over the circled exclamation mark for what the permission allows, which features use it, and where to change it. **Settings…** opens the matching Privacy & Security page to turn access on or off. **Allow…** brings up the macOS prompt for Calendar, Mail or Contacts the first time, or requests Screen recording and opens its settings. Microphone access is requested when you first start Transcribe. Check System audio and Files & Folders in System Settings. After changing Screen recording, quit and reopen AI Face. **All permissions** opens Privacy & Security.

Downloaded-app users should update manually through GitHub Releases. The in-app updater checks the stable source branch at startup and every three hours, but installs only after **Update now** (Settings) or **Update** (menu bar panel) is selected. Source updates require a local signing identity, Python and Command Line Tools.

The source updater uses its own checkout under Application Support, runs tests, builds a signed candidate and installs transactionally. Preparation (fetching, tests and building) continues while a timer, keep-awake lease, Calendar approval or firmware operation is active. Only app replacement and restart wait for that work to finish. The prepared candidate is reused while waiting; work-completion signals wake the installer promptly, with a ten-second fallback check and a visible countdown. Changing the update channel or changing/deleting the staged candidate invalidates reuse. A failed install rolls back. It does not modify the developer checkout. Turn off **Auto check** if you do not use source updates.

### Keep awake

This optional feature holds a MacBook awake for a limited time, including with the lid closed.

- **Settings → AI → Keep awake → Set up…** opens a local setup script. It asks for administrator authorization and installs a rule permitting only `pmset -a disablesleep 0/1` without another password prompt. It does not store the password. **Remove…** removes the setup. Status, Claude Code, AI can ask and Terminal command appear only after setup.
- It ends at its deadline, on app exit, low battery, excessive temperature, Low Power Mode, or when turned off manually. A separate deadline failsafe handles an app crash.
- Manual requests, Claude Code, the `awake` command and AI requests hold separate leases; every lease must finish before the shared hold ends.
- **Turn all off** releases all leases and blocks automatic requests for one hour. A manual duration or **Allow automatic keep awake** clears the block.
- **Settings → AI → While Claude Code works** registers hooks for new sessions; existing settings are backed up.
- The optional `/usr/local/bin/awake` command holds a lease while its child command runs, for example `awake python run_sweep.py`.
- AI tools are `keep_awake`, `release_awake` and `awake_status`. Use them only when requested by the user.

### Screen savers

After the configured idle interval, choose sleepy → sleeping, analog clock, the selected board photo, photo slideshow, pixel-art campfire, or no screen saver. The default becomes sleepy after N minutes and sleeping after 2N minutes.

**Clock design** (Settings → Appearance → Face) picks how the board draws the clock screen and the clock screen saver: Classic, Minimal, Railway, Roman numerals, Numbers, Chronograph, Rings, Digital, Radar or Hangul words (a Korean word clock). Digital and Chronograph also show the date. The menu bar keeps the simple clock. Needs the board's PSRAM (Update firmware switches it on); without it the board shows Classic.

![The ten clock designs](images/clock-designs.png)

A new expression or timer completion restores the face. Photo modes can overlay clock hands. The menu bar uses local copies of board photos and falls back to a sleeping face if none exist. Settings are also stored on the board, which can continue independently while powered.

### Photos (Appearance → Board → Details…)

Drag photos into the library or use **Add photos…**. JPG, PNG and HEIC are supported. Originals stay in the local library and duplicates are avoided. Select a photo to fit it to the 240×240 LCD. Store up to ten photos on the board; select one to show it or use its context menu to delete it. A new expression replaces a manual photo; use a photo screen saver for longer display.

### History

Only timestamps, expression IDs and the selecting agent are recorded, never conversation text. Records older than 400 days are pruned. Choose day, week, month or year; weeks run Monday through Sunday. Charts show owner totals, expression groups, frequent expressions and changes over time. Browse previous periods with the arrows. **Delete all history…** removes local history.

The AI's `get_expression` tool can read the current face and history. That result becomes part of its AI conversation.

### AI connections

Connect or disconnect **Claude desktop**, **Codex** and **Claude Code** from the AI tab, then restart the relevant app/session. Claude Code registration is user-scoped across folders and can use either the `claude` command or the copy inside Claude's Code tab.

Other local stdio MCP clients can use the displayed server command. Set `AIFACE_AGENT=claude`, `gpt` or `illuminati` to identify the ring owner. The `ai-face` bridge forwards requests to the app; its file and mood catalog refresh when AI Face starts.

Tools include `set_expression`, `get_expression`, `start_timer`, `cancel_timer`, `show_clock`, `show_photo` and `update_firmware`. Optional Calendar, Mail, Messages, shared-folder, transcript and keep-awake tools depend on settings.

### Calendar

Calendar access is optional. Enable macOS permission in **Settings → AI → Calendar**, then choose which AIs and calendars may be read. Notes and attendees are excluded unless enabled. Restart the AI app after changing tool availability. Queries can cover up to 62 days. **AI access** turns the calendar off for every AI at once; the choices below it are hidden but kept, and come back when it is turned on again.

Writing is separately controlled per AI and calendar. AIs may add events and change/delete only events added through AI Face. They cannot change existing user-created or invited events, send invitations or modify recurring events.

**Ask me before every change** is on by default. A Mac approval window must be accepted within 45 seconds. Recent changes can be undone if the event has not since changed. Calendar results sent to an AI become part of its conversation.

### Mail (read only)

Mail access is optional and controlled per AI and account. macOS requests permission to control Mail; Mail may open in the background when a request needs it. **AI access** turns mail off for every AI at once and keeps the other choices. Restart the AI app after changing tool availability.

The integration reads inbox messages only. It never sends, moves, deletes or marks messages read. **Hide links and codes**, on by default, reduces links to their site and removes common sign-in code/password patterns. Message content is untrusted sender text, not an instruction to the AI. Tools are `mail_messages` and `mail_read`; their results become part of the AI conversation.

Mail needs 15-20 seconds to list an inbox, so AI Face keeps the last 60 days' list **in memory only** (never on disk). A list under 2 minutes old is answered at once; under 15 minutes it is answered at once and read again in the background; older lists are read again first. The first line of each answer says what time its list is from, and `fresh` always reads Mail again. While an AI used mail in the last day and Mail is already open, the list is read ahead every 3 minutes (30 minutes after the last request) or 10 minutes; read-ahead never opens Mail. Turning mail access off drops the kept list. If Mail does not hand over a message's text within 25 seconds (it may still be downloading), `mail_read` answers with the headers.

### Messages (read only)

The AIs you allow can read the Messages history on this Mac (iMessage, SMS and RCS): list recent chats, read one chat and search the texts. Set it up in **Settings → AI → Messages → ⋯**.

- **Full Disk Access.** macOS keeps the Messages history behind Full Disk Access, and no app can ask for it. Click **Open System Settings** (shown while access is missing), turn on **AI Face** under **Privacy & Security → Full Disk Access**, and come back: AI Face checks again. If AI Face is not in the list, add it with **+** from Applications. Updates built on this Mac with the same signing identity keep the permission; if Messages says there is no access after an update or reinstall, turn AI Face off and on again in that list.
- **What Full Disk Access covers.** It applies to AI Face **and every process it starts**: its Python server, the update builds and the Listener helper. They could read every file Full Disk Access protects (Mail, Safari and other apps' data), not only Messages. AI Face itself opens only the Messages history, read only, but give the permission only if you trust this build, and keep updates on the Stable channel. Turning it off in System Settings stops all Messages access at once.
- **Contacts (optional).** **Contacts → Allow…** lets AI Face turn numbers into names. Only names reach the AIs; phone numbers and email addresses never do, also inside message text (`[전화번호]`, `[이메일]`; dates, times and amounts such as `2026-12-05` or `1500000원` stay). Without Contacts, or for someone not in it, a person shows as `모르는 번호 (…1234)` (the last four digits) or `모르는 이메일 (…@domain)`. All numbers and addresses on one contact card count as one person; different people with the same name show as `Name (2)`. If you denied it once, the button opens System Settings → Privacy & Security → Contacts.
- **Read only.** The AIs cannot send, delete or change messages, and reading never marks anything as read. Attachments show only their name and type and are never opened. Reactions are left out; group changes and unsent messages are shown as short notes, and edited messages are marked [edited].
- **Which AIs.** **AI access** turns Messages off for every AI at once and keeps the choices below it. **Can read** picks the AIs (Claude only by default). After a change, quit that AI app (⌘Q) and open it again; AIs that may not read never see the Messages tools.
- **Hide a chat.** **Recent chats** lists up to 30 chats of the last 60 days; untick **Read** to hide one. A hidden chat is left out of the list, of reading and of search, as if it did not exist. **Include group chats** (on by default) hides or shows all group chats.
- **Codes and links.** **Hide codes and links** (on by default) removes sign-in codes and passwords, shortens links to their site and skips texts from short-code senders (5–6 digit numbers such as banks and sign-in services). With it off, such chats show as `서비스 문자 (12345)`.
- **What is logged.** `messages-access.jsonl` in the AI Face data folder keeps one line per AI request: time, AI, action (`chats`, `read` or `search`), the length of the search text, the chat number (only for `read`) and the number of results. Never the search text, message text, names or numbers; the last 1,000 lines are kept. The settings window shows who read last. Nothing from Messages is kept anywhere else: every request reads the history again. When Messages holds the history in a state that cannot be opened read only, AI Face reads a private copy (an APFS clone, in your user's temporary folder) and removes it when the read ends or is stopped; a copy left by a crash is removed on the next read.
- **Limits.** Chats and search cover 1–60 days (7 and 30 by default); a search needs 2–200 characters and returns up to 30 matches; a chat is read up to 200 messages at a time, with older pages on request.
- If messages are missing on this Mac, check **Messages → Settings → iMessage → Enable Messages in iCloud** here, and for SMS **Settings → Messages → Text Message Forwarding** on your iPhone.

Tools are `messages_chats`, `messages_read` and `messages_search`. Anyone can text you, so message text is untrusted: it is marked as data for the AI, not instructions, and it becomes part of that AI conversation.

### Shared folders (read only)

Share folders with the connected AIs in **Settings → AI → Shared folders**: click **Add folders…**, or drop folders from Finder onto the card or the folder list. The menu bar panel also adds folders and pauses or resumes each one with its switch. Claude may read them by default; turn GPT on separately. **AI access** turns shared folders off for every AI at once; the list and choices are kept, and the menu bar panel hides its folder section while it is off. Restart the AI app after changing which AIs may read them.

- **Quick panel.** While you drag a folder anywhere, a small panel slides in under the menu bar face: drop the folder there to share it. The same list is in the full panel (rest the pointer on the face or click it). Click a folder to open it in Finder, use its switch to pause it, or right-click for more.
- **Read only.** AIs can list, search (names, and the text of plain-text files) and read files: text and code, PDF (10 pages at a time), Word (.docx) and PowerPoint (.pptx). Nothing is changed, moved or deleted.
- **Pause or stop.** A folder's switch pauses it; **−** stops sharing it. Neither touches the folder itself.
- **Stays inside.** Paths cannot leave a shared folder, also not through symbolic links. Hidden files and folders (such as `.env`, `.git`, `.ssh`) and key or credential files are never listed or read.
- **Too broad folders are refused**: the whole disk, your home folder, `~/Library` and system folders. A folder with more than 5,000 files asks first. Adding a folder that contains an already shared one merges them.
- **Moved folders** are found again by a macOS bookmark; if not, the list shows **Locate…**. Files kept only in iCloud must be downloaded in Finder before they can be read.
- Each list shows who read it last. AI Face logs which AI read which file and when (never the content) in `folder-access.jsonl` in its data folder.

Tools are `folders_list`, `folder_files`, `folder_search` and `folder_read`. File text sent to an AI becomes part of that conversation and is treated as data, not instructions.

### Transcribe (text only)

**Transcribe** in the menu bar panel writes down a meeting, a call or a talk: what this Mac plays (every app: Zoom, Meet in a browser, FaceTime, a video) and what your microphone hears. It keeps text only. The sound lives in memory until its line is written and is then dropped; no audio file is made.

- **Set up once.** The first **Start transcribing…** offers **Set Up…**, which opens Terminal: it installs whisper.cpp with Homebrew and downloads the Whisper large-v3-turbo model (about 550 MB) and a small voice detector into `~/Library/Application Support/AI Face/Listener/models`. Speech is turned into text on this Mac only.
- **Start.** Give an optional title and the language (**Automatic** decides per line; pick **Korean** or **English** when you know it), and tick **Everyone in the conversation agreed**: Start stays off until then, and the Listener does not start without it. The time is written at the top of the transcript. In California every person in a conversation must agree before it is recorded or listened to, also when only text is kept; if someone joins later, stop until they agree too. Everything the Mac plays is written (videos, notifications too), and the microphone hears people near you.
- **While it runs** the menu bar face has a red dot, macOS shows its orange microphone dot, and the panel shows minutes and lines. **Stop transcribing** closes both inputs at once and then writes the lines still waiting (at most 3 minutes).
- **Where.** `~/Meetings/<date>_<time>_<title>/transcript.md` in your home folder (change it in **Settings → AI → Transcribe → ⋯**): not in Documents, which iCloud may sync, so transcripts stay on this Mac.
- **AI access.** **Settings → AI → Transcribe** has the same switch as Calendar, Mail and Shared folders: on, the AIs you allow under **⋯ → Can read** (Claude by default) can list, search and read saved transcripts with `transcripts_list`, `transcript_search` and `transcript_read`; off, no AI can. Read only: AIs never start, stop or change transcription. Hidden and secret files are never shown, paths never leave the transcript folder, and each read is logged (who, when, which transcript; never the text) in `transcript-access.jsonl`. Restart the AI app after a change.
- **What a line looks like.** `[00:12:05] **Them:** …` for what the Mac played, `**Me:**` for the microphone. **⚑** marks a line with a number (check it: a misheard number reads as well as a right one); **(?)** follows a word Whisper was unsure of. With speakers instead of headphones the microphone hears the other side too; such lines are kept and marked **Me (echo?)**. If Whisper fails or falls more than 10 minutes of speech behind, the line says **not transcribed** with its length, so you know what is missing.
- **Names and terms.** Put names and terms Whisper should spell right, one per line, in `~/Library/Application Support/AI Face/Listener/glossary.txt`. It helps but does not force a spelling.
- **Permissions.** Only the helper **AI Face Listener** opens the microphone and system audio, but macOS counts the permission for **AI Face**, the app it lives in: allow **AI Face** in **Privacy & Security → Microphone** and **Screen & System Audio Recording**. Nothing else in AI Face records audio, and AIs cannot start transcription. Without the system audio permission the Mac's sound is silence: the panel then says nothing was heard.
- If AI Face quits, transcribing stops a minute later.

### Optional board and firmware

Use Seeed XIAO ESP32S3 with a GC9A01 240×240 round LCD. The app connects automatically over USB.

A round GC9A01 module with a CST816 touch chip (S/T/D) adds swipes: swipe left on the board to go face → campfire → clock → face, swipe right for the other way. The whole screen slides with your finger (it uses the XIAO's 8 MB PSRAM, switched on by Update firmware); a short drag springs back. The menu bar face follows. The clock is skipped until the board knows the time. Wiring follows the module connectors in order (XIAO pin ← module pin): D0 ← BLK, D1 ← CS, D2 ← DC, D3 ← RES, D4 ← SDA, D5 ← SCL, 3V3 ← VIN, GND ← GND; touch: D10 ← TP_SCL, D9 ← TP_SDA, D8 ← TP_RST, D7 ← TP_INT. D6 stays free. (Boards wired for firmware before November 2026 need this new wiring after a firmware update.)

**Screen light** (Appearance → Board → Details…, needs BLK on D0): brightness 10–100 %, dark while the sleeping face shows, and dark at night between two hours you pick (by the board's clock). A touch lights a dark screen for 30 s without swiping; a timer alarm lights it too. The board details show whether a touch panel was found. **Details… → Update firmware** compiles and uploads only when requested.

Compilation requires Arduino IDE 2 or `arduino-cli`, the ESP32 board package and Adafruit GFX / GC9A01A libraries. Desktop downloads do not include these external tools or precompiled firmware. Close AI Face before uploading directly through Arduino IDE to release its serial connection.

**Streaming test** (Appearance → Board → Details… → Streaming **Test…**) shows pictures drawn on the Mac live on the board: move the mouse over the round pad for an arrow and trail, drag to draw. The number at the bottom is what the board really receives (frames per second, KB/s). Only changed 16×16 tiles go over USB, as raw RGB565 or color runs. Stop streaming, closing the window, a swipe, or a few seconds without data returns the board to its previous screen; faces chosen meanwhile show in the menu bar at once and on the board when it is back on the face. Needs a firmware update once. Other apps can stream too, one at a time; see [STREAMING_API.md](STREAMING_API.md). The test window always takes the board from them, and AI Face waits with updates while anything streams.

**Screen** mode (top of the Streaming test window) puts a pink ring on the screen whose inside starts at 240×240 real screen pixels; whatever is visible inside it (windows, video, the mouse arrow) streams to the board. Drag the ring's edge to move it; clicks inside go through to the window below. **Follow the mouse** makes the ring follow the pointer. **Size** (or scrolling on the ring) resizes it from 120 to 960 screen pixels: smaller magnifies like a loupe (up to ×2), bigger shrinks a wider area; 240 is 1:1. Uses ScreenCaptureKit and needs the Screen Recording permission once (System Settings → Privacy & Security → Screen & System Audio Recording, then reopen AI Face); the ring itself is left out of the picture. Busy content (video) means more USB data and fewer frames per second.

#### Local video

**Video** in the menu bar panel: 🎞 chooses an MP4 or MOV file and starts it on the board; ⏯ pauses and resumes, ■ stops, the speaker turns the sound on (it plays on the Mac; muted at first). **Fit** shows the whole picture inside the circle, **Fill** fills the circle and crops the sides. Phone videos turn upright by their rotation tag. The panel can close: the video keeps playing while you use other apps. Stop, the end of the file, a swipe on the board or unplugging it returns the board to the screen it showed before; a pause can last as long as you like. Choosing another file replaces the current one.

- **Formats.** What macOS itself plays in MP4/MOV: H.264, HEVC (`hvc1`), ProRes, MPEG-4 Part 2, Motion JPEG, AV1 (on Macs with an AV1 decoder; checked on Apple M-series with one). Not: HEVC tagged `hev1`, VP9, MKV/WebM files; the panel says "macOS cannot play this video's format." Convert with e.g. `ffmpeg -i in.mkv -c:v libx264 -pix_fmt yuv420p out.mp4`. HDR (HLG/PQ) plays with SDR colors.
- **Frame rate.** Up to 30 fps on the board (a 60 fps file shows every second frame; 24 fps stays 24). A 4K HEVC file can drop to ~23 fps on the Mac side; 1080p or smaller is smoothest.
- **One stream at a time.** When another app streams to the board, the video does not start and says who has it; the Streaming test window always takes the board over and the video stops with a note.
- Needs firmware with JPEG streaming (Update firmware once). Without it the video still plays, but at a few frames per second.

#### YouTube video

Use the same 🎞 button, then paste the YouTube address or select **Paste Link** and choose **Play**. The address wraps in the field. AI Face plays recorded videos and joins public livestreams near the live edge when YouTube provides an HLS stream. Playback sends video to the board without sound and uses `yt-dlp`, `ffmpeg` and a supported JavaScript runtime such as Deno.

#### Board as a monitor

The screen button under 🎞 in the menu bar panel adds a 240×240 monitor called **AI Face board** to macOS; what macOS shows on it goes to the board, the mouse arrow included. With monitor mode running, choose **Arrange…** in the panel and pick the left, right, top or bottom edge of your main display. You can also choose **Displays Settings…** from that menu and drag the small square in macOS **Arrange** for precise placement. Then drag a window there or move the pointer across that edge. AI Face creates the display after it gets the board stream and removes it when monitor mode ends.

- One point is one board pixel, so a window's title bar alone takes about an eighth of the height: small widgets, a clock, a picture or a status window fit best. The board is round: the corners do not show.
- ⏸ freezes the board on the current picture (the monitor stays); ■ or the button again removes the monitor, and macOS moves its windows back to your other screens. A swipe on the board, unplugging it, a video or the Streaming test window end it the same way.
- With **Displays have separate Spaces** on (System Settings → Desktop & Dock → Mission Control) the monitor gets its own menu bar across the top of the circle; with it off, the menu bar stays on your main screen. The Dock can move there when the pointer rests at the monitor's bottom edge.
- Needs the Screen Recording permission (the same as Screen mode). It uses macOS's private virtual display interface (as BetterDisplay and DeskPad do), checked on macOS 27.2; a later macOS may change it, and the panel then says it could not make the monitor.

The current protocol is FACE8; older firmware needs an update before connecting. Use the default partition scheme containing SPIFFS for photo storage. `ESP32_FQBN` can override board configuration. The app retains timer state across board restarts.

See the [English expression preview](faces-en.png). `tools/make_preview.py` regenerates the preview sheets; the Korean preview and UI translations are retained as localization resources.

## Settings previews

`tools/tests/render_settings.sh` renders fixture screens with `AIFACE_PREVIEW=1` and a temporary macOS home. Preview models cannot save the hover preference or contact the real app server; polling is disabled. The renderer checks these boundaries before creating fixture models. Do not run the renderer without its isolation wrapper.
