# AI Face <version> — Source Installation

## What’s new

<Lead with user-visible additions. Include prerequisites next to each feature and link to the matching tagged user guide.>

## Download and install

1. Download `AI-Face-<version>-source.zip` from this release’s assets and extract it. Compare its hash to `SHA256SUMS.txt` if you want to check the download.
2. On macOS 13 or later, install Xcode Command Line Tools (`xcode-select --install`) if needed. An internet connection is required.
3. Double-click **Install AI Face.command**. It downloads this tag, builds AI Face and signs it using a local identity on your Mac. If macOS blocks this trusted installer as from an unidentified developer, use **System Settings → Privacy & Security → Open Anyway** for that file. [Apple’s instructions](https://support.apple.com/en-us/102445).
4. Open **Settings → AI** to connect your AI client. Future updates are available under **Settings → General → Updates**.

The app is signed locally, without Apple notarization. Installing over the earlier ready-made 2.1.0 app preserves settings, photos and history. macOS may ask you to grant permissions again.

## Verification and known limits

- Source tag and full commit: <tag and full SHA>
- Verification: <unit/simulator/staged-build results for this exact candidate>
- Hardware and macOS exercised: <architectures and macOS versions actually used>
- Installation and feature verification: <tested paths and any limits, distinguishing real devices from fixtures>

## License

Project-owned material is distributed under MIT. See the release’s third-party notices for external components.
