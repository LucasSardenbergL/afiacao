import type { Tables } from '@/integrations/supabase/types';
// Hook da tela avulsa de consulta de embalagem econômica (compra manual).
// Carrega TODOS os grupos de equivalência ativos da empresa (não filtra por pedido)
// + preços + descrição + demanda/cm, pra a página rodar o helper com a necessidade
// que o usuário digita. Espelha o carregamento do useEmbalagemPedido, sem o acoplamento
// aos itens de um pedido sugerido.
// Spec: docs/superpowers/specs/2026-06-04-embalagem-economica-design.md
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { estoqueEmUnidadeBase, giroEhAtual, giroEmUnidadeBase, litragemDaBase, type StatusPreco } from '@/lib/reposicao/embalagem-helpers';

interface EquivRow { grupo_id: string; sku_codigo_omie: string; unidade_base: string; fator_para_base: number; unidades_omie_por_embalagem: number | null; }
type PrecoRow = Pick<Tables<'sku_preco_fornecedor_capturado'>, 'sku_codigo_omie' | 'preco' | 'capturado_em' | 'status'>;

interface MembroEmbalagem {
  sku_codigo_omie: string;
  fator_para_base: number;            // QT=1, GL=4
  preco: number | null;
  preco_status: StatusPreco | null;
  descricao: string;                  // descrição do Omie (fallback = código)
  capturado_em: string | null;
  inativa_no_omie: boolean;           // só vale com `situacao_omie_lida` no grupo
}

export interface GrupoEmbalagem {
  grupo_id: string;
  unidade_base: string;
  titulo: string;
  membros: MembroEmbalagem[];         // ordenado por fator ascendente
  demanda_base: number | null;        // giro ATUAL do grupo em unidade-base/dia (null = sem giro recente)
  sem_giro_motivo: 'litragem' | 'calculo_parado' | 'sem_venda' | null; // null = há giro
  estoque_base: number | null;        // estoque físico do grupo em unidade-base (null = não lido)
  custo_capital_anual: number;        // decimal (0 quando indisponível)
  cm_disponivel: boolean;
  situacao_omie_lida: boolean;        // false = não se sabe quem está inativa: sem indicação de compra
}

export interface EmbalagemConsultaResult {
  grupos: GrupoEmbalagem[];
  limiar: number;
  isLoading: boolean;
  isError: boolean;
}

export function useEmbalagemConsulta(empresa: string): EmbalagemConsultaResult {
  const emp = (empresa ?? '').toLowerCase();
  // Parâmetros, custos e estoque gravam a empresa em MAIÚSCULAS; com 'oben' a leitura volta vazia, sem erro.
  const empParametros = emp.toUpperCase();

  const { data, isPending, isError } = useQuery({
    queryKey: ['embalagem-consulta', emp],
    enabled: !!emp,
    queryFn: async (): Promise<{ grupos: GrupoEmbalagem[]; limiar: number }> => {
      // 1) Todos os grupos ativos da empresa
      const equivResp = await supabase
        .from('sku_embalagem_equivalencia')
        .select('grupo_id, sku_codigo_omie, unidade_base, fator_para_base, unidades_omie_por_embalagem')
        .eq('empresa', emp)
        .eq('ativo', true);
      if (equivResp.error) throw equivResp.error; // money-path: não degradar silencioso
      const equiv = (equivResp.data ?? []);
      if (equiv.length === 0) return { grupos: [], limiar: 5 };

      const skusGrupo = [...new Set(equiv.map((e) => e.sku_codigo_omie))];
      const skuNums = skusGrupo.map(Number).filter((n) => Number.isFinite(n));

      // 2) Preço mais recente por SKU
      const precoResp = await supabase
        .from('sku_preco_fornecedor_capturado')
        .select('sku_codigo_omie, preco, capturado_em, status')
        .eq('empresa', emp)
        .in('sku_codigo_omie', skusGrupo)
        .order('capturado_em', { ascending: false });
      if (precoResp.error) throw precoResp.error;
      const precoRows = (precoResp.data ?? []);
      const precoMap = new Map<string, PrecoRow>();
      for (const p of precoRows) {
        const k = String(p.sku_codigo_omie);
        if (!precoMap.has(k)) precoMap.set(k, p);
      }

      // 3) Descrição (omie_products) — rótulo legível por SKU
      const descMap = new Map<string, string>();
      if (skuNums.length > 0) {
        const prodResp = await supabase
          .from('omie_products')
          .select('omie_codigo_produto, descricao')
          .in('omie_codigo_produto', skuNums);
        if (prodResp.error) throw prodResp.error; // senão o SKU perde o rótulo e vira código cru
        ((prodResp.data ?? []))
          .forEach((p) => {
            const k = String(p.omie_codigo_produto);
            if (p.descricao && !descMap.has(k)) descMap.set(k, p.descricao);
          });
      }

      // Ativa ou inativa no Omie, lida JUNTO dos grupos: sem isso a tela pode indicar o que não se compra. Erro não derruba
      // a tela (preço e cadastro continuam úteis), só a indicação. Resposta vazia para todos também é "não li".
      const situacaoResp = await supabase
        .from('sku_status_omie')
        .select('sku_codigo_omie, ativo_no_omie')
        .eq('empresa', empParametros)
        .in('sku_codigo_omie', skusGrupo);
      const situacao_omie_lida = !situacaoResp.error && (situacaoResp.data ?? []).length > 0;
      const inativasOmie = new Set((situacaoResp.data ?? [])
        .filter((s) => s.ativo_no_omie === false).map((s) => String(s.sku_codigo_omie)));

      // 4) Giro e estoque por SKU + custo de capital da empresa. Falha de leitura ≠ dado ausente: erro derruba a tela
      // em vez de virar "sem giro", "prateleira vazia" ou "capital de graça".
      const paramMap = new Map<string, { demanda: number | null; calculado_em: string | null }>();
      const estoqueMap = new Map<string, number | null>();
      if (skuNums.length > 0) {
        const paramResp = await supabase
          .from('sku_parametros')
          .select('sku_codigo_omie, demanda_media_diaria, ultima_atualizacao_calculo')
          .eq('empresa', empParametros)
          .in('sku_codigo_omie', skuNums);
        if (paramResp.error) throw paramResp.error;
        (paramResp.data ?? []).forEach((p) => paramMap.set(String(p.sku_codigo_omie), {
          demanda: p.demanda_media_diaria, calculado_em: p.ultima_atualizacao_calculo,
        }));

        const estoqueResp = await supabase
          .from('sku_estoque_atual')
          .select('sku_codigo_omie, estoque_fisico')
          .eq('empresa', empParametros)
          .in('sku_codigo_omie', skusGrupo); // aqui o código é TEXTO; em sku_parametros é número
        if (estoqueResp.error) throw estoqueResp.error;
        (estoqueResp.data ?? []).forEach((e) => estoqueMap.set(String(e.sku_codigo_omie), e.estoque_fisico));
      }

      // O custo de capital é UM por empresa (mesma soma do `cm_anual` de v_sku_parametros_sugeridos). Ler pela view, por
      // SKU, fazia ele sumir para quem não vendeu em 90 dias.
      const custoResp = await supabase
        .from('empresa_configuracao_custos')
        .select('selic_anual, spread_oportunidade, armazenagem_fisica')
        .eq('empresa', empParametros)
        .maybeSingle();
      if (custoResp.error) throw custoResp.error;
      const c = custoResp.data;
      const cmPerc = c && c.selic_anual != null && c.spread_oportunidade != null && c.armazenagem_fisica != null
        ? Number(c.selic_anual) + Number(c.spread_oportunidade) + Number(c.armazenagem_fisica)
        : null;
      const cm_disponivel = cmPerc != null && cmPerc > 0;

      // 5) Config (limiar de economia + janela de stale)
      const cfgResp = await supabase.from('company_config').select('value').eq('key', 'embalagem_limiar_economia_rs').maybeSingle();
      const limiar = Number((cfgResp.data?.value as string | undefined) ?? '5') || 5;
      const staleResp = await supabase.from('company_config').select('value').eq('key', 'embalagem_preco_stale_horas').maybeSingle();
      const staleHoras = Number((staleResp.data?.value as string | undefined) ?? '24') || 24;
      const agoraMs = Date.now();
      const statusComStale = (p: PrecoRow | undefined): StatusPreco | null => {
        if (!p) return null;
        if (p.status === 'falhou') return 'falhou';
        const idadeH = (agoraMs - Date.parse(p.capturado_em)) / 3_600_000;
        // `status` é texto no banco; fora de 'falhou' (tratado acima) o que decide é a idade.
        return idadeH > staleHoras ? 'stale' : 'ok';
      };

      // 6) Montar grupos (>= 2 membros)
      const porGrupo = new Map<string, EquivRow[]>();
      for (const e of equiv) {
        const a = porGrupo.get(e.grupo_id) ?? [];
        a.push(e);
        porGrupo.set(e.grupo_id, a);
      }

      // Nenhum SKU recalculado, de grupo nenhum: suspeita do cálculo diário, não de falta de venda.
      const algumGiroAtual = [...paramMap.values()].some((p) => giroEhAtual(p.calculado_em, agoraMs));

      const grupos: GrupoEmbalagem[] = [];
      for (const [grupo_id, membrosRaw] of porGrupo) {
        if (membrosRaw.length < 2) continue; // grupo de 1 → sem decisão de embalagem
        const membrosOrd = [...membrosRaw].sort((a, b) => Number(a.fator_para_base) - Number(b.fator_para_base));
        const membros: MembroEmbalagem[] = membrosOrd.map((m) => {
          const p = precoMap.get(m.sku_codigo_omie);
          return {
            sku_codigo_omie: m.sku_codigo_omie,
            fator_para_base: Number(m.fator_para_base),
            preco: p ? Number(p.preco) : null,
            preco_status: statusComStale(p),
            descricao: descMap.get(m.sku_codigo_omie) ?? m.sku_codigo_omie,
            capturado_em: p?.capturado_em ?? null,
            inativa_no_omie: inativasOmie.has(m.sku_codigo_omie),
          };
        });
        const conv = membrosOrd.map((m) => ({
          fator_para_base: Number(m.fator_para_base),
          unidades_omie: m.unidades_omie_por_embalagem,
          demanda_omie: paramMap.get(m.sku_codigo_omie)?.demanda ?? null,
          calculado_em: paramMap.get(m.sku_codigo_omie)?.calculado_em ?? null,
          estoque_omie: estoqueMap.get(m.sku_codigo_omie) ?? null,
        }));
        const demanda_base = giroEmUnidadeBase(conv, agoraMs);
        grupos.push({
          grupo_id,
          unidade_base: membrosOrd[0].unidade_base,
          titulo: descMap.get(membrosOrd[0].sku_codigo_omie) ?? `Grupo ${grupo_id.slice(0, 8)}`,
          membros,
          demanda_base,
          sem_giro_motivo: demanda_base ? null
            : litragemDaBase(conv) == null ? 'litragem'
            : algumGiroAtual ? 'sem_venda' : 'calculo_parado',
          estoque_base: estoqueEmUnidadeBase(conv),
          custo_capital_anual: cm_disponivel ? Number(cmPerc) / 100 : 0,
          cm_disponivel,
          situacao_omie_lida,
        });
      }
      grupos.sort((a, b) => a.titulo.localeCompare(b.titulo, 'pt-BR'));
      return { grupos, limiar };
    },
  });

  // `isPending`, não `isLoading`: sem rede a query PAUSA com isLoading=false, e a tela diria que não há grupo nenhum.
  return { grupos: data?.grupos ?? [], limiar: data?.limiar ?? 5, isLoading: isPending, isError };
}
