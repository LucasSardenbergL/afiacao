// Hooks do alerta dos pedidos do Omie (crédito-IA, opção A). Leitura do gestor pela RPC com gate
// (credito_alerta_omie_painel); abertura só pelo destinatário do push (credito_alerta_omie_abrir).
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerClientesAlerta, lerPainelOmie, type ClienteAlerta, type PainelOmie } from './alertaOmie';

// RPCs novas ainda fora do types.ts gerado: cliente sem tipagem só aqui.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const db = supabase as any;

export function usePainelAlertaOmie(habilitado: boolean) {
  return useQuery({
    queryKey: ['credito', 'alerta-omie', 'painel'],
    enabled: habilitado,
    queryFn: async (): Promise<PainelOmie> => {
      const { data, error } = await db.rpc('credito_alerta_omie_painel');
      if (error) throw error;
      const p = lerPainelOmie(data);
      if (!p) throw new Error('painel do alerta Omie em formato inesperado');
      return p;
    },
    refetchInterval: 60_000,
  });
}

/** Grava a abertura (só o destinatário consegue) e devolve os clientes do lote. Uma chamada por lote. */
export async function abrirAlertaOmie(lote: string): Promise<ClienteAlerta[]> {
  const { data, error } = await db.rpc('credito_alerta_omie_abrir', { p_lote: lote });
  if (error) throw error;
  const lista = lerClientesAlerta(data);
  if (!lista) throw new Error('resposta da abertura em formato inesperado');
  return lista;
}
