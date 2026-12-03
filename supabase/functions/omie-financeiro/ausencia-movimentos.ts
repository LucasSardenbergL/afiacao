// Ausência de movimento no Omie (db/2026-11-29-fin-movimentos-ausentes-omie.sql).
//
// O sync de `fin_movimentacoes` só faz upsert: uma baixa estornada/refeita no Omie some do
// ListarMovimentos e fica no espelho para sempre. Achado da conferência de saldo (item 7): Itaú/oben
// set/26, 2 BAXP órfãs = R$ 31.677,31, a divergência inteira.
//
// Ao COMPLETAR um ciclo de varredura (do topo provado até a página 1), a linha da janela do ciclo que
// o ciclo não viu ganha a 1ª falta; a que já faltava e falta de novo é arquivada e removida (só ela sai
// do espelho, arquivada). Aqui fica a decisão pura da JANELA em que a ausência pode ser afirmada.

import { diaSP } from "../_shared/hoje-sp.ts";

const DIA_ISO = /^\d{4}-\d{2}-\d{2}$/;

export interface JanelaAusencia {
  desde: string;
  ate: string;
}

/**
 * Janela em que o ciclo PROVA ausência: as linhas com `data_movimento` dentro dela foram filtradas
 * para dentro em TODAS as invocações do ciclo.
 * - `desde` = o início da janela da invocação que completou (no incremental ele só avança com os dias,
 *   então é o mais estreito do ciclo);
 * - `ate` = o menor entre o fim pedido e o dia (SP) em que o ciclo começou (uma linha datada depois
 *   do arranque pode ter caído numa página já passada).
 * Sem ciclo conhecido (cursor de antes do mecanismo, leitura do cursor falhou) ⇒ null: não marca.
 */
export function janelaAusencia(input: {
  cicloIniciadoEm: Date | null;
  dataInicioIso: string | null;
  dataFimIso: string | null;
}): JanelaAusencia | null {
  const { cicloIniciadoEm, dataInicioIso, dataFimIso } = input;
  if (!cicloIniciadoEm || Number.isNaN(cicloIniciadoEm.getTime())) return null;
  if (!dataInicioIso || !DIA_ISO.test(dataInicioIso)) return null;
  const diaCiclo = diaSP(cicloIniciadoEm);
  const fim = dataFimIso && DIA_ISO.test(dataFimIso) && dataFimIso < diaCiclo ? dataFimIso : diaCiclo;
  if (dataInicioIso > fim) return null;
  return { desde: dataInicioIso, ate: fim };
}

/**
 * Arranque do ciclo para ESTA invocação (v1.32, revisão Codex P0 "filtro_data_ate numa retomada").
 * Janela manual (`filtro_data_ate` no corpo) em QUALQUER invocação ⇒ null: o fim pedido não é persistido,
 * então as páginas desta invocação filtram com uma janela que o fechamento não conhece. Gravado no cursor,
 * o null ANULA o ciclo em curso — a retomada seguinte herda null e não marca ausência.
 * Até a v1.31 a anulação só valia sem `startPage` (ciclo novo); a retomada manual preservava o ciclo.
 */
export function cicloDaInvocacao(input: {
  retomada: boolean;
  janelaManual: boolean;
  cicloDoCursor: Date | null;
  agora: Date;
}): Date | null {
  if (input.janelaManual) return null;
  return input.retomada ? input.cicloDoCursor : input.agora;
}

/**
 * Marca ausência só DEPOIS que o cursor registrou o fechamento (v1.32, revisão Codex P0 "mesmo cursor fechado
 * várias vezes"): com o cursor não gravado, a próxima invocação relê a p1 e fecha o MESMO ciclo de novo.
 */
export function podeMarcarAusencia(input: { complete: boolean; cursorGravado: boolean; ciclo: Date | null }): boolean {
  return input.complete && input.cursorGravado && input.ciclo !== null;
}

/**
 * Grupos em que a linha SEM nCodBaixa é uma FOTO do título ou da previsão (v1.34). O hash legado leva `cStatus`
 * e os valores: o título em aberto muda de chave a cada virada de status (A VENCER → VENCE HOJE → ATRASADO) e a
 * previsão a cada edição do pedido. A chave antiga deixa de ser vista e vira candidata sem que nada tenha sumido
 * do Omie. Medido em 03/12: 127 das 140 marcas da v1 eram fotos antigas assim, todas com `valor` 0.
 */
const GRUPOS_FOTO_SEM_ID = new Set(["CONTA_A_RECEBER", "CONTA_A_PAGAR", "PREVISAO_PEDIDO_VENDA", "PREVISAO_ORDEM_SERVICO"]);

/** Linha do espelho como a seleção de candidatas a lê (bigints como TEXTO). */
export type LinhaCandidata = { chave: string | null; ncodbaixa: string | null; grupo: string | null };

/**
 * A linha pode concorrer à ausência? Fica FORA só a foto sem nCodBaixa (chave no espaço do hash, >= 0) de um grupo
 * de `GRUPOS_FOTO_SEM_ID`. Ela nunca confirmaria (`confirmar-ausencia.ts` só confirma a chave -nCodBaixa); na fila,
 * custava releitura do título e inflava `so_hash`. A marca antiga de uma linha assim ainda sai pela RPC quando a
 * varredura a vê de novo (`revividas`). Qualquer outra forma (baixa bancária, grupo nulo ou desconhecido, chave
 * negativa ou ilegível) segue elegível, como antes: ser candidata não marca nada.
 */
export function elegivelParaAusencia(l: LinhaCandidata): boolean {
  const semId = l.ncodbaixa === null;
  const chaveDeHash = typeof l.chave === "string" && /^\d+$/.test(l.chave);
  const foto = typeof l.grupo === "string" && GRUPOS_FOTO_SEM_ID.has(l.grupo);
  return !(semId && chaveDeHash && foto);
}

/** Lê `ciclo_iniciado_em` do cursor. Valor ausente/ilegível ⇒ null (o ciclo não marca). */
export function lerCicloIniciadoEm(v: unknown): Date | null {
  if (typeof v !== "string" || v.length === 0) return null;
  const d = new Date(v);
  return Number.isNaN(d.getTime()) ? null : d;
}
