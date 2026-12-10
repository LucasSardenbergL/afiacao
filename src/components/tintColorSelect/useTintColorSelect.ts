// Lógica do diálogo de seleção de cor tintométrica (queries, preços, alternativas).
// Extraída verbatim de src/components/TintColorSelectDialog.tsx (god-component split).
import { useState, useEffect, useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { imatchTokensSemAcento } from '@/lib/postgrest';
import { useTintPricing, useTintPrices } from '@/hooks/useTintPricing';
import { track } from '@/lib/analytics';
import { selectTintPrice, csvTabelaElegivel, type TintPriceSource, type AltPriceSource } from '@/lib/tint/select-price';
import type { Product } from '@/hooks/useUnifiedOrder';
import type { FormulaResult, AlternativePackaging } from './types';
import { semCorDeTesteDaFabrica } from '@/lib/tint/cor-teste-fabrica';

interface UseTintColorSelectArgs {
  product: Product;
  open: boolean;
  customerUserId?: string | null;
  /** Pré-preenche a busca ao abrir (re-pedido via "Cores do cliente"). */
  initialSearch?: string | null;
}

export function useTintColorSelect({ product, open, customerUserId, initialSearch }: UseTintColorSelectArgs) {
  const [search, setSearch] = useState('');
  const [debouncedSearch, setDebouncedSearch] = useState('');
  const [selectedFormula, setSelectedFormula] = useState<FormulaResult | null>(null);
  const [discountPct, setDiscountPct] = useState<number>(0);
  const [altDiscounts, setAltDiscounts] = useState<Record<string, number>>({});
  const [syncDiscount, setSyncDiscount] = useState(false);
  useEffect(() => {
    if (!open) {
      setSearch('');
      setDebouncedSearch('');
      setSelectedFormula(null);
      setPriceSourceOverride(null);
      setAltPriceSourceOverrides({});
      // Fase 3 (achado Codex P1): desconto NÃO sobrevive entre aberturas do
      // diálogo — senão um 99% digitado numa cor reapareceria silencioso na
      // próxima, e o gate o consideraria "coerente" (desconto declarado é
      // escolha POR ITEM, não estado ambiente).
      setDiscountPct(0);
      setAltDiscounts({});
      setSyncDiscount(false);
    }
  }, [open]);

  // Re-pedido: abre já filtrado pela cor do histórico (debounced direto,
  // sem esperar os 300ms — a vendedora vê a lista filtrada na hora).
  useEffect(() => {
    if (open && initialSearch) {
      setSearch(initialSearch);
      setDebouncedSearch(initialSearch);
    }
  }, [open, initialSearch]);

  useEffect(() => {
    const t = setTimeout(() => setDebouncedSearch(search), 300);
    return () => clearTimeout(t);
  }, [search]);

  // Find SKU id + produto_id + base_id for this omie product
  // Erro LANÇA: antes `data || null` sem ler `error` fazia uma falha de rede/RLS virar
  // skuId=null, e o diálogo afirmava "esta base não está configurada" — mentira que manda
  // a vendedora de volta pro Omie. `order('id')` torna determinística a escolha quando o
  // mesmo produto Omie tiver 2 SKUs (0 em prod em 2026-10-10; a unicidade é do mapeamento).
  const { data: skuInfo, isLoading: loadingSku, isError: skuError, refetch: refetchSku } = useQuery({
    queryKey: ['tint-sku-for-product', product.id],
    staleTime: 5 * 60 * 1000,
    enabled: open,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('tint_skus')
        .select('id, produto_id, base_id')
        .eq('omie_product_id', product.id)
        .eq('account', 'oben')
        .order('id', { ascending: true })
        .limit(1)
        .maybeSingle();
      if (error) throw error;
      return data || null;
    },
  });
  const skuId = skuInfo?.id || null;

  // Get base description to extract the numeric suffix (e.g. ".7666" from "WFOB.7666 BASE BRANCA...")
  const { data: currentBaseInfo } = useQuery({
    queryKey: ['tint-base-info', skuInfo?.base_id],
    staleTime: 10 * 60 * 1000,
    enabled: !!skuInfo?.base_id,
    queryFn: async () => {
      const { data } = await supabase
        .from('tint_bases')
        .select('id, descricao, id_base_sayersystem')
        .eq('id', skuInfo!.base_id)
        .maybeSingle();
      return data || null;
    },
  });

  // Extract numeric suffix like "6736" from "WFOB.6736 BASE BRANCA..."
  const currentBaseSuffix = useMemo(() => {
    if (!currentBaseInfo?.descricao) return null;
    const match = currentBaseInfo.descricao.match(/\.(\d+)/);
    return match ? match[1] : null;
  }, [currentBaseInfo?.descricao]);

  // Search formulas in current SKU — lê a CANÔNICA (v_tint_formula_canonica,
  // Fase 2): 1 linha por (account, sku_id, cor_id), preferência SL, fallback
  // SAYERLACK. Elimina a duplicata das 2 gerações no picker sem apagar nada.
  // ORDER determinístico (antes: LIMIT 20 sem order — resultado instável).
  const { data: formulas, isLoading: loadingFormulas, isError: formulasError, refetch: refetchFormulas } = useQuery({
    queryKey: ['tint-formula-search', skuId, debouncedSearch],
    staleTime: 5 * 60 * 1000,
    enabled: !!skuId && debouncedSearch.length >= 2,
    queryFn: async () => {
      // Fase 2A: uma cláusula POR PALAVRA, sem acento ("acucar cristal" acha "AÇÚCAR CRISTAL").
      const palavras = imatchTokensSemAcento(['cor_id', 'nome_cor'], debouncedSearch);
      if (palavras.length === 0) return []; // só pontuação: sem palavra, sem busca (#1062)
      // Erro (timeout/RLS/cache do PostgREST sem a view) LANÇA — senão vira
      // lista vazia e a UI mente "cor não encontrada" (achado Codex no diff).
      // Cor de teste da fábrica (CK) não aparece no balcão — filtro no servidor, antes do limit.
      let q = semCorDeTesteDaFabrica(
        supabase
          .from('v_tint_formula_canonica')
          .select('id, cor_id, nome_cor, preco_final_sayersystem, preco_csv_legado, is_sl')
          .eq('account', 'oben')
          .eq('sku_id', skuId!),
      );
      for (const p of palavras) q = q.or(p);
      const { data, error } = await q
        .order('cor_id', { ascending: true })
        .order('id', { ascending: true })
        .limit(20);
      if (error) throw error;
      return (data || []) as FormulaResult[];
    },
  });

  // When color not found in current base, search ALL bases for it
  const colorNotFoundInBase = debouncedSearch.length >= 2 && !loadingFormulas && formulas && formulas.length === 0;

  const { data: globalColorData, isLoading: loadingGlobalColors, isError: globalError, refetch: refetchGlobal } = useQuery({
    queryKey: ['tint-global-color-search', debouncedSearch, currentBaseSuffix],
    staleTime: 5 * 60 * 1000,
    // Roda mesmo sem sufixo (base sem código na descrição): aí não filtra por
    // família e mostra todas as bases vendáveis — nunca esconde a cor em silêncio.
    enabled: !!colorNotFoundInBase,
    queryFn: async (): Promise<{ matches: AlternativePackaging[]; colorExists: boolean }> => {
      // só pontuação → sem palavra útil (#1062); busca vazia não acha cor nenhuma
      const palavras = imatchTokensSemAcento(['cor_id', 'nome_cor'], debouncedSearch);
      if (palavras.length === 0) return { matches: [], colorExists: false };
      // Search formulas across all SKUs — canônica (a view já filtra ativas
      // com sku e resolve a gêmea SL×SAYERLACK por chave)
      let qGlobal = semCorDeTesteDaFabrica(
        supabase
          .from('v_tint_formula_canonica')
          .select('id, cor_id, nome_cor, sku_id, preco_final_sayersystem, preco_csv_legado, is_sl')
          .eq('account', 'oben'),
      );
      for (const p of palavras) qGlobal = qGlobal.or(p);
      const { data: globalRaw, error: globalErr } = await qGlobal
        .order('cor_id', { ascending: true })
        .order('id', { ascending: true })
        .limit(50);
      if (globalErr) throw globalErr;
      // Narrowing na fronteira: o tipo gerado da view é nullable; a base é NOT
      // NULL e a view filtra sku — o filtro materializa o contrato ANTES de
      // qualquer uso (o `.in(skuIds)` abaixo usava `!` pré-guard).
      const globalFormulas = (globalRaw ?? []).filter(
        (r): r is typeof r & { id: string; sku_id: string; cor_id: string; nome_cor: string } =>
          r.id != null && r.sku_id != null && r.cor_id != null && r.nome_cor != null,
      );

      // Achou fórmula = a cor EXISTE no catálogo (mesmo que nenhuma seja vendável).
      if (globalFormulas.length === 0) return { matches: [], colorExists: false };

      // Get SKU details
      const skuIds = [...new Set(globalFormulas.map(f => f.sku_id))];
      const { data: skus, error: skusErr } = await supabase
        .from('tint_skus')
        .select('id, omie_product_id, produto_id, base_id')
        .in('id', skuIds)
        .not('omie_product_id', 'is', null);
      if (skusErr) throw skusErr;

      if (!skus || skus.length === 0) return { matches: [], colorExists: true };

      // Filter SKUs to only those with the same base suffix (e.g. ".7666")
      if (currentBaseSuffix) {
        const baseIds = [...new Set(skus.map(s => s.base_id))];
        const { data: bases, error: basesErr } = await supabase
          .from('tint_bases')
          .select('id, descricao')
          .in('id', baseIds);
        if (basesErr) throw basesErr;

        const validBaseIds = new Set(
          (bases || [])
            .filter(b => {
              const match = b.descricao?.match(/\.(\d+)/);
              return match && match[1] === currentBaseSuffix;
            })
            .map(b => b.id)
        );

        // Remove SKUs with non-matching bases — filtra skus in-place
        const filteredSkus = skus.filter(s => validBaseIds.has(s.base_id));
        if (filteredSkus.length === 0) return { matches: [], colorExists: true };
        // Replace skus reference
        skus.length = 0;
        skus.push(...filteredSkus);
      }

      // Get product details
      const productIds = skus.map(s => s.omie_product_id!).filter(Boolean);
      const { data: products, error: productsErr } = await supabase
        .from('omie_products')
        .select('id, codigo, descricao, unidade, valor_unitario, estoque, ativo, omie_codigo_produto, account, is_tintometric, tint_type')
        // money-path: não oferecer produto-base desativado no Omie (UX; o gate final é no submit)
        .eq('ativo', true)
        .in('id', productIds);
      if (productsErr) throw productsErr;

      if (!products) return { matches: [], colorExists: true };

      const result: AlternativePackaging[] = [];
      for (const gf of globalFormulas) {
        const sku = skus.find(s => s.id === gf.sku_id);
        if (!sku?.omie_product_id) continue;
        const prod = products.find(p => p.id === sku.omie_product_id);
        if (!prod) continue;

        result.push({
          formulaId: gf.id,
          skuId: gf.sku_id,
          omieProductId: sku.omie_product_id,
          productDescricao: prod.descricao,
          productCodigo: prod.codigo,
          precoFinalCsv: gf.preco_csv_legado ? Math.ceil(gf.preco_csv_legado * 10) / 10 : gf.preco_csv_legado,
          product: prod as Product,
          sameAcabamento: false,
          corId: gf.cor_id,
          nomeCor: gf.nome_cor,
          isSl: gf.is_sl,
        });
      }

      result.sort((a, b) => a.productDescricao.localeCompare(b.productDescricao));
      return { matches: result, colorExists: true };
    },
  });

  const globalColorMatches = globalColorData?.matches ?? [];
  const globalColorExists = globalColorData?.colorExists ?? false;

  // Pricing breakdown for selected formula (motor honesto get_tint_price)
  const {
    data: pricing,
    isLoading: pricingLoading,
    isError: pricingError,
    isFetching: pricingFetching,
    refetch: refetchPricing,
  } = useTintPricing(selectedFormula?.id || null);

  // Último preço PRATICADO do cliente — Fase 3: a inferência crua (50 pedidos
  // sem filtro de status) virou a RPC tint_ultimo_preco_cliente, ENDURECIDA
  // server-side: só pedido real no Omie (omie_pedido_id), não-cancelado, janela
  // de 180 dias. A MESMA função valida a fonte 'cliente' no gate do submit
  // (tint_gate_revalida) — paridade estrutural picker×fronteira, zero espelho.
  const { data: lastPracticedPrice, isLoading: loadingLastPrice } = useQuery({
    queryKey: ['tint-last-price', customerUserId, product.id, selectedFormula?.cor_id],
    staleTime: 30 * 1000,
    enabled: !!customerUserId && !!selectedFormula?.cor_id && !!product.id,
    queryFn: async () => {
      if (!customerUserId || !selectedFormula?.cor_id || !product.id) return null;
      const { data, error } = await supabase.rpc('tint_ultimo_preco_cliente', {
        p_customer_user_id: customerUserId,
        p_product_id: product.id,
        p_cor_id: selectedFormula.cor_id,
      });
      // Erro (RPC ausente/permissão) → sem histórico, NUNCA preço fabricado;
      // a fonte 'cliente' simplesmente não aparece no seletor.
      if (error) return null;
      // `jsonb` lido por forma: `{price, date, sales_order_id}` ou NULL (sem pedido na janela).
      const row = data !== null && typeof data === 'object' && !Array.isArray(data) ? data : null;
      const price = row?.price;
      if (typeof price !== 'number' || price <= 0) return null;
      const date = row?.date;
      return { price, date: typeof date === 'string' ? date : '' };
    },
  });

  // Alternative packagings: same color, different SKUs
  const { data: alternatives, isLoading: loadingAlternatives, isError: alternativesError, refetch: refetchAlternatives } = useQuery({
    queryKey: ['tint-alternatives', selectedFormula?.cor_id, skuId],
    staleTime: 5 * 60 * 1000,
    enabled: !!selectedFormula?.cor_id && !!skuId,
    queryFn: async (): Promise<AlternativePackaging[]> => {
      if (!selectedFormula?.cor_id || !skuId) return [];

      // Get all formulas with the same cor_id but different sku_id — canônica
      // (1 por SKU; sem a gêmea SAYERLACK duplicando cada embalagem)
      const { data: altFormulas, error: altErr } = await supabase
        .from('v_tint_formula_canonica')
        .select('id, sku_id, preco_csv_legado, is_sl')
        .eq('account', 'oben')
        .eq('cor_id', selectedFormula.cor_id)
        .neq('sku_id', skuId)
        .order('id', { ascending: true });
      if (altErr) throw altErr;

      if (!altFormulas || altFormulas.length === 0) return [];

      // Get SKU details with omie_product_id, produto_id, base_id
      const skuIds = [...new Set(altFormulas.map(f => f.sku_id!))];
      const { data: skus, error: skusErr } = await supabase
        .from('tint_skus')
        .select('id, omie_product_id, produto_id, base_id')
        .in('id', skuIds)
        .not('omie_product_id', 'is', null);
      if (skusErr) throw skusErr;

      if (!skus || skus.length === 0) return [];

      // Get product details
      const productIds = skus.map(s => s.omie_product_id!).filter(Boolean);
      const { data: products, error: productsErr } = await supabase
        .from('omie_products')
        .select('id, codigo, descricao, unidade, valor_unitario, estoque, ativo, omie_codigo_produto, account, is_tintometric, tint_type')
        // money-path: não oferecer produto-base desativado no Omie (UX; o gate final é no submit)
        .eq('ativo', true)
        .in('id', productIds);
      if (productsErr) throw productsErr;

      if (!products) return [];

      const currentProdutoId = skuInfo?.produto_id;
      const currentBaseId = skuInfo?.base_id;

      const result: AlternativePackaging[] = [];
      for (const af of altFormulas) {
        // Guard de narrowing: view gerada é nullable; base é NOT NULL (ver busca global)
        if (af.id == null || af.sku_id == null) continue;
        const sku = skus.find(s => s.id === af.sku_id);
        if (!sku?.omie_product_id) continue;
        const prod = products.find(p => p.id === sku.omie_product_id);
        if (!prod) continue;

        result.push({
          formulaId: af.id,
          skuId: af.sku_id,
          omieProductId: sku.omie_product_id,
          productDescricao: prod.descricao,
          productCodigo: prod.codigo,
          precoFinalCsv: af.preco_csv_legado ? Math.ceil(af.preco_csv_legado * 10) / 10 : af.preco_csv_legado,
          product: prod as Product,
          sameAcabamento: sku.produto_id === currentProdutoId && sku.base_id === currentBaseId,
          isSl: af.is_sl,
        });
      }

      // Sort: same acabamento first, then by description
      result.sort((a, b) => {
        if (a.sameAcabamento && !b.sameAcabamento) return -1;
        if (!a.sameAcabamento && b.sameAcabamento) return 1;
        return a.productDescricao.localeCompare(b.productDescricao);
      });

      return result;
    },
  });

  // Preços honestos (motor batch get_tint_prices) das "outras embalagens" + "busca global":
  // uma cor em várias bases, cada fórmula com seu próprio preço. Mapa { formulaId: breakdown }.
  const altFormulaIds = useMemo(
    () => [...(alternatives ?? []), ...globalColorMatches].map((a) => a.formulaId),
    [alternatives, globalColorMatches],
  );
  const {
    data: altPriceMapBruto,
    isLoading: altPriceQueryLoading,
    isError: altPriceError,
    isFetching: altPriceFetching,
    refetch: refetchAltPrices,
  } = useTintPrices(altFormulaIds);
  // Refazendo após erro ("Tentar de novo") conta como carregando: mostra "calculando", não "sem preço".
  const altPriceLoading = altFormulaIds.length > 0 && (altPriceQueryLoading || (altPriceError && altPriceFetching));
  // Fail-closed (Codex P1): após um erro o React Query MANTÉM o último mapa bom — sem este
  // corte, as alternativas seguiam confirmáveis com preço obsoleto durante/após o retry.
  const altPriceMap = altPriceError || altPriceLoading ? undefined : altPriceMapBruto;

  // Preço honesto da cor selecionada: motor get_tint_price (base + corantes, NULL quando
  // a base/corante falta) + CSV legado + último preço do cliente. Quando o motor não tem
  // preço, vira "sem preço" — nunca um número fabricado. Regras em src/lib/tint/select-price.ts.
  // Fase 2b: o CSV considerado é o da CHAVE (preco_csv_legado) — desde a migration
  // 20260722100002 a view GARANTE que, na canônica SL, ele vem só de linhas não-SL
  // (a VERSÃO ANTERIOR da tinta); a vendedora escolhe entre novo × anterior.
  // CSV implausível frente ao calculado (só corantes, sem a base) NÃO vira fonte — nem no
  // chip "Tabela" nem no "−x% da tabela": filtrado AQUI, na origem, com a regra espelho do
  // gate (csvTabelaElegivel). Filtrar só no selectTintPrice deixava o override oferecer R$ 0,70.
  const rawCsv = csvTabelaElegivel(selectedFormula?.preco_csv_legado ?? null, pricing?.precoFinal);
  const custoCorantes = pricing?.custoCorantes || 0;

  const [priceSourceOverride, setPriceSourceOverride] = useState<TintPriceSource | null>(null);

  // Override de fonte POR alternativa (Fase 2b-fix): a vendedora escolhe calculado × tabela
  // também nas "outras embalagens" e na busca global — antes o selectAltPrice decidia sozinho.
  // A validação (fonte sem valor → default; sem preço confiável → nada) mora em selectAltPrice.
  const [altPriceSourceOverrides, setAltPriceSourceOverrides] = useState<Record<string, AltPriceSource>>({});
  const setAltPriceSourceOverride = (formulaId: string, source: AltPriceSource) =>
    setAltPriceSourceOverrides((prev) => ({ ...prev, [formulaId]: source }));

  // Trocar de cor reseta a escolha manual de fonte — senão um override antigo (ex.: "tabela")
  // venceria o auto da nova cor e esconderia o aviso de recálculo dela. Os overrides das
  // alternativas resetam junto (a lista de embalagens é da cor anterior).
  useEffect(() => {
    setPriceSourceOverride(null);
    setAltPriceSourceOverrides({});
    // Fase 3: o DESCONTO também reseta por cor (escolha por item, nunca herdada).
    setDiscountPct(0);
  }, [selectedFormula?.id]);

  // Enquanto a RPC do MOTOR carrega, NÃO decidir o preço (a UI mostra
  // "calculando" e segura o "Adicionar"). Fase 3: o último-preço do cliente
  // NÃO trava mais o preço seguro — deixou de ser default (é chip opt-in);
  // lentidão/falha da RPC de histórico não pode impedir calc/tabela (Codex P2).
  // Refetch pós-ERRO ("Tentar de novo") também segura: a cor fica, o preço volta a "calculando".
  const precoCarregando = !!selectedFormula && (pricingLoading || (pricingError && pricingFetching));

  // A RPC de preço pode FALHAR (erro/permissão/runtime) e o hook devolve pricing null igual a
  // "carregando". Sem distinguir, a seleção cairia no CSV legado/preço-cliente e venderia base/
  // corante inativo que a RPC barra. Fail-closed: fórmula selecionada + parou de carregar + a RPC
  // não confirmou breakdown (erro ou sem dado) ⇒ motor falhou ⇒ sem preço (regra 0 de select-price).
  const motorFalhou = !!selectedFormula && !precoCarregando && (pricingError || pricing == null);

  const selection = selectTintPrice({
    lastPracticedPrice: lastPracticedPrice?.price ?? null,
    precoCsv: rawCsv,
    pricing: pricing ?? null,
    motorFalhou,
  });

  // Qualquer "sem preço confiável" (base ausente/zero ex. PRD03657, corante sem custo, receita
  // faltando) bloqueia TODAS as fontes — inclusive o override manual: não deixar a vendedora
  // forçar CSV/cliente quando o motor honesto não tem preço. Corrigir no Omie (self-healing).
  const semPrecoConfiavel = selection.motivoSemPreco != null;
  const precoCsv = !semPrecoConfiavel && rawCsv && rawCsv > 0 ? Math.ceil(rawCsv * 10) / 10 : 0;
  const precoCalc = !semPrecoConfiavel && pricing?.precoFinal != null ? Math.ceil(pricing.precoFinal * 10) / 10 : null;
  const precoCliente = !semPrecoConfiavel ? (lastPracticedPrice?.price ?? null) : null;
  const precoPorFonte: Record<TintPriceSource, number | null> = {
    cliente: precoCliente,
    tabela: precoCsv > 0 ? precoCsv : null,
    calculado: precoCalc,
  };

  // Override manual da vendedora só vale se aquela fonte tiver preço.
  const overrideValido = priceSourceOverride && precoPorFonte[priceSourceOverride] != null ? priceSourceOverride : null;
  const priceSource = overrideValido ?? selection.source;
  // Durante o carregando, segura o preço (null) até o motor responder.
  const precoSemDesconto = precoCarregando ? null : (priceSource ? precoPorFonte[priceSource] : null);
  const disponivel = precoSemDesconto != null;

  // Aviso de recálculo só quando a fonte mostrada é o cálculo que subiu vs o importado.
  const recalculado = priceSource === 'calculado' && selection.recalculado;
  const precoImportadoAnterior = recalculado ? selection.precoImportadoAnterior : null;
  // Carregando ≠ sem preço: sem o motor ter respondido, o select devolve 'receita' — e o
  // evento tint.sem_preco disparava com motivo FALSO a cada cor selecionada.
  const motivoSemPreco = disponivel || precoCarregando ? null : selection.motivoSemPreco;

  const precoFinal = precoSemDesconto == null
    ? null
    : (discountPct > 0 ? Math.round(precoSemDesconto * (1 - discountPct / 100) * 100) / 100 : precoSemDesconto);

  // Falha de LEITURA (≠ "não existe"): a UI mostra o erro com "tentar de novo" em vez de
  // tela em branco / "base não configurada" / "cor não encontrada".
  const falhaLeitura = skuError || formulasError || globalError || alternativesError;
  const tentarDeNovo = () => {
    if (skuError) void refetchSku();
    if (formulasError) void refetchFormulas();
    if (globalError) void refetchGlobal();
    if (alternativesError) void refetchAlternatives();
    // O preço também: antes só o catálogo voltava e a cor seguia "sem preço até recarregar".
    // Refetch mantém a cor selecionada (a queryKey é a mesma fórmula).
    if (motorFalhou) void refetchPricing();
    if (altPriceError) void refetchAltPrices();
  };

  // ── Telemetria de jornada do balcão (PR de adoção, 2026-10-10) ───────────────────
  // Pergunta que estes eventos respondem: ONDE a vendedora desiste do fluxo do app e volta
  // pro Omie (0 de 171 pedidos com cor nos 90d passaram pela fórmula). Cada evento dispara
  // 1x por transição (deps), nunca por render. O sinal DECISÓRIO de adoção continua sendo o
  // banco (pedido com tint_formula_id ÷ pedido com cor — query em docs/agent/tintometrico.md);
  // isto aqui é o funil, censurável por bloqueador, e assumido como tal.
  useEffect(() => {
    if (open) track('tint.seletor_aberto', { com_busca_inicial: !!initialSearch });
  }, [open, initialSearch]);
  useEffect(() => {
    if (open && !loadingSku && !skuError && skuId === null) track('tint.base_nao_configurada');
  }, [open, loadingSku, skuError, skuId]);
  useEffect(() => {
    if (open && falhaLeitura) track('tint.falha_leitura');
  }, [open, falhaLeitura]);
  useEffect(() => {
    if (colorNotFoundInBase && !loadingGlobalColors && !globalError) {
      track('tint.cor_nao_encontrada_na_base', {
        cor_existe_no_catalogo: globalColorExists,
        outras_bases: globalColorMatches.length,
      });
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps -- 1x por busca concluída
  }, [colorNotFoundInBase, loadingGlobalColors, globalError, debouncedSearch]);
  useEffect(() => {
    if (selectedFormula && motivoSemPreco) track('tint.sem_preco', { motivo: motivoSemPreco });
  }, [selectedFormula?.id, motivoSemPreco]); // eslint-disable-line react-hooks/exhaustive-deps

  const onSearchChange = (value: string) => {
    setSearch(value);
    setSelectedFormula(null);
    setPriceSourceOverride(null);
    setAltPriceSourceOverrides({});
  };

  return {
    search,
    // Texto digitado == texto já buscado (debounce assentou): o Enter só seleciona aí.
    buscaEstavel: search === debouncedSearch,
    onSearchChange,
    loadingSku,
    skuId,
    formulas,
    loadingFormulas,
    colorNotFoundInBase,
    globalColorMatches,
    globalColorExists,
    loadingGlobalColors,
    selectedFormula,
    setSelectedFormula,
    lastPracticedPrice,
    loadingLastPrice,
    alternatives,
    loadingAlternatives,
    altPriceMap,
    altPriceLoading,
    altPriceError,
    falhaLeitura,
    skuError,
    tentarDeNovo,
    discountPct,
    setDiscountPct,
    altDiscounts,
    setAltDiscounts,
    syncDiscount,
    setSyncDiscount,
    priceSource,
    setPriceSourceOverride,
    altPriceSourceOverrides,
    setAltPriceSourceOverride,
    precoCsv,
    precoCalc,
    precoCliente,
    custoCorantes,
    precoSemDesconto,
    precoFinal,
    disponivel,
    precoCarregando,
    recalculado,
    precoImportadoAnterior,
    motivoSemPreco,
  };
}
