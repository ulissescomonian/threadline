# Architecture

Threadline is a native SwiftUI and AppKit app written in Swift 6.1. Each Mac owns
an independent library. Macs exchange encrypted files through a folder and never
share a database.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/how-it-works-dark.svg">
    <img src="images/how-it-works-light.svg" width="900" alt="Sessions are imported read-only into a local library on each Mac. Recent sessions and library records travel encrypted through a cloud folder.">
  </picture>
</p>

## Modules

| Module | Responsibility |
| --- | --- |
| `ProviderKit` | Finds and parses Claude Code and Codex histories, and adds received sessions to them |
| `ConversationCore` | Models, SQLite and FTS5, compression, encryption, folder transport, devices |
| `ThreadlineRuntime` | Import, automatic runs, sync, session exchange, health |
| `Threadline` | The app: library, transcripts, menu bar, settings |
| `ThreadlineAgent` | Embedded prototype, not used by the automatic runs |
| `CZstd` | The unmodified Zstandard decoder, for sessions Codex compacted |

Dependencies point to the lower layers. The interface reads through its own
read-only database connection, so it never waits for an import or a sync.

## An automatic run

The app owns these runs, also when only its menu bar icon is visible:

1. **Import** what changed in the Claude Code and Codex histories.
2. **Exchange sessions**, if Continue on Another Mac is on. Received sessions are
   applied before local ones are shared, newest first.
3. **Sync the library** with the other Macs.
4. **Optimize storage**, if it is on and the sync succeeded.

A run starts when the app opens, when the Mac wakes, 15 seconds after the last
change in a history, and every five minutes. Only one run happens at a time.
Requests that arrive meanwhile become a single follow-up run, and **Sync Now** is
one of those requests.

Automatic runs are quiet. They show no spinner or alert and update the library
once, at the end, without moving the selection. Only a long exchange of sessions
shows a counter. A failure appears as **Needs attention** and is retried.

## Import

Histories are untrusted input. Files, lines, messages, and events have size
limits, unsafe links are rejected, and a line that is still being written is read
in the next run.

- **Claude Code**: project JSONL files. Sessions and subagents are separate
  conversations. The library does not keep hidden reasoning or signatures.
- **Codex**: active and archived rollout files. The Codex app-server supplies only
  the sessions without a readable file, and never replaces one that was imported
  from its file.

Fingerprints let Threadline skip what did not change.

## Library sync

- Every Mac writes only to its own area of the folder. Records are immutable and
  numbered, so a file that arrives late, twice, or out of order is harmless.
- Conversations are compressed with LZFSE and sealed with AES-GCM. The compact
  format is used only when every active Mac can read it.
- A signed manifest identifies the sync space. Device profiles are encrypted.
- A Mac advances only through records it verified, without gaps. Temporary and
  partial files are ignored, and invalid records are quarantined.
- Optimization writes an authenticated index before it removes the older versions
  this Mac published. Readers stop at a gap that the index does not explain.
- When the same conversation diverges, both versions are kept as explicit forks.

## Session exchange

Continue on Another Mac works with the original session files, separately from the
library.

- A session is split into encrypted blocks named by their content, so growth
  uploads only the tail.
- The index is written before unused blocks are removed. Sessions older than 30
  days leave the folder.
- A received location must be a project folder (Claude Code) or a date folder
  (Codex) with a valid session identifier. Links are never followed.
- Threadline can create a file, or append the missing lines to one that has been
  quiet for 10 minutes and is contained in the received version. A file that
  another process has open is left alone.
- When Codex compacted a session, it continues in a plain file beside the
  compacted one, which Codex prefers.
- `codex resume` shows only the sessions Codex registered, so Threadline asks its
  app-server for a full listing after it adds files. It never opens the databases
  of Codex.

## Local files

| Purpose | Default location |
| --- | --- |
| Threadline data | `~/Library/Application Support/Threadline` |
| Claude Code histories | `$CLAUDE_CONFIG_DIR`, otherwise `~/.claude` |
| Codex histories | `$CODEX_HOME`, otherwise `~/.codex` |

Inside the Threadline folder:

- `Threadline.sqlite`: library and search index, in readable form
- `sync-configuration.json`: chosen folder and the permission to open it
- `session-continuity.json`: which sessions were shared and received
- `device-id` and `device-registry.json`: this Mac and the known devices

Set `THREADLINE_APP_SUPPORT` to use another folder. Tests always use temporary
ones. Do not let two processes share one library.

## Tests

`make test` runs XCTest and Swift Testing suites that cover parsing, migrations,
search, conflicts, encryption, compression, atomic publication, late and partial
files, optimization, session exchange, recovery, and scheduling. All fixtures are
synthetic. CI runs them on every push and packages a release bundle.
