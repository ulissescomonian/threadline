# Troubleshooting

## The library is empty

Check that Claude Code or Codex has history on this Mac, then choose **Refresh
Library** and open **Health Center**. For folders outside the default location,
set `CLAUDE_CONFIG_DIR` or `CODEX_HOME` before you open a source build.

## A session does not appear on the other Mac

1. **Continue on Another Mac** must be on in **Settings → Sync** on both.
2. Use the same project path on both, or `codex resume --all`.
3. Close the session on the first Mac and choose **Sync Now** there. Give the
   cloud provider time to move the files, then choose **Sync Now** on the second.
4. Look at the numbers in **Settings → Sync**. Sessions waiting for the cloud
   provider arrive when it delivers them.

A Codex session that was continued elsewhere keeps its old date in the list until
you open it.

## Conversations are waiting to sync

**Saved on this Mac** means that they are safe and will be sent. If the number
does not go down, check that the provider's app is running and that the folder is
downloaded.

The first sync of a new Mac downloads the whole library. When the provider
refuses downloads, Threadline asks for fewer files at a time and waits before it
reports a problem. What arrived is kept, and the next attempt continues from
there. If it persists, quit and reopen the provider's app.

## Threadline needs attention

Open **Health Center** for the complete message. Your library stays available and
Threadline keeps trying. Nothing that is waiting is discarded.

## The sync folder is unavailable or disconnected

Check that the provider's app is running and the folder is downloaded. Then
choose **Reconnect** in **Settings → Sync** and select the same folder.

## Joining a sync space fails

Select the existing folder, not a new one, and enter the exact recovery key of
that space. The system log names each step without paths or keys:

```bash
log show --last 30m --info --predicate \
  'subsystem == "com.ulisses.threadline" AND category == "sync-setup"'
```

Do not copy the local database between Macs.

## macOS cannot verify Threadline

This is expected, because the release is not notarized. Check where the DMG came
from and follow the [first launch](INSTALL.md#first-launch) steps. Never disable
Gatekeeper.

## macOS asks for a password after an update

It asks for your **Mac login password**, so that the new build can use the
Threadline key in your Keychain. Choose **Always Allow**. It never needs the
recovery key. Deny the request if you did not just update or open Threadline.

## Start at login does not work

Approve Threadline in **System Settings → General → Login Items**. If it is not
listed, the local signature was not accepted. Open Threadline yourself and leave
it in the menu bar.
