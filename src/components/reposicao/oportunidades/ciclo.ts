/**
 * Leitura do retorno da RPC `ciclo_oportunidade_do_dia`.
 *
 * A RPC é `RETURNS TABLE(executou, motivo, pedidos_gerados, skus_incluidos, economia_estimada)` →
 * o PostgREST devolve uma LISTA de 1 linha. A tela lia `data` como OBJETO com `pedidos_criados` e
 * `valor_total` (nomes que não existem) e fazia `?? 0` → o toast dizia "0 pedidos · R$ 0,00" mesmo
 * quando gerava pedidos, e "Ciclo gerado" quando a RPC respondia `executou=false` (sem_eventos_hoje).
 *
 * Aqui não se fabrica número: forma desconhecida vira `forma_inesperada` (a tela avisa que não
 * conseguiu ler o resultado), e campo numérico ausente vira `null` (a tela imprime "—").
 * Obs.: na RPC, `economia_estimada` recebe `valor_total` dos pedidos gerados — exibimos como valor.
 */
export type ResultadoCiclo =
  | {
      tipo: "executou";
      motivo: string | null;
      pedidos: number | null;
      skus: number | null;
      valor: number | null;
    }
  | { tipo: "nao_executou"; motivo: string | null }
  | { tipo: "forma_inesperada" };

function numOuNull(v: unknown): number | null {
  if (typeof v === "number" && Number.isFinite(v)) return v;
  if (typeof v === "string" && v.trim() !== "" && Number.isFinite(Number(v))) return Number(v);
  return null;
}

export function lerResultadoCiclo(data: unknown): ResultadoCiclo {
  const linha = Array.isArray(data) ? data[0] : data;
  if (linha === null || typeof linha !== "object" || Array.isArray(linha)) return { tipo: "forma_inesperada" };
  const r = linha as Record<string, unknown>;
  if (typeof r.executou !== "boolean") return { tipo: "forma_inesperada" };
  const motivo = typeof r.motivo === "string" && r.motivo !== "" ? r.motivo : null;
  if (!r.executou) return { tipo: "nao_executou", motivo };
  return {
    tipo: "executou",
    motivo,
    pedidos: numOuNull(r.pedidos_gerados),
    skus: numOuNull(r.skus_incluidos),
    valor: numOuNull(r.economia_estimada),
  };
}

const MOTIVOS: Record<string, string> = {
  sem_eventos_hoje: "não há janela crítica de promoção ou aumento hoje",
};

export function descreverMotivo(motivo: string | null): string {
  if (!motivo) return "motivo não informado";
  return MOTIVOS[motivo] ?? motivo;
}

/**
 * Eventos (campanhas + aumentos) que pedem o ciclo hoje, da RPC `ciclo_oportunidade_eventos` (lista de 1 linha).
 * Forma inesperada LANÇA: virar 0 diria "Sem ciclo hoje" no último dia para comprar.
 */
export function contarEventosDoCiclo(data: unknown): number {
  const linha = Array.isArray(data) && data.length === 1 ? (data[0] as Record<string, unknown> | null) : null;
  const campanhas = numOuNull(linha?.campanhas);
  const aumentos = numOuNull(linha?.aumentos);
  if (campanhas == null || aumentos == null) throw new Error("ciclo_oportunidade_eventos respondeu num formato inesperado");
  return campanhas + aumentos;
}
