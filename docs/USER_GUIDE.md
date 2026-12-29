# AI Face user guide

AI Face shows an animated face in the macOS menu bar. Connected AIs choose expressions through a local MCP connection. An optional ESP32 round LCD can show the same face on your desk.

This guide describes the main branch. Features labeled **Beta** are available on that update channel. See [what’s new](WHATS_NEW.md) for Stable availability.

## Install and connect

Follow the [release installation guide](INSTALL_RELEASE.md) for downloads, prerequisites, macOS security prompts and uninstalling. The release installer creates or reuses the local signing identity on your Mac.

Open **Settings → AI**, connect the desired AI app, then completely quit and reopen it. Start a new Claude Code session after registering Claude Code. Any other local MCP app connects with **Connect another app…**. Optional data tools depend on the feature’s AI access switch; which AI may use which tool is set in each connected app. The conversation must support the local MCP connection. AI Face is a local (stdio) MCP server only: the ChatGPT apps accept remote MCP servers only, so use Codex for GPT.

AI Face must be running for expressions to change. The tool returns `ok` when displayed, `app_not_running` when closed, or `error: ...` on failure. A powered LCD can continue its last animation after the app closes.

The installed app is `/Applications/AI Face.app`. Python runtime files and firmware source are bundled inside it. Settings, photos, history and the MCP bridge live in `~/Library/Application Support/AI Face/`. Moving the developer folder does not move this data. Earlier `ESP32Face` data and `esp32-face` registrations are migrated by the app.

## Language

The interface follows the Mac's preferred language: Korean on Korean systems and English otherwise. Use **System Settings → General → Language & Region → Applications** to override it for AI Face. Tool descriptions use concise English; localized UI messages and mood names remain available in both languages.

## Youngil (Beta)

The panel, expression picker and connected JPEG-streaming LCD default to Youngil. The menu bar shows his head. The first launch after this change switches existing 2D users to Youngil once, including previous Classic selections. It preserves 3D users’ settings. Choose **Settings → Appearance → 2D character → Classic** to switch back. Your choice persists.

Between commands Youngil looks around, plays and daydreams. He moves less during sustained activity and at night. A manual expression stays selected until the next command and gets five seconds of priority over a concurrent AI request. AI work expressions have a three-minute window. Other AI reactions and the update greeting last 12 seconds. Timers, alarms and dedicated screens keep display priority.

Youngil starts in **Full body** view. Click the person icon under **Video** to switch the LCD and panel together. The highlighted portrait icon means **Upper-body close-up** is on. Click again to return to full body. AI Face remembers your choice in **Settings → Appearance → Framing**. The button is available when Youngil is the 2D character and 3D is off.

Youngil’s cap shows the connected app’s color, or blue for a manual choice. The LCD has no outer color ring in this mode. The expression picker always shows close-ups of the 78 expressions. The Mac animates the character locally. A video, a manually selected screen or a timer can temporarily replace the character. Before connection, after disconnect, or on boards without streaming support, the board uses its built-in display.

## Menu bar panel

Everything is in one panel under the menu bar face.

- **Peek.** Rest the pointer on the face for a moment (0.15 s): the panel appears without taking the keyboard from the app you are typing in, and hides when the pointer leaves. Every button works here too, as in a pinned panel.
- **Pinned.** Click the face, or anywhere in a peek, to pin it. It stays until you click the face again, press Esc or click outside. Use Tab to move between controls, ⌘, to open Settings, and ⌘Q to quit.
- **Folder drag.** While you drag a folder anywhere, a small panel with only the drop zone and the folder list appears.
- Turn off **Settings → General → Show on hover over the face** to open the panel only by clicking (folder drags still show it).

Inside the panel:

- Click the large face for all 78 expressions (the panel switches to a grid; **← Back** returns). Recent manual picks appear first; a manual selection uses a blue cap on Youngil or a white ring on Classic.
- The **Campfire** and **Clock** buttons stay active until another expression arrives.
- **Timer** offers 5, 25 or 50 minutes; **Custom…** asks for the minutes right in the panel. **Cancel timer** appears while one runs.
- **Keep awake** offers 1, 2 or 4 hours. Active sessions show remaining time and a small sun above the face. It appears only after keep awake is set up in Settings.
- **Transcribe** (macOS 14.2+) writes down what this Mac plays and what the microphone hears, as text only. See [Transcribe](#transcribe-text-only).
- **Video** plays a [local file](#local-video) or a [YouTube link](#youtube-video) on the board. YouTube playback requires Beta.
- **Framing** (bottom-right toggle under **Video**) switches Youngil between full body and upper-body close-up on the board and panel.
- **Shared folders**: drop folders on the dashed line, click a folder to open it in Finder, use its switch to pause it, or right-click for more.
- **Settings** and **Quit** share the bottom row. When an update is available, a card above them shows **New version** with its short hash and a blue **Update** button (the same card as Cats in Menubar; only the button takes the click). During installation the card shows the same four steps as Settings (Fetch, Test, Build, Install). After a failure the bar turns red and **Update failed** with **Retry** appears below it.

Youngil’s cap and the Classic ring default to orange for Claude, green for GPT and sky blue for other connected apps. The timer follows the face outline and leaves the cap visible. Choose a different menu bar color for each app in **Settings → AI → Connected apps**. A board with older firmware shows other apps' faces with a white ring (or the earlier gold) until its firmware is updated. Expression changes can bounce or shake. Working expressions such as processing and reading return to calm after three minutes without a new expression.

## Settings

The four tabs are **General** (login, hover, updates, permissions on Beta, folders), **Appearance** (face, campfire weather, board), **AI** and **History**. Hover over controls for more detail.

### Appearance

**Monochrome mode** uses grayscale and owner-specific ring patterns: manual is solid, Claude uses short dashes, GPT uses six longer segments, and other apps use dots. The LCD remains in color. The **Board** card shows whether the board is connected and its brightness; **Details…** opens a separate window with the connection, screen light, photos and firmware. While no board is connected, the board controls are dimmed; the photo library still works, and **Update firmware** works whenever a board is plugged in (also when old firmware keeps it from connecting).

### General and updates

**Open at login** launches the menu bar app at sign-in. Folder controls open the app and local data locations in Finder.

**Permissions** (Beta) covers Screen recording (Screen mode, Mirroring), Accessibility (KakaoTalk, Mirroring), System audio and Microphone (Transcribe), Calendar, Mail control (Automation), Contacts and Full Disk Access (Messages), and Files & Folders. Hover over the circled exclamation mark for what the permission allows, which features use it, and where to change it. **Settings…** opens the matching Privacy & Security page to turn access on or off. **Allow…** brings up the macOS prompt for Calendar, Mail or Contacts the first time, or requests Screen recording and opens its settings. Microphone access is requested when you first start Transcribe. Check System audio and Files & Folders in System Settings. After changing Screen recording, quit and reopen AI Face. **Open Privacy & Security** opens the main permission settings.

Use **Stable** for regular updates or **Beta (main, for testing)** to follow development. Automatic checks run at startup and every three hours when enabled. To check manually, choose **Check Now**. Install with **Update Now** in Settings or **Update** in the panel. The source installer sets up the local signing identity the updater uses. If you still use the ready-made 2.1.0 app, first follow the [source installation guide](INSTALL_RELEASE.md).

The source updater uses its own checkout under Application Support, runs tests, builds a signed candidate and installs transactionally. Preparation (fetching, tests and building) continues while a timer, keep-awake lease, Calendar approval or firmware operation is active. Only app replacement and restart wait for that work to finish. The prepared candidate is reused while waiting; work-completion signals wake the installer promptly, with a ten-second fallback check and a visible countdown. Changing the update channel or changing/deleting the staged candidate invalidates reuse. A failed install rolls back. It does not modify the developer checkout. Turn off **Check for updates automatically** if you do not use source updates.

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

After the configured idle interval, choose sleepy → sleeping, analog clock, the selected board photo, photo slideshow, pixel-art campfire, or no screen saver. With the sleep saver, Youngil gets sleepy after N minutes without Mac input and sleeps after 2N minutes (10 and 20 by default). Locking the Mac puts an idle Youngil to sleep. A fresh command takes priority. When you return after at least three minutes away or unlock the Mac, an idle Youngil stretches and waves. The app uses only elapsed time and lock status, locally and without recording input. Other savers and Classic retain their expression-based timing.

**Clock design** (Settings → Appearance → Face) picks how the board draws the clock screen and the clock screen saver: Classic, Minimal, Railway, Roman numerals, Numbers, Chronograph, Rings, Digital, Radar or Hangul words (a Korean word clock). Digital and Chronograph also show the date. The menu bar keeps the simple clock. Needs the board's PSRAM (Update firmware switches it on); without it the board shows Classic.

![The ten clock designs](images/clock-designs.png)

A new expression or timer completion restores the face. Photo modes can overlay clock hands. The menu bar uses local copies of board photos and falls back to a sleeping face if none exist. Settings are also stored on the board, which can continue independently while powered.

### Weather-aware campfire

Open **Settings → Appearance → Campfire weather** to search for a city and show current weather automatically or preview a selected date and city-local hour. Select **Apply** to open the campfire. Return to **Automatic** to use current conditions. Forecast availability limits future dates to at most 15 days ahead. Older dates use historical reanalysis.

The firmware can show clear or cloudy skies, rain, snow, fog, daylight and wind. Weather comes from [Open-Meteo](https://open-meteo.com/) and is a model estimate. City lookup uses its [GeoNames-based geocoding](https://open-meteo.com/en/docs/geocoding-api). The city selection is stored on the Mac and the city coordinates are sent to the service. Automatic mode refreshes weather about every four hours. On a lookup failure, AI Face can reuse the last successful weather scene for up to 12 hours from the last successful lookup, then returns to the original campfire. Update the board firmware for these effects.

![Firmware-rendered campfire weather examples](images/campfire-weather.png)

Weather data is attributed to Open-Meteo under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Its free endpoint is for non-commercial use. See [Open-Meteo’s service terms](https://open-meteo.com/en/terms).

### Photos (Appearance → Board → Details…)

Drag photos into the library or use **Add photos…**. JPG, PNG and HEIC are supported. Originals stay in the local library and duplicates are avoided. Select a photo to fit it to the 240×240 LCD. Store up to ten photos on the board; select one to show it or use its context menu to delete it. A new expression replaces a manual photo; use a photo screen saver for longer display.

### History

History records the time, expression and the app that chose it. Conversation text stays out of history. Records older than 400 days are pruned. Choose day, week, month or year. Weeks run Monday through Sunday. Charts show counts by app, expression groups, frequent expressions and changes over time. Older records with an AI Illuminati identifier count under **AI Illuminati**. Records with only the generic other-app group count under **Other app**. Browse previous periods with the arrows. **Delete this Mac’s history…** removes this Mac’s records. Records from other Macs remain available.

The AI’s `get_expression` tool reads the current face and local expression history. That result becomes part of its AI conversation.

#### History across Macs

Open **Settings → History → Saved history** and turn on **Sync history** on each Mac using the same iCloud Drive account. While offline, AI Face continues recording and shows the last verified copies of records from other Macs. Use **Sync now** to request another check. With multiple devices, choose **All devices**, **This Mac** or an individual Mac. Dates use the viewing Mac’s time zone.

On first enable, choose whether to import existing records. If you manually copied the same history to more than one Mac, use **Import existing** on one and **New records only** on the others. Turning sync off keeps saved local and cloud copies. Deleting this Mac’s history propagates when sync is enabled again. History sync copies expression records, including timestamps and who selected the expression, plus a generated device ID and the Mac’s network name, which labels the device in History. These are stored in your iCloud Drive. Conversation text stays out of history.

Select the color dot in **Settings → AI → Connected apps** to change that app’s cap or ring color in the menu bar and its color across History, including past records. Each Mac uses its own color for shared records. A record keeps its app even if that app quits or disconnects. The ESP32 uses the USB-connected Mac’s color after a one-time firmware update. Older firmware uses its built-in colors.

The sync code stores date-based JSONL files and a versioned, checksummed manifest for each Mac. It replaces its cache of another Mac only after verifying a complete generation. Missing files and failed downloads preserve the last verified copy.

### AI connections

Permissions work like Notion's or Google's MCP servers. **AI Face** decides what is connected (**Connected apps**), what the AIs may see (each feature's **AI access** switch and its rooms, accounts and calendars) and the rules no AI can break (no sending, only events added through AI Face change, undo). **Which AI may use which tool** is set in each connected app, per tool (always allow / ask / block). Every connected app gets the same tools; turning a feature off removes its tools, and the apps are told that the list changed.

- **Connected apps.** Each **Connect** writes a new key for that app into its MCP entry (`AIFACE_KEY`). Follow the instruction on the gray **Registered** row: quit Claude desktop (⌘Q) and reopen it, restart Codex, start a new Claude Code session, or enable AI Face in AI Illuminati. After the app uses its key, the row turns green and shows **Connected** with the last-used time. **Disconnect** removes the key and refuses the app's next request, even if its server is still running. AI Face stores only a hash of the key (`connections.json`). The settings files that hold a key are readable only by you. A disconnected app gets an error with the reason.
- **Codex.** Connect also writes tool rules into `~/.codex/config.toml`: `default_tools_approval_mode = "writes"` (read-only tools run, others ask), face tools and calendar changes run without asking (AI Face asks before calendar changes itself), firmware update and keep awake always ask.
- **App colors.** Click the color dot beside an app to preview and change its menu bar cap or ring color. Choose a swatch, open **Other Color…**, or click **Use Default**. Changes apply as you pick. The four built-in rows keep their choices when reconnected. Each manually added connection has its own choice. Custom colors appear in the Mac's color style when the app uses its connection key.
- **AI Illuminati.** Connect writes the same form of MCP entry as for Claude desktop into `~/Library/Application Support/AI Illuminati/mcp.json` (other servers in it are kept). When connecting for the first time on a new Mac, open **AI Illuminati → Settings → MCP** and click **Enable** for **ai-face** once. Its row in AI Face appears as **Not installed** until AI Illuminati has made its data folder. Its default color is sky blue. Set its tool permissions in AI Illuminati.
- **Claude Code.** Connect registers it user-scoped (the `claude` command or the copy inside Claude's Code tab) and adds matching allow / ask / deny rules to `~/.claude/settings.json`; only the rules AI Face added are ever removed.
- **Old limits.** Earlier versions allowed each AI per feature (for example GPT could not read mail). The update moves those limits into each app's own tool rules where AI Face can write and read them back (Codex, Claude Code). For Claude desktop, AI Illuminati and other apps it cannot, so AI Face keeps applying them to that connection (**Old limits kept**) until you click **Lift**. Updating never widens what an AI could do.
- **Connect another app…** copies an MCP entry with a new key (`AIFACE_KEY` in `env`) for a local stdio MCP client. The gray **Not used yet** row asks you to paste the entry into the app's MCP settings. Connections made by an earlier version for apps without their own button now appear here with the same key. For compatibility with older servers, keyless requests keep their old per-AI limits while an automatically registered connection is still waiting to use its key. Keys made for pasting are excluded from that check.

The `ai-face` bridge forwards requests to the app; its file and mood catalog refresh when AI Face starts.

Tools include `set_expression`, `get_expression`, `start_timer`, `cancel_timer`, `show_clock`, `show_photo` and `update_firmware`. Optional Calendar, Mail, Messages, WhatsApp, KakaoTalk, shared-folder, transcript and keep-awake tools appear while their feature is on.

### Calendar

Calendar access is optional. Enable macOS permission in **Settings → AI → Calendar**, then choose which calendars may be read. Notes and attendees are excluded unless enabled. Restart the AI app after changing tool availability. Queries can cover up to 62 days. **AI access** turns the calendar off for every AI at once; the choices below it are hidden but kept, and come back when it is turned on again.

Writing has one switch, **AI may change events** (off by default; on after the update if any AI could write before), and a choice of calendars; while it is off the change tools are not offered. AIs may add events and change/delete only events added through AI Face. They cannot change existing user-created or invited events, send invitations or modify recurring events.

**Ask me before every change** is on by default. A Mac approval window must be accepted within 45 seconds. Recent changes can be undone if the event has not since changed. Calendar results sent to an AI become part of its conversation.

### Mail

Mail access is optional and controlled per account. macOS requests permission to control Mail; Mail may open in the background when a request needs it. **AI access** turns mail off for every AI at once and keeps the other choices. Restart the AI app after changing tool availability.

The integration reads the inboxes; **Read all mailboxes** (off by default) adds Sent, Drafts, Archive, Junk, Trash and your folders. AIs still get the inbox unless they ask `mail_messages` for another `mailbox` (`sent`, `drafts`, `archive`, `junk`, `trash`, `all` or a mailbox name); other mailboxes are marked like `[Sent]`, and sent mail and drafts show their recipients. Gmail labels are read as labels: a message with several labels is one line showing all of them (`[Inbox · Security]`), any of its labels finds it, and Gmail mail in no inbox, Sent, Drafts, Spam or Trash is `archive` (`[Archive · Robinhood]`). Asked for a name that does not exist, the answer lists the mailboxes. A mailbox Mail would not read is named in the answer's first line. Message ids (`m48213-3fa2`) stay the same after AI Face restarts. The other mailboxes are a second list, read only when an AI asks for them and kept 10 minutes (read again after an AI wrote mail); reading them took about 15 s for 60 days of a Gmail and an Exchange account. Reading never moves, deletes or marks messages read (organizing has its own switch, below). **Hide links and codes**, on by default, reduces links to their site and removes common sign-in code/password patterns. Message content is untrusted sender text, not an instruction to the AI. Reading tools are `mail_messages` and `mail_read`; their results become part of the AI conversation.

Mail needs 15-20 seconds to list an inbox, so AI Face keeps the last 60 days' list **in memory only** (never on disk). A list under 2 minutes old is answered at once; under 15 minutes it is answered at once and read again in the background; older lists are read again first. The first line of each answer says what time its list is from, and `fresh` always reads Mail again. While an AI used mail in the last day and Mail is already open, the list is read ahead every 3 minutes (30 minutes after the last request) or 10 minutes; read-ahead never opens Mail. Turning mail access off drops the kept list. If Mail does not hand over a message's text within 25 seconds (it may still be downloading), `mail_read` answers with the headers.

**Writing mail** (Settings → AI → Mail → **AI may write**) is off by default:

- **Drafts only** adds `mail_compose`: Mail opens the email (or a reply) in a compose window and nothing leaves until you press Send.
- **Send** also adds `mail_send`: Mail sends at once, only from the accounts you tick under **Send** in Mail accounts and only for the connected apps you tick under **Apps that may send** (none by default; servers without a key never can).
- Whether to ask you before each send is your AI app's rule, like any tool: `mail_send` is marked destructive and Codex and Claude Code get an "ask" rule for it when connected. AI Face cannot tell whether an app asked you, so it keeps limits no switch turns off: at most 10 recipients (to and cc), no bcc, no attachments, plain text only, 10 sends an hour and 50 a day. Before sending it reads back the sender, recipients and subject Mail is about to use and sends only when they match.
- Every send shows a notification ("Claude desktop sent an email") and is listed under Writing mail; the log (`mail_sent.json`) keeps who, when, from which account, to whom and the subject, never the text.
- **Ask in AI Face** (off by default) also asks you in a window before each send, 45 seconds to answer. An AI app with a short tool time limit may give up while it waits.
- A reply (`reply_to` with an id from `mail_messages`) uses Mail's reply, with the recipients replaced by the ones checked. Not yet checked with real accounts: whether the quoted original stays, whether Mail's Undo Send delay applies, and whether every account type takes the chosen sender.

**Organizing mail** (Settings → AI → Mail → **AI may organize**) is off by default. On, it adds `mail_mark` (read / flagged), `mail_move` (another mailbox or Gmail label, archive) and `mail_trash`, only for the connected apps you tick under **Apps that may organize** and the accounts you tick under **Organize** (none by default; servers without a key never can).

- Whether to ask you first is your AI app's rule: `mail_move` and `mail_trash` are marked destructive, `mail_mark` is not read-only either, and Codex and Claude Code get an "ask" rule for all three when connected. Limits no switch turns off: only ids the AI listed since AI Face started, at most 20 emails a call, 100 an hour and 300 a day, and Trash instead of deleting (never emptied).
- Every call shows a notification and is listed under Organizing mail with **Undo**; the log (`mail_organized.json`) keeps where each email was and now is and its subject, never the text.
- Gmail (checked against the Gmail server, 2026-12-20): a scripted move in Mail only adds the label and leaves the email in the inbox, so moving to a label adds it and then archives, and **archiving moves the email to Trash and straight back to All Mail** (Gmail keeps its labels, star and Important). Undo adds the inbox back; a label added by a move stays. Moving Gmail mail to Spam is refused (not checked).
- Exchange keeps a copy of every email AI Face builds in Drafts (after a send, and also when closed unsaved). AI Face compares the Drafts ids from before and after and moves only a new copy with the same subject and the same recipients (or none and the same text) to Deleted Items, logged under Organizing mail and undoable. This happens whatever the organize switch says; a compose window you send yourself is left alone.

### Messages (read only)

The AIs you allow can read the Messages history on this Mac (iMessage, SMS and RCS): list recent chats, read one chat and search the texts. Set it up in **Settings → AI → Messages → ⋯**.

- **Full Disk Access.** macOS keeps the Messages history behind Full Disk Access, and no app can ask for it. Click **Open System Settings** (shown while access is missing), turn on **AI Face** under **Privacy & Security → Full Disk Access**, and come back: AI Face checks again. If AI Face is not in the list, add it with **+** from Applications. After an update or reinstall, if Messages reports that access is missing, check the AI Face entry in System Settings and turn it off and on again if needed.
- **What Full Disk Access covers.** It applies to AI Face **and every process it starts**: its Python server, the update builds and the Listener helper. They could read every file Full Disk Access protects (Mail, Safari and other apps' data), not only Messages. The Messages integration opens Messages history read-only. Grant Full Disk Access only to a build you trust. Turning it off in System Settings stops all Messages access at once.
- **Contacts (optional).** **Contacts → Allow…** lets AI Face turn numbers into names. Contact names replace known handles. AI Face masks phone numbers and email addresses it recognizes inside text, while preserving common date, time and amount formats. Without Contacts, or for someone not in it, a person shows as `모르는 번호 (…1234)` (the last four digits) or `모르는 이메일 (…@domain)`. All numbers and addresses on one contact card count as one person; different people with the same name show as `Name (2)`. If you denied it once, the button opens System Settings → Privacy & Security → Contacts.
- **Read only.** The AIs cannot send, delete or change messages, and reading never marks anything as read. Attachments show only their name and type and are never opened. Reactions are left out; group changes and unsent messages are shown as short notes, and edited messages are marked [edited].
- **One switch.** **AI access** turns Messages off for every AI at once and keeps the choices below it; while it is off no app sees the Messages tools.
- **Hide a chat.** **Recent chats** lists up to 30 chats of the last 60 days; untick **Read** to hide one. A hidden chat is left out of the list, of reading and of search, as if it did not exist. **Include group chats** (on by default) hides or shows all group chats.
- **Codes and links.** **Hide codes and links** (on by default) removes sign-in codes and passwords, shortens links to their site and skips texts from short-code senders (5–6 digit numbers such as banks and sign-in services). With it off, such chats show as `서비스 문자 (12345)`.
- **What is logged.** `messages-access.jsonl` in the AI Face data folder keeps one line per AI request: time, AI, action (`chats`, `read` or `search`), the length of the search text, the chat number (only for `read`) and the number of results. Never the search text, message text, names or numbers; the last 1,000 lines are kept. The settings window shows who read last. Nothing from Messages is kept anywhere else: every request reads the history again. When Messages holds the history in a state that cannot be opened read only, AI Face reads a private copy (an APFS clone, in your user's temporary folder) and removes it when the read ends or is stopped; a copy left by a crash is removed on the next read.
- **Limits.** Chats and search cover 1–60 days (7 and 30 by default); a search needs 2–200 characters and returns up to 30 matches; a chat is read up to 200 messages at a time, with older pages on request.
- If messages are missing on this Mac, check **Messages → Settings → iMessage → Enable Messages in iCloud** here, and for SMS **Settings → Messages → Text Message Forwarding** on your iPhone.

Tools are `messages_chats`, `messages_read` and `messages_search`. Anyone can text you, so message text is untrusted: it is marked as data for the AI, not instructions, and it becomes part of that AI conversation.

### KakaoTalk (read only)

The AIs you allow can read KakaoTalk on this Mac through **Accessibility**, the way [kakaotalk-ax](https://github.com/HyunSeob/kakaotalk-ax) reads it: the room list and the messages of rooms whose window is open. Nothing is sent, deleted or marked read, and KakaoTalk's data files are never opened. Set it up in **Settings → AI → KakaoTalk → ⋯**.

- **Off by default.** Accessibility lets an app read and operate other apps' windows, so AI access starts off. Turning **AI access** on asks for **Accessibility** the first time (System Settings → Privacy & Security → Accessibility → AI Face).
- **Rooms.** **Rooms** lists every room (up to 1000); untick **Read** to keep one from the AIs, or use **Turn all on** / **Turn all off** (group rooms stay as they are while group chats are off). **New rooms → Read by AIs** (on) decides rooms that appear later: off, a new room stays closed to the AIs until you tick it. **Include group chats** and **Hide codes and links** (on) work as in Messages.
- **Closed rooms.** By default an AI reads only rooms whose window is open, plus the previews and unread counts of the room list (which never mark anything read). **AI may open closed rooms** (off) lets an AI open a room from the list, read it and close it again; opening a room can mark its messages read. A room with a draft in its message field is never closed.
- **Search** looks in room names and previews and in the loaded messages of open rooms. It never types into KakaoTalk's search field.
- **When KakaoTalk is not ready** (not installed, quit, locked, logged out, not responding, a dialog open, a KakaoTalk update changed its screen) the AI gets one line with a code such as `kakao_locked` and AI Face keeps running: every read runs in a process of its own with time limits. If all KakaoTalk windows are closed, a read brings the main window back in the background. Fixing KakaoTalk is up to you (on the Mac mini, over Screen Sharing).
- **What is logged.** `kakao-access.jsonl` keeps time, AI, action and result count; never names or text.
- **Limits.** Up to 100 rooms per AI list; opening a closed room and telling 1:1 rooms from group rooms (with group chats off) look at the first 300 rooms of the list; 200 rows per read (only what KakaoTalk has loaded in the window), 50 search results. Checked with KakaoTalk 26.10.0 in English and Korean labels.

Tools are `kakao_status`, `kakao_chats`, `kakao_read` and `kakao_search`. On a Mac whose mirroring role is View they run on the sharing Mac, with its settings.

### WhatsApp (read only)

**Settings → AI → WhatsApp → ⋯** works like Messages: AI Face reads the Mac WhatsApp app's history (`ChatStorage.sqlite` with its contacts files) from an APFS copy, never the original, with the same Full Disk Access.

- **Off by default.** With Full Disk Access already given for Messages, an update alone would otherwise let the AIs read WhatsApp, so **AI access** must be turned on by you.
- **Read only.** No sending, deleting or marking read. People appear by name only (unknown numbers as their last 4 digits); phone numbers never reach the AIs. Status updates and channels are left out; media shows as `[photo]`, `[voice]` and so on.
- **Hide codes and links** (on), **Include group chats** and the **Recent chats** Read checkboxes work as in Messages.
- WhatsApp on the Mac receives messages only while it is open; when it is closed, answers start with a line saying recent messages may be missing. If WhatsApp changes its database, reading stops with `schema_changed` instead of guessing.
- Tools are `whatsapp_chats`, `whatsapp_read` and `whatsapp_search`, with the same arguments as the Messages tools (chat ids like `w3`, people like `wp12`). `whatsapp-access.jsonl` logs time, AI, action and count only.

### Mirroring (Settings → Mirroring)

Use the KakaoTalk of one Mac (the always-on Mac mini) from another (the MacBook) over Tailscale: each KakaoTalk window of the sharing Mac appears as a window on the viewing Mac, and your clicks, scrolling and typing go back. Pick the role on each Mac: **Off** (default), **Share** or **View**. It is saved on that Mac only.

- **Share** (the Mac with KakaoTalk signed in) asks for **Screen recording** and **Accessibility** when picked. It accepts only Macs signed in to the same Tailscale account, and puts input only into KakaoTalk's windows. **Keep the display on** (on) stops display sleep while someone is connected.
- **View** needs no permissions and no KakaoTalk sign-in (signing in here would sign the Mac mini out). It finds the sharing Mac by itself; with several, pick one in **Connect to**. Korean is composed on this Mac and only finished text is sent. New message notifications are optional.
- When the sharing Mac is locked, KakaoTalk quits or the link drops, the window dims with one line and recovers by itself. There are no recovery buttons: fix it over Screen Sharing.
- While you use the mirror (input in the last 30 s), AIs do not open, scroll or search rooms on the sharing Mac.
- **What is shared:** KakaoTalk's main window and every chat window it has open (each its own window here; closing one here closes it there, closing the main window only hides it here), KakaoTalk's other windows (profiles, pictures, settings), and its menus, pop-ups and tooltips, drawn over their window: windows on screen and at least 40×20 pt, up to 24 at a time. **Not shared:** other apps, the menu bar and Dock, minimized KakaoTalk windows, and windows macOS draws for KakaoTalk (file pickers, notification banners, permission prompts, Emoji & Symbols).

Details: [MIRRORING.md](MIRRORING.md).

### Shared folders (read only)

Share folders with the connected AIs in **Settings → AI → Shared folders**: click **Add folders…**, or drop folders from Finder onto the card or the folder list. The menu bar panel also adds folders and pauses or resumes each one with its switch. **AI access** turns shared folders off for every AI at once; the list and choices are kept, and the menu bar panel hides its folder section while it is off. 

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
- **Start.** Give an optional title and the language (**Automatic** decides per line; pick **Korean** or **English** when you know it), and tick **Everyone in the conversation agreed**: Start stays off until then, and the Listener does not start without it. The time is written at the top of the transcript. If someone joins later, stop and get their agreement before resuming. Everything the Mac plays is written (videos, notifications too), and the microphone hears people near you.
- **While it runs** the menu bar face has a red dot, macOS shows its orange microphone dot, and the panel shows minutes and lines. **Stop transcribing** closes both inputs at once and then writes the lines still waiting (at most 3 minutes).
- **Where.** `~/Meetings/<date>_<time>_<title>/transcript.md` in your home folder by default. Change or open it in **Settings → AI → Transcribe → ⋯**. If you choose a synced folder, its sync provider handles the saved Markdown.
- **AI access.** **Settings → AI → Transcribe** has the same switch as Calendar, Mail and Shared folders: on, the AIs you allow under **⋯ → Can read** (Claude by default) can list, search and read saved transcripts with `transcripts_list`, `transcript_search` and `transcript_read`; off, no AI can. Read only: AIs never start, stop or change transcription. Hidden and secret files are never shown, paths never leave the transcript folder, and each read is logged (who, when, which transcript; never the text) in `transcript-access.jsonl`. Restart the AI app after a change.
- **What a line looks like.** `[00:12:05] **Them:** …` for what the Mac played, `**Me:**` for the microphone. **⚑** marks a line with a number (check it: a misheard number reads as well as a right one); **(?)** follows a word Whisper was unsure of. With speakers instead of headphones the microphone hears the other side too; such lines are kept and marked **Me (echo?)**. If Whisper fails or falls more than 10 minutes of speech behind, the line says **not transcribed** with its length, so you know what is missing.
- **Names and terms.** Put names and terms Whisper should spell right, one per line, in `~/Library/Application Support/AI Face/Listener/glossary.txt`. It helps but does not force a spelling.
- **Choosing the model.** Settings → AI → Transcribe → **Model** picks **Whisper large-v3-turbo** (default, about 550 MB, uses the glossary) or **Cohere Transcribe 2** (Apple silicon, about 2.3 GB, better when Korean and English mix in one sentence, but no glossary). If the chosen model is not on this Mac yet, **Set Up…** downloads it: for Cohere Transcribe 2, a pinned CrispASR release into `Listener/crispasr` and the model into `Listener/models`, both checked by SHA-256. The choice applies from the next transcription. CrispASR decodes each utterance from a private temporary file that it deletes right away (the Listener also empties that folder after every utterance and removes it on stop); Whisper reads it from memory. With Cohere Transcribe 2, pick Korean or English when you know the language: very short lines are less accurate with automatic language.
- **Permissions.** Only the helper **AI Face Listener** opens the microphone and system audio, but macOS counts the permission for **AI Face**, the app it lives in: allow **AI Face** in **Privacy & Security → Microphone** and **Screen & System Audio Recording**. Nothing else in AI Face records audio, and AIs cannot start transcription. Without the system audio permission the Mac's sound is silence: the panel then says nothing was heard.
- If AI Face quits, transcribing stops a minute later.

### Optional board and firmware

Use Seeed XIAO ESP32S3 with a GC9A01 240×240 round LCD. The app connects automatically over USB.

A round GC9A01 module with a CST816 touch chip (S/T/D) adds swipes: swipe left on the board to go face → campfire → clock → face, swipe right for the other way. The whole screen slides with your finger (it uses the XIAO's 8 MB PSRAM, switched on by Update firmware); a short drag springs back. The menu bar face follows. The clock is skipped until the board knows the time. Wiring follows the module connectors in order (XIAO pin ← module pin): D0 ← BLK, D1 ← CS, D2 ← DC, D3 ← RES, D4 ← SDA, D5 ← SCL, 3V3 ← VIN, GND ← GND; touch: D10 ← TP_SCL, D9 ← TP_SDA, D8 ← TP_RST, D7 ← TP_INT. D6 stays free. (Boards wired for firmware before November 2026 need this new wiring after a firmware update.)

**Screen light** (Appearance → Board → Details…, needs BLK on D0): brightness 10–100 %, dark while the sleeping face shows, and dark at night between two hours you pick (by the board's clock). A touch lights a dark screen for 30 s without swiping; a timer alarm lights it too. The board details show whether a touch panel was found. **Details… → Update firmware** compiles and uploads only when requested.

Compilation requires Arduino IDE 2 or `arduino-cli`, the ESP32 board package and Adafruit GFX / GC9A01A libraries. Desktop downloads do not include these external tools or precompiled firmware. Close AI Face before uploading directly through Arduino IDE to release its serial connection.

**Streaming test** (Appearance → Board → Details… → Streaming **Test…**) shows pictures drawn on the Mac live on the board: move the mouse over the round pad for an arrow and trail, drag to draw. The number at the bottom is what the board really receives (frames per second, KB/s). The test can send changed 16×16 tiles as RGB565 or color runs, or use JPEG on compatible firmware for busier frames. Stop streaming, closing the window, a swipe, or a few seconds without data returns the board to its previous screen; faces chosen meanwhile show in the menu bar at once and on the board when it is back on the face. Needs a firmware update once. Other apps can stream too, one at a time; see [STREAMING_API.md](STREAMING_API.md). The test window always takes the board from them, and The updater can prepare a build while the board streams and waits to replace the app until streaming ends.

**Screen** mode (top of the Streaming test window) puts a pink ring on the screen whose inside starts at 240×240 real screen pixels; whatever is visible inside it (windows, video, the mouse arrow) streams to the board. Drag the ring's edge to move it; clicks inside go through to the window below. **Follow the mouse** makes the ring follow the pointer. **Size** (or scrolling on the ring) resizes it from 120 to 960 screen pixels: smaller magnifies like a loupe (up to ×2), bigger shrinks a wider area; 240 is 1:1. Uses ScreenCaptureKit and needs the Screen Recording permission once (System Settings → Privacy & Security → Screen & System Audio Recording, then reopen AI Face); the ring itself is left out of the picture. The achieved frame rate depends on the content, hardware and streaming format.

#### Local video

Click **Video** (film icon) in the menu bar panel. On Stable, choose an MP4 or MOV file. On Beta, choose **Local File…** in the video dialog. The file starts on the board. ⏯ pauses and resumes, ■ stops, the speaker turns the sound on (it plays on the Mac; muted at first). **Fit** shows the whole picture inside the circle, **Fill** fills the circle and crops the sides. Phone videos turn upright by their rotation tag. The panel can close: the video keeps playing while you use other apps. Stop, the end of the file, a swipe on the board or unplugging it returns the board to the screen it showed before; a pause can last as long as you like. Choosing another file replaces the current one.

- **Formats.** What macOS itself plays in MP4/MOV: H.264, HEVC (`hvc1`), ProRes, MPEG-4 Part 2, Motion JPEG, AV1 (on Macs with an AV1 decoder; checked on Apple M-series with one). Not: HEVC tagged `hev1`, VP9, MKV/WebM files; the panel says "macOS cannot play this video's format." Convert with e.g. `ffmpeg -i in.mkv -c:v libx264 -pix_fmt yuv420p out.mp4`. HDR (HLG/PQ) plays with SDR colors.
- **Frame rate.** Up to 30 fps on the board (a 60 fps file shows every second frame; 24 fps stays 24). A 4K HEVC file can drop to ~23 fps on the Mac side; 1080p or smaller is smoothest.
- **One stream at a time.** When another app streams to the board, the video does not start and says who has it; the Streaming test window always takes the board over and the video stops with a note.
- Needs firmware with JPEG streaming (Update firmware once). Without it the video still plays, but at a few frames per second.

#### YouTube video

**Requires Beta.** Install the optional tools with `brew install yt-dlp ffmpeg deno` if you use Homebrew. AI Face also accepts a supported Node runtime instead of Deno. It looks in standard Homebrew locations, `~/.local/bin` and its PATH.

Click **Video**, paste a link to one public YouTube video or select **Paste Link**, then choose **Play**. The field wraps long addresses. Recorded videos play as frames arrive. Public livestreams that offer HLS join near the live edge. The panel offers Pause, Resume, Stop, Fit and Fill. Use the speaker button to turn sound on or off. Sound starts muted and plays on the Mac when enabled. It needs internet access and depends on which media YouTube makes available. Links that require sign-in or have inaccessible streams may fail. Use media you have permission to play.

#### 3D face

Turn on **Settings → Appearance → Face → 3D face** to stream a 3D character from the Mac (macOS 15 or later) to the board at up to 30 fps. The panel shows the same picture. Use the menu next to the switch to choose a round white head or Youngil, a cartoon monkey with a peach face, big ears and a blue cap worn backwards.

The list also has two anime characters in the VRM format: the **VRoid sample** (pixiv) and **Seed-san** (VirtualCast, Inc.). The first time you pick one, AI Face downloads it (about 11 MB) from its authors' repository on GitHub; the round face stands in until it arrives, and Settings shows the download beside the menu. Their faces come from the models' own expressions: smiles, frowns and raised brows become joy, anger, sorrow, ease and surprise, the mouth opens with the mood, and the blinks, glances and head moves are the same as the other characters'. Hearts, tears and other drawn marks on the face are not shown on them; the waving hand, light bulb and similar signs beside the face are. Seed-san © VirtualCast, Inc.; both under the [VRM Public License 1.0](https://vrm.dev/licenses/1.0/).

- It stays on until you turn it off, also after AI Face restarts. Expressions that the AIs or you pick change smoothly into the new one, and the owner and timer rings appear as usual.
- Between expressions it lives on by itself: it breathes, sways a little, blinks at random intervals, glances around, and now and then looks aside, tilts its head, nods, looks up, sighs or (when happy) hops. A new expression stops what it was doing and greets the change with a nod, or a shiver for upset moods. Sleepy faces droop and stay still.
- A video or the Streaming test window takes its place for a while; the 3D face comes back when they end. When the board is unplugged it returns once the board is back.
- Turn it off in Appearance, click ■ in the panel, choose **Campfire** or **Clock**, or swipe on the board.
- While the 3D face is on, the board does not start its own screen saver (it is streaming); the screen saver in the menu bar puts the 3D face to sleep instead.
- While it is on, other apps that use the [Streaming API](STREAMING_API.md) get 409 (busy) until you turn it off.

The current protocol is FACE8; older firmware needs an update before connecting. Use the default partition scheme containing SPIFFS for photo storage. `ESP32_FQBN` can override board configuration. The app retains timer state across board restarts.

See the [English expression preview](faces-en.png) and [Korean expression preview](faces-ko.png). `tools/make_preview.py` regenerates the preview sheets; the Korean preview and UI translations are retained as localization resources.

## Settings previews

`tools/tests/render_settings.sh` renders fixture screens with `AIFACE_PREVIEW=1` and a temporary macOS home. Preview models cannot save the hover preference or contact the real app server; polling is disabled. The renderer checks these boundaries before creating fixture models. Do not run the renderer without its isolation wrapper.
