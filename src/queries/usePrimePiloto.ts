// Prime PR-5 — dados do painel do piloto (staff). O gate é do banco: `prime_painel_piloto()` barra quem não
// é staff (42501) e a coorte tem RLS de staff. Leitura honesta: erro vira erro (nunca "coorte vazia").
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { track } from '@/lib/analytics';
import { fetchAllPages } from '@/lib/postgrest';
import { mesAtualSP } from '@/lib/prime/competencia';
import { traduzirErroPrime } from '@/lib/prime/erros';
import { paraPrimeExtrato } from '@/lib/prime/borda';
import {
  coberturaDoExtrato,
  resumirPainelPiloto,
  type BracoPiloto,
  type CoberturaExtrato,
  type LinhaPainelPiloto,
  type ResumoPainel,
} from '@/lib/prime/painel-piloto';

const KEY_PILOTO = ['prime', 'piloto'] as const;
/** O piloto é de 15–25 clientes (spec §6); o teto só existe para a tela dizer quando passou dele. */
const TETO_EXTRATO = 1000;

export interface MembroCoorte {
  customer_user_id: string;
  braco: BracoPiloto;
  par: string | null;
  data_convite: string;
  motivo: string | null;
  created_at: string;
  nome: string | null;
}

export interface PainelPiloto {
  resumo: ResumoPainel | null;
  cobertura: CoberturaExtrato | null;
  /** O extrato bateu no teto de linhas: a cobertura é de uma amostra, a tela avisa. */
  coberturaTruncada: boolean;
}

function paraBraco(v: string): BracoPiloto {
  if (v === 'oferta' || v === 'controle') return v;
  throw new Error(`prime_painel_piloto: braço desconhecido "${v}"`);
}

export function usePainelPiloto() {
  return useQuery({
    queryKey: [...KEY_PILOTO, 'painel'],
    queryFn: async (): Promise<PainelPiloto> => {
      const [painelData, extrato] = await Promise.all([
        // Set-returning: a capa de 1.000 do PostgREST vale para .rpc() — paginação com ordem estável.
        fetchAllPages(
          (de, ate) =>
            supabase.rpc('prime_painel_piloto').order('braco').order('mes_relativo').range(de, ate),
          'prime_painel_piloto',
        ),
        supabase
          .from('v_prime_extrato_mensal')
          .select(
            'assinatura_id, customer_user_id, status, competencia, mensalidade_contratada, monetizado_total, dentes_usados, dentes_bonus, franquia_total, dentes_restantes, dentes_excedentes, usos_operacionais, n_registros',
          )
          .order('competencia', { ascending: true })
          .order('assinatura_id', { ascending: true })
          .range(0, TETO_EXTRATO - 1),
      ]);
      if (extrato.error) throw extrato.error;
      if (!Array.isArray(extrato.data)) throw new Error('v_prime_extrato_mensal: resposta fora do formato');
      const linhas: LinhaPainelPiloto[] = painelData.map((l) => ({ ...l, braco: paraBraco(l.braco) }));
      return {
        resumo: resumirPainelPiloto(linhas),
        cobertura: coberturaDoExtrato(extrato.data.map(paraPrimeExtrato), mesAtualSP()),
        coberturaTruncada: extrato.data.length >= TETO_EXTRATO,
      };
    },
  });
}

export function useCoortePiloto() {
  return useQuery({
    queryKey: [...KEY_PILOTO, 'coorte'],
    queryFn: async (): Promise<MembroCoorte[]> => {
      const { data, error } = await supabase
        .from('prime_piloto_coorte')
        .select('customer_user_id, braco, par, data_convite, motivo, created_at')
        .order('data_convite', { ascending: true })
        .order('customer_user_id', { ascending: true })
        .limit(500);
      if (error) throw error;
      const ids = (data ?? []).map((m) => m.customer_user_id);
      const nomes = new Map<string, string>();
      if (ids.length > 0) {
        const { data: perfis, error: e2 } = await supabase
          .from('profiles')
          .select('user_id, name, razao_social')
          .in('user_id', ids);
        if (e2) throw e2;
        for (const p of perfis ?? []) nomes.set(p.user_id, p.razao_social || p.name);
      }
      return (data ?? []).map((m) => ({ ...m, braco: paraBraco(m.braco), nome: nomes.get(m.customer_user_id) ?? null }));
    },
  });
}

export interface NovoMembroCoorte {
  customer_user_id: string;
  braco: BracoPiloto;
  par: string | null;
  data_convite: string;
  motivo: string | null;
}

export function useIncluirNaCoorte() {
  const qc = useQueryClient();
  return useMutation({
    mutationFn: async (m: NovoMembroCoorte) => {
      const { error } = await supabase.from('prime_piloto_coorte').insert(m);
      if (error) throw error;
    },
    onSuccess: (_d, m) => {
      qc.invalidateQueries({ queryKey: KEY_PILOTO });
      track('prime.piloto_membro_incluido', { braco: m.braco });
      toast.success(m.braco === 'oferta' ? 'Incluído no braço oferta' : 'Incluído no grupo controle');
    },
    onError: (e) =>
      toast.error(
        (e as { code?: string })?.code === '23505'
          ? 'Esse cliente (ou o outro cadastro fiscal dele) já está na coorte.'
          : traduzirErroPrime(e),
      ),
  });
}

export function useRemoverDaCoorte() {
  const qc = useQueryClient();
  return useMutation({
    mutationFn: async (customerUserId: string) => {
      // A RLS filtra em silêncio fora da janela de correção: conferir se a linha saiu de fato.
      const { data, error } = await supabase
        .from('prime_piloto_coorte')
        .delete()
        .eq('customer_user_id', customerUserId)
        .select('customer_user_id');
      if (error) throw error;
      if (!data || data.length === 0) {
        throw new Error(
          'Não saiu: o registro já tinha sido removido, ou está fora da janela de correção (só sai quem foi registrado há menos de 24h ou tem convite no futuro).',
        );
      }
    },
    onSuccess: () => {
      qc.invalidateQueries({ queryKey: KEY_PILOTO });
      toast.success('Removido da coorte');
    },
    onError: (e) => {
      qc.invalidateQueries({ queryKey: KEY_PILOTO }); // relê a coorte: outro operador pode ter removido
      toast.error(e instanceof Error && !('code' in e) ? e.message : traduzirErroPrime(e));
    },
  });
}
