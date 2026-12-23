<p align="center">
  <img src="Resources/ThreadlineIcon-1024.png" width="128" height="128" alt="Threadline app icon">
</p>

<h1 align="center">Threadline</h1>

<p align="center">
  <strong>Start a Claude Code or Codex session on one Mac. Continue it on another.</strong>
</p>

<p align="center">
  Native macOS app · One searchable library · Encrypted sync through your own cloud folder
</p>

<p align="center">
  <a href="https://github.com/ulissescomonian/threadline/releases/latest"><img src="https://img.shields.io/github/v/release/ulissescomonian/threadline?style=flat-square&amp;label=version&amp;color=2F6BFF" alt="Latest version"></a>
  <a href="https://github.com/ulissescomonian/threadline/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/ulissescomonian/threadline/ci.yml?branch=main&amp;style=flat-square&amp;label=tests" alt="Test status"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-1A2130?style=flat-square&amp;logo=apple" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Apple%20silicon-arm64-1A2130?style=flat-square&amp;logo=apple" alt="Apple silicon">
  <img src="https://img.shields.io/badge/Swift-6.1-F05138?style=flat-square&amp;logo=swift&amp;logoColor=white" alt="Swift 6.1">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/ulissescomonian/threadline?style=flat-square&amp;color=5B667A" alt="MIT License"></a>
</p>

<p align="center">
  <a href="https://github.com/ulissescomonian/threadline/releases/latest"><strong>Download for Apple silicon</strong></a>
  &nbsp;·&nbsp;
  <a href="Docs/INSTALL.md">Installation guide</a>
  &nbsp;·&nbsp;
  <a href="Docs/SYNC.md">Set up a second Mac</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Docs/images/library-dark.png">
    <img src="Docs/images/library-light.png" width="900" alt="Threadline library with Claude Code and Codex conversations in one list, and an open transcript">
  </picture>
</p>

## Pick up where you left off

Claude Code and Codex keep their sessions on the Mac where you started them.
Threadline brings the recent ones to your other Macs, so they show up in the
tools you already use:

```bash
claude --resume   # sessions from your other Mac are in the list
codex resume      # and here too
```

1. Work on one Mac and close the session.
2. Threadline encrypts it and hands it to your cloud folder.
3. On the other Mac, open the same project folder and resume.

It works in both directions. If you continue the same session on both Macs,
Threadline keeps both versions and never overwrites one with the other.

This is optional. Turn on **Continue on Another Mac** in **Settings → Sync** on
each Mac. [See how it behaves](Docs/SYNC.md#continue-on-another-mac).

## One library for every conversation

- **Claude Code and Codex together**, in one timeline, with projects, favorites,
  and conversations that need your attention
- **Full-text search** across everything you asked and everything they answered
- **Readable transcripts**: long runs of commands, edits, and tool calls fold
  into one line that you can open
- **Always current**: new messages appear by themselves while Threadline runs in
  the menu bar, without spinners or interruptions
- **Small in the cloud**: conversations are compressed before encryption, and
  Threadline can keep only the newest version of each one

<table>
  <tr>
    <td width="37%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="Docs/images/menu-bar-dark.png">
        <img src="Docs/images/menu-bar-light.png" alt="Menu bar panel with sync status, search, and recent conversations">
      </picture>
      <br><sub>Status, search, and recent conversations in the menu bar</sub>
    </td>
    <td width="63%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="Docs/images/sync-settings-dark.png">
        <img src="Docs/images/sync-settings-light.png" alt="Sync settings with the cloud folder, storage use, and Continue on Another Mac">
      </picture>
      <br><sub>Your cloud folder, its size, and sessions on their way</sub>
    </td>
  </tr>
</table>

<p align="center"><sub>Images show sample conversations.</sub></p>

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Docs/images/how-it-works-dark.svg">
    <img src="Docs/images/how-it-works-light.svg" width="900" alt="On each Mac, sessions are imported read-only into a local library. Recent sessions and library records are encrypted and travel through your cloud folder to the other Mac.">
  </picture>
</p>

There is no Threadline server and no account. Each Mac has its own library, and
the only thing between them is a folder in the iCloud Drive, OneDrive, or Google
Drive you already use. You can also stay on one Mac and never sync.

## Private by design

- **Encrypted before it leaves your Mac.** Conversations are sealed with AES-GCM.
  The cloud provider can see file names, sizes, and times, but not what you wrote.
- **Your key, on your Macs.** The key lives in each Mac's Keychain. The recovery
  key is shown to you once and never saved in the cloud folder.
- **Your histories stay intact.** Threadline reads them without changing them.
  Continue on Another Mac may add a session, or new lines to a quiet one. It
  never rewrites, moves, or deletes what is there.
- **Local text is readable.** The library on your Mac relies on your account and
  disk protection, so keep FileVault on.

The details are in [SECURITY.md](SECURITY.md).

## Install

You need macOS 14 or later on Apple silicon, and Claude Code, Codex, or both.

1. Download the DMG from the [latest release](https://github.com/ulissescomonian/threadline/releases/latest).
2. Drag **Threadline** to **Applications** and open it.
3. macOS will say that it cannot verify the app. Open **System Settings →
   Privacy & Security** and choose **Open Anyway**.

> [!NOTE]
> Threadline is not signed with an Apple Developer ID or notarized, which is why
> macOS asks. Download it only from this repository, [verify the
> checksum](Docs/INSTALL.md#verify-the-download), and never disable Gatekeeper.

To connect a second Mac, choose a cloud folder in **Settings → Sync** on the
first one, save the recovery key in a password manager, and join the same folder
on the other. The [sync guide](Docs/SYNC.md) walks through it.

## Good to know

- Threadline must be running to sync. It can start at login and stay in the menu
  bar.
- Sessions from the last 30 days are shared. One that is still active is sent at
  most once an hour, so close it or choose **Sync Now** before switching Macs.
- Subagent transcripts, tool result attachments, and Codex side chats stay on
  the Mac where they were created.
- There is no automatic updater, and removing a device does not erase what it
  already received.

## Documentation

| Guide | What it covers |
| --- | --- |
| [Installation](Docs/INSTALL.md) | Verifying, first launch, updating, building from source |
| [Sync](Docs/SYNC.md) | Second Mac, continuing sessions, storage, changing providers |
| [Troubleshooting](Docs/TROUBLESHOOTING.md) | Missing sessions, waiting items, Keychain and folder problems |
| [Architecture](Docs/ARCHITECTURE.md) | Modules, automatic updates, import, file formats, local paths |
| [Security](SECURITY.md) | Boundaries, and how to report a vulnerability |
| [Contributing](CONTRIBUTING.md) | Development setup, contracts, and tests |

## Build from source

```bash
git clone https://github.com/ulissescomonian/threadline.git
cd threadline
make test
make run
```

Swift 6.1 is required, from Xcode or the Command Line Tools.

## License

[MIT](LICENSE). Threadline includes the decoder of
[Zstandard](Sources/CZstd/README.md) under its [BSD license](Sources/CZstd/LICENSE)
and icons from [Font Awesome Free](https://fontawesome.com/license/free).

Threadline is an independent project. It is not affiliated with Anthropic or
OpenAI.
