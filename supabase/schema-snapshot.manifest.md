# Manifest — `schema-snapshot.sql`

> Contagens do snapshot. Ao re-gerar o dump, atualize esta tabela: o **diff do git é a revisão do drift** de schema entre uma geração e a próxima.

| Campo | Valor |
|---|---|
| Gerado em | 2026-11-28 (anterior: 2026-10-15 — ver as notas por geração abaixo) |
| Fonte | produção (Supabase Lovable, `fzvklzpomgnyikkfkzai`) — **gerado via `pg_dump` por `~/.config/afiacao/psql-ro`** (read-only, role `claude_ro`). Idêntico objeto-por-objeto ao dump do chat do Lovable (cross-validado no #1093); difere só no **preâmbulo** do `pg_dump`: token `\restrict`, versão 17.9→17.10, e `client_encoding` SQL_ASCII→UTF8 / `standard_conforming_strings` off→on (estilo da ferramenta, **não** conteúdo — corpo dos objetos idêntico; cada dump é internamente consistente; replay valida o restore). |
| Versão do banco | PostgreSQL 17.6 |
| pg_dump | 17.10 (Homebrew, via psql-ro) |
| Flags | `--schema-only --schema=public --schema=private --no-owner --no-privileges` |
| Linhas do arquivo | 103.942 (anterior: 60.629) |
| Tamanho | ~2,6 MB |

> **Geração 2026-11-28 (por quê):** 44 dias de deriva e o gate `objeto-existe` (M-06) reprovando a RPC
> `fin_conferencia_saldo_mes` (item 7 da DRE, criada por `db:aplicar`, recibo #1605) — o snapshot é a fonte
> de "existe no banco" desse gate. Gerado por `db/refresh-snapshot.sh`: integridade ok, paridade **0/0**
> (510/107/743/830), replay com enforcement de RLS ok, 148 `cron.job` capturados. A 1ª tentativa NÃO
> instalou: a paridade acusou falta de `radar_carga_publicar`, que é uma **PROCEDURE** — o lado do dump só
> contava `CREATE FUNCTION` e o do catálogo (`pg_proc`) conta os dois; desde 11/11 todo refresh reprovaria
> por isso. Corrigido no próprio script (conta `CREATE PROCEDURE`).

> **Geração 2026-10-15 (por quê):** 7 dias depois da anterior, `db/snapshot-parity-check.sh` (novo nesta
> geração) mediu deriva **sensível**: 8 tabelas (módulo `picking_*` inteiro), 5 views (`v_ciclo_*`),
> 38 funções — 7 delas em `private`, incluindo saneamento de margem (`sanear_jsonb_margem`,
> `tactical_plan_saneia_margem`) e `estoque_reservas_pv_write_once` — e 5 policies. Um DR naquele dia
> perderia controles de dado sensível da semana. Gerado por `db/refresh-snapshot.sh`: integridade ok,
> paridade **0/0** (354/89/409/716), replay com enforcement de RLS ok, 105 `cron.job` capturados.
> Revisão por **conjunto de nomes** snapshot-antigo × novo (não por `git diff -U0`: linha que só MUDOU DE
> POSIÇÃO aparece como `-CREATE` sem `+` pareado e simula remoção — fabricou aqui um falso "sumiu
> `fin_movimentacoes`"): **+67 objetos, 1 remoção real** — `_quarantine_omie_clientes_20260722` com 2
> policies e 2 triggers, versionada em `20261011120500_drop_quarentena_omie_clientes` (ausente em prod).
> **O re-dump matou 9 provas do núcleo (CI do #3096), em duas classes — consertadas no próprio PR:**
> (a) 4 da `db/lib/corpo-vivo.sh` (fornecedores-classificacao, melhorias-rpcs, whatsapp-funil/proposta):
> `CV_INICIO` 20261008010000 → **20261015120100**, medido pelo audit contra prod (53/54 aplicadas; a ❌
> `20261013180000` não toca objeto guardado). (b) 5 provas de MIGRATION HISTÓRICA (tint-fase5-desativacao,
> tint-grants-escrita-staff, tint-promote-tombstone-fase5, tint-tombstone-fase5-imutavel,
> motor-desconta-comprometido): o dump absorveu a migration que cada uma testa **e** objetos que em prod
> vieram DEPOIS dela (o trigger `tint_tombstone_fase5_imutavel` barra o UPDATE que a Fase 5 faz; o motor
> já está na `20261010210000`) — re-aplicar inverte a ordem de prod. **Ancoradas no snapshot de 10-08 pelo
> id do blob** (`c4f6a319…`, endereçado por conteúdo), que é a base contra a qual foram escritas. ⇒ No
> próximo re-dump: prova que testa migration já absorvida → ancore no blob da base dela; não a reescreva
> contra o vivo (deixaria de provar a migration).
>
> **Geração 2026-10-08 (por quê):** o caminho 3 do acervo (exclusão nominal do total líquido) criou em
> prod uma tabela (`pedido_total_liquido_excecao`) e patcheou o corpo de `pedido_total_liquido_converter`
> por envelope em `db/` — **fora** de `supabase/migrations/`, então até este dump os dois só existiam no DR
> pelo doc. Um mês de deriva junto: 51.692 → 56.647 linhas. Gerado por `db/refresh-snapshot.sh`, e
> **o replay recusou instalar duas vezes**, com razão: o dump novo citava `auth.refresh_tokens` (view de
> diagnóstico `private.auth_refresh_tokens_diag`, nova) e as roles `claude_ro`/`claude_rw`, que o
> `db/stubs-supabase.sql` não criava. Levantadas TODAS as dependências do tipo de uma vez pelo catálogo
> (grantees, owners, roles de policy; referências a `auth.*` em views/matviews/constraints) antes de
> relançar; o 3º run passou as 3 provas (integridade, paridade 0/0, replay com enforcement de RLS OK).
> Revisão do diff pareando `-CREATE`/`+CREATE` por nome (a lição da geração de 08-28): **3 remoções
> reais, todas versionadas** — `auto_assign_commercial_super_admin` + `trg_auto_commercial_super_admin`
> (`20260830122702_remove_trigger_auto_super_admin`, hardening de autorização; confirmado ausente em prod)
> e um overload de `expandir_promocao_item` (`20260930220148`, a função segue viva com a assinatura nova).
>
> **Geração 2026-08-28 (por quê):** o snapshot era de **08/08** e **40 migrations** mergearam desde
> então — três semanas de deriva num artefato de **DR**. Medido antes de re-gerar: `telemetria_probes`,
> `analytics_outbox` e `reposicao_param_fila_log` existiam em prod e **não existiam no dump**; um restore
> não as reproduziria. Gerado por `db/refresh-snapshot.sh` (as 3 provas passaram: integridade,
> paridade objeto-a-objeto **0 faltando / 0 sobrando**, e replay em PG17 descartável com enforcement
> de RLS OK).
>
> ⚠️ **Lição de método, registrada porque quase virou falso-positivo:** revisar o drift com
> `git diff | grep '^-CREATE'` **não funciona** num dump regenerado. O `pg_dump` reescreve o arquivo
> inteiro, então 6 `CREATE`s apareceram como removidos — inclusive duas tabelas que **existem em prod**
> (`omie_customer_account_map`, `pedido_compra_sugerido`). As três estavam no arquivo novo, com `CREATE`
> presente: os `-` tinham `+` pareados. Quem responde sobre drift é a **paridade objeto-a-objeto contra
> o catálogo vivo** (passo 3 do `refresh-snapshot.sh`), não o diff textual.

> **Geração 2026-08-08 · 2ª do dia (por quê):** o **CHECK de finitude money-path** (`20260807223000`, PR #1691) foi aplicado à mão no SQL Editor **~7h depois** do dump da manhã, que por isso já nasceu sem ele. O buraco de DR aqui é **de hardening**, e da espécie que não dá erro: um restore a partir do dump anterior traria `tint_formula_itens` **sem CHECK nenhum** em 3.425.812 linhas e reinstalaria `cmc_snapshot_cmc_check` na forma FRACA `CHECK ((cmc > (0)::numeric))` — que aceita `NaN` e `Infinity`, porque em `numeric` NaN é maior que todo número. Seria o §"migration committada é IMUTÁVEL" do `docs/agent/database.md` na sua forma pior: o gate volta atrás **sob o mesmo nome**, e nenhum teste de "a constraint existe" percebe. Estado após o apply, provado por catálogo (`convalidated = t` nas duas): `CHECK (qtd_ml > 0 AND qtd_ml <> 'NaN' AND qtd_ml < 'Infinity')` e o equivalente em `cmc`. Pré-voo antes do apply media **0 linhas violando** nas duas colunas (3.425.812 e 31.342), e o `VALIDATE CONSTRAINT` varreu a tabela grande em **2,24s**. Entra junto **`public.expirar_planos_taticos`** (migration `20260807210912`, PR #1693 — fila do Plano Tático), também aplicada à mão e ausente do dump da manhã: é o +1 em `CREATE FUNCTION public` (317 → 318). Diff: **+40/−4, nenhum objeto removido**. Provas do `db/refresh-snapshot.sh`: 5/5 — integridade (termina em `\unrestrict`), **paridade objeto-a-objeto contra o catálogo de prod com 0 faltando e 0 sobrando** (tables 329, views 79, funcs 317, policies 688), replay PG17 descartável e enforcement RLS OK. ⚠️ Nenhuma das duas migrations consta de `supabase_migrations.schema_migrations` (o último registrado segue sendo `20260807015000`) — é o estado **aplicado-sem-registro** do §2 do `database.md`, normal para nome custom, **não** dívida.

> **Geração 2026-08-08 · 1ª do dia (por quê):** duas migrations aplicadas à mão no SQL Editor ficaram fora do dump anterior, e o buraco era **de autorização e de hardening**, não de conveniência. (1) **ATP fase 1.1** (`20260806225052`, PR #1682): o snapshot de 06/08 guardava `private.atp_disponivel` na versão da fase 1 — **sem** os guards C1–C4 (saldo `Infinity`, colchão inválido fail-closed, divergência entre contas do pool, bound superior do `synced_at`) — e sem `private.expirar_reservas_vencidas_job` (C7) nem a troca de policy `estoque_reservas_service_all` → `_service_select` (C6). Um DR a partir dele restauraria o motor de reserva **com o hardening desfeito, em silêncio**: a irmã-DR da armadilha do `docs/agent/database.md` §"migration committada é IMUTÁVEL". (2) **ATP fase 2** (`20260807015000`, PR #1683): `public.atp_gate_pedido` e a tabela de trilha `public.atp_decisoes` (+ policy) simplesmente não existiam no dump. Entram junto duas mudanças menores: `public.import_tint_formulas` **sai** (dropada de propósito pela `20260806223407`, PR #1678 — remoção legítima) e `public.get_whatsapp_proposta_cotacao` **entra** (tem migration versionada desde 13/07, `20260713040000`/`_v2`, mas não constava dos snapshots de 21/07 nem de 06/08 e não está em `supabase_migrations.schema_migrations` ⇒ apply manual em prod nesse intervalo). Diff: +393/−172. Provas do `db/refresh-snapshot.sh`: 5/5 — integridade (termina em `\unrestrict`), **paridade objeto-a-objeto contra o catálogo de prod com 0 faltando e 0 sobrando** (tables 329, views 79, funcs 316, policies 688), replay PG17 descartável e enforcement RLS OK.

> **Geração 2026-08-06 (por quê):** a migration `20260806101417_atp_reserva_estoque_fase1.sql` (ATP/reserva de estoque, PR #1672) foi aplicada à mão no SQL Editor e validada por catálogo — sem o re-dump, um DR restauraria prod SEM a tabela `estoque_reservas`, as 6 funções e os privilégios fechados da fase 1. Entra junto o drift acumulado desde 21/07 (+1.812/−168 no git diff); a única remoção de objeto é `calcular_gatilhos_reposicao`, dropada de propósito pela `20260801120000` (limpeza legítima). Contagens desta geração: 328 tabelas · 79 views · 5 matviews · 316 funções public + 17 private · 123 triggers · 687 policies · RLS habilitada em 328 tabelas. Provas do `db/refresh-snapshot.sh`: 5/5 (integridade, paridade com o catálogo de prod, replay PG17 + enforcement RLS OK).

> **Geração anterior (2026-05-24, pg_dump 17.9, 23.745 linhas) estava gravemente stale:** faltavam ~60 tabelas, ~124 funções, ~105 policies, ~75 índices criados por migrations posteriores (inclui o drift da Opção A: `farmer_client_scores`/`customer_visit_scores` → `UNIQUE(customer_user_id)` + `idx_fcs_customer`/`idx_cvs_customer`). As ~16 policies + 1 matview que "sumiram" são **remoções reais** em prod (hardening de RLS substituiu as policies amplas `"Staff can manage …"` pelas granulares por carteira; matview `mv_sku_ranking_negociacao_paralela` **movida para o schema `private`** — NÃO dropada; ver §"Schema `private`" abaixo) — confirmado via psql-ro.

## Contagens por tipo (schema `public`)

| Objeto | Quantidade |
|---|---:|
| `CREATE TABLE` | 347 |
| `CREATE VIEW` | 84 |
| `CREATE MATERIALIZED VIEW` | 2 (public; +3 em `private` = 5 no arquivo) |
| `CREATE FUNCTION` | 379 (public) **+ 26 em `private`** |
| `CREATE TRIGGER` | 136 |
| `CREATE TYPE` | 14 |
| `CREATE POLICY` | 713 |
| `ENABLE ROW LEVEL SECURITY` | 347 (= todas as tabelas) |
| views com `security_invoker` LIGADO | 81 de 84 (62 `'on'` + 19 `'true'`) — ver ⚠️ abaixo |

> ⚠️ **Contar `security_invoker` no dump exige DOIS padrões, não um** (medido nesta geração; é o §"o `reloptions` preserva o LITERAL" do `docs/agent/database.md` na forma do `pg_dump`). O dump renderiza o valor **com aspas** (`security_invoker='on'` / `='true'` / `='false'`) **e sem aspas** (`security_invoker=off`, sempre acompanhado de `security_barrier='true'`). Um padrão que exija aspas mede **74 de 79** e some justamente com as 5 view-gates — o pior falso-negativo possível, porque são exatamente as views cuja autorização mora no `WHERE`. As **6 desligadas** são todas deliberadas, e o discriminante do §61 (`barrier=true` + `relacl` sem `anon` + gate no corpo) confere nas 6: `v_oportunidade_economica_hoje_badge_cached` (gate sobre MV `private`), `customer_metrics_mv` (fechada no #1380), as 3 `selfservice_*` (definer intencional — ligar o invoker QUEBRA o self-service) e **`inventory_position_operacional`**, que ainda não estava na lista do `database.md` §61 e foi conferida aqui: `barrier=true`, `relacl` = `authenticated=r` + `service_role=r` **sem `anon`**, gate no corpo. Nenhuma regressão.

## ✅ Schema `private` incluído + replay VALIDADO (2026-06-19)

A geração **+`private`** (35.485 linhas) dumpa o schema `private`: `CREATE SCHEMA private` + o matview `private.mv_sku_ranking_negociacao_paralela` + 2 índices (`idx_mv_ranking_pk`, `idx_mv_ranking_categoria`). Isso **fecha o gap** da 1ª geração de 2026-06-19 (public-only), em que 3 objetos do `public` (`get_sku_ranking_negociacao_paralela` / `refresh_sku_ranking_negociacao` + view `v_sugestao_negociacao_ativa`) referenciavam o matview sem ele ser dumpado → o restore quebrava com `schema "private" does not exist`. O matview foi movido `public`→`private` pela migration `20260527160000` (segurança — tirar o ranking cru do PostgREST, deixá-lo atrás de RPCs SECURITY DEFINER).

> **Replay VALIDADO em 2026-06-19** (`db/verify-snapshot-replay.sh`, PG17 descartável + prelude + stubs, transação única `ON_ERROR_STOP`): restore **limpo** + contagens públicas batem (272/53/3/210/91/14/579) + **enforcement RLS amostrado OK** (own-scope=1 / staff-gate=2 / anon-deny=0). **Limitação:** prova ordem/dependência/sintaxe + RLS amostrada do `public`; **não** o runtime Supabase completo ("Gold" pede projeto vazio/docker).

> **Re-validado em 2026-06-24** (geração 36.129 linhas): `db/verify-snapshot-replay.sh` → restore **limpo** + RLS amostrada OK (own=1/staff=2/anon=0); contagens públicas **274/55/3/218/95/14/579** (drift desde 06-19: +2 tabelas, +2 views, +8 funções, +4 triggers — vários PRs mergeados). ✅ A policy ALL antiga de `farmer_tactical_plans` saiu (split [#1043](https://github.com/LucasSardenbergL/afiacao/pull/1043)) e as RPCs v2 hardened entraram ([#1046](https://github.com/LucasSardenbergL/afiacao/pull/1046): FOR UPDATE + status-guard) — confirmado no snapshot. **Fecha o #6 do `/codex challenge`.**

> **Re-validado em 2026-06-26** (geração 36.235 linhas, +106 vs 06-24): `db/verify-snapshot-replay.sh` → restore **limpo** + RLS amostrada OK (own=1/staff=2/anon=0); contagens públicas **274/55/3/219/95/14/579** (drift desde 06-24: **+1 função**). Diff do drift (06-24→06-26): (1) colunas `estoque_fisico`/`estoque_a_caminho` + COMMENTs em `pedido_compra_item` e o INSERT correspondente em `gerar_pedidos_sugeridos_ciclo` — migration `20260626150457` (PR #1079), **agora registrada em `supabase_migrations.schema_migrations`** (era apply manual via SQL Editor, sem registro; reconciliada nesta sessão); (2) função nova `get_ultimos_precos_cliente` (migration `20260625120000`); (3) check `pedidos_compra_sync` no `_data_health_compute`/`data_health_watchdog` — migration `20260626150000` ([#1081](https://github.com/LucasSardenbergL/afiacao/pull/1081), mergeado 27/06). ⚠️ **Snapshot é retrato de ~26/06 20:20 UTC — já stale p/ #1090:** [#1090](https://github.com/LucasSardenbergL/afiacao/pull/1090) (motor galão econômico, mergeado 27/06 00:13 UTC) recriou `gerar_pedidos_sugeridos_ciclo` em prod (md5 `b4eff3ec…`→`00663b74…`) via `db/embalagem-motor-rpc.sql`, **sem migration formal** em `supabase/migrations/` → **fora deste snapshot**. Contagens seguem válidas (REPLACE não muda nº de objeto); só o corpo dessa função está defasado. **Pendente: re-dump p/ capturar #1090.** _(✅ RESOLVIDO na geração 2026-06-27 — ver nota a seguir.)_

> **Re-gerado em 2026-06-27** (36.608 linhas, +373 vs 06-26) — **fecha o "Pendente: re-dump p/ #1090".** Fonte: `pg_dump` via `~/.config/afiacao/psql-ro` (read-only; o founder optou por gerar direto, já que o dump é idêntico-OBJETO ao do chat do Lovable — difere só no preâmbulo do `pg_dump`: token `restrict`, versão, e `client_encoding`/`standard_conforming_strings` (UTF8/on no pg_dump nativo vs SQL_ASCII/off do Lovable; estilo da ferramenta, não conteúdo — replay valida o restore)). `db/verify-snapshot-replay.sh` → restore **limpo** + RLS amostrada OK (own=1/staff=2/anon=0); contagens públicas **276/57/3/221/95/14/581**. Drift do diff (06-26→06-27) **100% aditivo, 0 objetos removidos** — `md5(pg_get_functiondef)` de `gerar_pedidos_sugeridos_ciclo` **prod × snapshot agora batem (`00663b74…`)**: (1) **#1090** (motor galão, [PR #1090](https://github.com/LucasSardenbergL/afiacao/pull/1090)) recriou a função — REPLACE, não muda contagem — **agora também formalizada** na migration `20260627132029_reposicao_embalagem_motor_galao.sql` (corpo byte-idêntico a `db/embalagem-motor-rpc.sql`; guard de paridade em `src/lib/reposicao/__tests__/embalagem-motor-paridade.test.ts`); (2) **cold-start** (#1087): `reposicao_cold_start_log` + `v_reposicao_cold_start_elegivel` + `reposicao_cold_start_parametros` + 1 policy (migrations `20260626210000`/`20260627130000`); (3) **de-para Sayerlack auto**: `reposicao_depara_auto_log` + `v_reposicao_depara_sayerlack_elegivel` + `reposicao_aplicar_depara_sayerlack_auto` + 1 policy (migration `20260626193000`). → +2 tabela/view/função/policy (as 2 features); `ENABLE RLS` 269→271 e `security_invoker` 53→55. ⚠️ **`schema_migrations` ainda atrás:** `20260625120000`/`20260626150000`/`20260626193000`/`20260626210000`/`20260627130000` estão aplicadas mas **não registradas** (backlog de registro — fora do escopo deste re-dump; ver achado da sessão).

> **Re-gerado em 2026-07-21** (45.022 linhas, **+8.115** vs o arquivo que estava no HEAD) — fecha uma janela de **24 dias** em que o DR restauraria um estado ANTERIOR à matriz de autorização E2/FU4. Fonte: `pg_dump` 17.10 via `~/.config/afiacao/psql-ro` (read-only). `db/verify-snapshot-replay.sh` → restore **limpo** (`exit 0`) + RLS amostrada OK (own=1/staff=2/anon=0); contagens do replay **323/77/2/303/125/14/678**, com **paridade objeto-a-objeto verificada contra o catálogo de prod** (`pg_class`/`pg_proc`/`pg_policies`): 323/323 tabelas · 77/77 views · 302/302 funções · 678/678 policies — **0 faltando, 0 sobrando**.
>
> **Drift medido 06-27 → 07-21** (104 migrations custom no intervalo): **+51 tabelas** (módulos PCP, Prime, pedidos programados e `fin_dividas*` inteiros), **+19 views**, **+82 funções**, **+112 policies novas**, **−17 policies** removidas em prod. ⚠️ **O número que importa não é nenhum desses: são as 61 policies que existiam no snapshot com o NOME certo e o CORPO velho** — invisíveis a qualquer diff por nome, e por isso o stale passou despercebido. Das 79 policies que hoje chamam `private.cap_*`, **61 já estavam no snapshot sob o mesmo nome, com o gate pré-FU4**. Exemplo verificado: `staff_pedido_compra_item_select` era `has_role(uid,'master') OR has_role(uid,'employee')` (qualquer employee lê custo de compra) e em prod é `(SELECT private.cap_compras_ler((SELECT auth.uid())))`. Um DR reinstalaria o gate largo **sob um nome que parece correto**. Também entraram agora **as 14 funções do schema `private`** (`cap_compras_ler`/`cap_compras_escrever`/`cap_custo_ler`/`cap_carteira_*`/`cap_preco_escrever`/`cap_credito_escrever`/`cap_pedido_escrever`/`cap_regua_log_escrever` + `pode_ver_carteira_completa`/`carteira_visivel_para`/`is_super_admin`/`regua_*`) — o snapshot anterior tinha **zero** delas: só os matviews de `private`.
>
> ⚠️ **Achado adjacente — este manifest descrevia um arquivo que não estava mais lá.** A entrada de 06-27 registra "36.608 linhas, `pg_dump` via `psql-ro`", mas o arquivo no HEAD tinha **36.907** linhas e preâmbulo `pg_dump 17.9` + `client_encoding=SQL_ASCII` + `standard_conforming_strings=off` — que é a assinatura do **chat do Lovable**, não a do dump nativo (17.10 / UTF8 / on). O que houve: o dump do founder entrou pelo #1101 (27/06 14:06 UTC) e **4h30 depois o commit `d3a842f0` "Changes" o substituiu** pelo dump do próprio Lovable, sem que o manifest fosse corrigido. É a irmã da armadilha do sync bidirecional já documentada no `CLAUDE.md` — aqui não reverteu, **substituiu**. ⇒ Ao re-gerar, confira o preâmbulo (`Dumped by` + `client_encoding`) contra a linha "Fonte" desta tabela: divergir significa que outra geração entrou por cima.
>
> ℹ️ **Contexto de DR:** neste intervalo o caminho alternativo também deixou de replayar — `20260720120000_...fu4g.sql` aborta de propósito se `public.reposicao_pos_candidatos(text)` não existir, e a migration que a cria é `20260721190000`, **lexicograficamente posterior**. Ou seja, entre 27/06 e este re-dump **nem o snapshot nem `supabase/migrations/` reproduziam prod**. O snapshot segue sendo a fonte de DR (§"Por que existe"); esta nota existe só para que ninguém tente o replay das migrations como plano B durante um incidente.

## Extensions referenciadas pelo `public` (ver `schema-extensions-prelude.sql`)

| Extension | Schema | Uso no snapshot |
|---|---|---|
| uuid-ossp | extensions | `extensions.uuid_generate_v4()` |
| pgcrypto | extensions | `extensions.gen_random_bytes()` |
| pg_trgm | extensions | `extensions.gin_trgm_ops` |
| vector | public | `public.vector(1536)`, `public.vector_cosine_ops` |
| pg_cron | cron | views `v_cron_jobs_*` leem `cron.job` |
