# Kill switch da edição de pedido no Omie (`omie-vendas-sync` v1.64)

**Data:** 2026-12-03 · **Origem:** revisão final Fable do /sales (2026-12-01), achado "kill switch AINDA ABERTO".

## Problema

A action `alterar_pedido` da edge `omie-vendas-sync` escreve no pedido de venda REAL do Omie (exclui e reinclui itens, regrava cabeçalho), sem desfazer. Até a v1.63, desligá-la exigia um deploy de edge. Se ela começasse a errar em prod, não havia como pará-la em minutos.

## O que entrou

- Chave `edicao_pedido_omie_desligada` em `company_config` (tabela key/value já existente; **sem migration**).
- `recusaDaChaveDeEdicao` (`supabase/functions/omie-vendas-sync/edicao-omie.ts`, helper puro, testado em Deno):
  - ausente ou `'false'` → edição ligada;
  - `'true'` (também `"true"` JSON-quoted e em qualquer caixa) → recusa;
  - **erro de leitura ou valor inesperado → recusa (fail-closed, decisão do founder em 2026-12-03)**: não há como provar que a chave está desligada, e a edição escreve no Omie sem desfazer.
- A edge lê a chave logo no começo do `case "alterar_pedido"`, ANTES da validação de preço, da leitura do pedido, da reserva (`pedido_edicao_omie_reivindicar`) e de qualquer chamada ao Omie. A recusa é `{ success: false, blocked: "edicao_desligada", contexto: "edicao", motivo }` seguida de `break`.
- Front: `edicao_desligada` entrou em `RECUSAS_ANTES_DO_OMIE` e em `BLOQUEIOS_COM_MOTIVO` (`src/components/salesOrderEdit/recusasEdicao.ts`). A tela mostra o motivo ("Edição recusada — o Omie NÃO foi atualizado") e registra `pedido.edicao_bloqueada` com `motivo: 'edicao_desligada'`.

Isto é um controle operacional, não uma máquina meta: não há sensor, gate ou sonda novos.

## Comando (SQL Editor, produção)

Desligar a edição:

```sql
INSERT INTO public.company_config (key, value)
VALUES ('edicao_pedido_omie_desligada', 'true')
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
```

Religar:

```sql
UPDATE public.company_config SET value = 'false' WHERE key = 'edicao_pedido_omie_desligada';
```

Conferir o estado: `SELECT key, value FROM public.company_config WHERE key = 'edicao_pedido_omie_desligada';` (sem linha = ligada).

Vale na hora: a edge lê a chave a cada chamada, sem cache. Só vale com a edge **v1.64 ou mais nova** no ar (ledger `deploy_atestacoes`).

## Provas

- Deno (`edicao-omie_test.ts`): ausente/`false` liga; `true`/`"true"` desliga; erro de leitura e valores `""`, `sim`, `1`, `desligada`, `1` (número), `true` (booleano) recusam.
- Vitest (`alterarPedidoEdge.test.ts`): a leitura da chave vem antes da recusa; a recusa, seguida de `break`, vem antes da reserva, da leitura de `sales_orders` e de `assertOmieItemPricesValid`.
- Vitest (`vocabularioBlocked.test.ts`, já existente): o `blocked` novo está no vocabulário do front.
- Vitest (`useSalesOrderEdit.envio.test.tsx`): `edicao_desligada` mostra o motivo, não navega, não pede recarga.
- Falsificação: cada camada sabotada isoladamente ficou vermelha (detalhe no PR).
