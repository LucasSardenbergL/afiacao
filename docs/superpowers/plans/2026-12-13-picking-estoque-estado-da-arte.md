# Plano — Picking & Estoque rumo ao estado da arte

> Spec: [`2026-12-13-picking-estoque-estado-da-arte-design.md`](../specs/2026-12-13-picking-estoque-estado-da-arte-design.md). IDs (A1, B2…) referem o catálogo §3 da spec.
> Regra de ouro: **cada fase só começa com o sinal da anterior medido em prod** (query, não recado).

## Fase 0 — Verdade na tela (≈4 PRs pequenos, só Publish)

Sem migration de escrita, sem edge nova. Arquivo quente: `src/pages/AdminEstoquePicking.tsx` → antes de cada PR: `git fetch && gh pr list --search picking` e `git log -S` pós-merge (sync do Lovable).

### PR 0.1 — KPIs e painel do supervisor lendo o v2 (A1, A2, A5, A8, A9, B2, K7)
- **Arquivos:** novo `src/queries/useFilaPickingSupervisor.ts` (lê `picking_tarefas` + `picking_linhas_progresso` + `picking_coleta_estado`/ledger `acoes_execucoes` via RPC/consulta staff existente); `src/components/picking/PainelSupervisor.tsx`; `KpiCards` em `AdminEstoquePicking.tsx` repontado. Registrar os arquivos novos em `src/lib/modulos/manifesto.ts`.
- **KPIs novos:** Aguardando · Em separação · Suspensas/Bloqueadas · Separadas hoje · Idade da mais velha. FEFO sai.
- **Classificação única** em `src/lib/picking/classificacao-fila.ts`, consumida pelo desktop **e** pelo `SeparacaoV2` (o mobile hoje lista ausentes e só bloqueia após 2 ausências): trabalhável · ausente 1× · ausente ≥2× (seção recolhida com contagem) · suspensa · aguardando ajuste. Nada de "saiu por fora" — ausente ≠ saída confirmada.
- **Saúde da coleta:** `picking_coleta_estado` é só `service_role` → usar `acoes_execucoes` (staff lê) com **janela** (última execução completa + erros/24h), não só a última (`useUltimaExecucao` pega 1 linha; execução aplicada pode ter listagem incompleta).
- **Sensor B2 por coorte:** tarefas admitidas na semana (evento `criada`) × `concluir` bem-sucedido em `picking_eventos`, tarefas distintas; bloqueadas/ausentes/cobertura à parte; respeita o corte de 30 dias. Query versionada em `db/queries/picking-adocao.sql`.
- **Paginação desde já** (2.660 linhas > capa de 1.000): `.range()` + order estável. Normalizar conta `OBEN`→`oben`; **não** reutilizar `CONTA_ESTOQUE='vendas'` (`AdminEstoquePicking.tsx:85,832`).
- **K7:** repontar `src/hooks/dashboard/useEstoqueZone.ts:79-101` (picking abertos/FEFO v1) para o v2 no mesmo PR — senão o dashboard segue mostrando zero.
- **Testes:** vitest do hook (mapeamento de status, ausente fora do contador operacional, `null` → "—" e nunca 0); `track('picking.supervisor_visto')`.
- **Pré-voo:** pelo repo (SQL1:215-260), staff `employee`/`master` lê `picking_tarefas/_linhas/_leituras/_codigos_barras/_eventos`; a view de progresso é `security_invoker`. Confirmar o mesmo em prod via psql-ro (`has_table_privilege` + policy) antes de codar.

### PR 0.2 — Abas Movimentações/Auditoria no v2 (A4, I5 parcial)
- Movimentações ← `picking_eventos` + `picking_leituras` (filtro empresa, `useUrlState`, `useInfiniteQuery` com `.range()` + order estável — capa de 1.000).
- Auditoria ← **eventos** de falta (inclusive resolvidos — falta leva a `aguardando_ajuste`, e concluir exige igualdade por linha, então "separado com falta" não existe), estornos (leitura negativa), suspensões.
- `EmptyState tone="operational"` explicando "ainda sem separação pelo app" enquanto `picking_leituras` = 0.

### PR 0.3 — Estoque e Ruptura (A6, A7)
- Busca server-side por código **e** descrição (helper `@/lib/postgrest`, nunca `.or()` cru), paginação, filtros (zerado, negativo, desconhecido/NULL, inativo), idade do `synced_at`.
- "SKUs Críticos" → "Ruptura": reaproveitar a noção do motor de reposição (cobertura/ponto de pedido) se exposta; senão manter `saldo <= 0` **ativo** e mostrar NULL como "desconhecido". Money-path-adjacente: ausente ≠ zero.

### PR 0.4 — Aposentar o v1 (A3, A10, A12) — dividido em 4 (revisão Codex)
- **0.4a Interface:** remover aba "A separar" + `PedidosASepararTab`/`usePedidosASeparar`/`useEnviarParaSeparacao`; **trocar a aba default** (`AdminEstoquePicking.tsx:831`) para o painel do supervisor. Remover só o `handleScan` desktop — **`ScanBar` fica** (Produção usa: `ProducaoApontamento.tsx:15,121`); mover para módulo compartilhado e tirar a entrada de `fronteiras-baseline.ts:218`.
- **0.4b Consumidores:** confirmar `useEstoqueZone` já no v2 (0.1); remover `PickItemConfirmCard`, `services/picking-confirm.ts`, `lib/picking/optimistic-merge.ts`, `bridge-helpers.ts` (o bug §1.1 morre aqui) e testes; manifesto + `knip`.
- **0.4c Fila offline legada:** **não** remover o handler a seco (sem handler o flush devolve `false` e a pendência fica presa para sempre, `useOfflineFlush.ts:84-88`). Trocar por handler "legado" que marca a pendência como descartada-com-evidência (registro local + `track('picking.v1_pendencia_descartada')`) e avisa o operador. **Não reativar a RPC.**
- **0.4d DROP (migration, depois):** tabelas e RPCs v1 só após reescrever `contato_cliente_operacional` (`20261126230000_clientes_pii_fatia4b1_servidor.sql:81` referencia `picking_tasks`) com pré-flight `pg_get_functiondef` da prod, consulta a `pg_depend` e prova PG17 (skill `prove-sql-money-path`) — DROP quebraria fluxos de clientes. Skill `lovable-db-operator`.
- Doc: corrigir `docs/historico/estoque-picking-recebimento.md` (offline v1 aposentado, não "entregue").

**Saída da Fase 0 (definição de pronto):** a tela não mostra nenhum número de tabela vazia; o card Adoção existe e mede.

## Fase 1 — Piloto do v2 (🚧 Zebra TC22 ainda não chegou · gate: aparelho + separador definidos · roda em paralelo com 0.2–0.4 após o 0.1)

- B1: checklist (runbook DataWedge, perfil, som/vibração, Wake Lock), 1 separador Oben, 2 semanas.
- B6: modo treino (tarefa sintética que não toca o Omie) — opcional se o onboarding travar.
- **Antes de começar:** procedimento C4 (pedido editado/cancelado durante a separação) e K6 (defasagem máxima da coleta; o que fazer com Omie fora; quem resolve exceção).
- **Sinal de saída — 🧭 limiares propostos ao founder, não fechados:** coorte B2 com amostra mínima (≥ 50 tarefas Oben no turno piloto) e cobertura do turno; métricas **separadas**: falha de captura (`picking.leitura_falhou`), recusa do servidor, uso de quantidade manual, divergência offline. `picking.leitura` inclui recusadas — não serve de denominador de falha (`useSeparacao.ts:47-55,265-276`).

## Fase 2+ — Trilhas (cada uma com seu próprio spec curto + PRs)

| Ordem sugerida | Trilha | Passos | Gate de entrada | Camadas |
|---|---|---|---|---|
| 1 | **Omie** | C1 modo sombra → C2 `TrocarEtapaPedido` → C3 trava | sinal Fase 1 | edge + migration + Codex (money-path) |
| 2 | **Código** | B4 cadastro master → B3 Code128 interno → B5 impressão | Fase 1 Oben; necessário p/ Colacor (12% EAN) | migration + Publish |
| 3 | **Expedição** ✅ escolhida pelo founder (2026-12-13) antes de Endereço | D1 volumes → D2 etiqueta → D5 2ª conferência → D3 romaneio → D7 POD | C2 no ar | migration + Publish |
| 4 | **Acuracidade** | G4 kardex físico → G1 contagem cíclica cega → G5 painel divergência → G2 ajuste com alçada | aparelho em uso diário | migration + edge (G2 escreve no Omie: sombra primeiro) |
| 5 | **Endereço** | E1 cadastro → E2 endereço na linha → E3 rota → E6 reposição interna → E5 slotting | Fase 1 estável | migration + Publish |
| 6 | **Lote/FEFO** | F1 contrato (pode correr já) → K5 integridade → F2 saldo por lote → F8 GS1 → F6 quarentena → F3 FEFO → F7 recall → F9/F10 | trilha Recebimento (K1) + F1 | migration + edge + Codex |
| 7 | **Químico** | I1 FISPQ por QR (pode correr já) → I2 risco ONU → I4 ficha de emergência → I3 segregação | I1 livre; I3 exige E1 | Publish (+ base de conhecimento) |
| 8 | **Gestão** | J1 KPIs operacionais → J3 alertas → J4 previsão → J2 OTIF/dock-to-stock → J5 anomalias | 4+ semanas de leituras | Publish + cron |
| 9 | **Produtividade** | H1 prioridade → H5 substituição → H6/H4 multi-separador → H2 ondas → H3 batch | >1 separador | migration |
| 4b | **Recebimento** | K1 conferência cega → K2 divergência fornecedor×NF → K3 parcial/custódia | pode iniciar após o piloto (é pré-requisito de F2/E4) | migration + Publish |
| 10 | **Reverso/Tinto** | J7 devolução → J8 tintométrico×lote | F6/F2 | G |

## Corridas paralelas permitidas já (só leitura, sem gate de uso)

- **F1** — validar contrato de lote/validade nas APIs Omie (1 chamada por método, pela trava de cota).
- **I1** — FISPQ por QR a partir do boletim↔SKU (`docs/agent/knowledge-base.md`).

## Verificação por PR

`heavy bun run typecheck` · `bun lint` · `heavy bun run test` (exit 0 colado) · `bunx knip` (0.4) · manifesto gate · após merge: Publish do Lovable + conferir `git log -S` na página.
