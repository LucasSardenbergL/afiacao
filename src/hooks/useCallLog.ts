// src/hooks/useCallLog.ts
import { useQuery, useInfiniteQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { toast } from 'sonner';
import { acknowledgeMissedIds, type ResultadoRegistro } from '@/lib/call-log/record';
import { track } from '@/lib/analytics';
import { useAuth } from '@/contexts/AuthContext';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { padraoBuscaTelefone } from '@/lib/call-log/busca-digitos';
import type { CallLogRow } from '@/types/call-log';

export type CallLogTab = 'recentes' | 'recebidas' | 'perdidas' | 'feitas' | 'time';

const ABAS_VALIDAS: readonly CallLogTab[] = ['recentes', 'recebidas', 'perdidas', 'feitas', 'time'];

/** A URL não prova o vocabulário (`?aba=xyz`): valor fora da lista volta para Recentes. */
export function abaDaUrl(valor: string): CallLogTab {
  return (ABAS_VALIDAS as readonly string[]).includes(valor) ? (valor as CallLogTab) : 'recentes';
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
function applyTab(query: any, tab: CallLogTab) {
  switch (tab) {
    case 'recebidas': return query.eq('direction', 'inbound').neq('status', 'missed');
    case 'perdidas': return query.eq('direction', 'inbound').eq('status', 'missed');
    case 'feitas': return query.eq('direction', 'outbound');
    case 'time': return query; // RLS de time já filtra; sem .eq farmer_id
    case 'recentes':
    default: return query;
  }
}

/** Tamanho da página do histórico (D6). Bem abaixo da capa silenciosa de 1.000 do PostgREST. */
export const PAGINA_HISTORICO = 50;

/** Intervalo `.range()` (inclusivo) da página que começa em `offset`. */
export function intervaloDaPagina(offset: number): [number, number] {
  return [offset, offset + PAGINA_HISTORICO - 1];
}

/** Próximo offset, ou `undefined` quando a última página veio incompleta (acabou). */
export function proximoOffset(ultima: readonly unknown[], todas: readonly (readonly unknown[])[]): number | undefined {
  if (ultima.length < PAGINA_HISTORICO) return undefined;
  return todas.reduce((n, p) => n + p.length, 0);
}

/**
 * Achata as páginas descartando id repetido. Paginação por offset desliza quando entra ligação nova
 * entre uma página e a seguinte: a última linha da página 1 reaparece no topo da 2. Sem o dedup a
 * lista mostraria a ligação duas vezes (e a key do React colidiria).
 */
export function achatarPaginas(paginas: readonly (readonly CallLogRow[])[] | undefined): CallLogRow[] {
  const vistos = new Set<string>();
  const out: CallLogRow[] = [];
  for (const pagina of paginas ?? []) {
    for (const r of pagina) {
      if (vistos.has(r.id)) continue;
      vistos.add(r.id);
      out.push(r);
    }
  }
  return out;
}

/**
 * Histórico da Central paginado (Fase 3, D6). Ordem ESTÁVEL `started_at desc, id desc`: sem o `id` de
 * desempate, duas ligações no mesmo instante trocam de lugar entre requisições e uma cai entre páginas.
 * `busca` = termo cru digitado; vira filtro por dígitos em `phone_normalized` (D11) ou nada.
 * Erro LANÇA (D9): a tela mostra o erro com "tentar de novo", nunca "Sem chamadas".
 */
export function useCallLog(tab: CallLogTab, userId: string | undefined, busca = '') {
  const padrao = padraoBuscaTelefone(busca);
  return useInfiniteQuery({
    queryKey: ['call_log', tab, userId, padrao],
    enabled: !!userId,
    initialPageParam: 0,
    queryFn: async ({ pageParam }): Promise<CallLogRow[]> => {
      const [de, ate] = intervaloDaPagina(pageParam);
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      let q: any = (supabase.from('call_log') as any).select('*')
        .order('started_at', { ascending: false })
        .order('id', { ascending: false })
        .range(de, ate);
      if (tab !== 'time') q = q.eq('farmer_id', userId);
      q = applyTab(q, tab);
      if (padrao) q = q.like('phone_normalized', padrao);
      const { data, error } = await q;
      if (error) throw error;
      // Página sem dado e sem erro NÃO é fim de lista: virar [] encerraria a paginação com o histórico
      // PARCIAL apresentado como completo (gate paginacao-artesanal, classe #1338→#1564).
      if (data == null) throw new Error('call_log: página sem dados');
      return data as CallLogRow[];
    },
    getNextPageParam: (ultima, todas) => proximoOffset(ultima, todas),
    staleTime: 30_000,
  });
}

/**
 * Perdidas não-lidas (badge do menu). Erro LANÇA (D9): `data` fica `undefined` e o badge some —
 * antes `count ?? 0` com o erro ignorado FABRICAVA "zero perdidas".
 */
export function useMissedCount(userId: string | undefined) {
  return useQuery({
    queryKey: ['call_log_missed_count', userId],
    enabled: !!userId,
    queryFn: async (): Promise<number> => {
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const { count, error } = await (supabase.from('call_log') as any)
        .select('id', { count: 'exact', head: true })
        .eq('farmer_id', userId).eq('direction', 'inbound').eq('status', 'missed').is('acknowledged_at', null);
      if (error) throw error;
      // Sem erro e sem count = resposta sem o dado (não "zero"): também não vira badge.
      if (typeof count !== 'number') throw new Error('call_log: contagem de perdidas ausente');
      return count;
    },
    refetchInterval: 30_000,
  });
}

/** Linha que ainda conta no badge: recebida, perdida e sem baixa. */
export function perdidaNaoLida(r: Pick<CallLogRow, 'direction' | 'status' | 'acknowledged_at'>): boolean {
  return r.direction === 'inbound' && r.status === 'missed' && r.acknowledged_at == null;
}

/**
 * Baixa de perdidas POR ITEM (Fase 3, D7): ao religar ou ao marcar "resolvida", só aquelas linhas.
 * ESCRITA: usa SEMPRE `useAuth().user` (o usuário REAL) e recusa sob a lente "Ver como" — o master
 * inspeciona as perdidas do alvo sem alterá-las. Falha (incl. 0 linhas pela RLS) LANÇA: o caller avisa.
 */
export function useAcknowledgeMissed() {
  const qc = useQueryClient();
  const { user } = useAuth();
  const { isImpersonating } = useImpersonation();
  return useMutation({
    mutationFn: async (ids: readonly string[]) => {
      if (isImpersonating) throw new Error('call_log: baixa de perdida recusada sob a lente "Ver como"');
      if (!user) throw new Error('call_log: baixa de perdida sem usuário');
      const r = await acknowledgeMissedIds(user.id, ids);
      if (!r.ok) throw Object.assign(new Error(`call_log: baixa falhou (${r.codigo})`), { resultado: r });
    },
    onError: (e) => {
      const r = (e as { resultado?: ResultadoRegistro }).resultado;
      if (r && !r.ok) track('telefonia.historico_falhou', { etapa: r.etapa, codigo: r.codigo });
      toast.error('Não consegui dar baixa nesta perdida. Tente de novo.');
    },
    onSettled: () => {
      qc.invalidateQueries({ queryKey: ['call_log_missed_count'] });
      qc.invalidateQueries({ queryKey: ['call_log'] });
    },
  });
}
