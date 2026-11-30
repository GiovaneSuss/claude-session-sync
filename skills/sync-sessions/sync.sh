#!/bin/bash
# sync.sh: keeps the Claude Code session list (the desktop app's sidebar) identical
# across every account, always with the newest version of each session.
#
# Only changes:  ~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_*.json
# Never:         deletes sessions, or touches ~/.claude/projects, scheduled-tasks.json or waiting-input.
#
# Flow: validate -> plan (only what changed since the last sync) -> verified .tar.gz backup
#       -> build and check the new files in a staging area -> swap file by file
#       (atomic rename, skipping anything the app changed meanwhile) -> verify -> save timestamp.
# A journal (journal.json) lets an interrupted run be resumed or discarded safely.
#
# Usage:
#   sync.sh                  sync (incremental)
#   sync.sh --full           compare every session, ignoring the timestamp
#   sync.sh --dry-run        only show what it would do
#   sync.sh --status         last sync and backups
#   sync.sh --restore [FILE] restore a backup (default: the newest). The app must be CLOSED.
#
# State, backups and log: ~/Library/Application Support/Claude/.session-sync/
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="$HOME/Library/Application Support/Claude"
ROOT="${CSS_ROOT:-$CLAUDE_DIR/claude-code-sessions}"
STATE="${CSS_STATE:-$CLAUDE_DIR/.session-sync}"

MODE=apply; FULL=0; RESTORE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE=dry; shift ;;
    --full) FULL=1; shift ;;
    --status) MODE=status; shift ;;
    --restore) MODE=restore
               if [ $# -ge 2 ] && [ "${2#--}" = "$2" ]; then RESTORE="$2"; shift 2; else RESTORE=latest; shift; fi ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "ERROR: unknown argument: $1"; exit 2 ;;
  esac
done

mkdir -p "$STATE" || { echo "ERROR: could not create $STATE"; exit 1; }

# Lock: no two runs at once. A lock left by a dead process is removed.
LOCK="$STATE/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    echo "ERROR: another sync is already running (pid $pid)"; exit 1
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || { echo "ERROR: could not create the lock at $LOCK"; exit 1; }
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT

/usr/bin/env python3 - "$HERE" "$ROOT" "$STATE" "$MODE" "$FULL" "$RESTORE" <<'PY'
import json, os, shutil, subprocess, sys, tarfile, time

HERE, ROOT, STATE, MODE, FULL, RESTORE = sys.argv[1:7]
FULL = FULL == '1'
STAGING = os.path.join(STATE, 'staging')
BACKUPS = os.path.join(STATE, 'backups')
JOURNAL = os.path.join(STATE, 'journal.json')
LAST = os.path.join(STATE, 'last_sync')
TARGETS = os.path.join(STATE, 'targets.json')
LOG = os.path.join(STATE, 'sync.log')
KEEP_BACKUPS = 10
MARGIN_MS = 5 * 60 * 1000          # look back 5 min before the last sync, to be safe
LIMIT = 10                         # max items per list in the report
CRASH_AFTER = int(os.environ.get('CSS_CRASH_AFTER', '-1'))  # testing only: simulate a crash


class Abort(Exception):
    pass


def now_ms():
    return int(time.time() * 1000)


def log(line):
    with open(LOG, 'a') as f:
        f.write('%s %s\n' % (time.strftime('%Y-%m-%d %H:%M:%S'), line))


def done(text, code=0, extra_log=''):
    print(text)
    log(text.split('\n', 1)[0] + extra_log)
    sys.exit(code)


def fsync_dir(d):
    fd = os.open(d, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_atomic(path, data):
    tmp = path + '.tmp'
    with open(tmp, 'wb') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    fsync_dir(os.path.dirname(path))


def write_json(path, obj):
    write_atomic(path, json.dumps(obj).encode())


def read_json_file(path, default=None):
    if not os.path.exists(path):
        return default
    with open(path, 'rb') as f:
        return json.loads(f.read())


def validate(root):
    p = subprocess.run(['bash', os.path.join(HERE, 'validate.sh'), '--root', root],
                       capture_output=True, text=True)
    return p.returncode == 0, (p.stdout.strip() or p.stderr.strip())


def session_ts(d):
    v = d.get('lastActivityAt')
    if not isinstance(v, (int, float)):
        v = d.get('createdAt', 0)
    return v if isinstance(v, (int, float)) else 0


def list_targets():
    out = []
    for acc in sorted(os.listdir(ROOT)):
        p = os.path.join(ROOT, acc)
        if acc.startswith('.') or not os.path.isdir(p):
            continue
        for org in sorted(os.listdir(p)):
            if not org.startswith('.') and os.path.isdir(os.path.join(p, org)):
                out.append(acc + '/' + org)
    return out


def is_session(name):
    return name.startswith('local_') and name.endswith('.json')


def fmt_ms(ms):
    return time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(ms / 1000))


def plural(n, word):
    return '%d %s%s' % (n, word, '' if n == 1 else 's')


# ---------------------------------------------------------------- report

def clip(s, n=60):
    s = ' '.join(str(s).split())
    return s if len(s) <= n else s[:n - 1] + '…'


def short_folder(t):
    acc, org = t.split('/')
    return '%s/%s' % (acc[:8], org[:8])


def counts(entries, scope):
    folders = {e['target'] for e in entries}
    return '%s (%s) into %s of %s (out of %s)' % (
        plural(len({e['name'] for e in entries}), 'session'), plural(len(entries), 'file'),
        plural(len(folders), 'folder'), plural(len({t.split('/')[0] for t in folders}), 'account'), scope)


def report(applied):
    """Detailed lines for the synced files: accounts, folders, sessions (each capped at LIMIT)."""
    if not applied:
        return ''
    titles, by_folder, by_session = {}, {}, {}
    for e in applied:
        titles[e['name']] = clip(e.get('title') or e['name'][:-5])
        by_folder.setdefault(e['target'], []).append(e['name'])
        by_session[e['name']] = by_session.get(e['name'], 0) + 1
    seen = {}
    for t in titles.values():
        seen[t] = seen.get(t, 0) + 1
    for n, t in list(titles.items()):                    # same title twice: add a short id
        if seen[t] > 1:
            titles[n] = '%s (%s)' % (t, n[6:14])
    accounts = sorted({t.split('/')[0] for t in by_folder})

    acc_list = ', '.join(a[:8] for a in accounts[:LIMIT])
    if len(accounts) > LIMIT:
        acc_list += ', +%d more' % (len(accounts) - LIMIT)
    lines = ['ACCOUNTS (%d): %s' % (len(accounts), acc_list)]

    # Folders that received exactly the same sessions share one line, so nothing repeats.
    groups = {}
    for t, names in by_folder.items():
        groups.setdefault(frozenset(names), []).append(t)
    order = sorted(groups, key=lambda g: (-len(g), sorted(groups[g])[0]))
    lines.append('FOLDERS (%d):' % len(by_folder))
    shown_folders, visited = 0, 0
    for g in order:
        if shown_folders >= LIMIT:
            break
        visited += 1
        fs = sorted(groups[g])[:LIMIT - shown_folders]
        shown_folders += len(fs)
        label = ', '.join(short_folder(t) for t in fs)
        if len(fs) < len(groups[g]):
            label += ', +%d more' % (len(groups[g]) - len(fs))
        names = sorted(g, key=lambda n: titles[n].lower())
        shown = ', '.join('"%s"' % titles[n] for n in names[:LIMIT])
        if len(names) > LIMIT:
            shown += ', +%d more' % (len(names) - LIMIT)
        each = ' each' if len(groups[g]) > 1 else ''
        lines.append('  %s: %s%s: %s' % (label, plural(len(names), 'session'), each, shown))
    hidden = sum(len(groups[g]) for g in order[visited:])   # groups never reached
    if hidden:
        lines.append('  +%d more folders' % hidden)

    sessions = sorted(by_session, key=lambda n: (-by_session[n], titles[n].lower()))
    lines.append('SESSIONS (%d):' % len(sessions))
    for n in sessions[:LIMIT]:
        lines.append('  "%s": %s' % (titles[n], plural(by_session[n], 'file')))
    if len(sessions) > LIMIT:
        lines.append('  +%d more sessions' % (len(sessions) - LIMIT))
    return '\n' + '\n'.join(lines)


# ---------------------------------------------------------------- backup

def make_backup():
    os.makedirs(BACKUPS, exist_ok=True)
    for n in os.listdir(BACKUPS):                       # leftovers of an interrupted backup
        if n.endswith('.partial'):
            os.remove(os.path.join(BACKUPS, n))
    size = 0
    for dp, _, fs in os.walk(ROOT):
        for f in fs:
            try:
                size += os.path.getsize(os.path.join(dp, f))
            except OSError:
                pass
    free = shutil.disk_usage(STATE).free
    if free < size * 3 + 200 * 1024 * 1024:
        raise Abort('not enough disk space for the backup (%d MB free)' % (free // 2**20))

    name = 'sessions-%s.tar.gz' % time.strftime('%Y%m%d-%H%M%S')
    final = os.path.join(BACKUPS, name)
    part = final + '.partial'
    base = os.path.basename(ROOT)
    added = 0
    with tarfile.open(part, 'w:gz') as tf:
        tf.add(ROOT, arcname=base, recursive=False)
        for dp, dns, fs in os.walk(ROOT):
            rel = os.path.relpath(dp, ROOT)
            for n in sorted(dns):
                tf.add(os.path.join(dp, n), arcname=os.path.normpath(os.path.join(base, rel, n)), recursive=False)
            for n in sorted(fs):
                try:
                    tf.add(os.path.join(dp, n), arcname=os.path.normpath(os.path.join(base, rel, n)), recursive=False)
                except FileNotFoundError:
                    continue                            # the app removed a temp file meanwhile: fine
                if is_session(n):
                    added += 1
    with open(part, 'rb') as f:
        os.fsync(f.fileno())

    # Verify: reopen it, read and parse every session in the archive.
    seen = 0
    with tarfile.open(part, 'r:gz') as tf:
        for m in tf:
            if m.isfile() and is_session(os.path.basename(m.name)):
                json.loads(tf.extractfile(m).read())
                seen += 1
    if seen != added or added == 0:
        os.remove(part)
        raise Abort('backup did not verify (%d sessions written, %d read back)' % (added, seen))
    os.replace(part, final)
    fsync_dir(BACKUPS)

    backups = sorted(n for n in os.listdir(BACKUPS) if n.startswith('sessions-') and n.endswith('.tar.gz'))
    for old in backups[:-KEEP_BACKUPS]:
        os.remove(os.path.join(BACKUPS, old))
    return name


# ---------------------------------------------------------------- plan

def build_plan(targets, full_mode, since_ms):
    cands = set()
    for t in targets:
        with os.scandir(os.path.join(ROOT, t)) as it:
            for e in it:
                if e.is_file() and is_session(e.name) and (full_mode or e.stat().st_mtime * 1000 > since_ms):
                    cands.add(e.name)

    entries = []
    for name in sorted(cands):
        versions = []
        for t in targets:
            p = os.path.join(ROOT, t, name)
            try:
                st = os.stat(p)
                with open(p, 'rb') as f:
                    data = f.read()
            except FileNotFoundError:
                versions.append((t, p, None, None, None))
                continue
            try:
                d = json.loads(data)
            except ValueError:
                raise Abort('unreadable JSON while planning: ' + os.path.relpath(p, ROOT))
            versions.append((t, p, st, data, d))
        present = [v for v in versions if v[2] is not None]
        if not present:
            continue
        win = max(present, key=lambda v: (session_ts(v[4]), v[2].st_mtime_ns))
        title = win[4].get('title') if isinstance(win[4].get('title'), str) else ''
        for t, p, st, data, _ in versions:
            if data == win[3]:
                continue
            entries.append({
                'dest': p, 'target': t, 'name': name, 'title': title,
                'exp': [st.st_mtime_ns, st.st_size] if st else None,
                'mtime_ns': win[2].st_mtime_ns,
                'data': win[3],
            })
    return entries


# ---------------------------------------------------------------- swap

def stage(entries, run_start, backup):
    shutil.rmtree(STAGING, ignore_errors=True)
    os.makedirs(STAGING)
    j = {'phase': 'staging', 'started_ms': run_start, 'backup': backup, 'entries': []}
    write_json(JOURNAL, j)
    for i, e in enumerate(entries):
        sp = os.path.join(STAGING, '%05d.json' % i)
        with open(sp, 'wb') as f:
            f.write(e['data'])
            f.flush()
            os.fsync(f.fileno())
        os.chmod(sp, 0o600)
        os.utime(sp, ns=(e['mtime_ns'], e['mtime_ns']))
        with open(sp, 'rb') as f:
            d = json.loads(f.read())
        if not isinstance(d, dict) or d.get('sessionId') != e['name'][:-5]:
            raise Abort('staged file does not check out: ' + os.path.relpath(e['dest'], ROOT))
        rec = {k: e[k] for k in ('dest', 'target', 'name', 'title', 'exp')}
        rec['staged'] = sp
        j['entries'].append(rec)
    fsync_dir(STAGING)
    j['phase'] = 'swapping'
    write_json(JOURNAL, j)          # from here on a crash is resumed, not discarded
    return j


def swap(j):
    """Returns (applied entries, skipped count, bad count)."""
    rb = os.path.join(STAGING, 'rollback')
    os.makedirs(rb, exist_ok=True)
    skipped, applied = 0, []
    for i, e in enumerate(j['entries']):
        sp, dest = e['staged'], e['dest']
        if not os.path.exists(sp):                       # already swapped by an interrupted run
            applied.append((i, e))
            continue
        try:
            st = os.stat(dest)
            cur = [st.st_mtime_ns, st.st_size]
        except FileNotFoundError:
            cur = None
        if cur != e['exp']:                              # the app changed this file: leave it for next time
            skipped += 1
            continue
        if cur is not None:
            shutil.copy2(dest, os.path.join(rb, '%05d.json' % i))
        os.replace(sp, dest)
        applied.append((i, e))
        if len(applied) == CRASH_AFTER:
            os._exit(99)
    for d in {os.path.dirname(e['dest']) for _, e in applied}:
        fsync_dir(d)

    # Check every swapped file; anything that does not check out goes back to the original.
    good, bad = [], 0
    for i, e in applied:
        dest = e['dest']
        try:
            with open(dest, 'rb') as f:
                ok = json.loads(f.read()).get('sessionId') == e['name'][:-5]
        except Exception:
            ok = False
        if ok:
            good.append(e)
            continue
        bad += 1
        orig = os.path.join(rb, '%05d.json' % i)
        if os.path.exists(orig):
            shutil.copy2(orig, dest + '.restore')
            os.replace(dest + '.restore', dest)
        elif e['exp'] is None:
            os.remove(dest)
    return good, skipped, bad


def finish(j, targets):
    write_atomic(LAST, str(j['started_ms']).encode())
    write_json(TARGETS, targets)
    shutil.rmtree(STAGING, ignore_errors=True)
    os.remove(JOURNAL)


def recover():
    """Handles an interrupted run. Returns a note for the summary, or ''."""
    if not os.path.exists(JOURNAL):
        shutil.rmtree(STAGING, ignore_errors=True)
        return ''
    try:
        j = read_json_file(JOURNAL)
    except ValueError:
        raise Abort('journal %s is unreadable; check it by hand before running again' % JOURNAL)
    if j.get('phase') == 'swapping':
        good, _, bad = swap(j)
        if bad:
            raise Abort('resume: %d files did not check out and were put back' % bad)
        finish(j, list_targets())
        return 'resumed an interrupted sync (%s). ' % plural(len(good), 'file')
    shutil.rmtree(STAGING, ignore_errors=True)
    os.remove(JOURNAL)
    return 'discarded an interrupted sync that had not changed anything yet. '


# ---------------------------------------------------------------- commands

def cmd_status():
    last = read_json_file(LAST)
    bks = sorted(n for n in os.listdir(BACKUPS) if n.endswith('.tar.gz')) if os.path.isdir(BACKUPS) else []
    parts = ['last sync: ' + (fmt_ms(last) if last else 'never'),
             'backups: %d%s' % (len(bks), (' (newest %s)' % bks[-1]) if bks else '')]
    if os.path.exists(JOURNAL):
        parts.append('an interrupted sync is pending (the next sync handles it)')
    print('STATUS: ' + '; '.join(parts))


def cmd_restore():
    if subprocess.run(['pgrep', '-f', '/Claude.app/Contents/'], capture_output=True).returncode == 0:
        done('ERROR: quit the Claude app (Cmd+Q) before restoring, and run this command in a terminal', 1)
    bks = sorted(n for n in os.listdir(BACKUPS) if n.endswith('.tar.gz')) if os.path.isdir(BACKUPS) else []
    if RESTORE == 'latest':
        if not bks:
            done('ERROR: no backups in ' + BACKUPS, 1)
        src = os.path.join(BACKUPS, bks[-1])
    else:
        src = RESTORE if os.path.isabs(RESTORE) else os.path.join(BACKUPS, RESTORE)
    if not os.path.isfile(src):
        done('ERROR: backup not found: ' + src, 1)

    tmp = os.path.join(STATE, 'restore-tmp')
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    base = os.path.basename(ROOT)
    with tarfile.open(src, 'r:gz') as tf:
        for m in tf.getmembers():
            if os.path.isabs(m.name) or '..' in m.name.split('/') or not (m.isfile() or m.isdir()) \
                    or m.name.split('/')[0] != base:
                done('ERROR: unexpected content in the backup (%s); nothing was changed' % m.name, 1)
        tf.extractall(tmp)
    restored = os.path.join(tmp, base)
    ok, msg = validate(restored)
    if not ok:
        done('ERROR: the backup failed validation (%s); nothing was changed' % msg, 1)
    pre = os.path.join(STATE, 'pre-restore-%s' % time.strftime('%Y%m%d-%H%M%S'))
    os.rename(ROOT, pre)
    os.rename(restored, ROOT)
    shutil.rmtree(tmp, ignore_errors=True)
    shutil.rmtree(STAGING, ignore_errors=True)
    for p in (JOURNAL, LAST, TARGETS):
        if os.path.exists(p):
            os.remove(p)
    done('OK: restored from %s; the previous version is in %s' % (os.path.basename(src), pre))


def cmd_sync(dry):
    run_start = now_ms()
    note = ''
    if dry:
        if os.path.exists(JOURNAL):
            note = 'an interrupted sync is pending (run without --dry-run to handle it). '
    else:
        note = recover()

    ok, vmsg = validate(ROOT)
    if not ok:
        raise Abort('validation failed before syncing, nothing was changed: ' + vmsg)

    targets = list_targets()
    known = read_json_file(TARGETS, []) or []
    new = [t for t in targets if t not in known]
    last = read_json_file(LAST)
    full_mode = FULL or last is None or bool(new)
    since = (last - MARGIN_MS) if last else 0
    kind = 'full' if full_mode else 'incremental since %s' % fmt_ms(last)
    scope = '%s in %s' % (plural(len(targets), 'folder'), plural(len({t.split('/')[0] for t in targets}), 'account'))

    entries = build_plan(targets, full_mode, since)

    if dry:
        if not entries:
            print('DRY-RUN: %salready in sync (%s; mode %s)' % (note, scope, kind))
            return
        print('DRY-RUN: %swould sync %s; mode %s%s' % (note, counts(entries, scope), kind, report(entries)))
        return
    if not entries:
        write_atomic(LAST, str(run_start).encode())
        write_json(TARGETS, targets)
        done('OK: %salready in sync (%s; mode %s)' % (note, scope, kind))

    backup = make_backup()
    j = stage(entries, run_start, backup)
    good, skipped, bad = swap(j)
    if bad:
        shutil.rmtree(STAGING, ignore_errors=True)
        os.remove(JOURNAL)
        raise Abort('%d files did not check out after the swap and were put back; backup %s' % (bad, backup))
    finish(j, targets)

    ok, vmsg = validate(ROOT)
    tail = '' if ok else ' WARNING, final validation: ' + vmsg
    skip = '; %s skipped because the app was writing them (next sync picks them up)' % plural(skipped, 'file') \
        if skipped else ''
    done('OK: %ssynced %s%s; mode %s%s%s' % (note, counts(good, scope), skip, kind, tail, report(good)),
         0 if ok else 1, extra_log='; backup ' + backup)


try:
    if not os.path.isdir(ROOT):
        raise Abort('session folder not found: ' + ROOT)
    if MODE == 'status':
        cmd_status()
    elif MODE == 'restore':
        cmd_restore()
    else:
        cmd_sync(MODE == 'dry')
except Abort as e:
    j = read_json_file(JOURNAL) if os.path.exists(JOURNAL) else None
    if j and j.get('phase') == 'staging':           # nothing real was touched: discard
        shutil.rmtree(STAGING, ignore_errors=True)
        os.remove(JOURNAL)
    done('ERROR: ' + str(e), 1)
except KeyboardInterrupt:
    done('ERROR: interrupted; run it again to resume or discard safely', 1)
except Exception as e:
    hint = ' Run it again to resume.' if os.path.exists(JOURNAL) else ' Nothing was changed.'
    done('ERROR (unexpected): %s: %s.%s' % (type(e).__name__, e, hint), 1)
PY
