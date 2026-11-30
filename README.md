# claude-session-sync

Keeps the Claude Code session list (the sidebar of the desktop app's Code tab) identical across every account logged in on this Mac. When one account hits its limit and you switch to another, your history is still there.

Ships as the Claude Code plugin `session-sync`, with the skill `/sync-sessions`.

## Why it works

- The **conversations** live in `~/.claude/projects` and are already shared by every account. This tool **never touches that folder**.
- The **sidebar's session list** is kept per account and organization, in `~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_*.json`. That is all the sync changes: it copies the newest version of each session into every folder.

## Install

```bash
claude plugin marketplace add GiovaneSuss/claude-session-sync
```

```bash
claude plugin install session-sync@session-sync
```

Then, in a session: `/sync-sessions`.

## Update

Updating takes two steps: the first refreshes the marketplace (the catalog), the second updates the installed plugin. The first one alone leaves the plugin on the old version.

```bash
claude plugin marketplace update session-sync
```

```bash
claude plugin update session-sync@session-sync
```

Then restart the Claude app (Cmd+Q and open it again); `/reload-skills` is not enough.

If you also keep a standalone copy of the skill in `~/.claude/skills/sync-sessions`, delete it: it has the same name, so `/sync-sessions` keeps opening that copy instead of the plugin's. The plugin's version is always reachable as `/session-sync:sync-sessions`.

## Development

For development, point the marketplace at a local clone instead: `claude plugin marketplace add <clone folder>`.

You can also run the scripts directly, from inside the clone:

```bash
bash skills/sync-sessions/sync.sh --dry-run
```

## Commands

| Command | What it does |
|---|---|
| `sync.sh` | Incremental sync: only what changed since the last sync, with a 5-minute margin |
| `sync.sh --full` | Compare every session |
| `sync.sh --dry-run` | Show what it would do, change nothing |
| `sync.sh --status` | Last sync and backups |
| `sync.sh --restore [file]` | Restore a backup (default: the newest). The app must be **closed** |
| `validate.sh` | Read-only: checks the structure and whether the folders are in sync |

The output is short so it costs few tokens when Claude runs it: a summary line (`OK: …` or `ERROR: …`). After a sync with changes, it adds the accounts, folders and sessions that were synced, each list capped at 10 with `+N more`. The skill turns that into a reply in the user's language.

## Safety

- **Validates first.** If the folder structure or any JSON is not what it expects (for example after an app update), it refuses and changes nothing.
- **Verified `.tar.gz` backup** of the whole session folder before any change: once written, it reopens the archive and parses every session in it. It keeps the newest 10.
- **Staging area on the same disk.** It builds and checks the new files in a staging area (not `/tmp`, which macOS clears on reboot). The real files are only touched after that.
- **File-by-file swap** with an atomic `rename`: each file is whole, either the old one or the new one, never half-written. If the app changed a file after planning, that file is skipped and left for the next sync.
- **Journal (`journal.json`).** After a crash, power loss or Ctrl+C, the next run discards what had not been swapped yet, or resumes the swap where it stopped.
- **Lock** against two runs at once. A lock left by a dead process is removed automatically.
- **Never deletes sessions.** A session deleted in one account comes back on the next `--full` if it still exists in another.

State, backups, journal and log: `~/Library/Application Support/Claude/.session-sync/`.

## Limitations

- These folders are internal to the app, and an update may change their format. If that happens, `validate.sh` refuses.
- The app may need a restart (Cmd+Q) to show newly synced sessions.
- Sessions that used one account's connectors may open without them in another account. The history shows up normally.
- macOS only. Needs `python3`, which comes with the Command Line Tools.

## Testing

The scripts accept `CSS_ROOT` and `CSS_STATE` so they can run on a copy of the folders. `CSS_CRASH_AFTER=N` kills `sync.sh` after N swaps, to test resuming:

```bash
cp -Rp ~/Library/Application\ Support/Claude/claude-code-sessions /tmp/t-root
```

```bash
CSS_ROOT=/tmp/t-root CSS_STATE=/tmp/t-state CSS_CRASH_AFTER=2 bash skills/sync-sessions/sync.sh --full
```

```bash
CSS_ROOT=/tmp/t-root CSS_STATE=/tmp/t-state bash skills/sync-sessions/sync.sh
```
