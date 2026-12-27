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
- Automático 10 min depois de cada geração, e só se houver item a buscar. Item tentado nas últimas 20 h espera; o botão no pedido não espera. Item que não chegou a ser lido porque o portal caiu espera só 90 min; senha recusada, rascunho de pessoa e motivo desconhecido seguem em 20 h (`20261227220000`).
- Rodada de item avulso não conta como a captura mensal.
- A busca de item avulso nunca limpa o rascunho do portal: código igual não prova que a linha é nossa. Havendo linha lá, ela para e diz isso no item.
- O preço do portal já é o cobrado: a promoção do ciclo não desconta de novo (antes, o valor dependia da ordem entre leitura e promoção).

## O que as revisões mudaram
1ª rodada: Codex. 2ª, sobre as correções: agente adversarial próprio, porque o servidor do Codex recusou por limite de uso. **REVISÃO INDEPENDENTE PENDENTE** nas correções.
- **Leitura e envio se excluem no banco.** A consulta à fila antes de abrir o portal deixava uma janela em que uma aprovação entrava com a linha da leitura aberta. Agora as duas reservas usam a mesma trava, em todos os modos da captura (a mensal também): o envio espera a próxima retentativa (15 min).
- **O envio para se a grade tiver linha a mais** (`GRADE_COM_LINHA_A_MAIS`, edge de envio v1.22). Nos 167 envios medidos a grade sempre teve o número de itens do pedido.
- Leitura avulsa entra com `status='item_avulso'`: o motor usa só `ok` na troca de embalagem.
- Leitura mais nova em outra condição aposenta as antigas.
- A tela não aprova item que ganhou preço depois de aberta sem a pessoa conferir.

## Portal fechado (2026-12-27)
As duas primeiras buscas reais (rodadas `b51cd7f3` e `a86054ce`, domingo) morreram em `login_start`: o portal fica desligado de sábado 12h a segunda 6h. O disparo e a varredura já respeitavam a janela; a captura não. Agora ela recusa com `portal_fechado` antes de abrir navegador ou rodada (v2.1), em todos os modos. Rodada que falha contaria como tentativa e faria o automático esperar 20 h.

## Limites conhecidos
- **Antes de ligar `reposicao_auto_aprovacao_ativa`:** hoje item sem preço obriga decisão humana; com o preço do portal o pedido vira elegível à aprovação automática. Excluir ali os pedidos com `preco_portal_captura_id`.
- Reenvio de pedido aprovado há mais de 3 dias, pedido durante uma leitura (até 6 min), fica na fila sem retentativa automática: reenviar de novo.
- Se alguém trocar o código do portal de um item depois que o preço entrou, o pedido mantém o preço do código antigo até a próxima geração (de 2 em 2 horas durante o dia).
