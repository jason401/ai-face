# Release maintenance

GitHub Releases distribute a source installation ZIP. The installer downloads the tagged source, creates or reuses the user’s **AI Face Local Signing** identity, prepares an update checkout and builds on that Mac. The in-app updater follows **Stable** by default and **Beta** when selected. The release ZIP and in-app update channel are separate delivery paths.

## Prepare and verify a release

1. Choose the candidate commit. Set `CFBundleShortVersionString` in `tools/build_app.sh` and `RELEASE_TAG` in `Install AI Face.command` to the release version and tag. Update the version-specific download text in [README](../README.md) and the [install guide](INSTALL_RELEASE.md). Use [the release template](RELEASE_TEMPLATE.md) to prepare the release description.
2. Run the unit tests, firmware simulator and staged signed build for that candidate. Record the actual host architectures and macOS versions used. Verify fresh source installation and migration from the previous installation where available.
3. Verify user-visible features you plan to list. Use a generated clip for physical LCD playback. Check local and public YouTube playback separately, including a live HLS stream if listed. Check the 3D face on the board: on, expression changes, idle motion, off, and its return after a video. For Transcribe and Messages, distinguish fixture coverage from microphone/system audio capture and Full Disk Access tests on a real Mac.
4. Push the verified source to `main`. Publish that candidate to the Stable channel through the project’s release workflow when authorized. Create the matching version tag and package it with `zsh tools/package_release.sh vX.Y.Z`.
5. Verify the ZIP and `SHA256SUMS.txt`. The ZIP comes from the Git tag. Inspect the actual archive for signing material, controller settings, logs, local paths, backups, or personal data. Use generated or fixture assets and check labels and metadata. Leave optional app dependencies outside the archive.
6. Publish the GitHub release using the source ZIP and checksums. State what was verified on this candidate and any remaining limits. Confirm that the release page points to the intended tag and assets and that the README’s channel labels match the published branches.

The installer installs a first copy or replaces a copy signed elsewhere. It leaves an app signed on the same Mac alone so that the app can update itself. Keep the signing key in the local login keychain.

Archives contain tagged project files. The source package includes the app and firmware source and excludes compiled firmware. A firmware binary release needs an inventory of its exact SDK, Arduino core and libraries, along with their required notices and source.
