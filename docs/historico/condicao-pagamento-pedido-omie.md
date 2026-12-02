# Condição de pagamento dos pedidos importados do Omie (/sales leva 10)

**PR:** (preencher) · **Edge:** `omie-vendas-sync` v1.61-condicao-pagamento · **Migration:** `20261201223200_sales_orders_condicao_pagamento_omie.sql` · **Publish:** sim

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
- Depois: (preencher após o backfill)
