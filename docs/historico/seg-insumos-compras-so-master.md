# Dados do motor de compras e capturas do portal: só o master grava (2026-12-23)

Fecha os dois riscos que o [lote 8 do scanner](scanner-lovable-rescan-lote8.md) deixou fora. No lote 8 o funcionário parou de alterar o **pedido**; aqui para de alterar o que o motor **lê** para gerar o pedido. Era pré-requisito para ligar `reposicao_auto_aprovacao_ativa`: sem isto, um parâmetro editado por ele viraria compra aprovada sem passar pelo master.

## O que mudou

| Camada | Mudança |
|---|---|
| `20261223190000` | 18 tabelas: INSERT/UPDATE/DELETE por `private.cap_compras_escrever`; leitura de staff igual. `sku_leadtime_history` e `purchase_orders_tracking` tinham uma policy ALL que também dava a leitura: ganharam uma de SELECT. 4 RPCs `SECURITY DEFINER` (`consolidar_demanda_sku`, `converter_sugestao_em_campanha_flat`, `promover_candidato_primeira_compra`, `reposicao_sincronizar_embalagem_wp`) trocam o gate de staff por master |
| `20261223190100` | Bucket `portal_screenshots`: gravar, trocar e apagar só master. As edges gravam como `service_role` |
| Telas | Toda gravação nessas tabelas começa por `exigirEscritaCompras`, e 8 telas avisam o funcionário de que ali ele só consulta |

A trava na tela não é enfeite: **UPDATE barrado por RLS não devolve erro**, altera 0 linhas, e o `onSuccess` anunciaria "salvo".

## Como o alcance foi medido

As 18 tabelas saíram do grafo de leitura de `gerar_pedidos_sugeridos_ciclo` e `reposicao_pedido_auto_aprovavel` (funções e views, 4 níveis), mais os cadastros de fornecedor e promoção com policy de staff. Uso por funcionário em produção: nenhum. A primeira medição, só por id, não valia: várias colunas `*_por` guardam o **e-mail**.

## Prova

`db/test-seg-insumos-compras.sh`: 177 casos, 58 negações abertas antes e nenhuma depois, 57/57 sabotagens com vermelho só no alvo, em `C` e `pt_BR.UTF-8`.

Junto: `consolidar_demanda_sku` gravava `data_substituicao` com `CURRENT_DATE` (UTC), que depois das 21h é a data de amanhã. Passou à data de São Paulo; nada lê essa coluna para calcular.

Lição do harness: o stub de `auth.role()` devolve `NULL`, e `NOT (NULL OR false)` não barra ninguém. A prova relê a claim, como em produção.

## Fora, de propósito

- **`tint_corantes` e `tint_embalagens`** seguem de staff: são o trabalho do tintométrico. O vínculo corante → produto entra no giro de corante que o motor lê.
- **`sales_orders`**: venda digitada por funcionário é demanda legítima.
- **`raio_x_decidir`** segue por `private.cap_custo_ler` (master ou funcionário com papel estratégico). Hoje nenhum funcionário tem esse papel.
- **Syncs do Omie disparados por funcionário** (estoque, pedidos, NF-e, CT-e, status): ele aciona e escolhe a janela, mas o valor gravado vem do Omie.

## O que a revisão adversarial pegou

**Revisão por Fable no lugar do Codex (2026-12-25, decisão do founder):** revisor adversarial em contexto separado, conferindo em produção. Nenhum P0/P1. P2 e P3 em [scanner-lovable-revisao-fable-lotes-8-a-11.md](scanner-lovable-revisao-fable-lotes-8-a-11.md).

Codex sem cota até 2026-12-26 18:50; rodou um revisor em contexto separado. Nenhum furo na trava. Entraram:

- **Negociação Paralela** já era só do master no banco (`sugestao_negociacao_paralela`), mas a tela não sabia: o funcionário encerrava uma negociação, a RLS alterava 0 linhas e o toast dizia "encerrada". Defeito anterior a este lote. Os três handlers agora travam e a página avisa.
- O teste das telas conferia **por arquivo** e ignorava as RPCs. Agora confere cada gravação dentro da própria mutação.

## Em produção (2026-12-23)

PR #4781 mergeado. As duas migrations foram ensaiadas e depois aplicadas por `db:aplicar`; conferência por `psql-ro`, em outra conexão:

| Migration | Tentativa | Conferido por fora |
|---|---|---|
| `20261223190000` | #2078 | 18 tabelas com 0 policy de escrita de staff e 18 com leitura de staff; md5 das 4 funções igual ao esperado, `anon` sem EXECUTE |
| `20261223190100` | #2079 | As 3 policies de escrita do bucket só com master; leitura de staff mantida |

Não verificado: navegação com usuário real de cada papel.
