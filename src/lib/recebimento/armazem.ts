import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';

/**
 * Fonte ÚNICA da empresa/armazém do Recebimento (`/admin/estoque/recebimento`).
 *
 * Antes havia três seletores independentes: o do topo (só os KPIs, UUIDs fixos), os chips da
 * lista (auto-selecionavam `warehouses[0]` por `code` = CC) e o da aba Manual (default Oben).
 * Resultado: KPIs da Oben sobre a lista da Colacor (spec 2026-12-13, D6). Agora o código do
 * armazém vive na URL (`?armazem=OB`) e os três leitores derivam dele.
 */
export interface ArmazemRecebimento {
  id: string;
  code: string;
  name: string;
}

/** Oben concentra ~90% das NF-es de entrada (101 de 111 em 2026-12-13) — default histórico do topo. */
const ARMAZEM_PADRAO = 'OB';

/**
 * Resolve o armazém a partir do código vindo da URL. Código desconhecido ou ausente cai no padrão
 * (OB) e, se ele não existir, no primeiro da lista. Lista vazia → `null` (ausência, não um armazém
 * inventado).
 */
export function resolverArmazem(
  armazens: ReadonlyArray<ArmazemRecebimento> | null | undefined,
  codigo: string | null | undefined,
): ArmazemRecebimento | null {
  if (!armazens || armazens.length === 0) return null;
  const alvo = (codigo ?? '').trim().toUpperCase();
  return (
    (alvo ? armazens.find((a) => a.code.toUpperCase() === alvo) : undefined) ??
    armazens.find((a) => a.code.toUpperCase() === ARMAZEM_PADRAO) ??
    armazens[0]
  );
}

/** Armazéns ativos, ordenados por código. Mesma chave de cache para o shell e a lista. */
export function useArmazensAtivos() {
  return useQuery({
    queryKey: ['warehouses', 'ativos'],
    queryFn: async (): Promise<ArmazemRecebimento[]> => {
      const { data, error } = await supabase
        .from('warehouses')
        .select('id, code, name')
        .eq('is_active', true)
        .order('code');
      if (error) throw error;
      // `data` nulo sem erro é resposta malformada: ausência, não "nenhum armazém".
      if (!data) throw new Error('armazéns: resposta sem linhas');
      return data;
    },
    staleTime: 5 * 60_000,
  });
}
