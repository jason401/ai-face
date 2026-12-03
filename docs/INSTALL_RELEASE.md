# Install AI Face

AI Face is free, open-source software under the [MIT License](../LICENSE). The Mac app works without the optional ESP32 display.

## Requirements

- macOS 13 or later, Apple silicon or Intel. Transcribe requires macOS 14.2 or later.
- Xcode Command Line Tools for Swift, Git and `/usr/bin/python3`. Run `xcode-select --install` if needed. A paid Apple Developer membership is unnecessary.
- Internet access for the initial GitHub download and build.
- A local MCP-compatible AI client if you want AI-controlled expressions. Manual expressions work immediately.

## First installation

1. Download `AI-Face-2.2.0-source.zip` from the [latest GitHub release](https://github.com/jason401/ai-face/releases/latest). The ZIP is the only required download. You can compare `shasum -a 256 <filename>` with the value in the optional `SHA256SUMS.txt`.
2. Extract the ZIP and double-click **Install AI Face.command**. The installer downloads the official tagged source, creates or reuses the **AI Face Local Signing** identity in your login keychain, and builds and opens AI Face in **Applications**. The installer itself does not ask for or store your password. macOS may show its own authorization prompt.
3. The app is signed locally on your Mac. If macOS blocks the installer as from an unidentified developer and you trust the official download, open **System Settings → Privacy & Security → Open Anyway** for that file. Leave Gatekeeper enabled. See [Apple’s instructions](https://support.apple.com/en-us/102445).
4. In the menu bar face panel, open **Settings → AI** and connect your AI client. Quit and reopen Claude desktop or Codex. Claude Code registration applies to new sessions. AI Illuminati picks up connection changes while running.

If you use the ready-made 2.1.0 app, run the source installer once. It replaces that app and preserves its settings, photos and expression history. macOS may ask again for permissions because the signing identity changes. If the app is already signed on this Mac, use its own updater.

## Get newer features

The source ZIP installs the tagged version. Open **Settings → General → Updates** and choose **Check Now**, then **Update Now** when offered. On builds that show a channel picker, **Stable** is the default. The panel shows **Install new version** on newer builds. Automatic checks run at startup and every three hours when enabled. Installation requires your action.

The updater builds and tests a candidate using your Mac’s signing identity. It keeps the previous app until the new one is ready. If supported activity is running, the updater can prepare the build first and wait to replace and restart the app.

**Beta (main, for testing)** is available in the channel picker on newer builds. Beta follows development and may contain unfinished changes. Returning to Stable updates when the stable branch catches up. See [what’s available in each channel](WHATS_NEW.md).

## Optional features

- [Transcribe](USER_GUIDE.md#transcribe-text-only) installs whisper.cpp and speech models on request. It uses the microphone and system audio permissions.
- [Messages](USER_GUIDE.md#messages-read-only) needs Full Disk Access for AI Face. Contacts is optional.
- [The round display](USER_GUIDE.md#optional-board-and-firmware) requires compatible USB hardware and updated firmware. Arduino tooling is installed separately. YouTube playback also needs the [optional playback tools](USER_GUIDE.md#youtube-video).

## Uninstall

Disconnect integrations in **Settings → AI**, remove the optional Keep awake setup if installed, and turn off **Open at login**. Quit AI Face and remove it from Applications. To remove local app data, delete the folders `~/Library/Application Support/AI Face/` and `~/Library/Caches/AI Face/` after saving anything you want to keep. Transcripts and iCloud Drive history have separate storage locations. If you no longer build AI Face, you can remove **AI Face Local Signing** in Keychain Access.
