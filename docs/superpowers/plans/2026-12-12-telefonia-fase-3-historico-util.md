# Telefonia — Fase 3 "Histórico útil" — plano próprio

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Passos em checkbox.
> Plano-mãe: `docs/superpowers/plans/2026-12-11-telefonia-central-melhorias.md` (seção "Fases 3–7", itens D3–D11, A9).

**Goal:** o histórico de `/telefonia` diz QUEM é cada número (nome resolvido na leitura, não congelado),
deixa a vendedora corrigir o dono ("associar a cliente") e fica navegável (agrupamento, paginação, busca,
erro visível) — e mede se é usado.

## Portão: aberto SEM o sinal previsto (decisão do founder, 2026-12-12)

O portão do plano-mãe era "≥10 ligações reais em 14 dias". Medido por psql-ro em 2026-12-12: **0 ligações
em 14 dias**; a última linha de `call_log` é de 09/06/2026. O founder abriu a Fase 3 mesmo assim. Pela regra
"fase sem sinal" (`docs/historico/fase-sem-sinal.md`), **a Fase 3 nasce com o sensor** e a Fase 4+ só abre
com o sinal desta.

### Sensor (no ledger `analytics_outbox`, não PostHog)

Allowlist de `analytics_ledger_registrar` ganha 3 eventos (migration no PR 3.1):

| Evento | Quando | Chave (dedup diária da RPC) | Props |
|---|---|---|---|
| `telefonia.historico_servido` | a lista carregou SEM erro | aba | `{ aba, linhas }` |
| `telefonia.cliente_associado` | o UPDATE de associar gravou ≥1 linha | id da linha | `{ linhas }` |
| `telefonia.religar_clicado` | clique em "religar" | id da linha | `{ direcao, identificado }` |

Props só enums/contagens: nenhum telefone, nome ou id de cliente. Lente "Ver como" não emite (gate na
fonte em `registrarNoLedger`). Leitura com denominador: `db/sensor-telefonia-historico.sql` — o portão da
Fase 4 é **≥10 ligações em 14 dias** (`call_log`, servidor) **e** ≥1 `historico_servido` de quem ligou.

## Decisões de desenho

- **D3 no cliente, sem RPC nova.** Ordem de resolução por linha (`src/lib/call-log/nome-historico.ts`, puro):
  1. `customer_user_id` da própria linha → nome do `profiles`;
  2. outra linha da página com o MESMO `phone_normalized` já associada → esse cliente (cobre a ligação
     seguinte a um "associar");
  3. RPC `resolver_cliente_por_telefone` (o ponto único de identificação; uma chamada por número DISTINTO,
     cacheada 10 min) → dono único = nome; vários donos = "Cliente (N cadastros)"; nenhum = `display_name`
     congelado ou "Desconhecido";
  4. RPC com erro → "Não identificado" (nunca "Desconhecido": ausente ≠ negativo).
  A chave é `phone_normalized` — que a retenção 2.7 **também** passa a anular após 90 dias (decisão do founder,
  2026-12-12, sessão da 2.7). Linha expurgada sem dono = "Sem número registrado", sem "religar"; com
  `customer_user_id` gravado, o nome segue resolvendo. Por isso o D4 importa: só o dono GRAVADO sobrevive aos
  90 dias. D5 (agrupar por número) vale só dentro da janela.
  **Trade-off:** N chamadas por página (≤ números distintos em 50 linhas). Com o volume do piloto é nada;
  se o sensor mostrar volume, troca-se por uma RPC em lote — não antes.
  Descartado: view `call_log_enriquecido` — exigiria replicar a regra de dono (carteira, staff, placeholder)
  da RPC dentro da view, segunda fonte da verdade da identificação.
- **D4 "associar a cliente":** UPDATE em `call_log` pela RLS `call_log own update` (já existe), de TODAS as
  linhas sem dono do mesmo `phone_normalized` da própria vendedora (sem `phone_normalized` → só a linha);
  nunca sobrescreve linha que já tem dono. `.select('id')` conta as linhas: **0 linhas = erro visível**
  (RLS silenciosa). Só aparece na linha da própria vendedora, fora da lente.
- **"Cadastrar prospect" ADIADO (🧭 decisão do founder):** o app não tem fluxo de criar prospect/cliente
  (o modal de entrante só diz "cadastre novo prospect"). Criar cadastro é core sensível (auth/profiles,
  aliases fiscais — CLAUDE.md "Cliente do grupo = 2 cadastros"). Fica para quando houver o fluxo.
- **A9 (`farmer_call_id` nunca escrito; 2 `farmer_calls` por conversa):** PR próprio, mexe no
  `WebRTCCallContext` (arquivo quente) — não entra no PR de leitura.

## PRs

### PR 3.1 — D3 + D4 + sensor + residual do Codex  ← este
- [ ] `nome-historico.ts` puro + teste (ordem 1–4, ausente≠negativo) com falsificação.
- [ ] `useCallLogNomes` (profiles `in(ids)` + `useQueries` da RPC por número distinto).
- [ ] `CallHistoryRow`: nome resolvido; "associar" quando sem dono; `religar` emite sensor.
- [ ] `associar.ts` (UPDATE com contagem) + `AssociarClienteDialog` (busca nome/telefone mascarada, igual a
      `/farmer/calls/pending-link`).
- [ ] `CallHistoryTabs`: sai da aba `time` quando `isManager` vira false (residual Codex); emite
      `historico_servido`.
- [ ] Migration da allowlist (molde TRAVA→PRE→REPLACE→PÓS) + `db/test-analytics-ledger-telefonia.sh` +
      paridade TS; aplicar com `db:aplicar`, validar por psql-ro.
- Deploy: migration (eu, `db:aplicar`) + Publish (founder).

### PR 3.2 — leitura navegável: D6 + D9 + D11 + D10
- D6: `useInfiniteQuery` (`.range()` + ordem estável `started_at desc, id desc`) + `useInfiniteScroll`;
  aba/busca/status em `useUrlState`.
- D9: erro de leitura → `EmptyState` de erro com "tentar de novo" (hoje `isLoading`/vazio engolem o erro);
  `useMissedCount` checa `error` (hoje `count ?? 0` fabrica zero).
- D11: busca por dígitos em `phone_normalized` via `@/lib/postgrest`; o pending-link (`ILIKE` em `phone`
  cru) migra para o mesmo helper.
- D10: "há 5 min" + separador por dia (date-fns `ptBR`).
- **Entregue (PR 3.2).** Desvios: a busca ficou FORA da URL (telefone = PII; só `?aba=` em `useUrlState`);
  não existe filtro de status além das abas. Residual D11: o pending-link/associar segue com `ilikeOr(['phone'])`
  na `v_perfil_contato` (sem coluna só-dígitos) — migrar exige migration, fica para quando houver PR de banco.

### PR 3.3 — D5 + D7 + D8
- D5: agrupar tentativas por `phone_normalized` + dia ("3 tentativas"), expansível.
- D7: ack das perdidas por item (ao religar/resolver), não "abrir a aba dá baixa em todas".
- D8: aba Time mostra quem ligou (nome da vendedora por `farmer_id`).
- **Entregue (PR 3.3).** Desvios: o grupo D5 também separa por `farmer_id` (na aba Time, juntar vendedoras
  esconderia quem ligou) e rotula "N ligações" quando alguma foi atendida ("N tentativas" só com perdidas);
  na borda da paginação o último dia carregado mostra "N+". D7: baixa ao religar (o grupo todo daquele
  número) ou no botão "resolvida", sem RPC nova (UPDATE por `id` + `.select('id')` contando linhas).

### PR 3.4 — A9
- `farmer_calls` único por sessão e `call_log.farmer_call_id` escrito no `consumirSessao`.
- **Entregue (PR 3.4), sem migration.** A coluna e a FK (`ON DELETE SET NULL`) já existiam desde
  `20260523120000_call_log.sql`. O "2 `farmer_calls` por conversa" já tinha sido resolvido pela sessão
  explícita da Fase 0–1 (`consumirSessao` zera o `sessaoRef` antes de persistir). Em prod, 0 `farmer_calls`
  (psql-ro, 12/12), então não havia duplicata para medir. O teste "Encerrar + BYE = 1 insert e 1 vínculo"
  trava a unicidade. O vínculo é gravado depois do insert, por `vincularFarmerCall` (só em linha sem
  vínculo, contando linhas: 0 = falha visível). No histórico, um ícone na linha indica a conversa
  registrada. Mostrar o resumo/SPIN direto no histórico fica para quando houver `farmer_calls` em prod
  (hoje 0: não há o que mostrar nem como medir). Sem backfill: as 20 linhas antigas não têm sessão.

## Pronto da fase
Os 4 PRs mergeados e no ar (Publish + migration), e a query do sensor rodada 14 dias depois do Publish
do 3.1 — com o resultado colado no PR da Fase 4 (ou a decisão de não abri-la).
