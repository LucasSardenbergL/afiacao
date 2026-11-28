import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerConferenciaSaldo, type ConferenciaSaldo } from '@/lib/financeiro/conferencia-saldo';

// RPC nova (db/2026-11-28-fin-conferencia-saldo.sql), ainda fora do types.ts gerado: cliente sem tipo, como
// em services/financeiroExtratoBancario.ts. Devolve UM jsonb (não set-returning): sem capa de 1000 linhas.
interface ClienteRpc {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { message: string; code?: string } | null }>;
}
const db = supabase as unknown as ClienteRpc;

const MES_ISO = /^(\d{4})-(\d{2})$/;

export async function carregarConferenciaSaldo(company: string, mesISO: string): Promise<ConferenciaSaldo> {
  const m = MES_ISO.exec(mesISO);
  if (!m) throw new Error(`Mês inválido: ${mesISO}`);
  const { data, error } = await db.rpc('fin_conferencia_saldo_mes', {
    p_company: company,
    p_ano: Number(m[1]),
    p_mes: Number(m[2]),
  });
  // Falha de leitura LANÇA: a tela mostra erro, nunca selos vazios que parecem "nada a conferir".
  if (error) throw new Error(`Falha ao carregar a conferência de saldo: ${error.message}`);
  return lerConferenciaSaldo(data);
}

export function useConferenciaSaldo(company: string, mesISO: string) {
  return useQuery({
    queryKey: ['financeiro', 'conferencia-saldo', company, mesISO],
    queryFn: () => carregarConferenciaSaldo(company, mesISO),
    enabled: MES_ISO.test(mesISO),
  });
}
