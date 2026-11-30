#!/bin/bash
# validate.sh: checks the structure of the Claude desktop (Code tab) session folders.
# READ-ONLY. Never changes anything.
#
#   claude-code-sessions/<account-uuid>/<org-uuid>/local_*.json
#
# Output: one line, "OK: ..." (exit 0) or "ERROR: ..." (exit 1).
#
# Usage: validate.sh [--root DIR]
set -euo pipefail

ROOT="${CSS_ROOT:-$HOME/Library/Application Support/Claude/claude-code-sessions}"
PROJECTS="${CSS_PROJECTS:-$HOME/.claude/projects}"

while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "ERROR: unknown argument: $1"; exit 2 ;;
  esac
done

exec /usr/bin/env python3 - "$ROOT" "$PROJECTS" <<'PY'
import json, os, re, sys, time

root, projects = sys.argv[1], sys.argv[2]
UUID = re.compile(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')

def fail(msg):
    print("ERROR: " + msg)
    sys.exit(1)

def load(path):
    # The app rewrites these files constantly: retry before calling it an error.
    err = None
    for _ in range(3):
        try:
            with open(path, 'rb') as f:
                return json.loads(f.read())
        except (ValueError, OSError) as e:
            err = e
            time.sleep(0.5)
    raise err

if not os.path.isdir(root):
    fail("folder not found: " + root)

accounts, folders = [], []
for acc in sorted(os.listdir(root)):
    if acc.startswith('.'):
        continue
    p = os.path.join(root, acc)
    if not os.path.isdir(p) or not UUID.match(acc):
        fail("unexpected entry at the root (did the app's format change?): " + acc)
    accounts.append(acc)
    for org in sorted(os.listdir(p)):
        if org.startswith('.'):
            continue
        q = os.path.join(p, org)
        if not os.path.isdir(q) or not UUID.match(org):
            fail("unexpected entry in %s (did the app's format change?): %s" % (acc[:8], org))
        folders.append(q)

if not accounts:
    fail("no accounts found in " + root)

per_folder, all_ids, clis = {}, set(), set()
nfiles = 0
for q in folders:
    ids = set()
    for name in os.listdir(q):
        if not (name.startswith('local_') and name.endswith('.json')):
            continue
        rel = os.path.relpath(os.path.join(q, name), root)
        try:
            d = load(os.path.join(q, name))
        except Exception as e:
            fail("unreadable JSON: %s (%s)" % (rel, e))
        if not isinstance(d, dict):
            fail("JSON is not an object: " + rel)
        if d.get('sessionId') != name[:-5]:
            fail("sessionId does not match the file name: " + rel)
        ts = d.get('lastActivityAt', d.get('createdAt'))
        if not isinstance(ts, (int, float)) or isinstance(ts, bool):
            fail("no numeric lastActivityAt/createdAt: " + rel)
        cli = d.get('cliSessionId')
        if isinstance(cli, str) and cli:
            clis.add(cli)
        ids.add(name)
        nfiles += 1
    per_folder[q] = ids
    all_ids |= ids

if not all_ids:
    fail("no sessions found")

transcripts = set()
if os.path.isdir(projects):
    for pdir in os.listdir(projects):
        full = os.path.join(projects, pdir)
        if os.path.isdir(full):
            for n in os.listdir(full):
                if n.endswith('.jsonl'):
                    transcripts.add(n[:-6])
no_transcript = len(clis - transcripts)

missing = sum(len(all_ids - ids) for ids in per_folder.values())
sync = "every folder has every session" if missing == 0 else "%d files missing across folders" % missing

print("OK: %d accounts, %d folders, %d unique sessions, %d files; %s; %d without transcript"
      % (len(accounts), len(folders), len(all_ids), nfiles, sync, no_transcript))
PY
