// Classificação ÚNICA da fila do picking v2: o painel do supervisor (desktop) e a fila do separador
// (`SeparacaoV2`) leem a mesma regra, senão um diz "separável" e o outro "bloqueada" sobre a mesma
// tarefa (spec 2026-12-13 §3 A9). Puro — testável sem cliente.
//
// Vocabulário (decisão do founder, não re-litigar):
// - Ausente ≠ saída confirmada ≠ separado por fora. A coleta só sabe que o pedido NÃO veio na
//   listagem da etapa 10; a edge envia `p_confirmados_fora: []`. Por isso nada aqui diz "saiu".
// - Ausente 1×: ainda trabalhável (uma listagem pode falhar por um pedido; as RPCs aceitam).
// - Ausente ≥2×: as RPCs RECUSAM (`ausente_rodadas >= 2` em pegar/registrar/concluir, migration
//   20261011140000) → fora do contador operacional, numa seção recolhida COM contagem. Nunca some.
import type { TarefaV2 } from "./borda-rpc";

export type ClasseFila =
  | "trabalhavel"
  | "ausente_1x"
  | "ausente_bloqueada"
  | "suspensa"
  | "aguardando_ajuste"
  | "bloqueado_dado"
  | "fora_da_fila";

type TarefaClassificavel = Pick<TarefaV2, "status" | "ausente_rodadas">;

/** Limiar da RPC: a partir daqui o servidor recusa pegar/ler/concluir. */
export const AUSENCIAS_QUE_BLOQUEIAM = 2;

export function classificar(t: TarefaClassificavel): ClasseFila {
  if (t.status === "separado" || t.status === "interrompida_externa") return "fora_da_fila";
  // Antes do status: a RPC recusa por ausência qualquer que seja o status da tarefa.
  if (t.ausente_rodadas >= AUSENCIAS_QUE_BLOQUEIAM) return "ausente_bloqueada";
  if (t.status === "bloqueado_dado") return "bloqueado_dado";
  if (t.status === "suspensa_alteracao") return "suspensa";
  if (t.status === "aguardando_ajuste") return "aguardando_ajuste";
  if (t.ausente_rodadas === 1) return "ausente_1x";
  return "trabalhavel";
}

/** Entra no contador operacional (o que alguém do chão pode/precisa tocar agora). */
export function contaNaOperacao(c: ClasseFila): boolean {
  return c !== "ausente_bloqueada" && c !== "fora_da_fila";
}

export const ROTULO_CLASSE: Record<ClasseFila, string> = {
  trabalhavel: "Separável",
  ausente_1x: "Ausente 1× no Omie — ainda separável",
  ausente_bloqueada: "Fora da listagem do Omie (≥2 coletas)",
  suspensa: "Suspensa — pedido alterado no Omie",
  aguardando_ajuste: "Aguardando ajuste",
  bloqueado_dado: "Bloqueada por dado",
  fora_da_fila: "Fora da fila",
};

export interface FilaAgrupada<T> {
  /** Na operação, na ordem recebida (a fila já vem ordenada por inclusão). */
  visiveis: T[];
  /** Ausentes ≥2×: seção recolhida com contagem — nunca deletadas da tela. */
  recolhidas: T[];
}

export function agruparFila<T extends TarefaClassificavel>(tarefas: readonly T[]): FilaAgrupada<T> {
  const visiveis: T[] = [];
  const recolhidas: T[] = [];
  for (const t of tarefas) {
    const c = classificar(t);
    if (c === "fora_da_fila") continue;
    (contaNaOperacao(c) ? visiveis : recolhidas).push(t);
  }
  return { visiveis, recolhidas };
}

export interface KpisFila {
  aguardando: number;
  emSeparacao: number;
  /** suspensa + aguardando ajuste + bloqueado por dado (todas fora do "pegar" direto). */
  suspensasBloqueadas: number;
  /** Ausentes ≥2× — à parte, nunca somadas aos contadores operacionais. */
  foraDaListagem: number;
  /** Idade (ms) da tarefa operacional mais antiga pela inclusão no Omie; `null` = nenhuma / sem data. */
  idadeMaisVelhaMs: number | null;
}

type TarefaKpi = TarefaClassificavel & Pick<TarefaV2, "incluido_em">;

/**
 * KPIs da fila. `null` na entrada = a leitura NÃO aconteceu → `null` na saída (a tela mostra "—").
 * Devolver zeros aqui seria fabricar "fila vazia" de uma leitura que falhou (ausente ≠ zero).
 */
export function kpisDaFila(tarefas: readonly TarefaKpi[] | null | undefined, agora: number): KpisFila | null {
  if (tarefas == null) return null;
  const k: KpisFila = { aguardando: 0, emSeparacao: 0, suspensasBloqueadas: 0, foraDaListagem: 0, idadeMaisVelhaMs: null };
  let maisAntiga: number | null = null;
  for (const t of tarefas) {
    const c = classificar(t);
    if (c === "fora_da_fila") continue;
    if (c === "ausente_bloqueada") {
      k.foraDaListagem += 1;
      continue;
    }
    if (c === "suspensa" || c === "aguardando_ajuste" || c === "bloqueado_dado") k.suspensasBloqueadas += 1;
    else if (t.status === "em_separacao") k.emSeparacao += 1;
    else if (t.status === "aguardando") k.aguardando += 1;
    const inc = t.incluido_em ? Date.parse(t.incluido_em) : NaN;
    if (Number.isFinite(inc) && (maisAntiga === null || inc < maisAntiga)) maisAntiga = inc;
  }
  k.idadeMaisVelhaMs = maisAntiga === null ? null : Math.max(0, agora - maisAntiga);
  return k;
}

/** "3 d 4 h" / "5 h 12 min" / "8 min". `null` → "—" (nunca "0 min"). */
export function formatarDuracao(ms: number | null | undefined): string {
  if (ms == null || !Number.isFinite(ms)) return "—";
  const min = Math.floor(ms / 60_000);
  if (min < 60) return `${min} min`;
  const h = Math.floor(min / 60);
  if (h < 24) return `${h} h ${min % 60} min`;
  return `${Math.floor(h / 24)} d ${h % 24} h`;
}
