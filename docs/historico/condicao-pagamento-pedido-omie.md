# Condição de pagamento dos pedidos importados do Omie (/sales leva 10)

**PR:** #4395 (+ medição neste) · **Edge:** `omie-vendas-sync` v1.61-condicao-pagamento · **Migration:** `20261201223200_sales_orders_condicao_pagamento_omie.sql` · **Publish:** sim

## O defeito (P1 da 2ª revisão Fable da leva 9)

O cupom do `/sales` e o `/sales/print` liam o prazo **só** de `omie_payload.cabecalho.codigo_parcela`. O pedido importado
do Omie (`hash_payload omie_*`) nunca teve payload. Na prod em 01/12, os 513 pedidos não excluídos dos últimos 30 dias
eram todos importados e todos tinham `omie_payload` NULL (404 deles no universo de venda). Quase todo cupom real saía
sem "Prazo" e sem "Vencimentos", o mesmo papel de um pedido à vista. A trava N2 da leva 9 só pegava falha de leitura. O
teste "payload NULL imprime" consagrava o erro.

O Omie manda a condição: `ListarPedidos` real (20/11–01/12, Oben 100 + Colacor 67) trouxe `cabecalho.codigo_parcela`
(string: A28, 000, S41, T54…) e `cabecalho.qtde_parcelas` (int) em **167/167** pedidos.

O paliativo do #4394 (mergeado em 02/12, 02:54Z) imprimia "Não informada no sistema" em todo pedido de venda sem
código, inclusive no cupom do cliente, que não lê a condição. No merge, o cupom deste PR o substituiu: a régua de 4
estados cobre o caso dele (`nao_informada` / `nao_lida`), e os testes dele foram reescritos nela
(`buildPrintHtml.test.ts`).

## O desenho (decisão do founder: gravar no sync)

- **Colunas dedicadas, 1 escritor** (`condicao_parcela_codigo`, `condicao_qtde_parcelas`, `condicao_lida_em` +
  CHECK de coerência), escritas só por `sales_orders_registrar_condicao_omie` (service_role). É o molde do vendedor
  (`20261113120000`). Não vai no `omie_payload`, que é jsonb com vários escritores.
- **Ausente ≠ apagar**: código null não apaga o par conhecido. Nunca lido + null grava só `condicao_lida_em` ("Omie sem
  condição"). Código ilegível (não-texto, vazio, > 20) fica **fora** do lote e é contado (`condicao_ilegiveis`). Mandar
  cru faria a RPC recusar a página inteira, e gravar "sem condição" seria fabricar.
- **Leitura do cupom**: `staff_get_sales_order_impressao` (gate staff). Na linha do APP com gêmeo importado, devolve a
  condição do **gêmeo**: é a viva, que o sync relê do Omie. O payload guarda a que o app enviou.
  `sales_orders` segue fechada por coluna, sem GRANT novo.
- **Quatro estados no papel** (`src/components/sales/print/condicaoDoCupom.ts`):
  - `codigo` → "Prazo: <descrição da conta>" (ou o código cru) + "Vencimentos: a definir";
  - `nao_informada` → "Prazo: condição não informada";
  - `nao_lida` → "Prazo: condição não lida — confira no Omie" + toast à equipe;
  - `fora` (orçamento/rascunho/pendente do app) → nada, como sempre.

  Nenhum deles imprime o papel vazio de um pedido à vista. O cliente (sem o canal staff) mantém o cupom de antes.
- **/sales avulso** passa a imprimir "Prazo" (antes nem imprimia), com o mesmo mapa de formas do `/sales/print`
  (`formasDaImpressao.ts`, cache de 30 min). Se a conta está degradada, sai o código cru e a equipe recebe um toast.

## P2/P3 que vieram junto

1. **Avulso**: id que não volta da RPC (resposta vazia, sem erro) = leitura incompleta, marcada, como no `/sales/print`.
2. **Padrão antigo da Oben**: até 06/04/2026 a 1ª linha do `obs_prefix` dizia "via App **ColaCor**". Na prod há 5 PVs com
   o texto exato e 2 com "Cor: …" anexado. `observacao-padrao.ts` lista vigente + antigo (conferidos byte a byte com a
   prod), e `cabecalhoDaReleitura` reconhece o padrão como **prefixo**: a nota é só o que vem depois.
3. **Ligação edge ↔ RPC provada executando**: `argsDaLiberacao` (função pura) ≡ fixtures
   `supabase/functions/omie-vendas-sync/fixtures/args-liberacao-*.json` (Deno), e `db/test-pedido-edicao-cabecalho.sh`
   (L0–L3) executa a RPC real com elas por argumento nomeado. Trocar `p_notes`/`p_notes_relida`, mandar a obs crua ou
   renomear chave fica vermelho (sabotagens `fx_*`).
4. Toast "recibo (itens e total)" corrigido. O recálculo morto de `valor_total` em `salesOrders/print.ts` saiu
   (`itemTotal` segue, para o painel).

## Provas

- `db/test-condicao-pagamento-omie.sh`: 23 asserts, C e pt_BR. `--falsificar` OK nos dois locales (10 sabotagens).
- `db/test-pedido-edicao-cabecalho.sh`: 21 asserts. `--falsificar` 22 vermelhas / 0 falhas (11 sabotagens × 2 locales).
- Deno: `condicao-pedido_test.ts` (9), `recibo-da-releitura_test.ts` (13). Vitest: régua + `/sales/print` + avulso, com
  falsificação manual da régua (3 vermelhos).
- 2ª opinião: Fable adversarial no desenho e no diff (`sem-codex`: cota do Codex só em 02/12).

## Limitação registrada

O sync só relê pedidos da janela de 5 dias (pela data do pedido). Se o financeiro trocar a parcela no Omie depois disso,
a coluna fica com a condição antiga até um `backfill_condicao` daquela janela. O `sync-reprocess` relê o cabeçalho, mas
não chama o escritor. Para o cupom isso é aceitável, porque ele é impresso na venda. Se virar problema: um 2º chamador da
MESMA RPC no `sync-reprocess`.

## Deploy e medição

Ordem: migration → edge v1.61 → backfill → Publish.

- Antes (prod, 01/12): colunas inexistentes; importados no universo de venda = 404 (30 d) / 3.900 (desde 01/01/2026), todos sem condição legível pelo cupom.
- **Migration**: `bun run db:aplicar` (ensaio + apply, recibo #1659, 02/12 ~03:2xZ). Validada por fora (psql-ro): 3
  colunas, as 2 funções, ACL (escritor só service_role; leitura só staff; coluna fechada para authenticated), CHECK
  validado.
- **Edge v1.61**: deploy pelo MCP do Lovable às 03:28Z, 50/50 hashes conferidos contra `d4b0fa892`, "No files were
  edited" (o bot só regenerou `types.ts`, +9). Sonda direta às 03:30Z: `versao=v1.61-condicao-pagamento`,
  `fonte=9ff8c71e…`, igual ao `sonda-fingerprints.ts` da main. O ledger `deploy_atestacoes` vira no cron de sonda (:37,
  horas pares).
- **Backfill** (`backfill_condicao`, 01/01→02/12/2026, 03:32–03:37Z): Oben em 3 invocações / 48 páginas / 4.741
  pedidos lidos / 4.487 gravados; Colacor em 1 invocação / 14 páginas / 1.361 lidos / 1.283 gravados. 0 falhas, 0
  ilegíveis, 0 ambíguos.
- **Depois (03:37Z)**: pedidos de venda importados de 2026 com condição lida = **3.899 / 3.900** (Oben 3.134/3.134,
  Colacor 765/766); últimos 30 dias = **404 / 404**, todos com código. Os códigos mais frequentes: 000 (1.903), A28
  (851), S37 (576), T54 (359), A07 (316), A14 (314). O 1 que falta (Colacor, PV 5166886707, 08/05) não voltou no
  `ListarPedidos` filtrado por data. O cupom dele diz "condição não lida — confira no Omie".
- **Publish**: o ar serve `fb857482`, que contém o squash `d4b0fa892` (`monitor-deploy.sh --pr 4395` → `PR_NO_AR`). Um
  Publish só cobre o #4394 e o #4395. Bytes servidos (422 chunks rastreados a partir do `index.html` de
  `steu.lovable.app`): `staff_get_sales_order_impressao` está nos chunks `SalesOrders` e `SalesPrintDashboard`, ou seja, o
  cupom novo está no ar. O SW só troca de build quando o cliente clica: isso é disponibilidade, não adoção.
