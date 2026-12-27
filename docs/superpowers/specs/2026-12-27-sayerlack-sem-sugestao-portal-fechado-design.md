# Sayerlack sem sugestão de compra com o portal fechado

Aprovado pelo Lucas em 2026-12-27.

**Por quê:** o portal da Sayerlack fica fora do ar de sábado 12h a segunda 6h. Sugestão criada nessa janela não pode ser
enviada. Medido em prod (60 dias): nenhuma sugestão da Sayerlack criada na janela foi enviada.

**O que muda**
- Os dois geradores (`gerar_pedidos_sugeridos_ciclo` e `gerar_pedidos_oportunidade_ciclo`) pulam a Sayerlack na janela, no
  cron e no botão. O relógio é o da execução, não o `p_data_ciclo`.
- Os outros fornecedores seguem (vão por WhatsApp).
- O pendente normal de sábado de manhã some na primeira rodada depois do meio-dia, pela limpeza que o motor já faz. O de
  oportunidade expira na rodada matinal seguinte. Aprovado e disparado não mudam.
- Segunda 06:15 a primeira rodada recalcula com o estoque do momento.
- A tela diz que a Sayerlack está fora da lista e quando volta.

**Fora:** feriado e recesso da Sayerlack (a regra da janela só conhece o fim de semana).

**Caminhos considerados**
- *No motor (escolhido):* vale para cron, botão, e-mail e tela de uma vez.
- *Só esconder na tela:* o pedido existiria e geraria e-mail de alerta.
- *Prévia sem botão de aprovar:* mantém a visão de domingo, com mais código. Oferecida; o Lucas preferiu não gerar.
