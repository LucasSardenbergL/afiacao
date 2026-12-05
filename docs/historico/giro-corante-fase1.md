# Giro de corante — Fase 1 (advisory)

Spec: `docs/superpowers/specs/2026-10-27-giro-corante-reposicao-design.md` · Plano: `docs/superpowers/plans/2026-10-27-giro-corante-fase1.md`.

Medir o consumo real de corante dosado no SayerSystem (OBEN/M01) e mostrar, por WP, a faixa de giro e a recomendação de lata — **sem tocar o motor de compra** (`gerar_pedidos_sugeridos_ciclo`, `sku_parametros`). A Fase 2 (consumo dosado SUBSTITUI a demanda WP do Omie) é decidida pelo sensor `reposicao.corantes_aberta` e pela consulta `db/consultas/reconciliacao-corante-fase2.sql`.

## PR A — banco (#3387, mergeado 2026-10-28 como `74bf22837`)

- Migrations aplicadas em prod por `db:aplicar` a partir do commit da main: `20261028100000` (recibo #746), `20261028100100` (#747), `20261028100200` (#748).
- 2ª testemunha por psql-ro: `tint_promocao_tick` = `e5f375b0…` (só o predicado das preparações), ledger = `b9f9b6cb…`; 7 tabelas novas com RLS, `anon` sem privilégio, `authenticated` só SELECT; cron `tint-preparacoes-tick` ativo (15 s); 14 WP com canister 2.300 ml **não confirmado** (faixa "sem recomendação" até o Lucas conferir o canister do "400").
- Pós-apply: as 7 tabelas em `scripts/authz-tabelas-fechadas.ts`, os 7 pares (função, `20261028100000`) conciliados em `db/deriva-corpo-baseline.json` (o tick `ALTERA`; as outras 6 `SO_CITA` — o detector de patch por âncora marca o arquivo inteiro), carimbo regravado.
- Provas PG17 (C e pt_BR.UTF-8): consumo 170 + 15 falsificações, giro 34 + 8, reconciliação 11 + 7. No CI só o controle das três (as falsificações estouravam a parte de 20 min do `provas-sql`).

## Lições

- **Função SECURITY INVOKER herda o EXECUTE default de `anon`** (privilégio default do Supabase): não vaza nada enquanto as tabelas por baixo negarem SELECT a `anon` — conferir as DUAS pontas, não só o ACL da função.
- **Migration que cria funções E faz um patch por âncora** no mesmo arquivo cai inteira no detector de deriva (`alvosDePatch` olha o arquivo, não o bloco): toda função citada depois do próprio CREATE precisa de `SO_CITA` na baseline, senão o carimbo pós-apply sai com `PATCH_NAO_CONCILIADO`.
- **Aplique do commit da MAIN** (`git checkout --detach origin/main`), não do branch do PR: depois do squash, o commit do branch fica órfão e o recibo do ledger apontaria para bytes sem dono.

## PRs B (edge), C (app), D (conector)

- **B — edge `tint-sync-agent` v1.3** (#3391, mergeado 2026-10-28 11:23Z): `/preparations` com manifesto, saneado por allowlist (`cliente` nunca chega a staging, log ou resposta) e tudo-ou-nada (lote inválido → nada gravado, run `error`, 422 `{preparacao_id, motivo}`); `/preparations/plano` repassa `tint_consumo_plano_extracao`. Codex: 1 P1 (200 sem enfileiramento em loja fora de `automatic_primary` → 422 `modo_sem_promocao` antes de escrever) + 4 P2, todos corrigidos; falsificação com 13 sabotagens. **Deploy: chat Lovable, quem decide é `pendencias:deploy`.**
- **C — aba "Corantes"** (#3392): lê `v_corante_giro`, vocabulário fechado (valor desconhecido = aviso de leitura), `null → "—"`, dado parado mostra o último cálculo sem a regra, sensor `reposicao.corantes_aberta` no ledger 1× por montagem e só com leitura pronta. Codex: 3 P1 + 1 P2 tratados; falsificação com 9 sabotagens. **Publish depois da edge e do conector.**
- **D — conector, Tasks 9–10** (#3394): cliente do plano (200 exato, contrato estrito, nunca "zero janelas" por erro), janela cortada no relógio da ORIGEM, `vendas_item` isolada (não derruba o catálogo, fingerprint idêntico ao 0.2.x provado por hash), `test-pg17.sh`. Codex: 4 P2 corrigidos; falsificação com 10 sabotagens. **🚧 Tasks 11–12 aguardam o passo 0 do founder**; sem elas não há release 0.3.0.

- **Deploy da edge v1.3 atestado (2026-10-28 21:40Z, pela sessão via MCP):** pacote `55ca7febf6c6` @ `8bac43068` (banco ✅), 11/11 hashes conferidos pelo agente, 1 crédito. Sensor pós-envio `EDICAO_DETECTADA` **só** pelo `commit_sha` da resposta — `56bf9395f` regenerou apenas o `types.ts` (+417, as tabelas do PR A) e o agente não usou tool de escrita: nada a reverter. Sonda `db/sonda-tsa-v13-20261028.sql` (tentativa #750, aplicada do commit do branch `69c63b5f9`, não da main) → `DEPLOY CONFIRMADO`; `pendencias:deploy` exit 0 (83/83 confere). Publish segue para depois do conector.

### Lições (B/C/D)

- **Sabotagem que fica verde pode ser INALCANÇÁVEL, não redundante.** No D, a sabotagem "a isolada vaza para o fingerprint" passou verde porque o laço isolado rodava antes do laço do catálogo, que recriava a entrada. Refeita depois do laço, ficou vermelha. Antes de concluir "o teste não pega", confira se a sabotagem chega a executar.
- **Compatibilidade de identificador se prova contra o binário anterior, não contra a intenção.** O fingerprint do conector é fixado por hashes medidos em `origin/main` (via `git archive` num diretório temporário), para 3 schemas.
- **`Date.parse` normaliza data inexistente (`02-30` → março) e o Postgres arredonda além do µs.** Fronteira de janela comparada em JS precisa de parser de calendário estrito e de recusar fração além de 6 dígitos.
- **Gate de empresa por contexto sem provider é decorativo.** `AdminReposicaoBaixoGiro` lê sempre o default `OBEN` (vale para a página inteira). A aba é segura porque a view é só OBEN por construção; ligar a página ao seletor global é outra entrega.

## PR E — conector, Tasks 11–12 + release 0.3.0 (2026-12-04)

Depois do passo 0 (PR #4463): `ExtractJanela` (SQL mínimo do PG 9.3, `FROM "public"."vendas_item"`, limites em hora de parede SP como texto → `timestamp`, data lida por `to_char` e interpretada em SP pelo Go com `time/tzdata`), `montarPreparacoes` (slot `'0'` livre, ml cru, anomalia → `rejeitadas`), `montarLotes` (fatias contíguas em ordem de bytes, manifesto por lote, janela vazia = 1 lote vazio) e `syncPreparacoes` no `RunCycle` (depois do catálogo, com prazo próprio e o state salvo antes; falha isolada no heartbeat). `qtdMlMax = 18000` com paridade lida da edge e do CHECK. Codex: 4 P1 + 4 P2, sem P0, todos tratados ou aceitos com motivo (plano, §"Parecer Codex PR E"). Falsificação: 22 sabotagens vermelhas, controle verde na mesma invocação. `go test ./...` exit 0 · `test-pg17.sh` `PG17_OK 3` exit 0 · `go vet` exit 0. O CI NÃO roda os testes Go do conector: a prova é a local, colada no PR. Release `sayersync-0.3.0.exe`, sha256 `ef281b33…6e3a`, publicação no Storage com o founder.

- **Publicação e capacidade (2026-12-04):** a 0.3.0 foi publicada pela aba "Integração e Sync" (ela sobe o `.exe` e grava o `manifest.json`: um upload só); o manifest e o `.exe` servidos conferem com a build. O founder confirmou que uma QT cabe em todos os canisters → `db/2026-12-04-tint-capacidade-canister-confirmada.sql` pelo `db:aplicar` (recibo #1759); `psql-ro` depois: 14 WP com `capacidade_confirmada = true`. Pendentes: a loja trocar para 0.3.0 (auto-update diário), conferir heartbeat e promoções, e o Publish da aba.
- **Validado em prod (2026-12-05):** a loja trocou para 0.3.0 e o backfill (52 extrações, janela de 7 dias por ciclo de ~10 min enquanto não havia dosagem) chegou a hoje em ~9 h, tudo `promovido`. 3.406 preparações válidas de 26/01/2026 (início do registro de `data_dosagem` na loja — as semanas de 2025 vieram vazias, não é perda) a 04/12/2026, 2 rejeitadas (`slot_parcial`, `qtd_fora_da_faixa`), 9.293 itens com corante 100% resolvido, cobertura 313 dias sem lacuna. A aba Corantes (já publicada desde #3392, sem Publish novo) mostra as 14 faixas com confiança alta; consumo/dia da tela confere com a soma direta no banco (WP01 308,3 · WP08 104,9 · WP42 2,4 · WP71 0,5 · WP88 0,0 ml/dia). `v_corante_giro` é gate de staff (`auth.uid()`): o `claude_ro` não lê — a conferência da tela é do founder.

### Lições (E)

- **O tzdata do PG antigo é armadilha que o PG17 do harness não reproduz.** Emular com um fuso POSIX na sessão (`BRT3BRST,M10.3.0/0,M2.3.0/0`) e um CONTROLE que prova a armadilha armada (12:00 UTC de 15/12 = 10h) faz a sabotagem "o Postgres converte o fuso" ficar vermelha. Sem o controle, um fuso POSIX recusado deixaria o teste verde por não provar nada.
- **Converter os dois lados no MESMO fuso errado não mostra o erro.** Passar a borda como texto sem fuso e trocar só o cast para `timestamptz` desloca coluna e parâmetro juntos: a sabotagem ficaria verde. A sabotagem realista passa o INSTANTE absoluto e deixa o PG converter só a coluna.
- **Prazo do processo ≠ ordem do estado.** O teste da trava só pegou "state salvo depois das preparações" quando passou a ler o state DENTRO da extração presa (um gancho no fake), e não depois do retorno, quando o prazo já tinha resolvido tudo.

