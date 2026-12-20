# As 12 divergências do `authz:carimbo` no PR-6 do WhatsApp — diagnóstico (2026-12-19)

**Origem:** `bun run authz:carimbo:gravar` regravado no PR #4598 (commit `dc99aa823`, branch
`claude/wa-pr6-disparo-rota-5fe106`, `sourceHead 36ad1085`) acusou 12 achados: 11 em
`authz:rls:prod` (exit 1) e 1 em `deriva:corpo:prod` (exit 1). O CI só registra, não bloqueia.
**Modo:** SÓ LEITURA (`psql-ro`, `git log -S`, ledger `db_aplicacoes`). Nenhuma escrita em prod.

## Veredito em uma linha

**Nenhum dos 12 é falha aberta nem regressão operacional.** Todos são **contrato defasado em
relação a uma mudança deliberada e documentada em prod**, ou carimbo medido sobre uma main
velha. Prod está certa em todos. O contrato (`scripts/authz-rls-esperado.ts`) é que precisa
acompanhar.

Separação por proveniência:

- **9 são herdados da main** (estão no carimbo de `origin/main`, medido em 2026-12-19 13:14).
- **2 vêm do próprio PR-6** (WhatsApp): o contrato do PR já espera a migration dele, que ainda
  não foi aplicada.
- **1 é artefato de base velha** (`claim_nfe_efetivacao_lock`): já conciliado na main pelo #4686
  (`8ed38c2a1`, 10h26). O branch do PR-6 não contém esse commit (`merge-base --is-ancestor` =
  não), então remediu com a baseline antiga.

## Prioridade 1 — `sales_orders_delete_staff` (POLICY_SUMIU, desde 2026-11-25)

- **Quem removeu:** a migration `20261120230001_sales_orders_claim_envio_omie.sql` (PR #4043),
  **de propósito**: `DROP POLICY sales_orders_delete_staff` + `REVOKE DELETE` de
  `authenticated`/`anon`. O `DELETE` direto do front furava a disputa atômica envio × exclusão
  (Codex BLOQUEANTE ×3: PV órfão no Omie).
- **Como foi aplicada:** pela sessão, via MCP `query_database`, em 2026-11-21, a pedido do
  founder. Recibo em [deploy-claim-envio-exclusao-4043.md](deploy-claim-envio-exclusao-4043.md),
  com 2ª testemunha `psql-ro`. Não aparece em `db_aplicacoes` porque não passou pelo
  `db:aplicar`. A data 2026-11-25 é só o primeiro carimbo gravado depois do apply.
- **Prod hoje:** 4 policies (`insert_staff`, `select_customer`, `select_staff`, `update_staff`).
  `DELETE` = false para `authenticated` e `anon`. Coluna `envio_omie_reivindicado_em` presente.
- **Fluxo quebrado?** Não. Toda exclusão vai pela edge `excluir_pedido` (service_role), que usa a
  RPC `sales_order_excluir_conferido`. Essa RPC substituiu a `sales_order_excluir_sem_envio`, que a migration `20261129120000` dropa. O front (`excluir-orcamento.ts`,
  `soft-delete.ts`, `useSalesOrders.ts`) chama a edge ou faz `UPDATE deleted_at`. Não há
  `.delete()` sobre `sales_orders` em `src/` fora de testes.
- **Lado certo:** **prod**. O PR #4043 esqueceu de tirar a entrada do contrato
  (`authz-rls-esperado.ts:222`).

## Prioridade 2 — `claim_nfe_efetivacao_lock` (SEM_PAR)

- **Prod:** `md5(prosrc) = 61e8f0f84683720be85eee6d379a55d4`.
- **Repo:** a única versão em `supabase/migrations/` é `20260704130000` (`WHERE lock IS NULL OR
  lock < p_cutoff`). O corpo vivo é o do **envelope**
  `db/2026-12-16-recebimento-1-5-intencao-atomica.sql` (`db_aplicacoes #1942`, 2026-12-15,
  `claude_rw`, PR #4683). Ele traz:
  - TTL único de 10 min no banco: `lock < LEAST(p_cutoff, clock_timestamp() - 10 min)`. Antes, o
    cron `omie-nfe-reconcile` usava 5 min e podia roubar o lock de uma efetivação viva.
  - Token `p_lock_ts` a ±60 s do relógio do banco.
  - A guarda `status IS DISTINCT FROM 'descartado'` (envelope de 2026-10-20, #3258) mantida.
- **Classe:** **SQL aplicada por envelope em `db/`**, fora do eixo `supabase/migrations/` que o
  `deriva:corpo` lê. Não é edição manual nem atropelo do sync do Lovable. O rastro completo está
  no ledger.
- **Estado:** **já conciliado na main** (#4686 atualizou `db/deriva-corpo-baseline.json` para o
  md5 `61e8f0f8…`). O achado some quando o PR-6 for rebaseado.

## Prioridade 3 — os outros 10

| # | Objeto | Divergência | Classe | Risco | Correção sugerida |
|---|---|---|---|---|---|
| 1 | `sales_orders » sales_orders_delete_staff` | POLICY_SUMIU | Cosmética (contrato defasado) | Nenhum: remoção deliberada (#4043) | Tirar do contrato e declarar a ausência de DELETE |
| 2 | `claim_nfe_efetivacao_lock(uuid,tstz,tstz)` | SEM_PAR (deriva de corpo) | Cosmética (base velha do PR-6) | Nenhum: corpo = envelope #1942, já na baseline da main | Rebasear o PR-6 e regravar o carimbo |
| 3 | `farmer_client_scores » fcs_select_carteira` | POLICY_ALTERADA (USING) | Cosmética (reescrita equivalente) | Nenhum: mesma semântica, provada | Atualizar `qualMd5` para `184cfe6a…` e o `motivo` |
| 4 | `farmer_calls » fcall_select_carteira` | POLICY_ALTERADA (USING) | Cosmética (reescrita equivalente) | Nenhum | Atualizar `qualMd5` para `757ca14d…` e corrigir o `motivo` (omitia o ramo de carteira) |
| 5 | `private.carteira_clientes_visiveis` | PREDICADO_NAO_DECLARADO | Lacuna de cobertura do auditor | Baixo: corpo vigiado pelo `deriva:corpo` (verde); EXECUTE só `authenticated` | Declarar em `AUTHZ_RLS_PREDICADOS` com o md5 |
| 6 | `private.carteira_ve_tudo` | PREDICADO_NAO_DECLARADO | Lacuna de cobertura do auditor | Baixo: corpo = `uid NOT NULL AND has_role(master)` | Declarar em `AUTHZ_RLS_PREDICADOS` |
| 7 | `private.carteira_visivel_para` | PREDICADO_SUMIU | Cosmética | Nenhum: saiu das policies e fica para 9 funções | Remover de `AUTHZ_RLS_PREDICADOS` |
| 8 | grupo `private.carteira_visivel_para` | LACUNA_GRUPO_MUDOU (8 → 0) | Cosmética | Nenhum: as 8 policies migraram para o par novo | Re-chavear o grupo pelos predicados novos (8 tabelas) |
| 9 | grupo `fin_*` | LACUNA_GRUPO_MUDOU (44 → 49) | Cosmética (5 tabelas novas, todas com RLS) | Nenhum agora; as 5 não têm curadoria | Remedir `tabelasNoGrafo`/`tabelasMd5` |
| 10 | grupo `private.cap_compras_ler` | LACUNA_GRUPO_MUDOU (18 → 19) | Cosmética (1 tabela nova com RLS) | Nenhum | Remedir o grupo |
| 11 | `whatsapp_messages » wa_msg_staff_all` | POLICY_NOVA (no contrato do PR-6) | Esperado: migration do PR-6 pendente | Pré-existente: staff (employee/master) escreve direto na tabela; o PR-6 fecha isso | Nada além de aplicar a migration do PR-6 |
| 12 | `whatsapp_messages » wa_msg_staff_read` | POLICY_SUMIU (no contrato do PR-6) | Esperado: migration do PR-6 pendente | Idem | Idem |

Nenhuma linha é **falha aberta** (prod mais permissiva que a intenção) nem **falha fechada que
quebra fluxo**. A única permissividade real é a #11/#12. Ela é pré-existente, bate com o contrato
da main e é exatamente o que a migration `20261213120000_whatsapp_disparo_rota.sql` do PR-6
corrige.

### Evidência dos itens 3–8 (carteira)

- A migration `20261104192942_carteira_visibilidade_por_conjunto.sql` (#3604, `db_aplicacoes
  #898`, 2026-11-04) reescreveu 8 policies. A chamada por linha
  `carteira_visivel_para(customer_user_id, uid)` virou `(SELECT carteira_ve_tudo()) OR
  customer_user_id IN (SELECT carteira_clientes_visiveis())`, por custo (1,3–2,4 s → 1×/consulta).
- O contrato guarda o md5 **exato** do texto ANTERIOR. `md5` do texto antigo de `fcall` =
  `3e6d4404…` e de `fcs` = `4ce46ee9…`, iguais ao contrato. Prod = `757ca14d…`/`184cfe6a…`.
- A equivalência ponto a ponto (`IS TRUE`) é provada por
  `db/test-rls-carteira-visibilidade-conjunto.sh`, que está no núcleo do CI (`db/nucleo-ci.txt`).
- Em prod, 0 policies citam `carteira_visivel_para` e 8 citam `carteira_clientes_visiveis`.

### Evidência dos itens 9–10 (grupos)

- `fin_*`: as 5 mais novas por OID são `fin_contas_pagar_excluidos_omie`,
  `fin_movimentacoes_ausentes`, `fin_saldo_omie_leitura`, `fin_categoria_fluxo_mapping` e
  `fin_saldo_conta_diario`. Todas têm `relrowsecurity=t`, sem SELECT para `anon`. O gate é
  `fin_user_can_access(company)`, ou master/service_role, ou nenhuma policy (só service_role).
- `cap_compras_ler`: a mais nova é `pedido_sugerido_evento`, com RLS, SELECT só para
  `authenticated` via a capability e sem `anon`.

## Recomendação de PR (decisão do founder)

1. **PR único "contrato acompanha prod"** em `scripts/authz-rls-esperado.ts`, sem migration,
   edge nem Publish, cobrindo os itens 1 e 3–10:
   - remover `sales_orders_delete_staff`;
   - atualizar `fcs_select_carteira`/`fcall_select_carteira` (md5 + `motivo`);
   - trocar `carteira_visivel_para` por `carteira_ve_tudo` + `carteira_clientes_visiveis` em
     `AUTHZ_RLS_PREDICADOS` e no grupo de lacunas;
   - remedir os grupos `fin_*` e `cap_compras_ler`;
   - regravar o carimbo.

   Toca o contrato de authz, então é PR `[authz]`, com revisão do diff de md5 (não é money-path).
   Pode ir antes ou depois do PR-6. Se for antes, o PR-6 precisa rebasear e regravar o carimbo,
   porque os dois mexem em `authz-rls-esperado.ts` e no JSON.
2. **PR-6 (#4598):** rebasear sobre a main (apaga a SEM_PAR) e aplicar a migration dele (apaga
   #11/#12). Nada a mudar no conteúdo.
3. **Nenhuma correção de policy ou função em prod** é necessária.

## Lição

Um `POLICY_SUMIU`/`POLICY_ALTERADA` registrado em vez de bloqueado apodrece calado: os itens de
2026-11-04 e 2026-11-21 ficaram 4–6 semanas no carimbo porque os PRs que mudaram a prod (#3604,
#4043) não tocaram o contrato. Ler o achado como "alguém colou SQL à mão" teria mandado reverter
mudanças corretas. Antes de concluir isso, procure a migration com `git log -S <policy>` e o
recibo em `docs/historico/`.

## Executado (2026-12-20)

A recomendação 1 virou o PR "contrato de RLS acompanha a prod" (só `scripts/authz-rls-esperado.ts` +
carimbo). Os valores novos vieram do próprio auditor e foram conferidos por fora no `psql-ro`, pela
receita documentada no contrato (md5 normalizado do `prosrc`; `md5(string_agg(relname, ',' ORDER BY
relname COLLATE "C"))`). As duas contas bateram. O grupo de carteira re-chaveado tem o MESMO md5
(`a0dac67e…`) de 2026-08-28, ou seja, as mesmas 8 tabelas. Carimbo regravado: os 6 auditores com
exit 0 e `authz:carimbo` "nenhum achado aberto". Ficam para o PR-6 só a SEM_PAR (some no rebase) e
os 2 do WhatsApp (somem com a migration dele).
