# Syncing your Macs

Threadline syncs through a folder in iCloud Drive, OneDrive, or Google Drive. The
provider's own Mac app uploads and downloads the files, and they count against
your storage. There is no Threadline server.

## Set up the first Mac

1. Open **Settings → Sync** and choose your provider.
2. Choose **Create New** and select a new, empty folder inside the provider's
   folder.
3. Save the recovery key in a password manager.
4. Keep Threadline open until the provider finishes uploading.

> [!CAUTION]
> Anyone with the recovery key and the folder can read your synced
> conversations. Without the key, another Mac cannot join. It is not stored in
> the folder, and Threadline cannot recover it for you.

## Add another Mac

1. Install the same version of Threadline.
2. Wait until the provider shows the folder on this Mac.
3. In **Settings → Sync**, choose the provider and **Join Existing**.
4. Select the Threadline folder, or the folder that contains it, and enter the
   recovery key. A Mac that already used this space finds the key in its Keychain.
5. Leave Threadline running. The first sync brings the whole library.

You can connect more than two Macs. They appear in **Settings → Devices**, where
you can rename or remove them.

### About the folder

- Keep it downloaded on every Mac, and do not edit its files.
- Do not choose the history folder of Claude Code or Codex, a repository, or a
  folder with other files.

## Continue on Another Mac

Turn it on in **Settings → Sync** on each Mac. Sessions from the last 30 days
then appear in `claude --resume` and `codex resume` for the same project.

**What to expect**

- The most recent sessions arrive first, before the rest of the library.
  Settings and the menu bar show how many are still on their way.
- When a session grows, only the new part is uploaded.
- An open session is sent at most once an hour. Close it, or choose **Sync Now**,
  before you switch Macs.
- A session is updated only after it has been quiet for 10 minutes. One that is
  open in a terminal or app is never touched.
- If both Macs continue the same session, both versions are kept as separate
  sessions.
- A session that you removed from a Mac does not come back to it.

**Projects and paths**

Both tools list sessions by project folder, so use the same path on every Mac.
Codex records absolute paths. When they differ, use `codex resume --all`.

**Codex details**

Threadline asks the `codex` command to list the sessions it added. A session that
was continued on another Mac keeps its old date in the list until you open it.
Sessions that Codex already compacted are shared too.

**What is shared**

An encrypted copy of the complete session file. Subagent transcripts, tool result
attachments, and Codex side chats are not included.

**What it may change on your Mac**

It can create a session file, or append the missing lines to one that is quiet
and fully contained in the received version. It never rewrites, moves, or deletes
existing content.

## When things sync

While Threadline is running, it looks for changes:

- when it opens and when the Mac wakes;
- 15 seconds after the last change in the Claude Code or Codex history;
- every five minutes.

A new conversation is sent right away. One that is changing is sent after 10
quiet minutes, or at most hourly while it stays active. **Sync Now** sends
everything that is waiting.

Quitting Threadline stops the sync. Closing its window does not.

## Storage

Conversations are compressed before encryption. Every update publishes the whole
conversation, so older versions add up. Turn on **Settings → Sync → Optimize** to
keep only the newest version of each conversation published by this Mac.

- It starts after every active Mac runs Threadline 1.1 or later.
- It only removes files that this Mac published.
- It never touches the histories of Claude Code or Codex.

## Conflicts

If the same conversation takes different paths on two Macs, Threadline keeps both
and shows them in **Needs Attention**. It never picks one and discards the other.

## Change the provider or folder

1. Let every Mac finish syncing, then quit Threadline on all but one.
2. On that Mac, choose the new provider in **Settings → Sync**, then **Move to
   Another Folder**, and select a new, empty folder.
3. Keep Threadline open until it finishes verifying, and wait for the upload.
4. On the others, choose **Follow Existing Move** and select the new folder.
5. Check a second Mac before you delete the old folder yourself.

Do not leave another Mac writing to the old folder during the move.

**Local Only** stops syncing. It does not delete your library, your histories, or
the cloud folder.

## Remove a device

A removed Mac stops participating once it sees the change. This is cooperative:
it does not erase what that Mac already received, and Threadline cannot rotate
the recovery key yet.
