# Gerir pedidos — cabeçalho e filas honestos (2026-12-21)

Revisão do Codex de 2026-12-19, etapa "simplificar o cabeçalho e as filas" de `/admin/reposicao/pedidos`.

- **Contadores unificados** (`contadores.ts`): um contador por categoria (travados · portal · pedido de compra
  sumido · abaixo do mínimo), cada um é atalho para a sua seção. O mesmo pedido conta UMA vez (travados → portal →
  sumido). **"Tudo em dia" só com as três leituras feitas e zeradas**: antes, "1 precisa de atenção"/"Tudo em dia"
  ignorava o portal e podia aparecer em cima de uma pendência vermelha dele.
- **"Ciclo finalizado" saiu** (`CycleIndicator` lia 9h30/10h fixos do cron de disparo removido em 2026-10). No lugar
  (`StatusCiclo` + `ciclo-agenda.ts`): último cálculo (dado: `reposicao_motor_run`), próxima rodada (agenda do cron,
  conferida contra o dado) e portal aberto/fechado (cópia da `janela-portal.ts` da edge, provada igual por teste).
- **Três carimbos distintos**: retrato do estoque (`sku_estoque_atual`), último cálculo (motor) e última sincronização
  manual (`acoes_execucoes`, `UltimaExecucao titulo=`). Leitura falha = "sem leitura", nunca "nunca".
- **Card do portal**: cancelados com pedido de compra viram tabela compacta (protocolo · pedido de compra · valor ·
  estado · idade · Copiar/Conferir/Resolver), explicação uma vez, detalhe por linha. O card abre **recolhido**
  (`?portal=1` abre) com quantidade e severidade por categoria à vista, para a fila de compras subir.

**Achado (fora do escopo):** rodadas do motor somem de `reposicao_motor_run` (16–21/12: 18/12 sem 13:15; 19/12 sem
09:15 e 13:15; 21/12 sem 09:15). A tela agora mostra "a das HH:MM não registrou"; a causa (net.http_post/edge) não
foi investigada — começar por `net._http_response` do horário (docs/agent/sync.md).
