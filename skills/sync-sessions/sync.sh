#!/bin/bash
# sync.sh — deixa a lista de sessões do Claude Code (barra lateral do app desktop)
# idêntica em todas as contas, sempre com a versão mais recente de cada sessão.
#
# Só altera:  ~/Library/Application Support/Claude/claude-code-sessions/<conta>/<org>/local_*.json
# Nunca:      apaga sessões, mexe em ~/.claude/projects, scheduled-tasks.json ou waiting-input.
#
# Fluxo: valida -> planeja (só o que mudou desde o último sync) -> backup .tar.gz conferido
#        -> monta e valida os arquivos novos numa área temporária -> troca arquivo a arquivo
#        (rename atômico, pulando o que o app alterou no meio) -> valida -> grava o timestamp.
# Um diário (journal.json) permite retomar ou descartar com segurança um sync interrompido.
#
# Uso:
#   sync.sh                  sincroniza (incremental)
#   sync.sh --full           compara todas as sessões, ignorando o timestamp
#   sync.sh --dry-run        só mostra o que faria
#   sync.sh --status         último sync e backups
#   sync.sh --restore [ARQ]  restaura um backup (padrão: o mais recente). Exige o app FECHADO.
#
# Estado, backups e log: ~/Library/Application Support/Claude/.session-sync/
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
    *) echo "ERRO: argumento desconhecido: $1"; exit 2 ;;
  esac
done

mkdir -p "$STATE" || { echo "ERRO: não consegui criar $STATE"; exit 1; }

# Lock: impede duas execuções ao mesmo tempo. Lock de processo morto é removido.
LOCK="$STATE/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    echo "ERRO: outro sync já está rodando (pid $pid)"; exit 1
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || { echo "ERRO: não consegui criar o lock em $LOCK"; exit 1; }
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
MARGIN_MS = 5 * 60 * 1000          # volta 5 min antes do último sync, por segurança
CRASH_AFTER = int(os.environ.get('CSS_CRASH_AFTER', '-1'))  # só para teste de interrupção


class Abort(Exception):
    pass


def now_ms():
    return int(time.time() * 1000)


def log(line):
    with open(LOG, 'a') as f:
        f.write('%s %s\n' % (time.strftime('%Y-%m-%d %H:%M:%S'), line))


def done(line, code=0):
    print(line)
    log(line)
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


# ---------------------------------------------------------------- backup

def make_backup():
    os.makedirs(BACKUPS, exist_ok=True)
    for n in os.listdir(BACKUPS):                       # sobras de backup interrompido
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
        raise Abort('pouco espaço em disco para o backup (%d MB livres)' % (free // 2**20))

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
                    continue                            # o app apagou um temporário no meio: ok
                if is_session(n):
                    added += 1
    with open(part, 'rb') as f:
        os.fsync(f.fileno())

    # Confere: abre de novo, lê e faz parse de cada sessão do arquivo.
    seen = 0
    with tarfile.open(part, 'r:gz') as tf:
        for m in tf:
            if m.isfile() and is_session(os.path.basename(m.name)):
                json.loads(tf.extractfile(m).read())
                seen += 1
    if seen != added or added == 0:
        os.remove(part)
        raise Abort('backup não conferiu (%d sessões gravadas, %d lidas)' % (added, seen))
    os.replace(part, final)
    fsync_dir(BACKUPS)

    backups = sorted(n for n in os.listdir(BACKUPS) if n.startswith('sessions-') and n.endswith('.tar.gz'))
    for old in backups[:-KEEP_BACKUPS]:
        os.remove(os.path.join(BACKUPS, old))
    return name


# ---------------------------------------------------------------- plano

def build_plan(targets, full_mode, since_ms):
    cands = set()
    for t in targets:
        with os.scandir(os.path.join(ROOT, t)) as it:
            for e in it:
                if e.is_file() and is_session(e.name) and (full_mode or e.stat().st_mtime * 1000 > since_ms):
                    cands.add(e.name)

    entries, sessions = [], 0
    for name in sorted(cands):
        versions = []
        for t in targets:
            p = os.path.join(ROOT, t, name)
            try:
                st = os.stat(p)
                with open(p, 'rb') as f:
                    data = f.read()
            except FileNotFoundError:
                versions.append((p, None, None, None))
                continue
            try:
                d = json.loads(data)
            except ValueError:
                raise Abort('JSON ilegível durante o planejamento: ' + os.path.relpath(p, ROOT))
            versions.append((p, st, data, d))
        present = [v for v in versions if v[1] is not None]
        if not present:
            continue
        win = max(present, key=lambda v: (session_ts(v[3]), v[1].st_mtime_ns))
        touched = False
        for p, st, data, _ in versions:
            if data == win[2]:
                continue
            entries.append({
                'dest': p,
                'exp': [st.st_mtime_ns, st.st_size] if st else None,
                'mtime_ns': win[1].st_mtime_ns,
                'data': win[2],
            })
            touched = True
        sessions += touched
    return entries, sessions


# ---------------------------------------------------------------- troca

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
        if not isinstance(d, dict) or d.get('sessionId') != os.path.basename(e['dest'])[:-5]:
            raise Abort('arquivo montado não confere: ' + os.path.relpath(e['dest'], ROOT))
        j['entries'].append({'dest': e['dest'], 'staged': sp, 'exp': e['exp']})
    fsync_dir(STAGING)
    j['phase'] = 'swapping'
    write_json(JOURNAL, j)          # a partir daqui um crash é retomado, não descartado
    return j


def swap(j):
    rb = os.path.join(STAGING, 'rollback')
    os.makedirs(rb, exist_ok=True)
    swapped, skipped, applied = 0, 0, []
    for i, e in enumerate(j['entries']):
        sp, dest = e['staged'], e['dest']
        if not os.path.exists(sp):                       # já trocado numa execução interrompida
            applied.append((i, e))
            swapped += 1
            continue
        try:
            st = os.stat(dest)
            cur = [st.st_mtime_ns, st.st_size]
        except FileNotFoundError:
            cur = None
        if cur != e['exp']:                              # o app mexeu nesse arquivo: fica para o próximo
            skipped += 1
            continue
        if cur is not None:
            shutil.copy2(dest, os.path.join(rb, '%05d.json' % i))
        os.replace(sp, dest)
        applied.append((i, e))
        swapped += 1
        if swapped == CRASH_AFTER:
            os._exit(99)
    for d in {os.path.dirname(e['dest']) for _, e in applied}:
        fsync_dir(d)

    # Confere cada arquivo trocado; o que não conferir volta ao original.
    bad = 0
    for i, e in applied:
        dest = e['dest']
        try:
            with open(dest, 'rb') as f:
                ok = json.loads(f.read()).get('sessionId') == os.path.basename(dest)[:-5]
        except Exception:
            ok = False
        if ok:
            continue
        bad += 1
        orig = os.path.join(rb, '%05d.json' % i)
        if os.path.exists(orig):
            shutil.copy2(orig, dest + '.restore')
            os.replace(dest + '.restore', dest)
        elif e['exp'] is None:
            os.remove(dest)
    return swapped - bad, skipped, bad


def finish(j, targets):
    write_atomic(LAST, str(j['started_ms']).encode())
    write_json(TARGETS, targets)
    shutil.rmtree(STAGING, ignore_errors=True)
    os.remove(JOURNAL)


def recover():
    """Trata um sync interrompido. Devolve uma frase para o resumo, ou ''."""
    if not os.path.exists(JOURNAL):
        shutil.rmtree(STAGING, ignore_errors=True)
        return ''
    try:
        j = read_json_file(JOURNAL)
    except ValueError:
        raise Abort('diário %s ilegível; confira à mão antes de rodar de novo' % JOURNAL)
    if j.get('phase') == 'swapping':
        ok, skipped, bad = swap(j)
        if bad:
            raise Abort('retomada: %d arquivos não conferiram e voltaram ao original' % bad)
        finish(j, list_targets())
        return 'sync interrompido retomado (%d arquivos). ' % ok
    shutil.rmtree(STAGING, ignore_errors=True)
    os.remove(JOURNAL)
    return 'sync interrompido antes da troca foi descartado (nada tinha mudado). '


# ---------------------------------------------------------------- comandos

def cmd_status():
    last = read_json_file(LAST)
    bks = sorted(n for n in os.listdir(BACKUPS) if n.endswith('.tar.gz')) if os.path.isdir(BACKUPS) else []
    parts = ['último sync: ' + (fmt_ms(last) if last else 'nunca'),
             'backups: %d%s' % (len(bks), (' (mais recente %s)' % bks[-1]) if bks else '')]
    if os.path.exists(JOURNAL):
        parts.append('há um sync interrompido (o próximo sync resolve)')
    print('STATUS: ' + '; '.join(parts))


def cmd_restore():
    if subprocess.run(['pgrep', '-f', '/Claude.app/Contents/'], capture_output=True).returncode == 0:
        done('ERRO: feche o app Claude (Cmd+Q) antes de restaurar e rode este comando num terminal', 1)
    bks = sorted(n for n in os.listdir(BACKUPS) if n.endswith('.tar.gz')) if os.path.isdir(BACKUPS) else []
    if RESTORE == 'latest':
        if not bks:
            done('ERRO: nenhum backup em ' + BACKUPS, 1)
        src = os.path.join(BACKUPS, bks[-1])
    else:
        src = RESTORE if os.path.isabs(RESTORE) else os.path.join(BACKUPS, RESTORE)
    if not os.path.isfile(src):
        done('ERRO: backup não encontrado: ' + src, 1)

    tmp = os.path.join(STATE, 'restore-tmp')
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    base = os.path.basename(ROOT)
    with tarfile.open(src, 'r:gz') as tf:
        for m in tf.getmembers():
            if os.path.isabs(m.name) or '..' in m.name.split('/') or not (m.isfile() or m.isdir()) \
                    or m.name.split('/')[0] != base:
                done('ERRO: backup com conteúdo inesperado (%s); nada foi alterado' % m.name, 1)
        tf.extractall(tmp)
    restored = os.path.join(tmp, base)
    ok, msg = validate(restored)
    if not ok:
        done('ERRO: o backup não passou na validação (%s); nada foi alterado' % msg, 1)
    pre = os.path.join(STATE, 'pre-restore-%s' % time.strftime('%Y%m%d-%H%M%S'))
    os.rename(ROOT, pre)
    os.rename(restored, ROOT)
    shutil.rmtree(tmp, ignore_errors=True)
    shutil.rmtree(STAGING, ignore_errors=True)
    for p in (JOURNAL, LAST, TARGETS):
        if os.path.exists(p):
            os.remove(p)
    done('OK: restaurado de %s; a versão anterior ficou em %s' % (os.path.basename(src), pre))


def cmd_sync(dry):
    run_start = now_ms()
    note = ''
    if dry:
        if os.path.exists(JOURNAL):
            note = 'há um sync interrompido (rode sem --dry-run para resolver). '
    else:
        note = recover()

    ok, vmsg = validate(ROOT)
    if not ok:
        raise Abort('validação falhou antes do sync, nada foi alterado: ' + vmsg)

    targets = list_targets()
    known = read_json_file(TARGETS, []) or []
    new = [t for t in targets if t not in known]
    last = read_json_file(LAST)
    full_mode = FULL or last is None or bool(new)
    since = (last - MARGIN_MS) if last else 0
    kind = 'completo' if full_mode else 'incremental desde %s' % fmt_ms(last)

    entries, sessions = build_plan(targets, full_mode, since)
    accounts = len({t.split('/')[0] for t in targets})

    if dry:
        print('DRY-RUN: %s%d sessões seriam atualizadas (%d arquivos) em %d pastas de %d contas; modo %s'
              % (note, sessions, len(entries), len(targets), accounts, kind))
        return
    if not entries:
        write_atomic(LAST, str(run_start).encode())
        write_json(TARGETS, targets)
        done('OK: %sjá estava tudo em sincronia (%d pastas de %d contas; modo %s)'
             % (note, len(targets), accounts, kind))

    backup = make_backup()
    j = stage(entries, run_start, backup)
    ok_n, skipped, bad = swap(j)
    if bad:
        shutil.rmtree(STAGING, ignore_errors=True)
        os.remove(JOURNAL)
        raise Abort('%d arquivos não conferiram depois da troca e voltaram ao original; backup %s'
                    % (bad, backup))
    finish(j, targets)

    ok, vmsg = validate(ROOT)
    tail = '' if ok else ' ATENÇÃO, validação final: ' + vmsg
    done('OK: %s%d sessões atualizadas (%d arquivos) em %d pastas de %d contas; %d pulados por estarem em uso; '
         'backup %s; modo %s%s' % (note, sessions, ok_n, len(targets), accounts, skipped, backup, kind, tail),
         0 if ok else 1)


try:
    if not os.path.isdir(ROOT):
        raise Abort('pasta de sessões não encontrada: ' + ROOT)
    if MODE == 'status':
        cmd_status()
    elif MODE == 'restore':
        cmd_restore()
    else:
        cmd_sync(MODE == 'dry')
except Abort as e:
    j = read_json_file(JOURNAL) if os.path.exists(JOURNAL) else None
    if j and j.get('phase') == 'staging':           # nada real foi tocado: descarta
        shutil.rmtree(STAGING, ignore_errors=True)
        os.remove(JOURNAL)
    done('ERRO: ' + str(e), 1)
except KeyboardInterrupt:
    done('ERRO: interrompido; rode de novo para retomar ou descartar com segurança', 1)
except Exception as e:
    hint = ' Rode de novo para retomar.' if os.path.exists(JOURNAL) else ' Nada foi alterado.'
    done('ERRO inesperado: %s: %s.%s' % (type(e).__name__, e, hint), 1)
PY
