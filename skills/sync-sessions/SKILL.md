---
name: sync-sessions
description: Sincroniza o histórico de sessões do Claude Code (a lista da barra lateral do app desktop) entre todas as contas logadas neste Mac, para que as mesmas sessões apareçam depois de trocar de conta. Use quando o usuário pedir para sincronizar sessões/histórico entre contas, disser que trocou de conta e não vê o histórico, ou invocar /sync-sessions.
---

# Sync de sessões entre contas

Os scripts já fazem todo o trabalho e as checagens de segurança. Gaste o mínimo de tokens: **não leia os scripts, não liste as pastas, não investigue nada** a menos que algo dê erro.

## Passo único

`<pasta desta skill>` é a pasta onde está este SKILL.md (o "Base directory" informado ao carregar a skill). Os scripts ficam ao lado dele.

```bash
bash "<pasta desta skill>"/sync.sh
```

Repasse ao usuário a linha que o script imprimir, em uma frase. Se a linha começar com `OK` e houver sessões atualizadas, acrescente: se elas não aparecerem na barra lateral, feche o app (Cmd+Q) e abra de novo.

Se o usuário passar argumentos para a skill (por exemplo `--full`, `--dry-run`, `--status`), acrescente-os ao comando.

## Se a linha começar com `ERRO`

1. Rode `bash "<pasta desta skill>"/validate.sh` e repasse as duas linhas ao usuário.
2. Só então, e só se o usuário pedir, investigue. O log fica em `~/Library/Application Support/Claude/.session-sync/sync.log`.
3. `ERRO: outro sync já está rodando`: espere alguns segundos e rode de novo uma vez.
4. Sync interrompido (crash, apagão, Ctrl+C): basta rodar o `sync.sh` de novo. Ele retoma ou descarta com segurança.

## Regras

- Nunca edite, mova ou apague à mão os `local_*.json`, os backups ou a pasta `.session-sync`.
- Restaurar backup (`sync.sh --restore [arquivo]`) exige o app Claude **fechado**, então não dá para rodar daqui. Se o usuário pedir, passe o comando para ele rodar num terminal depois do Cmd+Q:
  `bash "<pasta desta skill>"/sync.sh --restore`

## Referência rápida

| Comando | O que faz |
|---|---|
| `sync.sh` | Sync incremental (só o que mudou desde o último sync, com 5 min de margem) |
| `sync.sh --full` | Compara todas as sessões |
| `sync.sh --dry-run` | Mostra o que faria, sem mudar nada |
| `sync.sh --status` | Último sync e backups |
| `sync.sh --restore [arquivo]` | Restaura um backup (padrão: o mais recente). App fechado. |
| `validate.sh` | Só confere a estrutura e diz se as pastas estão em sincronia |

O que é alterado: apenas `~/Library/Application Support/Claude/claude-code-sessions/<conta>/<org>/local_*.json`. As conversas em `~/.claude/projects` já são compartilhadas entre as contas e nunca são tocadas. Sessões nunca são apagadas: uma sessão apagada numa conta volta no próximo `--full` se ainda existir em outra.

Estado, backups (os últimos 10), diário e log: `~/Library/Application Support/Claude/.session-sync/`.
