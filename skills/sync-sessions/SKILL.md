---
name: sync-sessions
description: Syncs the Claude Code session history (the desktop app's sidebar list) across every account logged in on this Mac, so the same sessions show up after switching accounts. Use when the user asks to sync sessions/history between accounts, says they switched accounts and can't see their history, or invokes /sync-sessions.
---

# Sync sessions across accounts

The scripts do all the work and all the safety checks. Spend as few tokens as possible: **do not read the scripts, do not list the folders, do not investigate anything** unless something fails.

## The one step

`<skill dir>` is the folder holding this SKILL.md (the "Base directory" given when the skill loads). The scripts sit next to it.

```bash
bash "<skill dir>"/sync.sh
```

If the user passed arguments to the skill (for example `--full`, `--dry-run`, `--status`), append them to the command.

## Reply

Write the reply **in the language the user is writing in**, built only from the script's output. Never mention the backup.

When the output starts with `OK` and lists `ACCOUNTS` / `FOLDERS` / `SESSIONS` (and the same for `DRY-RUN`, phrased as "would sync"):

1. One opening sentence: how many sessions and files were synced, across how many folders and accounts.
2. **Accounts synced:** the `ACCOUNTS` list.
3. **Folders with synced sessions:** one bullet per folder: the folder, how many sessions, and the session titles.
4. **Sessions:** one bullet per session: the title and how many files (one file per folder that received it).
5. Keep every `+N more` exactly as the script prints it. The script already caps each list at 10, so do not add or drop items.
6. If the summary line mentions skipped files, say in one sentence that the app was writing them and the next sync picks them up.
7. Close with two short lines:
   - if the sessions do not show up in the sidebar, quit the app (Cmd+Q) and open it again;
   - if they want more details about this sync, they can just ask.

Folders print as `<account>/<org>`, the first 8 characters of each id. Show them as they are. One `FOLDERS` line can name several folders that received exactly the same sessions (`N sessions each`): keep them together in one bullet. A short id in parentheses after a title tells apart sessions that share that title: keep it.

When the output is `OK: ... already in sync`, reply with one sentence saying everything was already in sync. `STATUS:` lines are relayed in one sentence.

## When the output starts with `ERROR`

1. Run `bash "<skill dir>"/validate.sh` and relay both lines to the user, in their language.
2. Only then, and only if the user asks, investigate. The log is at `~/Library/Application Support/Claude/.session-sync/sync.log`.
3. `ERROR: another sync is already running`: wait a few seconds and run it again, once.
4. An interrupted sync (crash, power loss, Ctrl+C) is fixed by running `sync.sh` again. It resumes or discards the interrupted run safely.

## Rules

- Never edit, move or delete by hand the `local_*.json` files, the backups or the `.session-sync` folder.
- Restoring a backup (`sync.sh --restore [file]`) needs the Claude app **closed**, so it cannot run from here. If the user asks, give them the command to run in a terminal after Cmd+Q:
  `bash "<skill dir>"/sync.sh --restore`

## Quick reference

| Command | What it does |
|---|---|
| `sync.sh` | Incremental sync: only what changed since the last sync, with a 5-minute margin |
| `sync.sh --full` | Compare every session |
| `sync.sh --dry-run` | Show what it would do, change nothing |
| `sync.sh --status` | Last sync and backups |
| `sync.sh --restore [file]` | Restore a backup (default: the newest). App closed. |
| `validate.sh` | Only checks the structure and whether the folders are in sync |

What it changes: only `~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_*.json`. The conversations in `~/.claude/projects` are already shared by every account and are never touched. Sessions are never deleted: a session deleted in one account comes back on the next `--full` if it still exists in another.

State, backups (the newest 10), journal and log: `~/Library/Application Support/Claude/.session-sync/`.
