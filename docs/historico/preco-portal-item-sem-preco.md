# Item da Sayerlack sem preço busca o preço no portal (2026-12-26)

**Pedido do Lucas:** "Se o item não tem preço, já quero que você busque o preço de acordo com a condição de preço padrão que já está quando entramos no pedido da sayerlack."

## Causa
O motor usa o CMC do Omie e, sem ele, a média das compras recebidas. Item nunca comprado não tem nenhum dos dois. A captura do portal existia, mas só abria os itens de `sku_embalagem_equivalencia`.

## O que foi medido (só leitura)
- **A captura lê a condição padrão.** Itens capturados e pedidos reais do mesmo dia batem até a 4ª casa. Nos pedidos do começo do mês, sob outra condição padrão, o próprio preço de tabela era outro. Por isso a condição passou a ser gravada junto do preço.
- **O preço lido é sem IPI**; `preco_unitario` do item é com IPI. Copiar direto daria preço a menos em todo NCM tributado. `ipi_aliquota_ncm` cobre todos os itens com de-para.
- **Unidade:** alguns itens contam em litro no Omie e têm fator 1 no de-para. O preço da embalagem viraria preço do litro, então a busca recusa e diz por quê.

## Decisões
- Gatilho no INSERT do item, em vez de mudar o motor: ele apaga e refaz os pedidos várias vezes ao dia, e quem chama são três caminhos diferentes.
- Falha do gatilho vira aviso, nunca derruba a geração do pedido.
- Automático 10 min depois de cada geração, e só se houver item a buscar. Item tentado nas últimas 20 h espera; o botão no pedido não espera.
- Rodada de item avulso não conta como a captura mensal.
- Limpeza de rascunho só reconhece como nosso o item de rodada que não provou ter terminado com o rascunho vazio.

## Limite conhecido
A busca não abre o portal com envio na fila. O contrário (alguém aprovar um pedido durante os segundos em que a linha está aberta) continua possível, como já era na captura mensal.
