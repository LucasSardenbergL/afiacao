// Movimentações e Auditoria do picking v2 (spec 2026-12-13 A4 · I5 parcial; plano PR 0.2).
//
// FONTES: `picking_eventos` (transições da tarefa — vindas da coleta do Omie ou dos comandos do
// separador) e `picking_leituras` (bipes/manuais/estornos, imutáveis). O vocabulário de `tipo` dos
// eventos NÃO tem CHECK no banco; o daqui foi conferido nas funções de PROD em 2026-12-13
// (`picking_sincronizar_fila`, `picking_pegar_task`, `picking_marcar_falta`, `picking_retomar`,
// `picking_concluir`). Tipo desconhecido não some: aparece cru, com o rótulo "evento <tipo>".
//
// AUDITORIA = o que exige olhar de supervisor:
//  - falta registrada (leva a tarefa a `aguardando_ajuste`; resolvida ou não — o status ATUAL da
//    tarefa diz qual). "Separado com falta" NÃO existe: concluir exige separado = pedido por linha.
//  - estorno (leitura aceita de unidades negativas);
//  - suspensão por edição do pedido no Omie (tarefa já pega volta como `suspensa_alteracao`);
//  - interrupção externa (o pedido saiu da etapa no Omie com a tarefa aberta);
//  - bloqueio por dado (pedido sem dado mínimo para separar).
// Comando RECUSADO (`detalhe.resultado.ok = false`) não é fato: o RPC grava o evento com
// `para_status` NULL — nunca vira linha de auditoria (ex.: falta recusada porque a linha já estava
// completa). Na Movimentações ele aparece, marcado "recusado".
import type { Json } from "@/integrations/supabase/types";

export interface EventoV2 {
  id: string;
  tarefa_id: string;
  linha_id: string | null;
  tipo: string;
  de_status: string | null;
  para_status: string | null;
  operador_id: string | null;
  detalhe: Json;
  criado_em: string;
}

export interface LeituraV2 {
  id: string;
  tarefa_id: string;
  linha_id: string | null;
  tipo: string;
  codigo_lido: string | null;
  unidades: number | null;
  operador_id: string;
  aceita: boolean;
  motivo_rejeicao: string | null;
  recebido_em: string;
}

/** Status de destino que podem gerar linha de auditoria — o filtro SERVER-SIDE da aba. */
export const PARA_STATUS_AUDITORIA = [
  "aguardando_ajuste",
  "suspensa_alteracao",
  "interrompida_externa",
  "bloqueado_dado",
] as const;

export type CategoriaAuditoria = "falta" | "estorno" | "suspensao_omie" | "interrompida_externa" | "bloqueio";

export const ROTULO_CATEGORIA: Record<CategoriaAuditoria, string> = {
  falta: "Falta",
  estorno: "Estorno",
  suspensao_omie: "Suspensa (pedido editado no Omie)",
  interrompida_externa: "Interrompida no Omie",
  bloqueio: "Bloqueio por dado",
};

export interface LinhaAuditoria {
  chave: string;
  categoria: CategoriaAuditoria;
  quando: string;
  tarefa_id: string;
  linha_id: string | null;
  operador_id: string | null;
  /** texto livre do fato (observação da falta, motivo do bloqueio, código estornado); null = sem texto */
  detalhe: string | null;
  /** quantidade envolvida (faltante, unidades estornadas em módulo); null = não se aplica/ausente */
  quantidade: number | null;
}

function obj(v: Json | undefined | null): Record<string, Json | undefined> | null {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, Json | undefined>) : null;
}

function texto(v: Json | undefined): string | null {
  return typeof v === "string" && v.trim() !== "" ? v.trim() : null;
}

/** Número só se veio número (ausente ≠ zero: nunca `Number(null)`). */
function numero(v: Json | undefined): number | null {
  return typeof v === "number" && Number.isFinite(v) ? v : null;
}

/** `true` / `false` se o comando registrou o resultado; `null` se o evento não é de comando. */
export function resultadoOk(e: Pick<EventoV2, "detalhe">): boolean | null {
  const r = obj(obj(e.detalhe)?.resultado);
  return r && typeof r.ok === "boolean" ? r.ok : null;
}

export function linhaAuditoriaDeEvento(e: EventoV2): LinhaAuditoria | null {
  const d = obj(e.detalhe);
  const base = { chave: `e:${e.id}`, quando: e.criado_em, tarefa_id: e.tarefa_id, linha_id: e.linha_id, operador_id: e.operador_id };

  if (e.tipo === "falta") {
    if (resultadoOk(e) !== true || e.para_status !== "aguardando_ajuste") return null;
    return { ...base, categoria: "falta", detalhe: texto(d?.observacao), quantidade: numero(obj(d?.resultado)?.faltante) };
  }
  if ((e.tipo === "linha_revisada" || e.tipo === "recuperada") && e.para_status === "suspensa_alteracao") {
    return { ...base, categoria: "suspensao_omie", detalhe: null, quantidade: null };
  }
  if (e.tipo === "interrompida_externa") {
    return { ...base, categoria: "interrompida_externa", detalhe: null, quantidade: null };
  }
  if (e.para_status === "bloqueado_dado" && e.de_status !== "bloqueado_dado") {
    // `bloqueada_dado` (revisão) ou `criada` já bloqueada (entrada na fila sem dado mínimo).
    return { ...base, categoria: "bloqueio", detalhe: texto(d?.motivo), quantidade: null };
  }
  return null;
}

export function linhaAuditoriaDeLeitura(l: LeituraV2): LinhaAuditoria | null {
  if (!l.aceita || l.tipo !== "estorno") return null;
  return {
    chave: `l:${l.id}`,
    categoria: "estorno",
    quando: l.recebido_em,
    tarefa_id: l.tarefa_id,
    linha_id: l.linha_id,
    operador_id: l.operador_id,
    detalhe: l.codigo_lido,
    quantidade: l.unidades === null ? null : Math.abs(l.unidades),
  };
}

/* ─── Movimentações ─── */

export type FonteMovimento = "evento" | "leitura";

export interface Movimento {
  chave: string;
  fonte: FonteMovimento;
  tipo: string;
  rotulo: string;
  quando: string;
  tarefa_id: string;
  linha_id: string | null;
  operador_id: string | null;
  de_status: string | null;
  para_status: string | null;
  /** unidades da leitura (negativa no estorno); null em evento */
  unidades: number | null;
  /** comando recusado (evento) ou leitura rejeitada — o fato NÃO aconteceu */
  recusado: boolean;
  /** motivo da recusa/rejeição, quando registrado */
  motivo: string | null;
}

const ROTULO_EVENTO: Record<string, string> = {
  criada: "Entrou na fila",
  linha_revisada: "Pedido revisado no Omie",
  recuperada: "Voltou à fila",
  bloqueada_dado: "Bloqueada por dado",
  saiu_da_etapa: "Saiu da etapa no Omie",
  interrompida_externa: "Interrompida no Omie",
  pegar: "Pegou para separar",
  falta: "Falta",
  retomar: "Retomou",
  concluir: "Concluiu",
};

const ROTULO_LEITURA: Record<string, string> = { bipe: "Bipe", manual: "Leitura manual", estorno: "Estorno" };

export const TIPOS_EVENTO = Object.keys(ROTULO_EVENTO);
export const TIPOS_LEITURA = Object.keys(ROTULO_LEITURA);

export function rotuloDeTipo(tipo: string): string {
  return ROTULO_EVENTO[tipo] ?? ROTULO_LEITURA[tipo] ?? tipo;
}

export function movimentoDeEvento(e: EventoV2): Movimento {
  const ok = resultadoOk(e);
  const r = obj(obj(e.detalhe)?.resultado);
  return {
    chave: `e:${e.id}`,
    fonte: "evento",
    tipo: e.tipo,
    rotulo: ROTULO_EVENTO[e.tipo] ?? `evento ${e.tipo}`,
    quando: e.criado_em,
    tarefa_id: e.tarefa_id,
    linha_id: e.linha_id,
    operador_id: e.operador_id,
    de_status: e.de_status,
    para_status: e.para_status,
    unidades: null,
    recusado: ok === false,
    motivo: ok === false ? texto(r?.motivo) : null,
  };
}

export function movimentoDeLeitura(l: LeituraV2): Movimento {
  return {
    chave: `l:${l.id}`,
    fonte: "leitura",
    tipo: l.tipo,
    rotulo: ROTULO_LEITURA[l.tipo] ?? `leitura ${l.tipo}`,
    quando: l.recebido_em,
    tarefa_id: l.tarefa_id,
    linha_id: l.linha_id,
    operador_id: l.operador_id,
    de_status: null,
    para_status: null,
    unidades: l.unidades,
    recusado: !l.aceita,
    motivo: l.aceita ? null : texto(l.motivo_rejeicao),
  };
}

/* ─── Paginação de duas fontes ─── */

/** Posição (offset) já consumida em cada fonte; `null` = fonte fora do filtro. */
export interface CursorDuasFontes {
  a: number | null;
  b: number | null;
}

export interface PaginaMesclada<A, B> {
  itens: Array<{ fonte: "a"; item: A } | { fonte: "b"; item: B }>;
  proximo: CursorDuasFontes | undefined;
}

/**
 * Mescla duas páginas já ordenadas por `quando` DESC (offset `.range()` em cada tabela, ordem
 * estável com desempate por id) e devolve os `tamanho` mais recentes + o cursor seguinte.
 *
 * Correto porque cada fonte trouxe até `tamanho` linhas: qualquer linha NÃO buscada de uma fonte é
 * mais antiga que a última buscada dela, e a página nunca consome mais que `tamanho` de uma fonte.
 * Fonte que devolveu menos que `tamanho` acabou no servidor. `proximo` undefined = fim das duas.
 */
export function mesclarDuasFontes<A, B>(
  a: A[] | null,
  b: B[] | null,
  cursor: CursorDuasFontes,
  tamanho: number,
  quandoA: (x: A) => string,
  quandoB: (x: B) => string,
): PaginaMesclada<A, B> {
  const itens: PaginaMesclada<A, B>["itens"] = [];
  let i = 0;
  let j = 0;
  const la = a ?? [];
  const lb = b ?? [];
  while (itens.length < tamanho && (i < la.length || j < lb.length)) {
    const pegaA = j >= lb.length || (i < la.length && quandoA(la[i]) >= quandoB(lb[j]));
    if (pegaA) itens.push({ fonte: "a", item: la[i++] });
    else itens.push({ fonte: "b", item: lb[j++] });
  }
  const restaA = a !== null && (i < la.length || la.length === tamanho);
  const restaB = b !== null && (j < lb.length || lb.length === tamanho);
  const proximo =
    restaA || restaB
      ? { a: cursor.a === null ? null : cursor.a + i, b: cursor.b === null ? null : cursor.b + j }
      : undefined;
  return { itens, proximo };
}

export const ROTULO_STATUS_TAREFA: Record<string, string> = {
  aguardando: "Aguardando",
  em_separacao: "Em separação",
  separado: "Separado",
  aguardando_ajuste: "Aguardando ajuste",
  suspensa_alteracao: "Suspensa (alteração)",
  interrompida_externa: "Interrompida",
  bloqueado_dado: "Bloqueada",
};

/** Falta resolvida = a tarefa já saiu de `aguardando_ajuste`. `null` = status atual desconhecido. */
export function faltaResolvida(statusAtual: string | null): boolean | null {
  return statusAtual === null ? null : statusAtual !== "aguardando_ajuste";
}

/** Filtro da fonte: tudo, só transições da tarefa, ou só leituras (bipes/estornos). */
export type FiltroFonte = "todas" | "eventos" | "leituras";

export interface FiltrosMovimentacoes {
  fonte: FiltroFonte;
  /** tipo do evento (`picking_eventos.tipo`) ou da leitura (`bipe`/`manual`/`estorno`); "" = todos */
  tipo: string;
}

/** Fonte fora do filtro (pela aba ou pelo tipo escolhido) nem é lida: cursor `null`. */
export function cursorInicial(f: FiltrosMovimentacoes): CursorDuasFontes {
  const tipoDeLeitura = TIPOS_LEITURA.includes(f.tipo);
  const lerEventos = f.fonte !== "leituras" && !tipoDeLeitura;
  const lerLeituras = f.fonte !== "eventos" && (f.tipo === "" || tipoDeLeitura);
  return { a: lerEventos ? 0 : null, b: lerLeituras ? 0 : null };
}
