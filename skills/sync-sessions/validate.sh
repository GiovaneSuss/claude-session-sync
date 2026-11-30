#!/bin/bash
# validate.sh — confere a estrutura das pastas de sessões do Claude desktop (Code tab).
# SÓ LÊ. Nunca altera nada.
#
#   claude-code-sessions/<conta-uuid>/<org-uuid>/local_*.json
#
# Saída: uma linha "OK: ..." (exit 0) ou "ERRO: ..." (exit 1).
#
# Uso: validate.sh [--root DIR]
set -euo pipefail

ROOT="${CSS_ROOT:-$HOME/Library/Application Support/Claude/claude-code-sessions}"
PROJECTS="${CSS_PROJECTS:-$HOME/.claude/projects}"

while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "ERRO: argumento desconhecido: $1"; exit 2 ;;
  esac
done

exec /usr/bin/env python3 - "$ROOT" "$PROJECTS" <<'PY'
import json, os, re, sys, time

root, projects = sys.argv[1], sys.argv[2]
UUID = re.compile(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')

def fail(msg):
    print("ERRO: " + msg)
    sys.exit(1)

def load(path):
    # O app grava esses arquivos o tempo todo: tenta de novo antes de declarar erro.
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
    fail("pasta não encontrada: " + root)

accounts, folders = [], []
for acc in sorted(os.listdir(root)):
    if acc.startswith('.'):
        continue
    p = os.path.join(root, acc)
    if not os.path.isdir(p) or not UUID.match(acc):
        fail("entrada inesperada na raiz (formato do app mudou?): " + acc)
    accounts.append(acc)
    for org in sorted(os.listdir(p)):
        if org.startswith('.'):
            continue
        q = os.path.join(p, org)
        if not os.path.isdir(q) or not UUID.match(org):
            fail("entrada inesperada em %s (formato do app mudou?): %s" % (acc[:8], org))
        folders.append(q)

if not accounts:
    fail("nenhuma conta encontrada em " + root)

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
            fail("JSON ilegível: %s (%s)" % (rel, e))
        if not isinstance(d, dict):
            fail("JSON não é um objeto: " + rel)
        if d.get('sessionId') != name[:-5]:
            fail("sessionId não bate com o nome do arquivo: " + rel)
        ts = d.get('lastActivityAt', d.get('createdAt'))
        if not isinstance(ts, (int, float)) or isinstance(ts, bool):
            fail("sem lastActivityAt/createdAt numérico: " + rel)
        cli = d.get('cliSessionId')
        if isinstance(cli, str) and cli:
            clis.add(cli)
        ids.add(name)
        nfiles += 1
    per_folder[q] = ids
    all_ids |= ids

if not all_ids:
    fail("nenhuma sessão encontrada")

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
sync = "todas as pastas com todas as sessões" if missing == 0 else "%d arquivos faltando entre as pastas" % missing

print("OK: %d contas, %d pastas, %d sessões únicas, %d arquivos; %s; %d sem transcript"
      % (len(accounts), len(folders), len(all_ids), nfiles, sync, no_transcript))
PY
