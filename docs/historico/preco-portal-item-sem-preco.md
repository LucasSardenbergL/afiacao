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
- Rascunho do portal só é limpo com autoria provada: a rodada grava o item que abriu e não provou ter removido (`residuo_skus_portal`). Qualquer outra linha é de uma pessoa, e a busca para.
- O preço do portal já é o cobrado: a promoção do ciclo não desconta de novo (antes, o valor dependia da ordem entre leitura e promoção).

## O que a revisão independente (Codex) mudou
- **Leitura e envio se excluem no banco.** A consulta à fila antes de abrir o portal deixava uma janela em que uma aprovação entrava com a linha da leitura aberta. Agora as duas reservas usam a mesma trava: o envio espera a próxima retentativa (15 min).
- **O envio para se a grade tiver linha a mais** (`GRADE_COM_LINHA_A_MAIS`, edge de envio v1.22). Nos 167 envios medidos a grade sempre teve o número de itens do pedido.
- Leitura avulsa entra com `status='item_avulso'`: o motor usa só `ok` na troca de embalagem.
- Leitura mais nova em outra condição aposenta as antigas.
- A tela não aprova item que ganhou preço depois de aberta sem a pessoa conferir.

## Limite conhecido
Se alguém trocar o código do portal de um item depois que o preço entrou, o pedido mantém o preço do código antigo até a próxima geração (de 2 em 2 horas durante o dia).
