// Estado de cada membro ativo dos grupos de embalagem (inativo no Omie? número velho?) e a ação de tirá-lo do
// grupo. É a saída humana do grupo travado por `grupo_membro_retrato_fora_do_sync`.
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { track } from '@/lib/analytics';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { addDias, hojeSP } from '@/lib/time/sp-day';
import { diagnosticarMembro, impedimentoDesativar, referenciaDoSync, type DiagnosticoMembro } from '@/lib/reposicao/membro-embalagem-retrato';
import { exigirEscritaCompras, usePodeEscreverCompras } from '@/components/reposicao/escrita-compras';

const JANELA_PEDIDOS_DIAS = 90;
// Os estados que o motor conta como pedido real (a caminho).
const STATUS_PEDIDO_REAL = ['aprovado_aguardando_disparo', 'disparado', 'disparado_simulado', 'concluido_recebido'];

export interface MembroRetrato {
  id: number;
  grupo_id: string;
  sku_codigo_omie: string;
  descricao: string;
  inativoNoOmie: boolean;
  /** Por que não pode sair do grupo; null = pode. */
  impedimento: string | null;
  diagnostico: DiagnosticoMembro;
  /** false = `inventory_position` não veio (só quem tem capacidade de custo lê): o número está incompleto. */
  posicaoLida: boolean;
  /** Pedidos do app nos últimos 90 dias; pode já ter chegado. Embalagens, não unidade-base. */
  pedidosRecentes: { quantidade: number; ultimoEm: string } | null;
}

export interface MembroDesativado {
  id: number;
  sku_codigo_omie: string;
  descricao: string;
  desativadoEm: string | null;
}

export interface MembrosEmbalagem {
  ativos: MembroRetrato[];
  desativados: MembroDesativado[];
}

/** Lê o que decide se o membro pode sair. Usada na lista e de novo na hora de gravar (a tela pode estar velha). */
async function lerCadastro(empresa: string, skus: string[]) {
  const skuNums = skus.map(Number).filter((n) => Number.isFinite(n));
  const [status, catalogo, parametros] = await Promise.all([
    supabase.from('sku_status_omie').select('sku_codigo_omie, ativo_no_omie')
      .eq('empresa', empresa.toUpperCase()).in('sku_codigo_omie', skus),
    supabase.from('omie_products').select('omie_codigo_produto, descricao, ativo')
      .eq('account', empresa.toLowerCase()).in('omie_codigo_produto', skuNums),
    supabase.from('sku_parametros').select('sku_codigo_omie, habilitado_reposicao_automatica')
      .eq('empresa', empresa.toUpperCase()).in('sku_codigo_omie', skuNums),
  ]);
  if (status.error) throw status.error;
  if (catalogo.error) throw catalogo.error;
  if (parametros.error) throw parametros.error;
  const statusPorSku = new Map((status.data ?? []).map((s) => [String(s.sku_codigo_omie), s.ativo_no_omie]));
  const catalogoPorSku = new Map((catalogo.data ?? []).map((c) => [String(c.omie_codigo_produto), c]));
  const habilitados = new Set((parametros.data ?? [])
    .filter((x) => x.habilitado_reposicao_automatica === true).map((x) => String(x.sku_codigo_omie)));
  return (sku: string) => ({
    ativoNoOmie: statusPorSku.get(sku) ?? null,
    catalogoAtivo: catalogoPorSku.get(sku)?.ativo ?? null,
    habilitadoReposicao: habilitados.has(sku),
    descricao: catalogoPorSku.get(sku)?.descricao ?? sku,
  });
}

export function useMembrosRetrato(empresa: string, enabled = true) {
  const emp = empresa.toLowerCase();
  const empMotor = empresa.toUpperCase(); // estoque, status e parâmetros gravam a empresa em maiúsculas

  return useQuery({
    queryKey: ['embalagem-membros-retrato', emp],
    enabled,
    queryFn: async (): Promise<MembrosEmbalagem> => {
      const equiv = await supabase
        .from('sku_embalagem_equivalencia')
        .select('id, grupo_id, sku_codigo_omie, fator_para_base, ativo, vigente_ate')
        .eq('empresa', emp)
        .order('id', { ascending: false });
      if (equiv.error) throw equiv.error;
      const linhas = equiv.data ?? [];
      if (linhas.length === 0) return { ativos: [], desativados: [] };
      const membros = linhas.filter((m) => m.ativo);
      const skus = [...new Set(linhas.map((m) => m.sku_codigo_omie))];
      const skuNums = skus.map(Number).filter((n) => Number.isFinite(n));

      const [cadastro, ref, estoque, posicao, pedidos] = await Promise.all([
        lerCadastro(empresa, skus),
        supabase.from('sku_estoque_atual').select('ultima_sincronizacao').eq('empresa', empMotor)
          .like('fonte_sync', 'ListarPosEstoque%').not('ultima_sincronizacao', 'is', null)
          .order('ultima_sincronizacao', { ascending: false }).limit(1),
        supabase.from('sku_estoque_atual')
          .select('sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, ultima_sincronizacao')
          .eq('empresa', empMotor).in('sku_codigo_omie', skus),
        // As duas contas que o motor lê para a Oben; vale a posição mais recente.
        supabase.from('inventory_position').select('omie_codigo_produto, saldo, synced_at')
          .in('account', ['vendas', emp]).in('omie_codigo_produto', skuNums)
          .order('synced_at', { ascending: false, nullsFirst: false }),
        supabase.from('pedido_compra_item')
          .select('sku_codigo_omie, qtde_final, pedido_compra_sugerido!inner(data_ciclo, status, empresa)')
          .in('sku_codigo_omie', skus)
          .eq('pedido_compra_sugerido.empresa', empMotor)
          .in('pedido_compra_sugerido.status', STATUS_PEDIDO_REAL)
          .gte('pedido_compra_sugerido.data_ciclo', addDias(hojeSP(), -JANELA_PEDIDOS_DIAS))
          .limit(1000),
      ]);
      // Falha ≠ "embalagem sem problema": qualquer leitura perdida esconderia a culpada.
      if (ref.error) throw ref.error;
      if (estoque.error) throw estoque.error;
      if (posicao.error) throw posicao.error;
      if (pedidos.error) throw pedidos.error;

      const ultimaSync = ref.data?.[0]?.ultima_sincronizacao ?? null;
      const agora = Date.now();
      let porData = { futuras: 0, recentes: 0 };
      if (ultimaSync != null && Date.parse(ultimaSync) > agora) {
        const contar = async (desdeMs: number) => {
          const { count, error } = await supabase.from('sku_estoque_atual')
            .select('sku_codigo_omie', { count: 'exact', head: true }).eq('empresa', empMotor)
            .like('fonte_sync', 'ListarPosEstoque%').gt('ultima_sincronizacao', new Date(desdeMs).toISOString());
          if (error) throw error;
          if (count == null) throw new Error('Contagem do estoque sem resposta');
          return count;
        };
        const [futuras, recentes] = await Promise.all([contar(agora), contar(agora - 24 * 3_600_000)]);
        porData = { futuras, recentes };
      }
      const refSync = referenciaDoSync(ultimaSync, agora, porData);
      const estoquePorSku = new Map((estoque.data ?? []).map((e) => [String(e.sku_codigo_omie), e]));
      const posicaoPorSku = new Map<string, { saldo: number | null; synced_at: string | null }>();
      for (const p of posicao.data ?? []) {
        const k = String(p.omie_codigo_produto);
        if (!posicaoPorSku.has(k)) posicaoPorSku.set(k, p);
      }
      // A RLS não dá erro: devolve vazio. Nenhuma posição para NENHUM membro = não lida.
      const posicaoLida = posicaoPorSku.size > 0;
      const pedidosPorSku = new Map<string, { quantidade: number; ultimoEm: string }>();
      for (const i of pedidos.data ?? []) {
        const k = String(i.sku_codigo_omie);
        const em = i.pedido_compra_sugerido.data_ciclo;
        const a = pedidosPorSku.get(k);
        pedidosPorSku.set(k, {
          quantidade: (a?.quantidade ?? 0) + Number(i.qtde_final ?? 0),
          ultimoEm: a && a.ultimoEm > em ? a.ultimoEm : em,
        });
      }
      const menorFator = new Map<string, number>();
      for (const m of membros) {
        menorFator.set(m.grupo_id, Math.min(menorFator.get(m.grupo_id) ?? Infinity, Number(m.fator_para_base)));
      }

      const ativos = membros.map((m): MembroRetrato => {
        const sku = m.sku_codigo_omie;
        const c = cadastro(sku);
        const e = estoquePorSku.get(sku);
        const p = posicaoPorSku.get(sku);
        return {
          id: m.id,
          grupo_id: m.grupo_id,
          sku_codigo_omie: sku,
          descricao: c.descricao,
          inativoNoOmie: c.ativoNoOmie === false,
          impedimento: impedimentoDesativar({ ...c, ehBase: Number(m.fator_para_base) === menorFator.get(m.grupo_id) }),
          posicaoLida,
          pedidosRecentes: pedidosPorSku.get(sku) ?? null,
          diagnostico: diagnosticarMembro({
            ativoNoOmie: c.ativoNoOmie,
            estoque: e
              ? { fisico: e.estoque_fisico, pendente: e.estoque_pendente_entrada, sincronizadoEm: e.ultima_sincronizacao }
              : null,
            posicao: p ? { saldo: p.saldo, sincronizadoEm: p.synced_at } : null,
          }, refSync, agora),
        };
      });

      // Uma linha por SKU (a mais nova), e só de quem não voltou por outra linha.
      const vistos = new Set(membros.map((m) => m.sku_codigo_omie));
      const desativados: MembroDesativado[] = [];
      for (const m of linhas) {
        if (vistos.has(m.sku_codigo_omie)) continue;
        vistos.add(m.sku_codigo_omie);
        desativados.push({
          id: m.id, sku_codigo_omie: m.sku_codigo_omie,
          descricao: cadastro(m.sku_codigo_omie).descricao, desativadoEm: m.vigente_ate,
        });
      }
      return { ativos, desativados };
    },
  });
}

function useRecarregarEmbalagens() {
  const queryClient = useQueryClient();
  return () => Promise.all([
    queryClient.invalidateQueries({ queryKey: ['embalagem-consulta'] }),
    queryClient.invalidateQueries({ queryKey: ['embalagem-membros-retrato'] }),
  ]);
}

export function useReativarMembro() {
  const recarregar = useRecarregarEmbalagens();
  const podeEscrever = usePodeEscreverCompras();
  return useMutation({
    mutationFn: async (m: Pick<MembroDesativado, 'id'>) => {
      exigirEscritaCompras(podeEscrever);
      const { data, error } = await supabase
        .from('sku_embalagem_equivalencia')
        .update({ ativo: true, vigente_ate: null })
        .eq('id', m.id)
        .eq('ativo', false)
        .select('id');
      // 23505 = o cadastro automático já a recolocou por outra linha.
      if (error?.code === '23505') throw new Error('Ela já está ativa em um grupo. Recarregue a página.');
      if (error) throw error;
      if (data?.length !== 1) throw new Error('Nada foi alterado: o cadastro já tinha mudado ou você não tem permissão.');
    },
    onSuccess: async () => {
      await recarregar();
      toast.success('Embalagem de volta ao grupo');
    },
    onError: (e) =>
      toast.error('Não foi possível reativar', { description: mensagemDeErro(e) ?? 'Tente novamente.' }),
  });
}

export function useDesativarMembro(empresa: string) {
  const recarregar = useRecarregarEmbalagens();
  const podeEscrever = usePodeEscreverCompras();
  return useMutation({
    mutationFn: async (m: MembroRetrato) => {
      exigirEscritaCompras(podeEscrever);
      // Relê antes de gravar: se o galão voltou a valer no Omie com a tela aberta, tirá-lo do grupo compraria em dobro.
      const cadastro = await lerCadastro(empresa, [m.sku_codigo_omie]);
      const impedimento = m.impedimento ?? impedimentoDesativar({ ...cadastro(m.sku_codigo_omie), ehBase: false });
      if (impedimento) throw new Error(impedimento);

      const { data, error } = await supabase
        .from('sku_embalagem_equivalencia')
        .update({ ativo: false, vigente_ate: hojeSP() })
        .eq('id', m.id)
        .eq('ativo', true)
        .select('id');
      if (error) throw error;
      // 0 linhas = RLS negou ou outra pessoa já desativou: UPDATE sem linha não dá erro, e "pronto" seria mentira.
      if (data?.length !== 1) throw new Error('Nada foi alterado: a embalagem já estava desativada ou você não tem permissão.');
    },
    onSuccess: async (_r, m) => {
      track('reposicao.embalagem_membro_desativado', { sku: m.sku_codigo_omie, motivo: m.diagnostico.motivo });
      await recarregar();
      toast.success('Embalagem desativada no grupo', {
        description: 'Dá para reativar no fim da página. Para refazer os pedidos de hoje, use "Sincronizar e recalcular" em Pedidos.',
      });
    },
    onError: (e) =>
      toast.error('Não foi possível desativar', { description: mensagemDeErro(e) ?? 'Tente novamente.' }),
  });
}
