# Recebimento de NF-e — plano de implementação

> Spec: [`specs/2026-12-13-recebimento-estado-da-arte-design.md`](../specs/2026-12-13-recebimento-estado-da-arte-design.md) (IDs `D*` = defeitos, `R*` = catálogo).
> **Regra-mestra:** cada fase só começa com o **sinal de uso da anterior, medido por query** (CLAUDE.md, "Fase N+1 exige sinal"). Os limiares são propostas a calibrar com o founder, não métricas atuais.
> **1 PR = 1 entrega pequena.** Tudo o que for 💰 passa por `prove-sql-money-path` (PG17 local + falsificação) e pelo ritual Codex. Migrations no ritual `lovable-db-operator`; deploy pelo `lovable-deploy-verify` (Publish · edge · migration são 3 camadas manuais).

## Visão das fases

| Fase | Tema | Saída | Sinal para avançar |
|---|---|---|---|
| **0** | Observável e coerente | Tela honesta, empresa única, sensores | 2 semanas de medição; funil importadas → conferidas → efetivadas com denominador conhecido |
| **1** | Destravar o laço + blindar o dinheiro | Conversão, contagem por evento, efetivação única | Piloto assistido: **≥10 NFs reais da Oben** (incluindo Sayerlack L→UN) efetivadas pelo app, 0 duplicidade, 0 divergência inexplicada |
| **2** | Chão de doca de primeira | Bipagem EAN/GS1, cega, divergência estruturada, detalhe | **≥70% das NFs elegíveis** da Oben conferidas no app por 2 semanas |
| **3** | Fechar compras | Match 3-way em observação → ação, central de exceções, de-para | 100 linhas avaliadas, precisão ≥99%, 0 falso positivo material |
| **4** | Fiscal, custo e financeiro | DF-e, manifestação, CT-e/landed cost, impostos, contas a pagar | 1 fechamento mensal validado por compras + financeiro + contabilidade |
| **5** | Logística avançada | Lote no Omie, FEFO, quarentena, putaway, etiqueta, doca | Queda mensurável do tempo doca→disponível |
| **6** | Otimização | Scorecard, IA, anomalia, hardware | ROI comprovado (tempo, perda, capital) |

Ordem de expansão: **Oben primeiro** (Sayerlack é o caso obrigatório de conversão) → Colacor → Colacor SC, cada uma com validação própria.

---

## Fase 0 — Observável e coerente (sem money-path; ~5 PRs, só Publish)

| PR | Escopo | Arquivos | Pronto quando |
|---|---|---|---|
| 0.1 | **Contexto único de empresa** (D6/R0.1): um `useUrlState('empresa')` no shell alimenta KPIs, lista e aba Manual; remove o auto-select de `warehouses[0]` | `AdminEstoqueRecebimento.tsx`, `Recebimento.tsx`, `NfeReceipt.tsx` | Trocar a empresa no topo muda KPIs **e** lista; teste vitest do hook; URL compartilhável |
| 0.2 | **Limpeza de UX** (D8, D9, D10, D15, R12.1, R12.2, R12.7): `<h1>` único; Importar/Sincronizar no header; "Sincronizar" via `useMutationComRegistro` + `<UltimaExecucao>`; estetoscópio atrás de `isStaff` e menu "Diagnóstico"; "Reconciliar" vira badge de status Omie + ação só quando `cRecebido=S`; EmptyState corrigido | `Recebimento.tsx`, `AdminEstoqueRecebimento.tsx` | Print antes/depois; testes de render |
| 0.3 | **KPIs honestos** (D11, R12.3, R13.2): uma função pura `classificarFila()` usada por card, chip e aba; card "Falhas de efetivação"; aging P50/P90; renomear "Valor em Trânsito" → "Aguardando fechamento" | novo `src/lib/recebimento/fila.ts` (+ teste, registrar no `manifesto.ts`) | Os 3 números batem entre si num teste com fixtures; ausente → "—", nunca 0 |
| 0.4 | **Lista escalável** (D13, R12.4, R12.5): tabela densa, busca por nº/fornecedor/chave/PO, filtros em `useUrlState`, histórico DESC com `.range()` + `.order` estável, idade e próxima ação no card | `Recebimento.tsx` → componentes em `src/components/recebimento/` | Lista com >1.000 linhas pagina; teste do builder de query |
| 0.5 | **Fornecedor + sensores** (D7, R1.1, R0.2, R0.3, R13.1): CNPJ derivado da chave (pos. 7–20) + nome do cadastro Omie na sync (`cabecalho.ts`); `track('recebimento.*')` + linha no ledger de uso; painel de saúde (última importação, `nfe_importacao_falhas`) | `omie-nfe-recebimento-sync/cabecalho.ts` (edge: `sonda:bump` + fingerprint), páginas | `test:edges` + `edges:typecheck` verdes; query do funil versionada em `db/consultas/` |

**Sensor da fase:** query `recebimento_funil_semana` (importadas, abertas no app, conferidas, efetivadas pelo app, fora do app) — rodar via psql-ro após 14 dias.

---

## Fase 1 — Destravar o laço e blindar o dinheiro (💰; ~7 PRs, migration + edge + Publish)

**Pré-voo:** `pg_get_functiondef` da prod de toda função tocada; Codex `challenge` no desenho de 1.2 e 1.4 antes de codar.

> **⚠️ Ordem é obrigatória — o 1.5 NÃO pode vir antes do 1.1 e do 1.4** (Codex challenge, 2026-12-14, 169s, gpt-6.3-astra high).
> Decisão do founder no mesmo dia: seguir a Fase 1 mesmo com o sinal da Fase 0 em **0 conferidas de 83 NF-e**
> (0 itens contados; os 103 registros de efetivação são `reconciliado_auto`, recebimento feito no Omie).
> Ao desenhar o 1.5 primeiro, o challenge achou que **a trava de lote é hoje a única coisa entre o app e uma
> multiplicação de estoque no Omie**:
>
> - **P0 — conversão escondida.** O importador grava `unidade_estoque`/`quantidade_convertida` nulos e
>   `quantidade_esperada = smartRound(qtdNfe)` (`omie-nfe-recebimento-sync/itens.ts`); a edge colapsa
>   `cUnidadeNfe ?? aj.cUnidade` (`omie-nfe-recebimento/index.ts` ~139) e `detectarConversao` não compara
>   `nQtdeNFe` × `nQtdeRecebida`. Simulado em memória com as funções reais: NF de 54 L que o Omie já converteu em
>   3 UN, conferida como 54 → payload **54 UN (18×)**, e `confirmarEfetivacao` devolve `confirmado:true` (a
>   reconsulta confere a INTENÇÃO, que já nasce errada). Só não acontece hoje porque toda NF conferida no app
>   cai na trava de lote.
> - **P0 — a aba Manual contorna qualquer gate novo** (`AdminEstoqueRecebimento` → `NfeReceipt` →
>   `process-nfe/fluxo.ts` chama `AlterarRecebimento`/`ConcluirRecebimento` sem lote nem gate) → 1.4 antes.
> - **P0 — conta errada.** `CC` é **Colacor SC** (credencial `OMIE_COLACOR_SC_*` em `getOmieCredentials`), não
>   `colacor` — e `omie_products` **não tem nenhuma linha** de Colacor SC (prod: só `oben` e `colacor`): o cache não
>   cobre o CC. O join
>   de produto exige `(omie_codigo_produto, account)` e sem fallback implícito para Oben (`index.ts` ~323 e ~509).
> - **Flag de lote (`metadata->>'produto_lote'`):** só `'N'` EXPLÍCITO e fresco autoriza; o caso perigoso é
>   cache `N` × Omie `S` → no 1.5, `ConsultarProduto` na edge por produto distinto, com a credencial da NF.
>   Em prod hoje: oben S=60, N=3.659; nenhuma NF dos últimos 6 meses trouxe produto `S`.
> - **Rollout do 1.5:** edge protegida no ar e conferida pela sonda ANTES do Publish do front opcional
>   (front novo + edge antiga deixa produto `S` passar sem lote).
> - **Mapa da trava hoje:** o front exige lote+validade para contar (`RecebimentoConferencia.tsx` ~253/~806) e
>   sempre insere em `nfe_lotes_escaneados` (`recebimento-confirm.ts`); a edge recusa se houver QUALQUER linha
>   ali (`validarGatesEscrita`, espelho em `src/lib/recebimento/efetivacao-helpers.ts`). O banco não exige
>   lote (`data_validade` nullable; `numero_lote` NOT NULL → conferir sem lote = não inserir).
>
> Sequência daqui: **1.1 → 1.4 → 1.5** (os demais conforme a tabela). Sem conversão segura, o 1.5 só libera itens
> comprovadamente simples (unidade NF = unidade de estoque, quantidade inteira e igual à da NF).

| PR | Escopo | 💰 | Prova |
|---|---|---|---|
| 1.1 | **Conversão versionada** (R0.5): tabela `produto_conversao_fornecedor (produto_omie_id, fornecedor_cnpj, unidade_nfe, fator, vigente_desde, origem)` com RLS; semente com os fatores Sayerlack medidos (18/3,6/0,9/0,81/5) a partir de `sku_leadtime_history`; sync preenche `unidade_estoque`/`quantidade_convertida`; sem fator → `null` + badge "conversão desconhecida" (nunca `smartRound`) | ✅ | PG17: fator ausente ≠ 1; histórico reproduz os 3.676 pares |
| 1.2 | **Contagem como evento** (R0.6, R0.7, D3): `nfe_conferencia_eventos (event_id uuid PK do cliente, item_id, qtd, embalagem, lote?, validade?, conferente, ts)`; quantidade = `SUM`; RPC `registrar_contagem` idempotente; UI "recebi N" por item/embalagem; fila offline envia eventos. **Entregue 2026-12-20** ([histórico](../../historico/recebimento-1-2-contagem-evento.md)): coluna materializada = `SUM(eventos)` por trigger, edge intocada; legado `confirm-unit` descartado com evidência | ✅ | Teste de concorrência (2 sessões) e replay duplicado → soma correta; falsificar removendo o PK |
| 1.3 | **Finalização por RPC** (D5, R13.5): `finalizar_conferencia(nfe_id)` com guard de transição, checagem de completude, trilha; `handleFinalize` checa erro e fica no shell admin. **Entregue 2026-12-19 junto com o P0.1** (congelamento da conferência por trigger, `p_desfecho_esperado`, vínculo imutável, ledger de intenção imutável) → `docs/historico/recebimento-1-3-conferencia-congelada.md` | ✅ | SQLSTATE esperada em transição inválida (sem `WHEN OTHERS`) |
| 1.4 | **Efetivação única** (D2, D4, R0.8): aba Manual chama `omie-nfe-recebimento`; corrige updates sem checagem de erro; permite retomar `efetivacao_parcial`; "reconciliar" numa aberta não vira falha; respeita `cCancelada`; exige chave na resposta; credencial por empresa explícita, sem default Oben. **Entregue 2026-12-15** — a aba Manual virou busca sem escrita (desvio do Codex), ver `docs/historico/recebimento-1-4-efetivacao-unica.md`. **O 1.5 herda 7 pré-requisitos de escrita** listados lá (lock atômico, intenção rejeitada, REDUNDANT na revalidação, premissa de conversão na intenção, retry de transporte no Concluir) | ✅ | `test:edges` com mocks de timeout/indeterminado; ledger mostra intenção → resultado |
| 1.5 | **Lote não bloqueante** (R0.4): lote/validade opcionais por categoria; o gate da edge passa a bloquear só se a política exigir envio ao Omie (que vem na Fase 5). **Entregue 2026-12-15 com a escrita no Omie DESLIGADA na edge** (`ARMAZENS_COM_ESCRITA = []`, Codex challenge REPROVADO o desenho). Ligar exige os pré-requisitos listados em `docs/historico/recebimento-1-5-lote-nao-bloqueante.md` (P0.1 conferência congelada, posse operacional no Omie, confirmação durável…) | ✅ | Gate testado nos 2 ramos (marca do ramo, não `toThrow` pelado) |
| 1.6 | **Eixos de estado** (R0.9): colunas `estado_fisico`, `estado_omie`, `estado_fiscal` + view `nfe_recebimentos_status_compat` (`security_invoker=on`) derivando o `status` legado | ✅ | Leitores antigos inalterados (snapshot de queries) |
| 1.7 | **Higiene** (D16/R5.4, R13.4, R13.6): rateio de departamento sem `qtd × valor total`; RLS de itens/eventos por armazém staff; escrita gateada na lente "Ver como". **Entregue 2026-12-19** ([histórico](../../historico/recebimento-1-7-higiene.md)): D16 já tinha saído no 1.4; RLS por armazém em NF+itens+lotes (o cabeçalho entrou por challenge do Codex; eventos esperam o 1.2); a fila offline não enfileira na lente | ✅ | Teste RLS sob `SET ROLE authenticated` + GUC |

**Aceite da fase:** o teste norteador — NF Sayerlack real, 54 L → 3 baldes conferidos → efetivada pelo app → Omie com `cRecebido=S` e quantidades certas — **assistido pelo founder**, com evidência colada (ledger + `ConsultarRecebimento`).

---

## Fase 2 — Chão de doca de primeira (~6 PRs, majoritariamente Publish)

| PR | Escopo | Base reaproveitada |
|---|---|---|
| 2.1 | Bipagem EAN/GTIN via `BarcodeDetector` com fallback zxing + leitor HID (R3.1) | EAN já em 479/501 itens |
| 2.2 | GS1-128/DataMatrix → lote/validade automáticos; OCR vira plano B (R3.2) | `LoteScannerOCR.tsx` |
| 2.3 | Modo cego opcional + recontagem por 2º conferente (R3.3); trava/presença (R3.4) | lock da edge |
| 2.4 | Layout coletor `balcao`, atalhos `useRegisterShortcuts` (R3.5); checklist de avaria + foto no storage (R3.6) | DS v3 |
| 2.5 | Divergência estruturada (R4.1): tipos + qtd, substitui o texto livre (migration aditiva) | `recebimento-divergencia.ts` |
| 2.6 | Painel lateral de detalhe com PO, itens, CT-e e linha do tempo do ledger (R12.6, R2.1); importar por QR da DANFE / XML (R1.2) | `purchase_orders_tracking`, `nfe_efetivacao_tentativas` |

---

## Fase 3 — Fechar compras (~6 PRs, 💰)

1. **Match em observação** (R2.2): estender `recebimento_associacao_sombra` para comparar linha a linha (qtd convertida × PO × físico); só registra, não age.
2. **Tolerâncias** (R2.3, R6.4, R9.3): política por fornecedor (desconto do portal Sayerlack, % qtd, % preço, condição de pagamento).
3. **Central de exceções** (R4.2, R4.6, R11.4): fila única de divergência/match/conversão/falha, com responsável, SLA, aging e segregação conferente ≠ aprovador; resumo diário.
4. **Resolução** (R4.3, R4.5): aceitar parcial / recusar / devolução / pedir CC-e, com modelo de mensagem ao fornecedor.
5. **De-para assistido** (R11.1): sugestão SKU fornecedor↔interno com aprovação → Fase B (criar produto).
6. **Ação** (R2.4, R2.5, R2.6, R8.1): baixa automática do PO só depois de precisão ≥99% na sombra; parciais/N:N; NF sem PO para aprovação; visão "chegando hoje/amanhã".

---

## Fase 4 — Fiscal, custo e financeiro (~8 PRs, 💰, ritual Codex obrigatório)

- **4a Captura SEFAZ** (R1.3–R1.8): spike de decisão **DF-e próprio (cert A1 em Supabase secrets, cursor NSU por CNPJ) × Qive/Arquivei** → XML arquivado com hash → eventos (cancelamento/CC-e) → manifestação com aprovação humana e prazo → alerta de NF sem pedido → recusa ligada a "operação não realizada" (R4.4).
- **4b CT-e e landed cost** (R5.1–R5.3): vínculo por chave referenciada, N:N, todas as transportadoras; rateio em **modo observação** com relatório frente ao CMC antes de escrever qualquer coisa.
- **4c Impostos** (R6.1–R6.3): extração por item + validação CFOP/NCM/CST; auditoria do CMC antes/depois. Sem alterar custo até validação contábil (princípio 7, CPC 16).
- **4d Financeiro** (R9.1, R9.2, R9.4, R13.3): vincular títulos do `omie-financeiro` à NF; sinalizar pagamento com divergência aberta (alçada); previsão de caixa com NFs em trânsito; reconciliação pós-efetivação (estoque movimentou? títulos batem?).

## Fase 5 — Logística avançada (~7 PRs)

R7.1 lote/validade → Omie (destrava o gate de lote) · R7.2 FEFO no picking + recall · R7.3 shelf-life mínimo · R7.4 quarentena (eixo `disponibilidade`) · R7.5/R7.6 endereçamento + putaway dirigido + etiqueta · R7.7 cross-docking para ruptura · R7.8 base/corante → tintométrico · R8.2/R8.3 check-in de doca e ASN do portal Sayerlack.

## Fase 6 — Otimização

R10.1/R10.2 scorecard (OTIF, lead time, divergência, tempo doca→disponível por conferente) · R11.2 OCR/LLM de DANFE e rótulo (Anthropic direto, `MODELO_PADRAO`, gate `authorizeCronOrStaff`) · R11.3 anomalia · R3.7 balança/RFID.

---

## Decisões que dependem do founder (🧭)

1. **Limiar de sinal** da Fase 1 → 2 (proposto: 10 NFs assistidas) e da 2 → 3 (proposto: 70% das elegíveis).
2. **Se a Fase 0 mostrar que a operação não vai conferir no app:** manter o plano ou pivotar para "torre de controle" (Fases 3–4 sem conferência física).
3. **DF-e próprio × Qive/Arquivei** (custo × controle do certificado A1).
4. **Quem é o aprovador de divergência** (segregação R4.6).

## Próximo passo executável

PR **0.1 (contexto único de empresa)**: corrige o bug visível no print (OBEN no topo × Colacor na lista), não tem money-path e só pede Publish.
