// src/hooks/useCallLogNomes.ts
import { useMemo } from 'react';
import { useQuery, useQueries } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import {
  donosPorTelefone, telefonesParaResolver, resolverNomeDaLinha,
  type NomeResolvido, type ResolucaoTelefone, type ProspectNome,
} from '@/lib/call-log/nome-historico';
import { resolverTelefoneParaHistorico } from '@/lib/call-log/resolver-telefone';
import type { CallLogRow } from '@/types/call-log';

/**
 * Nome de cada linha do histórico resolvido na LEITURA (Fase 3, D3). Uma chamada da RPC por número
 * DISTINTO sem dono conhecido (cacheada 10 min) + os nomes dos perfis numa leitura só.
 * Devolve `Map<id da linha, NomeResolvido>`.
 */
export function useCallLogNomes(rows: readonly CallLogRow[]): Map<string, NomeResolvido> {
  const telefones = useMemo(() => telefonesParaResolver(rows), [rows]);

  const resolucoes = useQueries({
    queries: telefones.map((tel) => ({
      queryKey: ['call_log_resolver_telefone', tel],
      queryFn: () => resolverTelefoneParaHistorico(tel),
      staleTime: 10 * 60_000,
    })),
  });

  const resolucaoPorTelefone = useMemo(() => {
    const m = new Map<string, ResolucaoTelefone>();
    telefones.forEach((tel, i) => {
      const r = resolucoes[i];
      if (r?.data) m.set(tel, r.data);
      else if (r?.isError) m.set(tel, { estado: 'erro' });
    });
    return m;
    // `resolucoes` é um array novo a cada render; a identidade estável é o conteúdo.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [telefones, resolucoes.map((r) => r.dataUpdatedAt + ':' + r.status).join('|')]);

  const donoPorTelefone = useMemo(() => donosPorTelefone(rows), [rows]);

  const idsClientes = useMemo(() => {
    const s = new Set<string>(donoPorTelefone.values());
    for (const r of rows) if (r.customer_user_id) s.add(r.customer_user_id);
    for (const r of resolucaoPorTelefone.values()) if (r.estado === 'ok' && r.customerUserId) s.add(r.customerUserId);
    return [...s].sort();
  }, [rows, donoPorTelefone, resolucaoPorTelefone]);

  const { data: nomesPorCliente } = useQuery({
    queryKey: ['call_log_nomes_clientes', idsClientes],
    enabled: idsClientes.length > 0,
    staleTime: 10 * 60_000,
    queryFn: async (): Promise<Map<string, string>> => {
      const { data, error } = await supabase.from('profiles').select('user_id, name').in('user_id', idsClientes);
      if (error) throw error;
      return new Map((data ?? []).filter((p) => p.name).map((p) => [p.user_id, p.name as string]));
    },
  });

  // Fase 3.5: nome do prospect vinculado à própria linha (RLS: a dona e o time que já lê o call_log).
  const idsProspects = useMemo(() => {
    const s = new Set<string>();
    for (const r of rows) if (r.prospect_id && !r.customer_user_id) s.add(r.prospect_id);
    return [...s].sort();
  }, [rows]);

  const { data: prospectsPorId } = useQuery({
    queryKey: ['call_log_nomes_prospects', idsProspects],
    enabled: idsProspects.length > 0,
    staleTime: 10 * 60_000,
    queryFn: async (): Promise<Map<string, ProspectNome | null>> => {
      const { data, error } = await supabase.from('telefonia_prospects')
        .select('id, nome, empresa, anonimizado_em').in('id', idsProspects);
      if (error) throw error;
      return new Map((data ?? []).map((p) => [p.id, p.anonimizado_em || !p.nome ? null : { nome: p.nome, empresa: p.empresa }]));
    },
  });

  return useMemo(() => {
    const ctx = {
      nomesPorCliente: nomesPorCliente ?? new Map<string, string>(), resolucaoPorTelefone, donoPorTelefone,
      prospectsPorId: prospectsPorId ?? new Map<string, ProspectNome | null>(),
    };
    return new Map(rows.map((r) => [r.id, resolverNomeDaLinha(r, ctx)]));
  }, [rows, nomesPorCliente, resolucaoPorTelefone, donoPorTelefone, prospectsPorId]);
}
