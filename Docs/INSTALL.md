# Installing Threadline

## Requirements

- macOS 14 Sonoma or later
- Apple silicon (`arm64`); the release does not run natively on Intel Macs
- Claude Code, Codex, or both, with local history
- to sync, the same cloud provider set up on every Mac

## Verify the download

Download the DMG and its `.sha256` file from the
[latest release](https://github.com/ulissescomonian/threadline/releases/latest)
into the same folder, then run there:

```bash
shasum -a 256 -c Threadline-*-arm64.dmg.sha256
```

The answer must end in `OK`.

## First launch

1. Open the DMG and drag **Threadline** to **Applications**.
2. Eject the DMG and open Threadline. macOS will say that it cannot verify it.
3. Open **System Settings → Privacy & Security**, find Threadline in the Security
   section, and choose **Open Anyway**.
4. Authenticate if macOS asks, then confirm **Open**.

On macOS 14 you can also Control-click the app in Finder and choose **Open**.

Do not disable Gatekeeper, run `spctl --master-disable`, or strip quarantine
metadata to install Threadline.

### What the signature means

The app has a local, ad-hoc signature. It lets macOS check that the bundle was
not altered, but it carries no Apple identity. Neither the app nor the DMG is
signed with an Apple Developer ID or notarized. You can inspect it:

```bash
codesign --verify --deep --strict /Applications/Threadline.app
codesign -dv --verbose=4 /Applications/Threadline.app
```

## Updating

Threadline has no automatic updater.

1. Quit Threadline from its menu bar panel.
2. Replace the app in **Applications** with the one from the new DMG.
3. Open it. macOS may ask you to allow it again.

Keep `~/Library/Application Support/Threadline`: it holds your library and
configuration.

If you sync, macOS may ask whether the updated app can use the Threadline key in
your Keychain, because each build has a different local signature. Enter your
**Mac login password** and choose **Always Allow**. Never type the Threadline
recovery key there, and deny the request if you did not just update or open
Threadline.

Update every Mac that shares a sync space. Threadline waits until all of them run
version 1.1 or later before it uses the compact format or removes older versions.

## Start at login

**Settings → General → Start Threadline at login** opens Threadline in the menu
bar, without a window or a Dock icon. macOS may ask for approval in **System
Settings → General → Login Items**. The local signature can make this less
reliable than in a notarized app. If it is not available, open Threadline
yourself and leave it in the menu bar.

## Building from source

Swift 6.1 is required, from Xcode or the Command Line Tools.

```bash
git clone https://github.com/ulissescomonian/threadline.git
cd threadline
make build       # debug build
make test        # complete test suite
make app         # release bundle in .build/Threadline.app
make run         # package and open it
```

`make app` embeds the icon and helper, rejects binaries that contain the path of
your workspace, signs the bundle, and verifies it. It uses an ad-hoc signature
unless you choose a local identity:

```bash
CODESIGN_IDENTITY="Your Local Signing Identity" make app
```

A local identity is not an Apple Developer ID. See
[CONTRIBUTING.md](../CONTRIBUTING.md#release-dmg-packaging) to create a DMG.
