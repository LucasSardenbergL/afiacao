// Estado de cada membro ativo dos grupos de embalagem (inativo no Omie? número velho?) e a ação de tirá-lo do
// grupo. É a saída humana do grupo travado por `grupo_membro_retrato_fora_do_sync`.
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { track } from '@/lib/analytics';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { hojeSP } from '@/lib/time/sp-day';
import { diagnosticarMembro, type DiagnosticoMembro } from '@/lib/reposicao/membro-embalagem-retrato';

export interface MembroRetrato {
  grupo_id: string;
  sku_codigo_omie: string;
  descricao: string;
  /** Menor embalagem do grupo: é a âncora da compra, nunca se desativa por aqui. */
  ehBase: boolean;
  inativoNoOmie: boolean;
  /** Catálogo ainda ativo: o cadastro automático diário recoloca o membro no grupo. */
  catalogoAtivo: boolean;
  diagnostico: DiagnosticoMembro;
}

export function useMembrosRetrato(empresa: string, enabled = true) {
  const emp = empresa.toLowerCase();
  const empMotor = empresa.toUpperCase(); // estoque e status gravam a empresa em maiúsculas

  return useQuery({
    queryKey: ['embalagem-membros-retrato', emp],
    enabled,
    queryFn: async (): Promise<MembroRetrato[]> => {
      const equiv = await supabase
        .from('sku_embalagem_equivalencia')
        .select('grupo_id, sku_codigo_omie, fator_para_base')
        .eq('empresa', emp)
        .eq('ativo', true);
      if (equiv.error) throw equiv.error;
      const membros = equiv.data ?? [];
      if (membros.length === 0) return [];
      const skus = [...new Set(membros.map((m) => m.sku_codigo_omie))];
      const skuNums = skus.map(Number).filter((n) => Number.isFinite(n));

      const [ref, estoque, status, catalogo, posicao] = await Promise.all([
        supabase.from('sku_estoque_atual').select('ultima_sincronizacao').eq('empresa', empMotor)
          .like('fonte_sync', 'ListarPosEstoque%').not('ultima_sincronizacao', 'is', null)
          .order('ultima_sincronizacao', { ascending: false }).limit(1),
        supabase.from('sku_estoque_atual')
          .select('sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, ultima_sincronizacao')
          .eq('empresa', empMotor).in('sku_codigo_omie', skus),
        supabase.from('sku_status_omie').select('sku_codigo_omie, ativo_no_omie')
          .eq('empresa', empMotor).in('sku_codigo_omie', skus),
        supabase.from('omie_products').select('omie_codigo_produto, descricao, ativo')
          .eq('account', emp).in('omie_codigo_produto', skuNums),
        // As duas contas que o motor lê para a Oben; vale a posição mais recente.
        supabase.from('inventory_position').select('omie_codigo_produto, saldo, synced_at')
          .in('account', ['vendas', emp]).in('omie_codigo_produto', skuNums)
          .order('synced_at', { ascending: false, nullsFirst: false }),
      ]);
      // Falha ≠ "embalagem sem problema": qualquer leitura perdida esconderia a culpada.
      if (ref.error) throw ref.error;
      if (estoque.error) throw estoque.error;
      if (status.error) throw status.error;
      if (catalogo.error) throw catalogo.error;
      if (posicao.error) throw posicao.error;

      const refSync = ref.data?.[0]?.ultima_sincronizacao ?? null;
      const estoquePorSku = new Map((estoque.data ?? []).map((e) => [String(e.sku_codigo_omie), e]));
      const statusPorSku = new Map((status.data ?? []).map((s) => [String(s.sku_codigo_omie), s.ativo_no_omie]));
      const catalogoPorSku = new Map((catalogo.data ?? []).map((c) => [String(c.omie_codigo_produto), c]));
      const posicaoPorSku = new Map<string, { saldo: number | null; synced_at: string | null }>();
      for (const p of posicao.data ?? []) {
        const k = String(p.omie_codigo_produto);
        if (!posicaoPorSku.has(k)) posicaoPorSku.set(k, p);
      }
      const menorFator = new Map<string, number>();
      for (const m of membros) {
        menorFator.set(m.grupo_id, Math.min(menorFator.get(m.grupo_id) ?? Infinity, Number(m.fator_para_base)));
      }

      return membros.map((m) => {
        const sku = m.sku_codigo_omie;
        const e = estoquePorSku.get(sku);
        const p = posicaoPorSku.get(sku);
        const ativoNoOmie = statusPorSku.get(sku) ?? null;
        return {
          grupo_id: m.grupo_id,
          sku_codigo_omie: sku,
          descricao: catalogoPorSku.get(sku)?.descricao ?? sku,
          ehBase: Number(m.fator_para_base) === menorFator.get(m.grupo_id),
          inativoNoOmie: ativoNoOmie === false,
          catalogoAtivo: catalogoPorSku.get(sku)?.ativo === true,
          diagnostico: diagnosticarMembro({
            ativoNoOmie,
            estoque: e
              ? { fisico: e.estoque_fisico, pendente: e.estoque_pendente_entrada, sincronizadoEm: e.ultima_sincronizacao }
              : null,
            posicao: p ? { saldo: p.saldo, sincronizadoEm: p.synced_at } : null,
          }, refSync),
        };
      });
    },
  });
}

export function useDesativarMembro(empresa: string) {
  const emp = empresa.toLowerCase();
  const queryClient = useQueryClient();
  const recarregar = () => Promise.all([
    queryClient.invalidateQueries({ queryKey: ['embalagem-consulta'] }),
    queryClient.invalidateQueries({ queryKey: ['embalagem-membros-retrato'] }),
    queryClient.invalidateQueries({ queryKey: ['embalagem-pedido'] }),
  ]);

  const desfazer = async (id: number) => {
    const { data, error } = await supabase
      .from('sku_embalagem_equivalencia')
      .update({ ativo: true, vigente_ate: null })
      .eq('id', id)
      .eq('ativo', false)
      .select('id');
    if (error || data?.length !== 1) {
      toast.error('Não foi possível desfazer', {
        description: (error && mensagemDeErro(error)) ?? 'O cadastro já tinha mudado. Recarregue a página.',
      });
      return;
    }
    await recarregar();
    toast.success('Embalagem de volta ao grupo');
  };

  return useMutation({
    mutationFn: async (m: MembroRetrato) => {
      const { data, error } = await supabase
        .from('sku_embalagem_equivalencia')
        .update({ ativo: false, vigente_ate: hojeSP() })
        .eq('empresa', emp)
        .eq('grupo_id', m.grupo_id)
        .eq('sku_codigo_omie', m.sku_codigo_omie)
        .eq('ativo', true)
        .select('id');
      if (error) throw error;
      // 0 linhas = RLS negou ou outra pessoa já desativou: UPDATE sem linha não dá erro, e "pronto" seria mentira.
      if (data?.length !== 1) throw new Error('Nada foi alterado: a embalagem já estava desativada ou você não tem permissão.');
      return data[0].id;
    },
    onSuccess: async (id, m) => {
      track('reposicao.embalagem_membro_desativado', { sku: m.sku_codigo_omie, motivo: m.diagnostico.motivo });
      await recarregar();
      toast.success('Embalagem desativada no grupo', {
        description: 'Para refazer os pedidos de hoje, use "Sincronizar e recalcular" em Pedidos.',
        action: { label: 'Desfazer', onClick: () => void desfazer(id) },
      });
    },
    onError: (e) =>
      toast.error('Não foi possível desativar', { description: mensagemDeErro(e) ?? 'Tente novamente.' }),
  });
}
