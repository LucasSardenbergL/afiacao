// Marcador de versão da edge `picking-fila-omie`.
// Classificador da sonda (compartilhado): `_shared/sonda-versao.ts`.
//
// Spec: docs/superpowers/specs/2026-10-10-picking-v2-design.md (Fase 0.1 — confirmar contratos).
// Modos: diagnóstico e coleta só LEEM; `sincronizar` ESCREVE a fila no banco (nunca no Omie).

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("picking-fila-omie");

/**
 * Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho.
 * v0.1: modo `diagnostico` read-only — por conta (oben, colacor): `ListarEtapasFaturamento`,
 * `ListarPedidos{etapa:'10'}` (1 página) e `ListarProdutos` (1 página, cobertura de EAN).
 * v0.2 (Fase 0.2): o `ListarPedidos` pede a vez na trava compartilhada `omie_cota_metodo`
 * (_shared/omie-cota.ts); vez negada vira erro no resumo, sem chamar o Omie.
 * v0.3 (Fase 0.5a): modo `coleta`, SÓ leitura — por conta, o total da etapa 10 (1 registro) e a
 * listagem `ListarPedidos{etapa:'10', filtrar_por_data_de: hoje−30}` paginada até o fim; devolve
 * números (páginas, completude, corte, itens ilegíveis) e a prova do filtro (os 100 mais recentes
 * sem filtro têm de estar na filtrada), sem chamar o banco.
 * v0.4 (Fase 0.5b): modo `sincronizar` (uma conta por chamada) — ESCREVE no banco: reserva
 * exclusiva (`picking_coleta_reservar`), listagem desde a inclusão da tarefa aberta mais antiga
 * (ou hoje−30), UMA `picking_sincronizar_fila` com o token. Sem ConsultarPedido.
 * v0.5: a prova do filtro da `coleta` usa a CAUDA da etapa 10 (as duas últimas páginas na ordem
 * padrão) e MEDE a ordem — a 1ª página com `ordem_descrescente` eram os 100 mais ANTIGOS (o Omie
 * ordena só dentro da página; `amostra_no_corte` = 0 nas duas contas em 2026-10-12).
 * v0.6: o preflight `OPTIONS` atende a sonda de deploy por cron (`atenderSondaOptions`) e sai antes
 * do gate de auth — a edge passa a ser atestada pelo cron, sem sonda manual. Fora da sonda, nada muda.
 * v0.7 (C19, plano v9): no `sincronizar`, a página recusada por "Já existe uma requisição desse
 * método" (concorrência — um chamador fora do app às 11/15/17/19 h UTC) é repetida após 5/10/20 s,
 * passando de novo pela trava e só dentro do prazo de início de página (80 s). REDUNDANT, bloqueio
 * e os demais erros seguem abortando na 1ª vez. O resumo ganha `retentativas_concorrente`.
 */
// v0.8 (2026-12-06, alerta 801) — `_shared/omie-cota.ts`: vez OCUPADA (outra edge no meio de UMA chamada)
// passa a ser consultada a cada 2 s até o teto de espera, em vez de desistir pelo vencimento do lease (150 s).
// v0.9 (L1, runbook picking-excecoes-piloto.md) — `sincronizar`: pedido com `infoCadastro.cancelado = 'S'`
// (o Omie o mantém na etapa 10) sai de `p_presentes`/`p_pedidos` com o total descontado e, se
// acompanhado, vai em `p_confirmados_fora` → `interrompida_externa`. Tarefa já `separado` fica como estava.
export const VERSAO = "v0.9-cancelado-sai-da-fila";

/** Efeito citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge chama o Omie (ListarEtapasFaturamento, ListarProdutos e ListarPedidos — este paginado no " +
  "modo coleta — em cada conta) — " +
  "chamada repetida do mesmo método na mesma app_key arrisca o bloqueio REDUNDANT, que derruba os " +
  "syncs vizinhos";
