# Giro de corante, Fase 2, PR 6 — prontidão M02: edge, conector e tela

> Parte "fio" da prontidão para a 2ª máquina tintométrica. A parte banco (migration `20261205200000_tint_prontidao_m02`, prova PG17 com 93 asserts e 16 falsificações) está em `giro-corante-fase2.md` §PR 6. **Nenhuma M02 real foi cadastrada e nenhum WP foi ligado**: para ligar, siga `docs/runbooks/giro-corante-ligar-m02.md`.

## O que entrou

- **Edge `tint-sync-agent` (VERSAO `v1.6-m02-preparations-only`)**
  - **Autenticação por loja + token.** O UNIQUE de `tint_integration_settings` é `(account, store_code)`, e o `.single()` por `store_code` trancava as **duas** contas quando a loja se repetia. Agora a edge busca todas as linhas da loja e casa o token em tempo constante (`linhaDoToken`), exigindo exatamente uma; o índice único em `sync_token` vem da migration. O token nunca vai à URL do PostgREST: há um teste que lê as URLs, e a sabotagem E7 cai.
  - **`modo-rotas.ts`.** A loja `preparations_only` aceita só `heartbeat`, `test`, `preparations` e `preparations/plano`. Catálogo, fórmulas e keys-snapshot respondem **422 `rota_fora_do_modo` antes de qualquer efeito**: o oficial é por conta, então o catálogo e o snapshot da M02 sobrescreveriam o da M01. Os modos antigos seguem como antes, e um modo desconhecido é fail-closed.
  - **Fila por tipo de run.** `camposDeEnfileiramento(modo, tipo)`: `preparations_only` enfileira só `preparations`, e `modoPromove` aceita a M02.
  - **`/test` devolve `integration_mode`.**
  - **`reenvioIdentico`** ignora a loja `preparations_only` na contagem de "outra loja": sem isso, ligar a M02 desligaria o atalho e a M01 re-promoveria o lote inteiro de fórmulas todo dia.
- **Conector `sayersync` 0.3.3.** O `RunCycle` pergunta o modo em `/test` (`modo.go`). Em `preparations_only` carrega só os lookups e pula catálogo, fórmulas, keys-snapshot e full re-scan. Se o `/test` falhar ou vier sem o campo (edge anterior), o ciclo é **completo**: pular o catálogo da primária por uma falha seria pior que o 422 inofensivo.
- **Tela** `TintIntegrations`: opção "Só preparações (2ª máquina)", e o enum em `types.ts`.

## Prova

- `deno test` da pasta: **123 passed / 0 failed**.
- `falsificar-edge`: 8 sabotagens com vermelho (rota aberta, modo desconhecido aberto, gate fora do index, fila sem tipo, token no primeiro acerto, `/test` sem o modo, token na URL, M02 contando como loja de fórmulas no reenvio idêntico), em `LC_ALL=C` **e** `pt_BR.UTF-8`, com o controle verde na mesma invocação.
- `go vet` e `go test ./...` com exit 0.
- `falsificar-go`: 6 sabotagens com vermelho (catálogo rodando, full re-scan, keys-snapshot, falha virando só-preparações, status frouxo, `ok` ignorado), nos dois locales.

## Camadas de deploy

| camada | quem | quando |
|---|---|---|
| migration `20261205200000` | sessão (`db:aplicar` + 2ª testemunha por psql-ro) | depois da corretiva `20261205180000` — o estimador desta é recriado sobre o dela |
| edge `tint-sync-agent` | quem `bun run pendencias:deploy` indicar | depois do merge. Inofensiva antes da migration: nenhuma loja tem o modo novo |
| release do conector 0.3.3 | founder (aba "Integração e Sync", workflow `sayersync-release`) | depois do merge |
| Publish (tela) | founder | depois do merge |

## Depois do merge (#4504, 2026-12-06)

- **Edge publicada.** `tint-sync-agent` `v1.6-m02-preparations-only` saiu de `origin/main@98ced848f` pelo MCP, com 14/14 hashes conferidos pelo agente e "No files were edited."; `lovable-sensor-edicao` deu `SEM_EDICAO`. Ela saiu **duas vezes**: outra sessão mandou a leva de 6 edges (com esta dentro) 3 s depois do meu envio, e o meu `send_message` estourou o tempo de espera mas ficou na fila. A `list_messages` logo depois do timeout não mostrava a mensagem enfileirada, então "não aparece na lista" não prova "não foi aceita".
- **`types.ts` andou para trás e a `main` ficou vermelha no typecheck.** O primeiro deploy fez o bot do Lovable regenerar `src/integrations/supabase/types.ts` a partir do banco de PROD (commit `857f28a6b`). Como a migration `20261205200000` ainda não foi aplicada, o enum `tint_integration_mode` voltou a 3 valores, e o `update` da `TintIntegrations` deixou de compilar (TS2322). O conserto põe o cast só na fronteira do `update` (`ModoNoBanco`); ele vira no-op depois do apply. **Lição:** valor novo de enum em `types.ts` antes da migration aplicada é dívida que o bot cobra no primeiro deploy de edge. A tela não pode depender do valor no tipo gerado enquanto o banco não o tem.

