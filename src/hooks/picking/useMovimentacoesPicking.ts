// Leituras das abas Movimentações e Auditoria do picking v2 (plano 2026-12-13 PR 0.2).
// Lista infinita: cada página lê `.range()` nas DUAS tabelas com ordem estável (data DESC, id DESC)
// e mescla (`mesclarDuasFontes`) — nada passa pela capa silenciosa de 1.000 linhas do PostgREST.
// Qualquer leitura que falha LANÇA: lista vazia fingindo "nada aconteceu" é o dano a evitar.
import { useInfiniteQuery, useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import type { Conta } from "@/lib/picking/borda-rpc";
import {
  PARA_STATUS_AUDITORIA,
  cursorInicial,
  type FiltrosMovimentacoes,
  linhaAuditoriaDeEvento,
  linhaAuditoriaDeLeitura,
  mesclarDuasFontes,
  movimentoDeEvento,
  movimentoDeLeitura,
  type CursorDuasFontes,
  type EventoV2,
  type LeituraV2,
  type LinhaAuditoria,
  type Movimento,
} from "@/lib/picking/auditoria-movimentacoes";

export type { FiltroFonte } from "@/lib/picking/auditoria-movimentacoes";

export const TAMANHO_PAGINA = 50;

const COLUNAS_EVENTO = "id, tarefa_id, linha_id, tipo, de_status, para_status, operador_id, detalhe, criado_em";
const COLUNAS_LEITURA =
  "id, tarefa_id, linha_id, tipo, codigo_lido, unidades, operador_id, aceita, motivo_rejeicao, recebido_em";

/** Contexto legível de cada linha: pedido, cliente, status ATUAL da tarefa, produto, operador. */
export interface Contexto {
  numero_pedido: string | null;
  cliente_nome: string | null;
  status_tarefa: string | null;
  produto: string | null;
  operador_nome: string | null;
}

export type ComContexto<T> = T & Contexto;

async function contextoDe(
  conta: Conta,
  itens: Array<{ tarefa_id: string; linha_id: string | null; operador_id: string | null }>,
): Promise<(i: { tarefa_id: string; linha_id: string | null; operador_id: string | null }) => Contexto> {
  const tarefasIds = [...new Set(itens.map((i) => i.tarefa_id))];
  const linhasIds = [...new Set(itens.map((i) => i.linha_id).filter((v): v is string => !!v))];
  const operadoresIds = [...new Set(itens.map((i) => i.operador_id).filter((v): v is string => !!v))];

  const [tarefas, linhas, perfis] = await Promise.all([
    tarefasIds.length
      ? supabase.from("picking_tarefas").select("id, numero_pedido, cliente_nome, status").eq("account", conta).in("id", tarefasIds)
      : Promise.resolve({ data: [], error: null }),
    linhasIds.length
      ? supabase.from("picking_linhas").select("id, codigo_produto, descricao").eq("account", conta).in("id", linhasIds)
      : Promise.resolve({ data: [], error: null }),
    operadoresIds.length
      ? supabase.from("profiles").select("user_id, name").in("user_id", operadoresIds)
      : Promise.resolve({ data: [], error: null }),
  ]);
  if (tarefas.error) throw new Error(`picking_tarefas (contexto): ${tarefas.error.message}`);
  if (linhas.error) throw new Error(`picking_linhas (contexto): ${linhas.error.message}`);
  if (perfis.error) throw new Error(`profiles (operadores): ${perfis.error.message}`);

  const mt = new Map((tarefas.data ?? []).map((t) => [t.id, t]));
  const ml = new Map((linhas.data ?? []).map((l) => [l.id, l]));
  const mp = new Map((perfis.data ?? []).map((p) => [p.user_id, p.name]));
  return (i) => {
    const t = mt.get(i.tarefa_id);
    const l = i.linha_id ? ml.get(i.linha_id) : undefined;
    return {
      numero_pedido: t?.numero_pedido ?? null,
      cliente_nome: t?.cliente_nome ?? null,
      status_tarefa: t?.status ?? null,
      produto: l ? [l.codigo_produto, l.descricao].filter(Boolean).join(" · ") || null : null,
      operador_nome: i.operador_id ? (mp.get(i.operador_id) ?? null) : null,
    };
  };
}

/* ─── Movimentações ─── */

async function lerPaginaMovimentacoes(
  conta: Conta,
  f: FiltrosMovimentacoes,
  cursor: CursorDuasFontes,
): Promise<{ itens: ComContexto<Movimento>[]; proximo: CursorDuasFontes | undefined }> {
  const fim = (de: number) => de + TAMANHO_PAGINA - 1;
  const [ev, le] = await Promise.all([
    cursor.a === null
      ? Promise.resolve(null)
      : (() => {
          let q = supabase.from("picking_eventos").select(COLUNAS_EVENTO).eq("account", conta);
          if (f.tipo) q = q.eq("tipo", f.tipo);
          return q.order("criado_em", { ascending: false }).order("id", { ascending: false }).range(cursor.a, fim(cursor.a));
        })(),
    cursor.b === null
      ? Promise.resolve(null)
      : (() => {
          let q = supabase.from("picking_leituras").select(COLUNAS_LEITURA).eq("account", conta);
          if (f.tipo) q = q.eq("tipo", f.tipo);
          return q.order("recebido_em", { ascending: false }).order("id", { ascending: false }).range(cursor.b, fim(cursor.b));
        })(),
  ]);
  if (ev?.error) throw new Error(`picking_eventos: ${ev.error.message}`);
  if (le?.error) throw new Error(`picking_leituras: ${le.error.message}`);

  const pagina = mesclarDuasFontes<EventoV2, LeituraV2>(
    ev ? ((ev.data ?? []) as EventoV2[]) : null,
    le ? ((le.data ?? []) as LeituraV2[]) : null,
    cursor,
    TAMANHO_PAGINA,
    (e) => e.criado_em,
    (l) => l.recebido_em,
  );
  const movs = pagina.itens.map((x) => (x.fonte === "a" ? movimentoDeEvento(x.item) : movimentoDeLeitura(x.item)));
  const ctx = await contextoDe(conta, movs);
  return { itens: movs.map((m) => ({ ...m, ...ctx(m) })), proximo: pagina.proximo };
}

export function useMovimentacoesPicking(conta: Conta | null, filtros: FiltrosMovimentacoes) {
  return useInfiniteQuery({
    queryKey: ["picking-v2-movimentacoes", conta, filtros.fonte, filtros.tipo],
    enabled: conta !== null,
    initialPageParam: cursorInicial(filtros),
    queryFn: ({ pageParam }) => lerPaginaMovimentacoes(conta as Conta, filtros, pageParam),
    getNextPageParam: (ultima) => ultima.proximo,
  });
}

/* ─── Auditoria ─── */

async function lerPaginaAuditoria(
  conta: Conta,
  cursor: CursorDuasFontes,
): Promise<{ itens: ComContexto<LinhaAuditoria>[]; proximo: CursorDuasFontes | undefined }> {
  const fim = (de: number) => de + TAMANHO_PAGINA - 1;
  const [ev, le] = await Promise.all([
    supabase
      .from("picking_eventos")
      .select(COLUNAS_EVENTO)
      .eq("account", conta)
      .in("para_status", [...PARA_STATUS_AUDITORIA])
      .order("criado_em", { ascending: false })
      .order("id", { ascending: false })
      .range(cursor.a ?? 0, fim(cursor.a ?? 0)),
    supabase
      .from("picking_leituras")
      .select(COLUNAS_LEITURA)
      .eq("account", conta)
      .eq("tipo", "estorno")
      .eq("aceita", true)
      .order("recebido_em", { ascending: false })
      .order("id", { ascending: false })
      .range(cursor.b ?? 0, fim(cursor.b ?? 0)),
  ]);
  if (ev.error) throw new Error(`picking_eventos: ${ev.error.message}`);
  if (le.error) throw new Error(`picking_leituras: ${le.error.message}`);

  // A mescla corre sobre as linhas CRUAS (o cursor conta linhas do servidor); só depois o
  // mapeamento descarta o que não é fato de auditoria (ex.: revisão que não suspendeu nada).
  const pagina = mesclarDuasFontes<EventoV2, LeituraV2>(
    (ev.data ?? []) as EventoV2[],
    (le.data ?? []) as LeituraV2[],
    cursor,
    TAMANHO_PAGINA,
    (e) => e.criado_em,
    (l) => l.recebido_em,
  );
  const linhas = pagina.itens
    .map((x) => (x.fonte === "a" ? linhaAuditoriaDeEvento(x.item) : linhaAuditoriaDeLeitura(x.item)))
    .filter((l): l is LinhaAuditoria => l !== null);
  const ctx = await contextoDe(conta, linhas);
  return { itens: linhas.map((l) => ({ ...l, ...ctx(l) })), proximo: pagina.proximo };
}

export function useAuditoriaPicking(conta: Conta | null) {
  return useInfiniteQuery({
    queryKey: ["picking-v2-auditoria", conta],
    enabled: conta !== null,
    initialPageParam: { a: 0, b: 0 } as CursorDuasFontes,
    queryFn: ({ pageParam }) => lerPaginaAuditoria(conta as Conta, pageParam),
    getNextPageParam: (ultima) => ultima.proximo,
  });
}

/* ─── Já houve separação pelo app? ─── */

/** Total de leituras da conta. `count` ausente = erro (nunca 0 fabricado). */
export function useTotalLeiturasPicking(conta: Conta | null) {
  return useQuery({
    queryKey: ["picking-v2-total-leituras", conta],
    enabled: conta !== null,
    queryFn: async () => {
      const { count, error } = await supabase
        .from("picking_leituras")
        .select("id", { count: "exact", head: true })
        .eq("account", conta as Conta);
      if (error) throw new Error(`picking_leituras (total): ${error.message}`);
      if (count === null) throw new Error("picking_leituras (total): contagem ausente");
      return count;
    },
  });
}
