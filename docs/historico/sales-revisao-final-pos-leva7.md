# /sales — revisão final pós-leva 7 (1 P1 + 4 P2) — 2026-11-29

Fonte: revisão do Fable no lugar do Codex (main `aa8b60e00`), sem P0. Re-verificados na main `8e039b359` antes de corrigir; os cinco ainda estavam abertos.

## O que mudou (só front · Publish · sem migration · sem edge)

| # | Achado | Correção |
|---|---|---|
| P1 | `alterar_pedido` devolve `{blocked:'cfop_ambiguo', motivo}` (leva 7) e o front não conhecia: caía em desfecho desconhecido, trava "recarregue e salve de novo" em laço, motivo nunca aparecia | `cfop_ambiguo` em `RECUSAS_ANTES_DO_OMIE` + `BLOQUEIOS_COM_MOTIVO`, agora em `salesOrderEdit/recusasEdicao.ts`. **`vocabularioBlocked.test.ts`** lê a edge como TEXTO (literais do case `alterar_pedido` + union `BloqueioEdicao` e `bloqueio: "…"` de `edicao-omie.ts`) e exige igualdade com o front; forma nova de `blocked:` (variável solta) falha alto |
| P2-2 | OS de afiação com total 0 e subtotal ≠ 0 saía "TOTAL R$ 0,00" | espelho do `feed.ts:472`: `total: null` → "a orçar" na lista; a impressão recusa a OS com motivo; `buildPrintData` lança se chegar `null` (fail-closed) |
| P2-3 | `contato_cliente_operacional` (ledger LGPD) lido ao abrir e a cada troca de data, 2× (snapshot + mapa), inclusive dias vizinhos | lido **só no clique**, 1× por tipo de objeto, só dos pedidos/OS que vão ao papel (`sales/print/contatoDaImpressao.ts`); o endereço Omie (fallback) idem |
| P2-4 | pop-up bloqueado ignorado em `printSelected`/`printSingle`; seleção não zerava | fluxo único `imprimir`: `reservarJanela()` antes do 1º `await`; bloqueada → `AVISO_JANELA_BLOQUEADA`, sem ler contato nem avisos; contato falhou → fecha a janela, nada sai; trocar data/empresa/período zera a seleção |
| P2-5 | texto do diálogo do master (`SalesOrderEdit.tsx`) dizia que a tela mostra a versão do APP | reescrito: desde a leva 7 a liberação RELÊ o PV no Omie e grava itens+total de lá; releitura incompleta não libera |

## Conferências pedidas

- **Migration da `order_feed` (P2-2): NÃO feita.** `public.orders` tem **0 linhas** em prod (`n_live_tup=0`, psql-ro 2026-11-29); o `/sales` já aplica a regra no front (`feed.ts:472`). Migration manual sem dado nenhum a corrigir = custo/risco sem benefício. Reabrir se `orders` voltar a receber OS.
- **Frete na edição: sem perda.** Caminho real é `omie_payload->'frete'`; nos 27 payloads do app as chaves são `codigo_transportadora`, `especie_volumes`, `modalidade`, `quantidade_volumes` — **nenhum `valor_frete`**. E a edge reenvia o frete LIDO do PV vivo (`freteDaEdicao` = `{...lido.frete}`), não o do payload.
- **Grant `UPDATE(omie_payload)` para `authenticated`: existe e está em uso** (attacl `authenticated=w`, sem SELECT; RLS `sales_orders_update_staff` = `cap_pedido_escrever`). Escritor: o caminho local (pedido SEM PV) de `useSalesOrderEdit.ts` (`.is('omie_pedido_id', null)`). **Residual (não corrigido aqui):** nada no banco impede staff com a capacidade de reescrever via REST o payload de um pedido COM PV — e `cabecalho.codigo_cliente` é âncora do veredito `cliente_omie` quando `omie_response.reconciled !== true`. Endurecimento possível: trigger que recusa mudar `omie_payload` com `omie_pedido_id IS NOT NULL` fora de `service_role`. Insider-only; sem incidente.

## Falsificação

- P1: controle verde + sabotar o front (tirar `cfop_ambiguo`) → 3 vermelhos; sabotar a edge (`blocked:"valor_novo_x"`) → 3 vermelhos; em `LC_ALL=C` e `pt_BR.UTF-8`.
- P2 (`SalesPrintDashboard.leituras.test.tsx`, 28 testes; controle verde na MESMA invocação, nos dois locales): A pop-up ignorado → 2 vermelhos · B regra do total DEFAULT removida → 1 · C seleção não zera → 1 · E clique lê o contato de TODOS os pedidos do dia → 2. **D (lote usa `allOrdersRaw` em vez de `filteredOrders`) ficou VERDE = camada redundante:** o recorte do dia civil já está em `allOrdersRaw`; a garantia "só o dia" mora ali.
- Revisão independente: Codex sem cota (`COTA_ESGOTADA`, reabre 02/12) → Fable em subagente (`sem-codex:` no PR).

## Revisão Fable (sem P0/P1) — o que foi feito com os P2

- Corrigido: o "falha alto" do teste de vocabulário agora vale também em `edicao-omie.ts` (todo `bloqueio:` é literal/união de literais ou `BloqueioEdicao`; falsificado com `("novo_z" as …)` → vermelho nos dois locales). Pega `RecusaDaPosse` inteiro (antes só o 1º literal da união).
- Corrigido: falha ao montar/escrever a via depois do `await` fecha o "Preparando…" e avisa "Não consegui montar a impressão" (antes: janela órfã e toast de pop-up bloqueado).
- Aceito, registrado: `versao_ausente` só existe no union (sem produtor no index.ts) e conta como "viva" — superaproximação inofensiva (recusa conhecida a mais, nunca a menos).
- Aceito, registrado: consultas `omie-cliente` sequenciais agora no clique (antes ao abrir a tela) — lote com muitos clientes sem endereço local fica mais tempo em "Preparando…". Sem dado de que isso ocorra; paralelizar se doer.
- Intencional (LGPD): a exceção operacional do endereço Omie usa só pedido de VENDA que vai ao papel. Imprimir só a OS de um cliente fora da carteira (sem endereço local) não pega mais carona num pedido de venda NÃO impresso do mesmo dia — a via sai sem endereço. Antes o objeto do ledger era um pedido que não ia ao papel.
- Resíduo herdado (mesma régua do `feed.ts`): OS com total 0 **e** subtotal 0 ainda imprime R$ 0,00 — 0 linhas em `orders`, fora deste escopo.
