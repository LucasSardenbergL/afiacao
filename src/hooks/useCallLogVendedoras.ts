// src/hooks/useCallLogVendedoras.ts
import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';

/**
 * Quem ligou na aba Time (Fase 3, D8): nome da vendedora por `farmer_id`, pela `v_perfil_equipe`
 * (diretório de staff para leitor staff; só `user_id, name`, sem e-mail). Só liga com `ativo` (aba Time).
 *
 * Devolve `Map<farmer_id, nome>` e o estado da leitura. Falha ou nome ausente NÃO vira nome inventado:
 * a linha mostra "vendedora não identificada" (estado `erro`) ou nada (`carregando`), nunca o id cru.
 */
export type EstadoVendedoras = 'carregando' | 'erro' | 'ok';

export function useCallLogVendedoras(farmerIds: readonly string[], ativo: boolean): {
  nomes: Map<string, string>; estado: EstadoVendedoras;
} {
  const ids = useMemo(() => [...new Set(farmerIds)].sort(), [farmerIds]);
  const q = useQuery({
    queryKey: ['call_log_vendedoras', ids],
    enabled: ativo && ids.length > 0,
    staleTime: 10 * 60_000,
    queryFn: async (): Promise<Map<string, string>> => {
      // `.range()` explícito: a capa silenciosa de 1.000 do PostgREST (ids distintos de vendedoras ficam
      // muito abaixo disso, mas o corte não pode ser silencioso).
      const { data, error } = await supabase.from('v_perfil_equipe').select('user_id, name')
        .in('user_id', ids).order('user_id', { ascending: true }).range(0, 999);
      if (error) throw error;
      if (data == null) throw new Error('v_perfil_equipe: resposta sem dados');
      const m = new Map<string, string>();
      for (const p of data) if (p.user_id && p.name?.trim()) m.set(p.user_id, p.name.trim());
      return m;
    },
  });
  const nomes = useMemo(() => q.data ?? new Map<string, string>(), [q.data]);
  const estado: EstadoVendedoras = q.isError ? 'erro' : q.data ? 'ok' : 'carregando';
  return { nomes, estado };
}
