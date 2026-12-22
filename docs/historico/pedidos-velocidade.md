# Gerir pedidos — velocidade (2026-12-21)

Última etapa da revisão do Codex de 2026-12-19 para `/admin/reposicao/pedidos`: deixar a tela mais leve sem
mudar o que ela mostra.

- **Realtime manda, polling é contingência** (`cadencia.ts`). O evento de `pedido_compra_sugerido` recarrega só o
  que lê pedido ou nasce na geração do ciclo: lista do dia, atenção, painel do portal, prévias, candidatos de PO
  sumido, motor e suprimidos. Ficam de fora `pos-marcador` e `po-a-baixar`, que não leem pedido. É uma lista de
  EXCLUSÃO: chave nova sob `pedidos-ciclo` entra no Realtime por padrão. Com o canal `SUBSCRIBED`, lista/atenção
  (30s) e motor/suprimidos (60s) repolam a cada 5 min. Com o canal caído ou ainda conectando, voltam à cadência
  de antes. Ao reconectar, revalida uma vez, porque os eventos da queda se perderam.
- **Ficam em 60s de propósito**: o par do detector de PO sumido (marcador × candidatos na mesma cadência, para não
  alargar a janela entre as duas leituras), o frescor do estoque e o alerta de SKU sem fornecedor.
- **Leituras em paralelo**: no modal, parâmetros + status ativo/inativo saem juntos depois dos itens. Nas
  embalagens, 7 leituras em fila viraram 3 rodadas. Pedido sem embalagem equivalente continua custando 1 leitura.
  Hoje e anteriores da lista do dia já estavam em paralelo desde a revisão de 19/12.
- **Render**: o tique de 60s do frescor do detector saiu da página para `PoSumidoCardLive`, porque antes
  re-renderizava a tela inteira a cada minuto. Particionar/ordenar a fila e a atenção ficaram em `useMemo`.
- **Medido** (`AdminReposicaoPedidos.cadencia.test.tsx`, página real com supabase mockado e relógio falso):
  2 min parada com Realtime de pé passou de 25 para 9 idas; 1 evento de pedido, de 9 para 7; o carregamento segue
  em 18. Com Realtime caído, 25, igual a antes.
- **Não feito**: painel do portal "50 por categoria" já mostrava "Mostrando 50 de N" (6.5), então dispensa
  migration. N+1 de `fornecedor_habilitado_reposicao` em `disparar-pedidos-aprovados` (~2035): edge money-path,
  ganho de milissegundos num cron com poucos pedidos por disparo. Fica para outra sessão, se valer.
