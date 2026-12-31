# Fim de semana sem sugestão de compra, para todo fornecedor (2026-12-27)

**Pedido do Lucas:** seguir o padrão da Sayerlack nos demais fornecedores. Eles não respondem nem lançam pedido nos portais
deles nesse período, então o pedido de compra não faz sentido funcionar.

**Medido em prod:** em todo o histórico, um único pedido de outro fornecedor saiu na janela (Acre Caxias, domingo 2026-11-08,
pelo botão). Em 60 dias, 42 sugestões de outros fornecedores nasceram nela.

**O que mudou** (`20261227230000_reposicao_fim_de_semana_sem_compra.sql`)
- `reposicao_portal_fechado_para` responde "pausado" para todo fornecedor da OBEN de sábado 12h a segunda 6h. Motor,
  oportunidade e log de compra evitada já perguntavam a ela; nenhum deles foi recriado. O nome ficou o antigo.
- Pendente de sábado sai na rodada das 13:15; aprovado fica; segunda 06:15 recalcula com a necessidade cheia.
- A tela diz que as compras estão pausadas e quando há novo cálculo.

**Correção no mesmo dia** (`20261228000000`, edge `disparar-pedidos-aprovados` v1.28): "nenhum fornecedor fora a Sayerlack vai
colocar pedido para mim no sábado ou domingo".
- Para os outros a pausa começa sábado 00:00. A Sayerlack segue até 12:00. Todos voltam segunda 06:15.
- O disparo dos outros também é segurado (sábado 0h a segunda 6h), sem gravar nada: o pedido fica como estava e o Lucas dispara na segunda.

**Como era antes da correção:** o botão de disparo dos outros fornecedores continua enviando na janela. O da Sayerlack segura e o
`sayerlack_retry_orfaos` reenvia na segunda; os outros não têm reenvio, e segurar deixaria o pedido parado até alguém clicar.

**Oportunidade não se perde:** o gatilho olha o próximo dia útil, então prazo que cai no fim de semana dispara na sexta e no
sábado de manhã.

**Armadilha:** a cauda de `db/embalagem-motor-rpc.sql` ainda traz a janela só da Sayerlack (a paridade exige que seja igual à
última migration do motor). Copiá-la para a próxima migration do motor desfaria esta regra; o teste de paridade barra.
