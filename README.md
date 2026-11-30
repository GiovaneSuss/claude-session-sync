# claude-session-sync

Deixa a lista de sessões do Claude Code (a barra lateral da aba Code do app desktop) idêntica em todas as contas logadas neste Mac. Assim, quando uma conta bate o limite e você troca para outra, o histórico continua lá.

Vem como o plugin `session-sync` do Claude Code, com a skill `/sync-sessions`.

## Por que funciona

- As **conversas** ficam em `~/.claude/projects` e já são compartilhadas por todas as contas. Esta ferramenta **nunca toca nessa pasta**.
- A **lista de sessões** da barra lateral fica separada por conta e organização, em `~/Library/Application Support/Claude/claude-code-sessions/<conta>/<org>/local_*.json`. É só isso que o sync altera: copia para cada pasta a versão mais recente de cada sessão.

## Instalação

```bash
claude plugin marketplace add GiovaneSuss/claude-session-sync
```

```bash
claude plugin install session-sync@session-sync
```

Depois, numa sessão: `/sync-sessions`.

Para desenvolver, use um clone local no lugar do repositório: `claude plugin marketplace add <pasta do clone>`.

Também dá para rodar os scripts direto, de dentro do clone:

```bash
bash skills/sync-sessions/sync.sh --dry-run
```

## Comandos

| Comando | O que faz |
|---|---|
| `sync.sh` | Sync incremental: só o que mudou desde o último sync, com 5 min de margem |
| `sync.sh --full` | Compara todas as sessões |
| `sync.sh --dry-run` | Mostra o que faria, sem mudar nada |
| `sync.sh --status` | Último sync e backups |
| `sync.sh --restore [arquivo]` | Restaura um backup (padrão: o mais recente). Exige o app **fechado** |
| `validate.sh` | Só lê: confere a estrutura e diz se as pastas estão em sincronia |

Cada comando imprime uma única linha (`OK: …` ou `ERRO: …`), para gastar poucos tokens quando roda pelo Claude.

## Segurança

- **Valida antes de tudo.** Se a estrutura de pastas ou algum JSON não for o esperado (por exemplo, depois de uma atualização do app), recusa sem mudar nada.
- **Backup `.tar.gz`** de toda a pasta de sessões antes de qualquer alteração. Depois de criado, reabre o arquivo e lê cada sessão para conferir. Guarda os últimos 10.
- **Área temporária no mesmo disco.** Monta e valida os arquivos novos numa área temporária (fora do `/tmp`, que o macOS limpa ao reiniciar). Os arquivos reais só são tocados depois disso.
- **Troca arquivo a arquivo** com `rename` atômico: cada arquivo fica inteiro, ou o antigo ou o novo, nunca pela metade. Se o app alterou o arquivo depois do planejamento, ele é pulado e fica para o próximo sync.
- **Diário (`journal.json`).** Num crash, apagão ou Ctrl+C, a próxima execução descarta o que ainda não tinha sido trocado ou retoma a troca do ponto em que parou.
- **Lock** contra duas execuções ao mesmo tempo. Um lock deixado por um processo que morreu é removido sozinho.
- **Nunca apaga sessões.** Uma sessão apagada numa conta volta no próximo `--full` se ainda existir em outra conta.

Estado, backups, diário e log: `~/Library/Application Support/Claude/.session-sync/`.

## Limitações

- O formato dessas pastas é interno do app, e uma atualização pode mudá-lo. Nesse caso o `validate.sh` recusa.
- O app pode precisar ser reiniciado (Cmd+Q) para mostrar as sessões novas.
- Sessões que usavam conectores de uma conta podem abrir sem eles em outra. O histórico aparece normalmente.
- Só macOS. Precisa de `python3`, que vem com as Command Line Tools.

## Testes

Os scripts aceitam `CSS_ROOT` e `CSS_STATE` para rodar sobre uma cópia das pastas. `CSS_CRASH_AFTER=N` derruba o `sync.sh` depois de N trocas, para testar a retomada:

```bash
cp -Rp ~/Library/Application\ Support/Claude/claude-code-sessions /tmp/t-root
```

```bash
CSS_ROOT=/tmp/t-root CSS_STATE=/tmp/t-state CSS_CRASH_AFTER=2 bash skills/sync-sessions/sync.sh --full
```

```bash
CSS_ROOT=/tmp/t-root CSS_STATE=/tmp/t-state bash skills/sync-sessions/sync.sh
```
