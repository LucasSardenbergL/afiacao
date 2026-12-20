# Recebimento de NF-e — rumo ao estado da arte (design)

> **Data:** 2026-12-13 · **Rota:** `/admin/estoque/recebimento` · **Autoria:** Opus 5.5 (síntese/decisão) + Fable 5.2 (mapa do código + medição prod via psql-ro) + Codex gpt-6.3-astra xhigh (brainstorm independente, sem ver o do Fable).
> **Status:** proposta — nenhuma linha de código mudou. Plano de execução: [`plans/2026-12-13-recebimento-estado-da-arte.md`](../plans/2026-12-13-recebimento-estado-da-arte.md).
> **Antecessores:** [closed-loop (jun/26)](2026-06-04-recebimento-closed-loop-design.md) · [PR2 coreografia](2026-06-04-recebimento-pr2-coreografia-design.md) · `docs/historico/estoque-picking-recebimento.md`.

## 1. Diagnóstico — o achado que reordena tudo

Os dois pareceres, feitos sem um ver o outro, chegaram ao **mesmo P0**:

> **A conferência no app nunca foi usada em produção — e, pelo código, não conseguiria fechar o laço.**

- **Prod (2026-12-13):** 111 cabeçalhos em `nfe_recebimentos`, **0** com `conferido_at`; 501 itens, todos `status_item='pendente'`; 0 linhas em `nfe_lotes_escaneados` e 0 em `cte_associados`. Todo recebimento real acontece **no Omie**, e o app só *reconcilia* depois (`omie-nfe-reconcile`).
- **Contradição UI × edge** (conferida por mim no código):
  - a tela exige lote + validade para confirmar **cada unidade** (`src/pages/RecebimentoConferencia.tsx:253`);
  - a edge recusa escrever quando há lote escaneado (`supabase/functions/omie-nfe-recebimento/index.ts:231-232`, "fluxo de lote não automatizado (follow-up)") e também quando há conversão de unidade (`:234`).
- **A conversão é o caso dominante, não a exceção:** 3.765 de 4.118 recebimentos concluídos no Omie (91%) têm quantidade recebida ≠ faturada. A Sayerlack fatura em **litro** e o estoque é em **unidade**, com fatores 18 / 3,6 / 0,9 / 0,81 / 5 (`docs/historico/process-nfe-trilha-relogio-regra-quantidade.md:13`). Enquanto isso, o importador grava `unidade_estoque=null` e `quantidade_convertida=null` e usa `quantidade_esperada = smartRound(qtd NF)` (`supabase/functions/omie-nfe-recebimento-sync/itens.ts:60-67`). Resultado: 54 L faturados viram "54 unidades a conferir", quando são 3 baldes de 18 L.

**Consequência de produto:** qualquer feature "estado da arte" construída sobre a conferência atual seria construída sobre algo com **0 uso e incapaz de efetivar**. A regra *Fase N+1 exige sinal da fase N* (CLAUDE.md) obriga a começar por **observabilidade + coerência + destravar o laço**.

**Teste de aceitação norteador (proposto pelo Codex e adotado):** uma NF real da Sayerlack percorre o ciclo inteiro: 54 L faturados → 3 baldes conferidos por bipagem → efetivada pelo app no Omie → custo e parcelas conciliados → (fase futura) guardados no endereço certo.

## 2. Mapa do estado atual (resumo)

| Peça | Onde | Estado |
|---|---|---|
| Captura | cron horário `omie-nfe-recebimento-sync` → RPC transacional `importar_nfe_recebimento` (`db/2026-10-18-…`); botão "Importar NF-e" por chave; webhook `omie-nfe-webhook` (sem tráfego) | ✅ robusta (preservar) — mas só vê o que o Omie já capturou; não há DF-e nem manifestação |
| Estados | `pendente → em_conferencia → conferido \| divergencia → efetivado \| falha_efetivacao \| efetivacao_parcial`, mais `descartado` (`src/pages/Recebimento.tsx:33`) | ⚠️ um único `status` misturando eixos |
| Conferência | `/recebimento/:id` (904 linhas), uma confirmação por unidade, OCR Tesseract de lote, fila offline | 🚧 0 uso; ergonomia inviável (200 un = 200 toques); não é cega; EAN em 479/501 itens não é usado |
| Efetivação A | edge `omie-nfe-recebimento` (lock → consulta → `reconciliar` ou `escrever` → reconsulta; ledger `nfe_efetivacao_tentativas`) | ✅ bom desenho; ⚠️ ignora erro de update, parcial não retoma, `cteAplicavel:false` fixo |
| Efetivação B | aba Manual → `NfeReceipt.tsx` → edge `process-nfe` | ⚠️ 2º caminho que escreve no Omie **sem o lock** do A e sem reconsulta |
| Pipelines vizinhos | `omie-sync-nfes-recebidas` → `purchase_orders_tracking` (PO↔NF, lead time); `recebimento_associacao_sombra` + fila PO-a-baixar (`20261120100000_…`); `omie-sync-ctes-recebidos` (só Sayerlack) | ✅ existem, mas a tela **não os mostra** |
| Financeiro | nenhum arquivo do financeiro lê `nfe_recebimentos` | ❌ sem vínculo |
| Putaway / etiqueta / FEFO | — | ❌ inexistente |

## 3. Defeitos observáveis (P0/P1 — corrigir antes de qualquer feature)

| # | Defeito | Evidência | Sev. | 💰 |
|---|---|---|---|---|
| D1 | Conferência → efetivação é beco sem saída (lote obrigatório × gate de lote; conversão nula × gate de conversão) | §1 | P0 | ✅ |
| D2 | **Dois caminhos de efetivação** com garantias distintas (Manual sem lock/reconsulta) | `process-nfe/fluxo.ts:245-265,357-366` | P0 | ✅ |
| D3 | Contagem concorrente/offline: dois conferentes leem 3 e gravam 4; replay offline regride quantidade ou reabre status; lote, item e cabeçalho gravados em requisições separadas | `RecebimentoConferencia.tsx:258-288,396-409`; `recebimento-confirm.ts:22,39-67` | P0 | ✅ |
| D4 | Efetivação ignora erro do Supabase nas flags/status; `efetivacao_parcial` não reprocessa (gate exige `conferido`); "Reconciliar" numa pendente aberta pode virar `falha_efetivacao`; ignora `cCancelada` | `omie-nfe-recebimento/index.ts:148-176,482-487,519-525,552-559,635` | P0 | ✅ |
| D5 | `handleFinalize` não checa o erro do `update` e navega para fora do shell admin | `RecebimentoConferencia.tsx:405-409,438` | P1 | ✅ |
| D6 | **Empresa incoerente:** seletor do topo só alimenta KPIs (UUIDs fixos); a lista auto-seleciona `warehouses[0]` (=CC); a aba Manual tem um 3º seletor (default Oben); efetivação cai na credencial Oben para código desconhecido. É o "OBEN no topo × chip Colacor ativo" do print | `AdminEstoqueRecebimento.tsx:35-38,275-340`; `Recebimento.tsx:74,101-105`; `NfeReceipt.tsx:55`; `index.ts:315-327,509` | P0 | ✅ |
| D7 | "Fornecedor não identificado": `ConsultarRecebimento` veio sem CNPJ/razão e `cabecalho.ts:52-53` grava vazio. O CNPJ está na própria chave (pos. 7–20) | `Recebimento.tsx:399` | P1 | — |
| D8 | Título `<h1>` duplicado e botões Importar/Sincronizar repetidos nas 3 abas (página reaproveitada 3×) | `Recebimento.tsx:259`; `AdminEstoqueRecebimento.tsx:322-334` | P2 | — |
| D9 | Estetoscópio = andaime A0 que despeja JSON cru do Omie ("copie e cole pra mapear") para o operador | `Recebimento.tsx:197-215,530-553` | P2 | — |
| D10 | "Reconciliar" aparece em toda pendente da sync sem explicar que só serve se o Omie já recebeu | `Recebimento.tsx:368` | P2 | — |
| D11 | KPIs com **3 definições de "pendente"**; sem card de falhas (há 1 `falha_efetivacao` Oben parada desde abril); "Valor em Trânsito" é na verdade "lançada no Omie e não fechada no app"; sem aging | `AdminEstoqueRecebimento.tsx:131`; `Recebimento.tsx:141` | P1 | — |
| D12 | Divergência sem saída (card só clicável em pendente/em_conferencia); histórico não abre detalhe | `Recebimento.tsx:365` | P1 | ✅ |
| D13 | Lista sem paginação/busca/filtro; histórico ASC; teto silencioso de 1.000 linhas do PostgREST; filtros em `useState` | `Recebimento.tsx:127` | P1 | — |
| D14 | Zero sensores (`track` ausente); "Sincronizar Omie" sem `useMutationComRegistro`/`<UltimaExecucao>` | — | P1 | — |
| D15 | EmptyState menciona webhook (o caminho real é cron) e linka `/nfe-receipt` (conferir o prefixo — a rota existe aninhada em `App.tsx:344`) | `Recebimento.tsx:347-349` | P3 | — |
| D16 | Rateio de departamento na aba Manual: sem `nValorUnitario`, multiplica a quantidade pelo **valor total** do item (infla `vDepartamento`) — impacto a medir | `process-nfe/fluxo.ts:304-310` | P2 | ✅ |

## 4. Princípios de arquitetura (onde discordamos da abordagem ingênua)

1. **Separar eixos de estado** em vez de um único `status`: `fiscal` (autorizada/cancelada/CC-e/manifestação) · `fisico` (aguardando/conferindo/conferido/divergente) · `integracao_omie` (aberta/recebida/concluída/falha) · `disponibilidade` (quarentena/liberada) · `financeiro` (títulos conciliados/bloqueados). Uma NF pode estar fiscalmente OK e fisicamente em quarentena. O `status` atual vira **view derivada**, para não quebrar leitores.
2. **Um só caminho de efetivação** (o da edge `omie-nfe-recebimento`, com lock + intenção + reconsulta como juiz). A aba Manual passa a chamá-lo. Resultado indeterminado → reconciliar **antes** de reenviar; nunca "desabilitar o botão" como idempotência.
3. **Contagem como evento, não como contador:** `INSERT` de eventos idempotentes (`event_id` do cliente) e quantidade = `SUM` dos eventos. Concorrência e replay offline ficam corretos por construção. A finalização vira RPC com guard de transição.
4. **Conversão de unidade versionada por SKU×fornecedor** (L/kg/UN/caixa) é **pré-requisito** de conferência, match e custo. Começa por Sayerlack (os fatores já são conhecidos).
5. **Reaproveitar, não reinventar:** match PO×NF usa `recebimento_associacao_sombra` + fila de pares/decisão (`20261120100000_…`); lead time vem de `sku_leadtime_history`; o calendário vem de `RecebeEmCalendario.tsx`.
6. **Deduplicar por chave fiscal validada + CNPJ destinatário + id Omie restrito à conta**, nunca por número de NF.
7. **Custo/impostos: hipótese ≠ regra.** `fiscal-fase0-medicao.md:232-266` deixa a composição tributária em aberto. Nada de somar frete ou descontar crédito no CMC automaticamente antes de validação contábil (CPC 16). Risco de contar o mesmo efeito duas vezes.
8. **IA sugere, humano decide:** de-para, manifestação, pagamento e cadastro sempre com aprovação; precisão > recall.
9. **Orçamento de chamadas Omie:** listagens + fila, nunca N+1 (o histórico registra bloqueio de 30 min por consumo redundante).
10. **Ausente ≠ zero** em todo KPI e custo (degradar para `null`/"sem dado").

## 5. Catálogo completo de melhorias (estado da arte)

Legenda: **Esf.** P/M/G · **💰** money-path · **Orig.** F=Fable, C=Codex, F+C=ambos · **Base** = o que já existe · **Fase** = fase do plano.

### 5.0 Fundação (destravar o laço)
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R0.1 | Contexto único empresa/CNPJ/armazém nas 4 abas, em `useUrlState` (corrige D6) | M | ✅ | F+C | 3 seletores hoje | 0 |
| R0.2 | Sensores `recebimento.*` no **ledger** + `track()`: abriu, bipou, divergiu, finalizou, efetivou, duração | P | — | F+C | nenhum | 0 |
| R0.3 | Funil com denominador: importadas → conferidas no app → efetivadas pelo app × fora do app | P | — | F | `nfe_efetivacao_tentativas` | 0 |
| R0.4 | Política de lote: opcional por categoria e **não** bloqueante enquanto o envio ao Omie não existir | M | ✅ | F+C | gate existe | 1 |
| R0.5 | Conversão versionada SKU×fornecedor (L/kg/UN/cx), preenchendo `quantidade_convertida` | G | ✅ | C | colunas existem, nulas | 1 |
| R0.6 | Contagem por quantidade ("recebi N") e por embalagem/pallet, não por unidade | P | ✅ | F+C | — | 1 |
| R0.7 | Eventos de contagem idempotentes + RPC de finalização com guard (D3, D5) | G | ✅ | F+C | picking tem `eventId` | 1 |
| R0.8 | Efetivação única: Manual passa pela edge com lock; corrige D4; retomada de parcial | G | ✅ | C | ledger existe | 1 |
| R0.9 | Eixos de estado separados + view de compatibilidade | G | ✅ | C | — | 1 |

### 5.1 Captura fiscal e manifestação
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R1.1 | Fornecedor pelo CNPJ da chave + cadastro Omie (D7) | P | — | F+C | `cabecalho.ts` | 0 |
| R1.2 | Ler o código de barras/QR da DANFE pela câmera; upload de XML | P/M | ✅ | F+C | input de 44 dígitos | 2 |
| R1.3 | Guardar XML original, protocolo, hash e DANFE (`xml_completo` existe, sempre nulo) | M | ✅ | F+C | coluna | 4 |
| R1.4 | **DF-e SEFAZ** (NFeDistribuicaoDFe, cursor NSU por CNPJ, cert A1 no cofre) ou Qive/Arquivei: ver a NF na emissão, antes do Omie e do caminhão | G | ✅ | F+C | — | 4 |
| R1.5 | **Manifestação do destinatário** (ciência, confirmação, desconhecimento, operação não realizada) com prazo e aprovação humana | G | ✅ | F+C | — | 4 |
| R1.6 | Eventos pós-emissão: cancelamento, CC-e, NF complementar | M | ✅ | F+C | só `descartado` | 4 |
| R1.7 | Alerta de NF emitida contra o CNPJ sem pedido (fraude/erro) | M | ✅ | F | — | 4 |
| R1.8 | Captura por e-mail (caixa de XML dos fornecedores) | M | ✅ | C | — | 4 |

### 5.2 Match 3-way (pedido × NF × físico)
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R2.1 | Pedido de compra visível no card e na conferência | M | ✅ | F | `purchase_orders_tracking` | 2 |
| R2.2 | Match por linha em **modo observação** (sombra) antes de agir | G | ✅ | C | `recebimento_associacao_sombra` | 3 |
| R2.3 | Tolerâncias de qtd/preço/desconto/frete por fornecedor (reconhecer desconto do portal Sayerlack) | M | ✅ | F+C | `reposicao.md:131` | 3 |
| R2.4 | Entregas parciais, N NFs × N POs, saldo por item | G | ✅ | C | fila PO-a-baixar | 3 |
| R2.5 | Baixa automática do PO com decisão humana nos ambíguos | G | ✅ | F | spec citado | 3 |
| R2.6 | NF sem pedido → fila de aprovação | M | ✅ | F | — | 3 |

### 5.3 Conferência física (chão)
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R3.1 | **Bipar EAN/GTIN** (`BarcodeDetector`/zxing + leitor HID/Bluetooth) | M | ✅ | F+C | EAN em 479/501 | 2 |
| R3.2 | GS1-128/DataMatrix trazendo lote e validade (dispensa o OCR) | M | ✅ | F+C | OCR Tesseract | 2 |
| R3.3 | Conferência **cega** opcional (esconde o esperado) + recontagem por 2º conferente na divergência | M | ✅ | F+C | — | 2 |
| R3.4 | Trava/retomada por conferente; presença ("fulano está conferindo") | P | ✅ | F | lock existe na edge | 2 |
| R3.5 | Layout coletor: `size="balcao"`, atalhos, modo uma mão | P | — | F | DS pronto | 2 |
| R3.6 | Peso/volumes/lacre contra a NF/CT-e; checklist de avaria (vazamento, lata amassada, cor) + foto | M | — | F+C | — | 2 |
| R3.7 | Balança integrada, RFID, temperatura | G | — | C | — | 6 |

### 5.4 Divergência, recusa e devolução
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R4.1 | Taxonomia estruturada (falta, sobra, avaria, trocado, preço, validade curta) com quantidade | M | ✅ | F+C | texto livre | 2 |
| R4.2 | **Central de exceções** com responsável, prazo, SLA e aging | M | ✅ | F+C | — | 3 |
| R4.3 | Resolução: aceitar parcial, recusar, devolução (NF de devolução no Omie), pedir CC-e ou NF complementar | G | ✅ | F+C | — | 3 |
| R4.4 | Recusa na doca ligada a "operação não realizada" | M | ✅ | F | depende de R1.5 | 4 |
| R4.5 | Comunicação ao fornecedor por modelo (e-mail/WhatsApp, com consentimento) | M | — | F | WhatsApp existe | 3 |
| R4.6 | Segregação de função: conferente ≠ aprovador de divergência | M | ✅ | F | — | 3 |

### 5.5 CT-e, frete e custo de entrada (landed cost)
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R5.1 | CT-e vinculado automaticamente pela chave referenciada (N:N), todas as transportadoras | M | ✅ | F+C | só Sayerlack, manual | 4 |
| R5.2 | Rateio de frete/seguro/despesas por peso, volume ou valor | G | ✅ | F+C | `fornecedor_custo_adicional_config` | 4 |
| R5.3 | Auditoria do frete cobrado × tabela | M | ✅ | F | — | 4 |
| R5.4 | Corrigir o rateio de departamento da aba Manual (D16) | P | ✅ | C | — | 1 |

### 5.6 Impostos e custo médio
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R6.1 | Extrair por item ICMS, ICMS-ST, IPI, PIS/COFINS, DIFAL, IBS/CBS e crédito | G | ✅ | F+C | só NCM e valor | 4 |
| R6.2 | Validação de CFOP/NCM/CST contra o cadastro | M | ✅ | F | — | 4 |
| R6.3 | Auditoria do CMC antes/depois da entrada (cmc-first) | M | ✅ | F+C | motor cmc-first | 4 |
| R6.4 | Alerta de variação de custo × última entrada / aumento anunciado | M | ✅ | F | `fornecedor_aumento_*` | 3 |

### 5.7 Lote, validade, qualidade e putaway
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R7.1 | Lote/validade enviados ao Omie | G | ✅ | F+C | captura existe | 5 |
| R7.2 | FEFO no picking + recall por lote (tintas e catalisadores vencem) | G | ✅ | F+C | — | 5 |
| R7.3 | Shelf-life mínimo (% de vida restante) bloqueando o aceite | P/M | ✅ | F | — | 5 |
| R7.4 | Quarentena/liberação por qualidade (eixo `disponibilidade`) | G | ✅ | F+C | — | 5 |
| R7.5 | Putaway dirigido (endereço, capacidade, giro) + confirmação por bipagem | G | ✅ | F+C | — | 5 |
| R7.6 | Etiqueta interna (SKU, lote, validade, endereço) | M | — | F+C | — | 5 |
| R7.7 | Cross-docking para pedido de venda em ruptura | M/G | — | F | sensor de fill-rate | 5 |
| R7.8 | Entrada de base/corante alimentando o tintométrico | M | — | F | módulo existe | 5 |

### 5.8 Doca, ASN e agenda
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R8.1 | Visão "chegando hoje/amanhã" (PO + NF emitida + CT-e) como tela principal | M | — | F | `RecebeEmCalendario.tsx` | 3 |
| R8.2 | Check-in do veículo, fila de descarga, tempo de permanência | M | — | F+C | — | 5 |
| R8.3 | ASN/pré-aviso (portal Sayerlack) | G | — | F+C | portal existe | 5 |

### 5.9 Financeiro
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R9.1 | Recebimento ↔ contas a pagar: duplicatas, parcelas, vencimento, boleto/DDA | G | ✅ | F+C | `omie-financeiro` separado | 4 |
| R9.2 | Sinalizar/bloquear pagamento com divergência material ou NF não recebida (com alçada) | G | ✅ | F+C | — | 4 |
| R9.3 | Condição de pagamento NF × padrão do fornecedor | P | ✅ | F | `fornecedor_condicao_pagamento_padrao` | 3 |
| R9.4 | Previsão de caixa com NFs em trânsito (engines A1–A4) | M | ✅ | F | — | 4 |

### 5.10 Fornecedor (scorecard)
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R10.1 | OTIF, lead time real, taxa de divergência/avaria, aderência de preço, validade média | M | — | F+C | `sku_leadtime_history` | 6 |
| R10.2 | Tempo doca→disponível por NF e por conferente | P/M | — | F+C | depende de R0.2 | 6 |

### 5.11 Automação e IA
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R11.1 | Sugestão de de-para SKU fornecedor↔interno com aprovação (17/501 sem `produto_omie_id`) → Fase B (criar produto) | M | ✅ | F+C | — | 3 |
| R11.2 | OCR/LLM de DANFE e rótulo com confiança (substitui Tesseract) | M | — | F+C | Tesseract | 6 |
| R11.3 | Anomalia de qtd/preço fora do histórico | M | ✅ | F+C | — | 6 |
| R11.4 | Resumo diário (recebidas, exceções, paradas) | P | — | F | reconcile em massa | 3 |

### 5.12 UX e design (DS v3)
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R12.1 | Sem título duplicado; ações globais no header (D8) | P | — | F | — | 0 |
| R12.2 | Status Omie legível ("Já recebida no Omie" / "Aguardando conferência") no lugar de "Reconciliar"; estetoscópio atrás de menu staff (D9, D10) | P | — | F | — | 0 |
| R12.3 | KPIs redefinidos: pendentes (1 definição), divergências, **falhas**, aging P50/P90, valor aguardando fechamento (D11) | P | — | F+C | — | 0 |
| R12.4 | Tabela densa com busca (nº, fornecedor, chave, PO, SKU), filtros, ordenação, paginação `.range()` (D13) | M | — | F+C | — | 0 |
| R12.5 | Card com idade, previsão, transportadora e **próxima ação** | P | — | C | — | 0 |
| R12.6 | Painel lateral de detalhe: itens, PO, CT-e, linha do tempo do ledger, responsáveis | M | — | F+C | ledger | 2 |
| R12.7 | EmptyState correto (D15); `<UltimaExecucao>` da sync (D14) | P | — | F | componente existe | 0 |

### 5.13 Observabilidade, segurança e auditoria
| ID | Melhoria | Esf. | 💰 | Orig. | Base | Fase |
|---|---|---|---|---|---|---|
| R13.1 | Saúde do cron visível: última NF importada, estacionadas em `nfe_importacao_falhas` | P/M | — | F+C | tabela existe | 0 |
| R13.2 | Alerta de NF pendente há mais de X dias e de `falha_efetivacao` antiga | P | — | F | — | 0 |
| R13.3 | Reconciliação independente pós-efetivação (estoque movimentou? CMC? títulos?) | G | ✅ | C | — | 4 |
| R13.4 | RLS de `nfe_recebimento_itens`/`nfe_lotes_escaneados` (staff, no próprio armazém) | M | ✅ | F | — | 1 |
| R13.5 | Trilha unificada de quem conferiu, alterou e resolveu | P/M | ✅ | F+C | — | 1 |
| R13.6 | Lente "Ver como" + fila offline: gatear escrita na fonte | P | ✅ | F | `impersonation.md` | 1 |

**Total:** 78 itens em 14 temas; 16 defeitos (§3).

## 6. Fora de escopo deliberado

- Construir WMS completo de multi-site com otimização de slotting (R7.5 cobre o essencial; slotting fica para depois de sinal de uso real em R7.5).
- Automatizar manifestação, pagamento ou cadastro sem humano (princípio 8).
- Mudar o CMC antes de validação contábil (princípio 7).

## 7. Riscos

| Risco | Mitigação |
|---|---|
| Conferência continua sem uso mesmo destravada (operação prefere o Omie) | Fase 0 mede o denominador; a Fase 1 é piloto **assistido** na Oben com Sayerlack; se ficar abaixo do limiar, pivotar para "o app como torre de controle", sem conferência |
| Sync bidirecional do Lovable reverter arquivos | `git log -S` defasado pós-merge (CLAUDE.md) |
| Cota/bloqueio Omie | Listagens + orçamento compartilhado por conta (princípio 9) |
| Regras fiscais erradas no custo | Modo observação + validação contábil antes de escrever (princípio 7) |
