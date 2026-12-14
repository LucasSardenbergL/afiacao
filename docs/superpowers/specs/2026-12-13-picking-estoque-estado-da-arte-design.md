# Picking & Estoque — rumo ao estado da arte (brainstorm + spec)

> 2026-12-13 · autores: Claude Opus 5.5 (síntese, medição em prod), Fable 5.2 (mapa do código), Codex gpt-6.3-astra (brainstorm de engenharia de armazém).
> Continua a [spec do picking v2](2026-10-10-picking-v2-design.md) — **não a substitui**: as decisões do founder de 2026-10-10/11 seguem valendo.
> Plano de execução: [`docs/superpowers/plans/2026-12-13-picking-estoque-estado-da-arte.md`](../plans/2026-12-13-picking-estoque-estado-da-arte.md).

## 0. TL;DR

1. **A tela desktop é um mostruário vazio.** KPIs "Tasks Abertas", "Pedidos Aguardando", "FEFO Compliance" e as abas Picking/Movimentações/Auditoria leem o **picking v1** (`picking_tasks`, `picking_task_items`, `picking_events`) — **0 linhas em prod**, caminho de escrita revogado desde out/2026. O botão "Enviar para separação" da aba *A separar* chama uma RPC **sem EXECUTE** para `authenticated` (botão morto) e lista pedidos já **faturados**.
2. **O picking real (v2) está pronto e parado.** `picking_tarefas` tem **1.018 tarefas** sincronizadas do Omie (Oben 726 · Colacor 291 · 1 bloqueada), **0 com operador** e **`picking_leituras` = 0**. Ninguém separou pelo app ainda. 589/726 (Oben) e 196/291 (Colacor) têm `ausente_desde` — **sumiram da listagem do Omie, o que NÃO prova saída da etapa nem separação por fora** (a edge envia `p_confirmados_fora: []`, `picking-fila-omie/coleta.ts:461-470`; ausente ≠ saída confirmada). Quantas são separáveis de verdade exige consulta própria.
3. **Pela regra "Fase N+1 exige sinal da fase N"**, nada de estado da arte (endereço, FEFO, ondas) entra antes de o **piloto do v2 produzir leituras reais**. A primeira entrega é *verdade na tela + destravar o piloto*, não features.
4. O catálogo abaixo lista **79 possibilidades** em 11 eixos, com esforço, risco, dependência e o **gate** que libera cada uma.

## 1. Medição em prod (psql-ro, 2026-12-13)

| Medida | Valor |
|---|---|
| `picking_tasks` / `picking_task_items` / `picking_events` (v1) | 0 / 0 / 0 |
| `picking_tarefas` (v2) por status | oben aguardando 726 · colacor aguardando 291 · oben bloqueado_dado 1 |
| `picking_tarefas.operador_id` preenchido | 0 |
| `picking_leituras` | 0 |
| `picking_linhas` | 2.660 |
| Cobertura de EAN nas linhas | Oben 78% · Colacor 12% |
| SKUs críticos (KPI) | 138/899 na conta `vendas` (Oben) = `saldo <= 0`, inclui inativos, ignora NULL |
| Erros da coleta (7 dias) | Colacor 46/660 · Oben 33/660 rodadas |
| Recebimento | 103 NFs efetivadas (quase todas por reconciliação, recebidas no Omie); 501 itens nunca conferidos no app |

### 1.1 Bug latente no v1 (confirmado, sem dano)

`recalcular_picking_task` (prod e repo, `20260604120000_picking_bridge.sql:87`) e o oráculo TS `deriveParentStatus` (`src/lib/picking/bridge-helpers.ts`) fecham a task pelo **total agregado**: `sum(separada) >= sum(pedida)`. `confirmar_item_picking` **não limita** a quantidade por linha. Um pedido de 1×A + 1×B fecha como `concluido` com 2×A e 0×B. **Dano medido: zero** (nenhuma task v1 jamais concluída). O v2 já valida por linha (spec v2 §5 "igualdade por linha"). Decisão: **não consertar — aposentar o v1** (§4, Fase 0).

## 2. Princípios (invariantes desta frente)

1. **Omie é dono do saldo fiscal/empresarial e do pedido. O app é dono da execução física** (custódia, localização, leitura, volume). Toda divergência vira **reconciliação explícita**, nunca escrita silenciosa de saldo (`estoque-dono-unico.md`; registro fechado em `src/lib/gates/estoque-escritores-registro.ts`).
2. **Ausente ≠ zero ≠ cancelado.** Listagem paginada instável, REDUNDANT e espelho de conta já morderam (`picking-colacor-colisao-omie.md`). Degradar para "desconhecido", nunca fabricar.
3. **Pedido correto ≠ total correto.** Conclusão valida **cada linha** (unidade, lote, endereço, volume), inclusive após replay offline.
4. **Escrita no Omie só após modo sombra concordar** (ledger por passo + reconsulta; money-path + Codex).
5. **Fase N+1 exige sinal positivo com denominador da fase N.** Sinal do picking: *pedidos observados entrando na etapa 10 × tarefas `separado` pelo app, mesma janela* (spec v2 §5). Sensor = **banco/ledger** (PostHog bloqueado no founder).
6. Toda superfície nova nasce **com o sensor**.

## 3. Catálogo de possibilidades (brainstorm Claude + Fable + Codex)

Legenda — Esforço: P/M/G · Risco: 💰 dinheiro · 📦 estoque · 🔄 sync · ⚠️ segurança · Gate: o que precisa estar verdadeiro antes.

### Eixo A — Verdade na tela e higiene (o que está errado HOJE)

| # | Possibilidade | Motivação no código | Esf. | Risco | Gate |
|---|---|---|---|---|---|
| A1 | **Repontar KPIs para o v2** (tarefas aguardando/em separação/suspensas/separadas hoje; idade da mais velha) | `KpiCards` lê v1 vazio (`AdminEstoquePicking.tsx:87`) | P | — | nenhum |
| A2 | **Painel do supervisor da fila v2**: quem pegou, parado há quanto tempo, faltas, suspensas por edição no Omie, bloqueadas por dado | não existe visão desktop do v2 | M | — | nenhum |
| A3 | **Remover aba "A separar" + botão morto** (substituída pela fila v2, que admite a etapa 10 **incluída nos últimos 30 dias** — `picking-fila-omie/index.ts:39`; o acúmulo antigo fica fora por decisão de 2026-10-11) | RPC sem EXECUTE; lista faturados (`:273`) | P | — | nenhum |
| A4 | **Abas Movimentações/Auditoria lendo `picking_eventos`/`picking_leituras`** com filtro de empresa e paginação | leem `picking_events` v1, sem empresa, LIMIT 300 (`:656`) | M | — | nenhum |
| A5 | **FEFO Compliance some** até existir FEFO (cartão "—" permanente é ruído) | `:142`, sem denominador | P | — | nenhum |
| A6 | **"SKUs Críticos" vira "Ruptura"** com o conceito do motor de reposição (ponto de pedido, cobertura em dias), excluindo inativos e mostrando NULL como "desconhecido" | `saldo <= 0` cru (`:123`) | M | 📦 | nenhum |
| A7 | **Aba Estoque**: busca server-side (código+descrição), paginação, filtros (zerado, negativo, sem giro, empresa), idade do sync visível | LIMIT 500 antes do filtro local (`:576`) → falso "não existe" | P | 📦 | nenhum |
| A8 | **Saúde da coleta**: última coleta completa por conta, taxa de erro, colisões, tarefas ausentes | 46/660 erros invisíveis na tela | P | 🔄 | nenhum |
| A9 | **Classificação única da fila (desktop + mobile)**: trabalhável · ausente 1× (ainda trabalhável) · ausente ≥2× (bloqueada) · suspensa · aguardando ajuste. Ausentes ≥2× vão para seção recolhida com contagem, não deleção | o mobile **não esconde** ausentes (`v2-api.ts:24-41`, `SeparacaoV2.tsx:142,158-174`) | P | 🔄 | nenhum |
| A10 | **Aposentar v1**: remover tabs, `PickItemConfirmCard`, `services/picking-confirm.ts`, `optimistic-merge.ts`, handler offline v1, `bridge-helpers` (o bug §1.1 morre junto); DROP das tabelas v1 numa migration posterior | código morto + bug latente | M | — | A1–A4 no ar |
| A11 | ~~Colacor SC no seletor~~ — **resolvido: não tem estoque físico** (decisão 2026-12-13) | seletor só OBEN/COLACOR está certo | — | — | — |
| A12 | **Unidade de medida coerente** (decimal do Omie × `unidades_por_leitura`; acabar com `Math.ceil` do v1) | `bridge-helpers.ts:62` vs `picking-fila-omie` decimal | P (cai com A10) | 💰📦 | — |

### Eixo B — Adoção do piloto (gera o sinal que libera tudo)

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| B1 | **Checklist de piloto**: TC22 configurado (runbook `datawedge-picking.md`), 1 separador Oben, janela de 2 semanas, meta de cobertura | P | — | 🧭 aparelho chegou? |
| B2 | **Sensor de adoção por coorte**: tarefas admitidas na semana (evento `criada`) × desfecho por `concluir` bem-sucedido em `picking_eventos` (tarefas distintas — reabertura apaga `separado_em`), publicando à parte bloqueadas, ausentes e cobertura da coleta. Denominador respeita o corte de 30 dias | P | — | nenhum |
| B4 | **Cadastro de código de barras com aprovação master** (`picking_codigos_barras` já existe) — leitura desconhecida vira proposta. **Vem antes de B3**: código interno desconhecido é recusado pela RPC | M | 📦 | B1 |
| B3 | **Etiqueta interna Code128** para SKUs sem EAN (Colacor 12% de cobertura → quase tudo manual) | M | 📦 | B4 |
| B5 | Impressão de etiqueta (Zebra ZPL via navegador/BrowserPrint) | M | — | B3 |
| B6 | Modo treino / sandbox para onboarding de separador | P | — | B1 |

### Eixo C — Integração Omie (fechar o ciclo)

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| C1 | **Modo sombra do avanço de etapa** ("viraria a etapa agora" × manual) | M | 🔄 | sinal B2 |
| C2 | **`TrocarEtapaPedido`** com ledger por passo + reconsulta (Fase 2 do v2) | M | 💰🔄 | C1 concordando |
| C3 | **Trava de faturamento sem conferência — no app** (decisão 2026-12-13) | G | 💰 | C2 |
| C4 | Reconciliação de pedido alterado/cancelado durante separação (`p_confirmados_fora: []` hoje). **Ao menos o procedimento de exceção entra ANTES do piloto** (suspensão por edição já existe) | M | 📦🔄 | nenhum (procedimento) |
| C5 | Reservas: disponível = físico − alocado em tarefas abertas (evitar dupla alocação) | G | 📦🔄 | C2 |

### Eixo D — Conferência, embalagem e expedição

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| D1 | **Volumes**: bipar "coloca no volume N"; nº de volumes, peso | M | 📦 | C2 |
| D2 | **Etiqueta de volume** (QR/SSCC, pedido, destino, volume x/y), reimpressão auditada | M | 📦 | D1 |
| D3 | **Romaneio / conferência de carga** volume × NF × veículo na doca | G | 💰📦🔄 | D2 + NF |
| D4 | Pesagem com tolerância (balança) e foto de evidência | M | 💰 | D1 |
| D5 | Segunda conferência por risco (valor alto, cliente novo, tintométrico) | M | 💰 | D1 |
| D6 | Integração transportadora/rota (já existe roteirizador comercial) | G | — | D3 |
| D7 | Comprovante de entrega (POD) → base do OTIF | G | — | D3 |

### Eixo E — Endereçamento e movimentação

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| E1 | **Cadastro de endereços** (zona/corredor/nível/posição, capacidade) + etiquetas de prateleira | M | 📦 | sinal B2 estável |
| E2 | **Endereço por SKU** (frente de picking) exibido na linha da tarefa | M | 📦 | E1 |
| E3 | **Rota de separação** ordenada pelo endereço (percurso em S → grafo) | M | — | E2 |
| E4 | **Armazenagem dirigida** no recebimento (sugere e confirma guarda) | M | 📦 | E1 + recebimento usado no app |
| E5 | **Slotting ABC/XYZ** (giro, variabilidade, peso, afinidade) | M | — | E2 + 3 meses de leituras |
| E6 | **Reposição interna** pulmão → frente (mín/máx) | M | 📦 | E2 |
| E7 | Transferência entre depósitos/empresas com rastro | M | 📦🔄 | E1 |

### Eixo F — Lote, validade e qualidade (químico)

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| F1 | **Contrato de lote do Omie** validado (read-only, 1 chamada/método) — [medido](2026-12-13-picking-f1-contrato-lote-omie.md) | P | ✅ | nenhum (só leitura) |
| F2 | **Saldo por lote** a partir do recebimento (OCR já captura em `nfe_lotes_escaneados`, 0 linhas) | G | 📦🔄 | F1 + recebimento no app |
| F3 | **FEFO executável**: sugerir o lote elegível mais próximo do vencimento; leitura de lote diferente = divergência justificada | G | 📦 | F2 + **F6** (FEFO precisa excluir lotes bloqueados) |
| F4 | Validade mínima por cliente (shelf-life contratado) | M | 💰 | F3 |
| F5 | **Lote único por linha** quando houver restrição de tonalidade | M | 📦 | F2 |
| F6 | **Quarentena / bloqueio de qualidade** (vencido, avariado, devolvido, sob investigação) | M | 📦⚠️ | F2 |
| F7 | **Recall bidirecional** NF ↔ lote ↔ cliente | M | 💰⚠️ | F2 + D1 |
| F8 | **GS1-128/DataMatrix**: parse de GTIN, lote, validade (AI 01/10/17) no ScanBar | M | 📦 | F2 |
| F9 | Alerta de vencimento (90/60/30 dias) com ação comercial (promoção/transferência) | P | 💰 | F2 |
| F10 | FEFO Compliance real: conformes ÷ elegíveis, cobertura publicada à parte | P | — | F3 |

### Eixo G — Acuracidade de inventário

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| G1 | **Contagem cíclica cega** por SKU (frequência ABC), recontagem independente | M | 📦 | B2 (aparelho em uso) |
| G2 | **Ajuste com alçada** (divergência → aprovação → ajuste no Omie → reconsulta) | M | 💰📦🔄 | G1 + modo sombra |
| G3 | Contagem por endereço/lote | M | 📦 | G1 + E1/F2 |
| G4 | **Kardex de leitura**: histórico físico por SKU (entrada recebimento, saída picking, ajuste) — o app hoje não tem tabela de movimentação de estoque | M | 📦 | B2 |
| G5 | Divergência Omie × físico como painel (o que o espelho diz × o que foi contado) | M | 📦🔄 | G1 |
| G6 | Inventário geral anual assistido (congelamento, ondas de contagem) | G | 📦 | G1 |

### Eixo H — Produtividade e engenharia de separação

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| H1 | **Prioridade da fila** (data prometida, cliente-chave, retirada no balcão, rota do dia) | P | — | B2 |
| H2 | **Ondas** por corte/rota/transportadora | M | 📦 | H1 + D3 |
| H3 | **Batch/cluster picking** (vários pedidos num carrinho, compartimentos) | G | 📦 | E2 + D1 |
| H4 | Picking por zona + balanceamento por carga | M | — | E1 + >1 separador |
| H5 | Falta/excesso/substituição autorizada com fluxo comercial | M | 💰📦 | B2 |
| H6 | Atribuição automática (separador ocioso recebe a próxima) | P | — | >1 separador |

### Eixo I — Segurança química e conformidade

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| I1 | **FISPQ/FDS digital** por QR (vigente, offline) — liga à base de conhecimento (boletim↔SKU) | M | ⚠️ | nenhum |
| I2 | Classificação de risco (ONU, classe 3 inflamável) visível na linha e no volume | P | ⚠️ | I1 |
| I3 | **Segregação física** por matriz de compatibilidade (zonas) | G | ⚠️📦 | E1 + matriz técnica |
| I4 | Documentação de transporte de perigosos (ficha de emergência) no romaneio | M | ⚠️ | D3 + I2 |
| I5 | Auditoria completa: operador, dispositivo, antes/depois, justificativa | M | — | A4 |

### Eixo J — Gestão, alertas e IA

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| J1 | **KPIs operacionais**: tempo de fila, lead time pegar→separado, linhas/hora, erros por mil linhas | M | — | B2 |
| J2 | **OTIF** (exige D7) e **dock-to-stock** (exige E4) | M | — | D7/E4 |
| J3 | **Alertas acionáveis**: tarefa parada > X min, coleta atrasada, ruptura prevista, vencimento | M | 📦🔄 | A2 |
| J4 | Previsão de carga da fila (pedidos/hora) para dimensionar separadores | M | — | 3 meses de J1 |
| J5 | Anomalia de consumo (tintométrico × pedido; shrinkage) | G | 💰 | G4 |
| J6 | Assistente por voz/IA no coletor ("onde está o SKU X", "qual a próxima") | G | — | E2 |
| J7 | Devolução / logística reversa com inspeção e destino (estoque, quarentena, descarte) | G | 💰📦 | F6 + fiscal |
| J8 | Tintométrico integrado: preparação ↔ lote da base ↔ pedido | G | 💰📦🔄 | F2 |

### Eixo K — Recebimento, robustez e contingência (lacunas apontadas na revisão Codex)

| # | Possibilidade | Esf. | Risco | Gate |
|---|---|---|---|---|
| K1 | **Recebimento como trilha própria**: conferência cega no app (501 itens nunca conferidos; NFs recebidas direto no Omie) | M | 📦 | nenhum |
| K2 | Divergência fornecedor × NF (falta, sobra, avaria) com fluxo de devolução/carta de correção | M | 💰📦 | K1 |
| K3 | Recebimento parcial e custódia até a armazenagem | M | 📦 | K1 |
| K4 | **Recuperação operacional**: aparelho perdido, troca de turno, fila offline abandonada, tarefa parcialmente separada assumida por outro | M | 📦 | B1 |
| K5 | **Integridade do estoque físico**: saldo inicial reconciliado, movimentos idempotentes, estornos, movimentos durante contagem | G | 📦🔄 | antes de G1/F2 |
| K6 | **Contingência da coleta**: defasagem máxima aceitável, procedimento com Omie fora, dono das exceções | P | 🔄 | antes do piloto |
| K7 | **Onde mais o picking aparece**: dashboard `useEstoqueZone.ts:79-101` lê tarefas/FEFO v1 → repontar junto | P | — | Fase 0 |

## 4. Desenho escolhido (o que a spec decide)

**Ordem = gates, não ambição.** Três camadas:

1. **Fase 0 — Verdade (sem migration de escrita, sem edge nova):** A1–A9 + B2. A tela passa a mostrar o v2 real e a saúde da coleta; o que é mentira some. Sensor de adoção nasce aqui.
2. **Fase 1 — Destravar o piloto:** B1 (+B6), procedimento C4, K6. **Corre em paralelo com os PRs 0.2–0.4** assim que o 0.1 (classificação + sensor) estiver no ar — a limpeza do legado não atrasa o aprendizado operacional. Sai desta fase com **≥ 2 semanas de leituras reais** e o denominador B2.
3. **Fase 2+ — Estado da arte por trilhas**, cada uma liberada pelo sinal da anterior: *Omie (C1→C2→C3)* · *Código (B4→B3→B5)* · *Expedição (D1→D2→D3)* · *Endereço (E1→E2→E3)* · *Lote/FEFO (F1→K5→F2→F6→F3)* · *Acuracidade (G4→G1→G2)* · *Químico (I1→I2)* · *Gestão (J1→J3)*.

Itens sem gate de uso que podem correr cedo, por serem só leitura: **F1** (contrato de lote) e **I1** (FISPQ por QR, reaproveita a base de conhecimento).

### 4.1 Fora de escopo explícito

- App escrever saldo de estoque (viola §2.1).
- Consertar o v1 (§1.1) — aposenta.
- Faturamento parcial (falta sempre volta para vendas — decisão de 2026-10-10).

## 5. Decisões do founder (2026-12-13)

| # | Tema | Decisão |
|---|---|---|
| 1 | Zebra TC22 | **Ainda não chegou** → Fase 1 (piloto) 🚧 bloqueada; a Fase 0 segue sem depender dele |
| 2 | Colacor SC | **Não tem estoque físico** → fica fora do seletor da tela (A11 resolvido; nada a construir) |
| 3 | Trava de faturamento sem conferência (C3) | **No app** (não no Omie) |
| 4 | Pós-piloto: Expedição (D) ou Endereço (E) primeiro | **Expedição primeiro** — casa com a trava de faturamento no app (decisão 3) e ataca erro de envio; Endereço vem depois |

## 6. Riscos e armadilhas (Codex + docs)

0. **Aposentar o v1 tem consumidores vivos fora da tela** (verificado): `src/hooks/dashboard/useEstoqueZone.ts:79-101` (dashboard lê `picking_tasks`/`picking_task_items`), `src/pages/ProducaoApontamento.tsx:15,121` (usa `ScanBar`), função `contato_cliente_operacional` em `20261126230000_clientes_pii_fatia4b1_servidor.sql:81` (referencia `picking_tasks` — DROP quebra fluxos de clientes), e a fila offline local (handler v1 em `offline-handlers.ts:37` com RPC já revogada: a pendência fica presa, `useOfflineFlush.ts:84-88`). `git grep` sozinho não é gate suficiente.

1. **App virar segundo dono do estoque** → só custódia/localização; ajuste sempre via Omie + reconsulta.
2. **Ausência lida como zero/cancelamento** na fila ou no saldo → confirmação explícita, idempotência.
3. **Total certo, pedido errado** → validação por linha em toda conclusão (o bug §1.1 é exatamente isso).
4. **Cota/REDUNDANT do Omie**: toda chamada nova passa pela trava `omie_cota_metodo`; nunca retentar REDUNDANT.
5. **Sync do Lovable revertendo arquivo recém-mergeado** na página (arquivo quente) → conferir `git log -S` após merge.

## 7. Revisão cruzada (Codex, CHALLENGE, 2026-12-13)

Veredito: *aprova a direção, reprovou o plano como executável* por 2 bloqueadores — incorporados acima:
1. **Ausentes ≠ separados por fora** (TL;DR e A9 corrigidos).
2. **Aposentadoria do v1 incompleta** (§6.0; plano 0.4 dividido em 4).
Também incorporados: corte de 30 dias no denominador (A3, B2), sensor por coorte (B2), C4 antes do piloto, B4 antes de B3, F6 antes de F3, piloto em paralelo com 0.2–0.4, `picking_coleta_estado` só `service_role` (usar `acoes_execucoes`), paginação desde o 0.1, eixo K. Contagem do catálogo corrigida (72 → 79 com o eixo K).
