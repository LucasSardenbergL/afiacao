import { useState, useEffect, useCallback, useMemo, useRef } from 'react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { lerContatoNovoPedido, lerPerfilContato } from '@/lib/contato-cliente';
import { useAuth } from '@/contexts/AuthContext';
import { toast } from 'sonner';
import { condicoesComParcelaRetirada } from './unifiedOrder/parcela-manual';
import { dataEntregaJaPassou } from '@/components/unified-order/dias-entrega';
import { OmieServico } from '@/services/omieService';
import { usePricingEngine } from '@/hooks/usePricingEngine';
import { usePriceHistory } from '@/hooks/usePriceHistory';
import { useCart } from '@/hooks/unifiedOrder/useCart';
import { nascerItemProduto } from '@/hooks/unifiedOrder/nascimento-item';
import { bloqueioDePrecoNoFechamento } from '@/hooks/unifiedOrder/precos-praticados';
import type { SensorFunilPedido } from '@/hooks/unifiedOrder/sensor-funil';
import { codigoObenDoBuscarCliente } from '@/hooks/unifiedOrder/codigo-oben-busca';
import { useCustomerSelection } from '@/hooks/unifiedOrder/useCustomerSelection';
import { useProductCatalog } from '@/hooks/unifiedOrder/useProductCatalog';
import { useClienteTier, useTierPrecoConfig } from '@/hooks/useClienteTier';
import { precoDeNascimento } from '@/lib/pricing/precoDeNascimento';
import { mensagemBloqueioVendedor } from '@/hooks/unifiedOrder/validacao-vendedor';
import { mensagemBloqueioCadastro } from '@/hooks/unifiedOrder/cadastro-cliente';
import { submitOrder as submitOrderService, submitQuote as submitQuoteService, mensagemOrcamentoParcial, carrinhoAposOrcamentoParcial } from '@/services/orderSubmission';
import type { LastOrderDataShape, BloqueioCreditoPedido, BloqueioAtpPedido } from '@/services/orderSubmission';
import type { ContaPedido, PrazoDecisaoEstado, PrazoDecisaoPorConta } from '@/services/orderSubmission/prazoDecisao';
import { track } from '@/lib/analytics';
import type { RecommendationItem } from '@/hooks/useRecommendationEngine';
import { DeliveryOption } from '@/types';
import type { AIOrderResult, AICustomerMatch } from '@/components/UnifiedAIAssistant';
import type { RelatorioAdicaoIA } from '@/components/unifiedAI/types';
import { aplicarAdicaoIA, planejarAdicaoIA, relatorioTudoDescartado } from '@/hooks/unifiedOrder/adicao-ia';
import type { IdentifiedItem } from '@/components/VoiceServiceInput';
import { logger } from '@/lib/logger';
import { maskDocument } from '@/lib/format';
import { buildOmieCustomer, mapeamentoObenUnico } from '@/lib/unified-order/build-omie-customer';
import {
  decidirEnvelopeNaLista, passoDoEnvelope, envelopeDoCliente, envelopeDoRascunho as envelopeDoRascunhoNaLista, carrinhoEhEnvioPendente, itensDaFingerprintDoCarrinho, type CheckoutEnvelope,
  lerEnvelopesDoDisco, gravarEnvelopeNoDisco as persistCheckoutEnv, removerEnvelopeDoDisco, envioJaProtegidoNoDisco,
} from '@/services/orderSubmission/checkout-envelope';
import { reciboPorContaNoFront } from '@/lib/pedido/recibo-por-conta-gate';
import { executarComTravaDeEnvio, protegerDuranteEnvio } from '@/services/orderSubmission/travaEnvio';
import { resolveBridgeMetadata } from '@/services/orderSubmission/origem';
import { avisoDoAnteriorNoOmie, gravarVistosDepoisDeMostrar, PASSO_ANTERIOR_NO_OMIE } from '@/services/orderSubmission/recibo/fluxo';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { chaveDocumentoParaBusca } from '@/lib/omie/documento-cliente';
import {
  lerRespostaFormas,
  condicoesDoClienteIndisponiveis,
  condicoesBloqueantesDoCarrinho,
  mensagemCondicoesIndisponiveis,
  type EstadoFormasPagamento,
  type EstadoFormasUI,
} from '@/services/orderSubmission/formasDegradacao';

// A5 (rodada 2): aviso único quando algo tenta mudar o carrinho com envio em voo.
function avisarCarrinhoTravado() {
  toast.info('Aguarde o envio terminar para mudar o carrinho.');
}

// Re-export shared types for backwards compatibility
export type {
  ProductAccount,
  Product,
  ProductCartItem,
  UserTool,
  ServiceCartItem,
  CartItem,
  OmieCustomer,
  FormaPagamento,
  CompanyProfile,
  AddressData,
  ToolCategory,
} from '@/hooks/unifiedOrder/types';

import type {
  Product,
  ProductAccount,
  ProductCartItem,
  ServiceCartItem,
  CartItem,
  OmieCustomer,
  CompanyProfile,
  ToolCategory,
  UserTool,
} from '@/hooks/unifiedOrder/types';

/** B9: o toast fixo do aviso "pedido anterior no Omie" — um id para não empilhar e para fechar no envio. */
const TOAST_ANTERIOR_NO_OMIE = 'recibo-anterior-no-omie';

export const PAYMENT_OPTIONS = [
  { id: 'a_vista', label: 'À vista', description: 'PIX ou pagamento presencial na entrega/retirada' },
  { id: '30dd', label: '30 dias', description: 'Vencimento em 30 dias' },
  { id: '30_60dd', label: '30/60 dias', description: '2 parcelas: 30 e 60 dias' },
  { id: '30_60_90dd', label: '30/60/90 dias', description: '3 parcelas: 30, 60 e 90 dias' },
  { id: '28dd', label: '28 dias', description: 'Vencimento em 28 dias' },
  { id: '28_56dd', label: '28/56 dias', description: '2 parcelas: 28 e 56 dias' },
  { id: '28_56_84dd', label: '28/56/84 dias', description: '3 parcelas: 28, 56 e 84 dias' },
] as const;

export const fmt = (v: number) => v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' });
export const getToolName = (t: UserTool) => t.generated_name || t.custom_name || t.tool_categories?.name || 'Ferramenta';

export function useUnifiedOrder() {
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const { user, isStaff, loading: authLoading } = useAuth();

  // Company profiles (printing) — react-query, 1h stale
  const { data: companyProfiles = {} } = useQuery({
    queryKey: ['company-profiles'],
    staleTime: 60 * 60 * 1000,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('company_profiles')
        .select('account, legal_name, cnpj, phone, address');
      if (error) throw error;
      const map: Record<string, CompanyProfile> = {};
      for (const row of data || []) map[row.account] = row as CompanyProfile;
      return map;
    },
  });

  // Product catalog state lives in useProductCatalog hook (declared after customer selection below)

  const queryClient = useQueryClient();

  // Afiação (userTools/loadingTools agora vêm do useQuery declarado após customerSel)
  const [addToolDialogOpen, setAddToolDialogOpen] = useState(false);
  const [creatingLocalProfile, setCreatingLocalProfile] = useState(false);

  // Serviços Colacor — react-query, 5min stale (staff e customer usam)
  const { data: servicos = [], isLoading: loadingServicos } = useQuery<OmieServico[]>({
    queryKey: ['servicos-colacor'],
    staleTime: 5 * 60 * 1000,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('omie_servicos')
        .select('omie_codigo_servico, omie_codigo_integracao, descricao')
        .eq('inativo', false)
        .order('descricao');
      if (error) throw error;
      return (data || []).map((s) => ({
        omie_codigo_servico: s.omie_codigo_servico,
        omie_codigo_integracao: s.omie_codigo_integracao || '',
        descricao: s.descricao,
        codigo_lc116: '', codigo_servico_municipio: '',
        valor_unitario: 0, unidade: 'UN',
      }));
    },
  });

  // Tool categories — react-query, 30min stale
  const { data: toolCategories = [] } = useQuery<ToolCategory[]>({
    queryKey: ['tool-categories'],
    staleTime: 30 * 60 * 1000,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('tool_categories')
        .select('id, name, description, suggested_interval_days')
        .order('name');
      if (error) throw error;
      return (data || []) as ToolCategory[];
    },
  });

  // Payment (forms list & method) — react-query por conta, 10min stale, só staff.
  // A query carrega o ENVELOPE inteiro (formas + degradação declarada pelo edge #1597), não
  // só `formas`: ler só a lista devolve 8 condições genéricas indistinguíveis das reais do
  // cliente (money-path §7 — a correção do edge só termina na tela).
  const formasQueryFn = (account: ProductAccount) => async (): Promise<EstadoFormasPagamento> => {
    const { data, error } = await supabase.functions.invoke('omie-vendas-sync', {
      body: { action: 'listar_formas_pagamento', account },
    });
    if (error) throw error;
    return lerRespostaFormas(data);
  };
  const obenFormasQuery = useQuery<EstadoFormasPagamento>({
    queryKey: ['formas-pagamento', 'oben'],
    enabled: isStaff,
    staleTime: 10 * 60 * 1000,
    queryFn: formasQueryFn('oben'),
  });
  const colacorFormasQuery = useQuery<EstadoFormasPagamento>({
    queryKey: ['formas-pagamento', 'colacor'],
    enabled: isStaff,
    staleTime: 10 * 60 * 1000,
    queryFn: formasQueryFn('colacor'),
  });
  // useMemo estabiliza a referência: `|| []` criava um array novo a cada render,
  // invalidando os useMemo/useCallback que dependem destes (sortedFormas*, submit).
  const formasPagamentoOben = useMemo(() => obenFormasQuery.data?.formas || [], [obenFormasQuery.data]);
  const formasPagamentoColacor = useMemo(() => colacorFormasQuery.data?.formas || [], [colacorFormasQuery.data]);
  const loadingFormas = obenFormasQuery.isLoading || colacorFormasQuery.isLoading;
  // Recarrega as DUAS contas: o vendedor não sabe (nem precisa saber) qual delas degradou.
  const recarregarFormas = useCallback(() => {
    void obenFormasQuery.refetch();
    void colacorFormasQuery.refetch();
  }, [obenFormasQuery, colacorFormasQuery]);

  const [ordemCompra, setOrdemCompra] = useState<string>('');
  const [afiacaoPaymentMethod, setAfiacaoPaymentMethod] = useState<string>('a_vista');

  // Delivery
  const [deliveryOption, setDeliveryOption] = useState<DeliveryOption>('coleta_entrega');
  const [selectedTimeSlot, setSelectedTimeSlot] = useState<string>('');
  const [showAddressOptions, setShowAddressOptions] = useState(false);

  // Cart state lives in useCart hook (declared after pricing helpers below)
  const [notes, setNotes] = useState('');
  const [submitting, setSubmitting] = useState(false);
  // Guard re-entrante do submit por REF (não state): double-tap entre o clique
  // e o re-render do disabled veria a MESMA closure com submitting=false e
  // dispararia 2 fluxos completos (= 2 PVs cobrados no Omie).
  const submittingRef = useRef(false);
  // A6 (rodada 2): desfecho do ÚLTIMO envio (allConfirmed). Pendência de ERP não é "sucesso".
  const [ultimoEnvioConfirmado, setUltimoEnvioConfirmado] = useState(false);
  // activeTab moved into useCart hook below
  const [readyByDate, setReadyByDate] = useState<string>('');
  const [defaultProductionAssigneeId, setDefaultProductionAssigneeId] = useState<string | null>(null);

  // Load default production assignee (configured via Governance > Settings).
  // Used to attribute auto-created Colacor production orders.
  useEffect(() => {
    let cancelled = false;
    (async () => {
      const { data } = await supabase.rpc('get_default_production_assignee');
      if (!cancelled) setDefaultProductionAssigneeId((data as string | null) || null);
    })();
    return () => { cancelled = true; };
  }, []);
  
  // Order success dialog
  const [orderSuccessOpen, setOrderSuccessOpen] = useState(false);
  const [lastOrderData, setLastOrderData] = useState<LastOrderDataShape | null>(null);
  // Contas travadas pela trava de crédito no ÚLTIMO envio (Fase 2) — alimenta o
  // painel de bloqueio do dialog de resultado e o fluxo de exceção.
  const [bloqueiosCredito, setBloqueiosCredito] = useState<BloqueioCreditoPedido[]>([]);
  // ATP fase 2: recusa de estoque do envio corrente → painel de backorder explícito.
  const [bloqueioAtp, setBloqueioAtp] = useState<BloqueioAtpPedido | null>(null);

  // Pricing engine (calc-only, no customer dependency)
  const { loadDefaultPrices, calculatePrice } = usePricingEngine();

  // Customer selection (search, selection, prices, parcelas, addresses, history, vendedor validation)
  const customerSel = useCustomerSelection({
    onLocalUserResolved: () => { /* user-tools is auto-loaded via useQuery */ },
    reloadPriceHistory: () => { loadPriceHistory(); },
  });
  const {
    customerSearch, setCustomerSearch,
    customers, searchingCustomers, customerSearchFalhou, tentarBuscaDeNovo,
    selectedCustomer, setSelectedCustomer,
    loadingCustomer,
    customerUserId, setCustomerUserId,
    requiresPo,
    customerPricesOben,
    customerPricesColacor,
    customerPriceDatesOben,
    customerPriceDatesColacor,
    selectedParcelaOben, setSelectedParcelaOben,
    selectedParcelaColacor, setSelectedParcelaColacor,
    parcelasManuaisDaSelecao,
    customerParcelaRankingOben,
    customerParcelaRankingColacor,
    addresses,
    selectedAddress, setSelectedAddress,
    customerPurchaseHistory,
    vendedorDivergencias, validatingVendedor, estadoVendedor,
    estadoCadastro,
    selectCustomer, clearCustomer: clearCustomerInternal,
    waitForAccountEnsure, tokenDaSelecao,
    precosPraticados, precoTabelaConfirmado, recarregandoPrecos,
    tentarPrecosPraticadosDeNovo, confirmarPrecoDeTabela, desfazerConfirmacaoDoPadrao,
  } = customerSel;

  // User tools (afiação) — react-query, 2min stale; auto-loads quando customerUserId muda
  const { data: userTools = [], isLoading: loadingTools } = useQuery<UserTool[]>({
    queryKey: ['user-tools', customerUserId],
    enabled: !!customerUserId,
    staleTime: 2 * 60 * 1000,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('user_tools')
        .select('id, tool_category_id, generated_name, custom_name, quantity, specifications, tool_categories(name)')
        .eq('user_id', customerUserId!)
        .order('created_at', { ascending: false });
      if (error) throw error;
      return (data || []) as UserTool[];
    },
  });

  // Backward-compat: forces a refresh of the user-tools query (used by AddToolDialog onToolAdded)
  const loadUserTools = useCallback((_userId?: string) => {
    queryClient.invalidateQueries({ queryKey: ['user-tools'] });
  }, [queryClient]);

  // Pricing history (depends on customerUserId from above)
  const { loadPriceHistory, getLastPrice } = usePriceHistory(customerUserId || undefined);

  // Tier do cliente (por conta) + multiplicador de partida — alimentam a precedência
  // de NASCIMENTO do preço (precoPartida). Falha/ausência → null → comportamento vigente.
  const { data: tierPorConta, isLoading: tierLoading } = useClienteTier(customerUserId);
  const { data: multConfig, isLoading: configLoading } = useTierPrecoConfig();
  // Enquanto tier/config carregam, o preço de partida ainda não é FIRME (adicionar antes
  // faria o item tier C nascer sem o mult, não-determinístico — Codex P1). O wizard gateia
  // o ADD por este sinal. Só espera de fato quando há cliente (tier depende dele).
  const precoPartidaLoading = configLoading || (!!customerUserId && tierLoading);

  // Pricing helpers (defined here so useCart can depend on them)
  const getProductPrice = useCallback((product: Product): number => {
    // Mesma decisão que a edição de pedido usa (src/lib/pricing/precoDeNascimento.ts). `null` = sem
    // praticado e sem tabela positiva: devolve a tabela como sempre (o carrinho trata ≤ 0).
    return precoDeNascimento(product, {
      precos: { oben: customerPricesOben, colacor: customerPricesColacor },
      datas: { oben: customerPriceDatesOben, colacor: customerPriceDatesColacor },
      tierPorConta,
      multConfig,
    }, new Date()) ?? product.valor_unitario;
  }, [
    customerPricesOben, customerPricesColacor,
    customerPriceDatesOben, customerPriceDatesColacor,
    tierPorConta, multConfig,
  ]);

  const getServicePrice = useCallback((item: ServiceCartItem): number | null => {
    const serviceType = item.servico?.descricao || '';
    const lastPrice = getLastPrice(item.userTool.id, serviceType);
    if (lastPrice !== null) return lastPrice;
    const specs = item.userTool.specifications as Record<string, string> | null;
    return calculatePrice({ tool_category_id: item.userTool.tool_category_id, specifications: specs });
  }, [getLastPrice, calculatePrice]);

  // Cart hook — encapsulates cart state, derived items, totals, and actions
  const cartHook = useCart({ getProductPrice, getServicePrice, servicos });
  const {
    cart, setCart,
    tintPendingProduct, setTintPendingProduct,
    activeTab, setActiveTab,
    productItems, obenProductItems, colacorProductItems, serviceItems, cartProductIds,
    volumesOben, volumesColacor,
    obenSubtotal, colacorProdSubtotal, serviceSubtotal, serviceSubtotalExibicao, totalEstimated,
    addProductToCart: addProductToCartBruto, addTintProductToCart: addTintProductToCartBruto,
    addServiceToCart: addServiceToCartBruto,
    updateServiceServico: updateServiceServicoBruto, updateServiceNotes: updateServiceNotesBruto,
    updateServicePhotos: updateServicePhotosBruto,
    updateQuantity: updateQuantityBruto, updateProductPrice: updateProductPriceBruto,
    updateTintDiscount: updateTintDiscountBruto, aplicarDescontoCores: aplicarDescontoCoresBruto,
    removeFromCart: removeFromCartBruto, clearCart,
  } = cartHook;
  // #4413 (Codex r5 do PR 2): o carrinho de AGORA, para quem espera uma resposta lenta (a seleção da IA).
  const carrinhoRef = useRef(cart);
  useEffect(() => { carrinhoRef.current = cart; }, [cart]);
  // A base tintométrica em preparação (diálogo de cor aberto) também é do pedido de agora (Codex r6 do PR 2).
  const tintaPendenteRef = useRef(tintPendingProduct);
  useEffect(() => { tintaPendenteRef.current = tintPendingProduct; }, [tintPendingProduct]);
  // A5 (rodada 2): com envio em voo, mudar o carrinho era perdido — o sucesso faz clearCart() e a
  // edição posterior sumia sem aviso. Ponto ÚNICO: todo mutador que a tela (e os handlers de IA/voz/
  // recomendação abaixo) usam passa por aqui; `clearCart`/`setCart` internos ficam de fora de propósito.
  const mutadoresDoCarrinho = useMemo(() => protegerDuranteEnvio(submittingRef, {
    addProductToCart: addProductToCartBruto, addTintProductToCart: addTintProductToCartBruto,
    addServiceToCart: addServiceToCartBruto,
    updateServiceServico: updateServiceServicoBruto, updateServiceNotes: updateServiceNotesBruto,
    updateServicePhotos: updateServicePhotosBruto,
    updateQuantity: updateQuantityBruto, updateProductPrice: updateProductPriceBruto,
    updateTintDiscount: updateTintDiscountBruto, aplicarDescontoCores: aplicarDescontoCoresBruto,
    removeFromCart: removeFromCartBruto,
  }, avisarCarrinhoTravado), [
    addProductToCartBruto, addTintProductToCartBruto, addServiceToCartBruto,
    updateServiceServicoBruto, updateServiceNotesBruto, updateServicePhotosBruto,
    updateQuantityBruto, updateProductPriceBruto, updateTintDiscountBruto,
    aplicarDescontoCoresBruto, removeFromCartBruto,
  ]);
  const {
    addProductToCart, addTintProductToCart, addServiceToCart,
    updateServiceServico, updateServiceNotes, updateServicePhotos,
    updateQuantity, updateProductPrice, updateTintDiscount, aplicarDescontoCores, removeFromCart,
  } = mutadoresDoCarrinho;

  // Product catalog (Oben + Colacor) — só carrega para staff
  const catalog = useProductCatalog({
    enabled: isStaff,
    customerPricesOben,
    customerPricesColacor,
    customerPurchaseHistory,
  });
  const {
    obenProducts, colacorProducts,
    loadingObenProducts, loadingColacorProducts,
    estadoCatalogoOben, estadoCatalogoColacor, tentarCatalogoDeNovo,
    productSearch, setProductSearch,
    filteredObenProducts, filteredColacorProducts,
  } = catalog;

  // Reprecificação da FRONTEIRA (Codex P1-A): um item de produto comum pode nascer ANTES de
  // tier/mult firmarem — por QUALQUER via (lista, IA, recomendação, deep-link), não só a lista.
  // Quando o preço de partida fica firme, corrige os itens que o vendedor NÃO editou
  // (unit_price === precoNascimento). Idempotente: roda sobre a TABELA (getProductPrice), nunca
  // sobre o preço já no carrinho — se já está certo, devolve o mesmo valor e nada muda. Tint fica
  // de fora (precoNascimento ausente). O item da IA ENTRA desde 2026-09-30: ele nasce pela mesma
  // `nascerItemProduto` da lista (a IA deixou de fixar preço).
  // #4413 (Codex r1/r2 do PR 2): o item que entra DEPOIS de o preço firmar (rascunho restaurado, "Repetir
  // pedido" pela closure velha) trazia o preço provisório da tabela — a reprecificação já tinha rodado com
  // o carrinho vazio. Roda de novo a cada mudança do carrinho (idempotente: sem mudança, devolve `prev`).
  const catalogoPorId = useMemo(
    () => new Map<string, Product>([...obenProducts, ...colacorProducts].map(p => [p.id, p as Product])),
    [obenProducts, colacorProducts],
  );
  useEffect(() => {
    if (precoPartidaLoading) return;
    setCart(prev => {
      // P0-5 (follow-up Codex do #4271): o carrinho do envio pendente é CONGELADO — o reenvio tem de
      // sair idêntico (mesma fp → mesmo checkoutId → o servidor deduplica). Reprecificar viraria
      // `conflict`, e a saída (limpar o cliente) apagaria o envelope → 2º PV.
      // Olha TODOS os envelopes (memória + disco), não só o do cliente: durante a (re)seleção o titular
      // fica nulo e o envelope "do cliente" some por um instante — a trava não pode piscar ali.
      const itensAgora = itensDaFingerprintDoCarrinho(prev);
      if ([checkoutEnvRef.current, ...lerEnvelopesDoDisco()].some(e => carrinhoEhEnvioPendente(e, itensAgora))) return prev;
      let mudou = false;
      const next = prev.map(c => {
        if (c.type !== 'product') return c;
        const p = c as ProductCartItem;
        if (p.tint_formula_id || p.precoNascimento == null) return c;
        if (p.unit_price !== p.precoNascimento) return c; // vendedor editou → não toca
        // O preço sai do produto do CATÁLOGO: o `product` do rascunho restaurado traz a tabela antiga (Codex
        // r3 do PR 2). Fora do catálogo carregado, não mexe — a trava do envio barra a linha.
        const atual = catalogoPorId.get(p.product.id);
        if (!atual) return c;
        const novo = getProductPrice(atual);
        if (novo === p.unit_price) return c;
        mudou = true;
        return { ...p, unit_price: novo, precoNascimento: novo };
      });
      return mudou ? next : prev;
    });
  }, [precoPartidaLoading, getProductPrice, setCart, cart, catalogoPorId]);

  // #4413: a entrada da trava de preço do fechamento (envio novo e orçamento) — um objeto só, para os dois
  // caminhos não divergirem.
  const entradaDaTravaDePreco = useMemo(() => ({
    praticados: precosPraticados,
    tabelaConfirmada: precoTabelaConfirmado,
    precoCarregando: precoPartidaLoading,
    itens: cart.filter((c): c is ProductCartItem => c.type === 'product'),
    catalogo: [...catalogoPorId.values()],
    precoVigente: getProductPrice,
  }), [precosPraticados, precoTabelaConfirmado, precoPartidaLoading, cart, catalogoPorId, getProductPrice]);

  // Idempotência: envelope {checkout_id, fingerprint, committed} durável (refresh).
  // A fp amarra o checkout ao pedido; reseta só no clearCustomer e no sucesso TOTAL.
  // Envelope por TITULAR (r3 do Codex no #4271) + P0-6 (multi-aba): o disco guarda um envelope por
  // envio pendente; este ref é o DO CLIENTE NA TELA, relido do disco (compartilhado entre abas) a cada
  // troca de identidade e a cada envio — nunca só na montagem.
  const checkoutEnvRef = useRef<CheckoutEnvelope | null>(null);
  const [, setVersaoEnvelope] = useState(0);
  const sincronizarEnvelope = useCallback((): CheckoutEnvelope | null => {
    if (submittingRef.current) return checkoutEnvRef.current; // o envio em voo é dono do ref
    const antes = checkoutEnvRef.current;
    checkoutEnvRef.current = selectedCustomer
      ? envelopeDoCliente(lerEnvelopesDoDisco(), {
          customerUserId,
          localUserId: selectedCustomer.local_user_id,
          codigoCliente: selectedCustomer.codigo_cliente,
        })
      : null;
    const depois = checkoutEnvRef.current;
    if (antes?.checkoutId !== depois?.checkoutId || antes?.committed !== depois?.committed) setVersaoEnvelope(v => v + 1);
    return depois;
  }, [selectedCustomer, customerUserId]);
  useEffect(() => { sincronizarEnvelope(); }, [sincronizarEnvelope]);

  // Frente B (PR1): o que o aviso de prazo mostrou por conta (congelado na tela). Ref, não state:
  // só o ENVIO lê, e a tela já re-renderiza pelo próprio componente. Zera ao trocar/limpar cliente.
  const prazoDecisaoRef = useRef<PrazoDecisaoPorConta>({});
  const registrarEstadoPrazo = useCallback((conta: ContaPedido, estado: PrazoDecisaoEstado | null) => {
    if (estado) prazoDecisaoRef.current = { ...prazoDecisaoRef.current, [conta]: estado };
    else {
      const { [conta]: _descartado, ...resto } = prazoDecisaoRef.current;
      prazoDecisaoRef.current = resto;
    }
  }, []);
  // Invalida POR CONTA: resolver o código da Colacor não pode apagar a decisão já publicada da Oben (Codex P2 #7).
  useEffect(() => { const { oben: _o, ...resto } = prazoDecisaoRef.current; prazoDecisaoRef.current = resto; }, [selectedCustomer?.codigo_cliente]);
  useEffect(() => { const { colacor: _c, ...resto } = prazoDecisaoRef.current; prazoDecisaoRef.current = resto; }, [selectedCustomer?.codigo_cliente_colacor]);

  // Wrap clearCustomer to also clear cart + ordem de compra
  // Retorna false quando BARRADA: com envio/orçamento em voo, a troca apagaria o envelope antes de
  // `aoConfirmarOsAfiacao` carimbar a OS e a resposta atrasada ressuscitaria o rascunho (Codex P1).
  // `preservarEnvioPendente` (Codex r2 do #4271): a página está com o restore ESPERANDO o cliente do
  // rascunho e a seleção é a errada — o carrinho está vazio, não há nada deste cliente a descartar, e
  // o envelope é do envio pendente do OUTRO. Só a seleção sai; envelope (e rascunho) ficam.
  const clearCustomer = useCallback((opcoes?: { preservarEnvioPendente?: boolean }): boolean => {
    if (submittingRef.current) { avisarCarrinhoTravado(); return false; }
    prazoDecisaoRef.current = {};
    clearCustomerInternal();
    setCart([]);
    // B2 (Codex P2): trocar de cliente leva junto os campos DO pedido — antes só a OC era limpa.
    setOrdemCompra(''); setNotes(''); setReadyByDate(''); setSelectedTimeSlot('');
    if (opcoes?.preservarEnvioPendente) return true;
    // Só o envelope DESTE cliente (o que a confirmação de troca avisou): o de outro cliente e o que
    // outra aba criou depois do aviso ficam.
    const envDoCliente = checkoutEnvRef.current;
    checkoutEnvRef.current = null;
    if (envDoCliente) removerEnvelopeDoDisco(envDoCliente.checkoutId);
    // user-tools cache é invalidado dentro de clearCustomerInternal
    // O RASCUNHO em disco é apagado pela página (onClearCustomer) — mesmo ciclo do envelope.
    return true;
  }, [clearCustomerInternal, setCart]);

  // Ciclo único envelope × rascunho: a página pergunta antes de descartar o rascunho e, se a
  // vendedora confirmar, zera o envelope junto (o próximo pedido igual é NOVO, não "já enviado").
  // O envelope do cliente DO RASCUNHO (o diálogo abre antes de haver cliente na tela) — regra no service.
  const envelopeDoRascunho = useCallback(
    (r: Parameters<typeof envelopeDoRascunhoNaLista>[1]) => envelopeDoRascunhoNaLista(lerEnvelopesDoDisco(), r),
    [],
  );
  // A página registra aqui o rascunho (vale também para os reenvios do ATP, que chamam submitOrder
  // por dentro). `aoComprometer`: o envelope acabou de ser gravado → grava o rascunho EXATO do envio,
  // sem esperar o debounce. `aoConfirmarTudo`: sucesso TOTAL → apaga o rascunho antes de qualquer UI,
  // mesmo com a página já desmontada (navegou durante o envio) — Codex P1.
  const cicloRascunhoRef = useRef<{ aoComprometer?: () => void; aoConfirmarTudo?: () => void }>({});
  // Sensor do funil (PR 9.1): a página registra aqui o emissor do ledger; o envio só o avisa.
  const sensorEnvioRef = useRef<SensorFunilPedido | null>(null);
  const descartarEnvelope = useCallback((env: CheckoutEnvelope | null) => {
    if (!env) return;
    if (checkoutEnvRef.current?.checkoutId === env.checkoutId) checkoutEnvRef.current = null;
    removerEnvelopeDoDisco(env.checkoutId);
    setVersaoEnvelope(v => v + 1);
  }, []);


  const sortedFormasPagamentoOben = useMemo(() => {
    if (customerParcelaRankingOben.length === 0) return formasPagamentoOben;
    const rankSet = new Set(customerParcelaRankingOben);
    return [...formasPagamentoOben].sort((a, b) => {
      const aR = customerParcelaRankingOben.indexOf(a.codigo);
      const bR = customerParcelaRankingOben.indexOf(b.codigo);
      if (rankSet.has(a.codigo) && !rankSet.has(b.codigo)) return -1;
      if (!rankSet.has(a.codigo) && rankSet.has(b.codigo)) return 1;
      if (rankSet.has(a.codigo) && rankSet.has(b.codigo)) return aR - bR;
      return 0;
    });
  }, [formasPagamentoOben, customerParcelaRankingOben]);

  const sortedFormasPagamentoColacor = useMemo(() => {
    if (customerParcelaRankingColacor.length === 0) return formasPagamentoColacor;
    const rankSet = new Set(customerParcelaRankingColacor);
    return [...formasPagamentoColacor].sort((a, b) => {
      const aR = customerParcelaRankingColacor.indexOf(a.codigo);
      const bR = customerParcelaRankingColacor.indexOf(b.codigo);
      if (rankSet.has(a.codigo) && !rankSet.has(b.codigo)) return -1;
      if (!rankSet.has(a.codigo) && rankSet.has(b.codigo)) return 1;
      if (rankSet.has(a.codigo) && rankSet.has(b.codigo)) return aR - bR;
      return 0;
    });
  }, [formasPagamentoColacor, customerParcelaRankingColacor]);

  // Estado da degradação por conta, já cruzado com o histórico REAL do cliente no Omie
  // (`customerParcelaRanking*` + a parcela pré-selecionada, ambos da action
  // `buscar_ultima_parcela` — fonte INDEPENDENTE desta query, logo não degradam juntas).
  // `condicoesAusentes` não-vazio é a prova positiva de que a lista genérica não serve
  // para ESTE cliente; é o que autoriza o bloqueio do envio (precisão > recall).
  // Follow-up do #4068 (Codex P1): código de parcela PROVADO retirado do Omie no restore do rascunho
  // (lista completa sem ele). Se a sugestão do histórico o trouxer de volta, bloqueia como condição
  // ausente — no botão e no caminho de envio. Por cliente: troca de cliente zera.
  const [parcelasRetiradas, setParcelasRetiradas] = useState<{ oben: string | null; colacor: string | null }>({ oben: null, colacor: null });
  const marcarParcelaRetirada = useCallback((conta: 'oben' | 'colacor', codigo: string) => {
    setParcelasRetiradas(p => ({ ...p, [conta]: codigo }));
  }, []);
  useEffect(() => { setParcelasRetiradas({ oben: null, colacor: null }); }, [selectedCustomer?.codigo_cliente]);

  const estadoFormasOben = useMemo<EstadoFormasUI>(() => {
    const estado = obenFormasQuery.data ?? { formas: [], degradado: false, motivo: null };
    return {
      degradado: estado.degradado,
      motivo: estado.motivo,
      erro: obenFormasQuery.isError,
      condicoesAusentes: condicoesComParcelaRetirada(condicoesDoClienteIndisponiveis(
        estado,
        [selectedParcelaOben, ...customerParcelaRankingOben],
      ), parcelasRetiradas.oben, selectedParcelaOben),
    };
  }, [obenFormasQuery.data, obenFormasQuery.isError, selectedParcelaOben, customerParcelaRankingOben, parcelasRetiradas.oben]);

  const estadoFormasColacor = useMemo<EstadoFormasUI>(() => {
    const estado = colacorFormasQuery.data ?? { formas: [], degradado: false, motivo: null };
    return {
      degradado: estado.degradado,
      motivo: estado.motivo,
      erro: colacorFormasQuery.isError,
      condicoesAusentes: condicoesComParcelaRetirada(condicoesDoClienteIndisponiveis(
        estado,
        [selectedParcelaColacor, ...customerParcelaRankingColacor],
      ), parcelasRetiradas.colacor, selectedParcelaColacor),
    };
  }, [colacorFormasQuery.data, colacorFormasQuery.isError, selectedParcelaColacor, customerParcelaRankingColacor, parcelasRetiradas.colacor]);

  const isCustomerMode = !authLoading && !isStaff;
  // Índice no stepper da página: customer tem só ['Itens','Revisão'] (0/1); staff ['Cliente','Itens','Revisão'].
  const currentStep = isCustomerMode
    ? (cart.length === 0 ? 0 : 1)
    : (!selectedCustomer ? 0 : cart.length === 0 ? 1 : 2);

  // Staff: load default prices (servicos/categorias/formas/companyProfiles agora via react-query)
  useEffect(() => {
    if (isStaff) {
      loadDefaultPrices();
    }
  }, [isStaff, loadDefaultPrices]);

  // Customer: auto-setup own context (skip customer search)
  useEffect(() => {
    if (!isCustomerMode || !user || selectedCustomer) return;
    // servicos/categorias/userTools/addresses agora vêm via react-query automaticamente
    // (basta setar customerUserId que as queries reagem)
    loadDefaultPrices();
    setCustomerUserId(user.id);
    loadPriceHistory();
    // Set a synthetic customer object so the UI considers customer selected
    (async () => {
      try {
        // Onda D: o documento do PRÓPRIO cliente vem pela view (self é sempre visível).
        const [{ data: profile }, contato] = await Promise.all([
          supabase.from('profiles').select('name').eq('user_id', user.id).maybeSingle(),
          lerPerfilContato(user.id),
        ]);
        setSelectedCustomer({
          codigo_cliente: 0,
          razao_social: profile?.name || user.email?.split('@')[0] || 'Cliente',
          nome_fantasia: profile?.name || '',
          cnpj_cpf: contato?.document || '',
          codigo_vendedor: null,
          local_user_id: user.id,
        });
      } catch (err) {
        logger.error('Failed to load customer profile in customer-mode auto-setup', {
          mode: 'customer',
          stage: 'customer_profile_load',
          customerUserId: user.id,
          error: err,
        });
      }
    })();
    // Setup run-once ao entrar em modo cliente: o guard (selectedCustomer) + a natureza
    // mount-on-condition tornam intencional a omissão de loadDefaultPrices/loadPriceHistory/
    // selectedCustomer/setters. Incluí-los re-dispararia o fetch assíncrono de perfil até assentar.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [isCustomerMode, user]);

  // Customer search & selection now live in useCustomerSelection hook
  // loadProductsForAccount + syncStockInBackground now live in useProductCatalog hook
  // loadServicosColacor / loadCategories / loadCompanyProfiles / loadFormasPagamento /
  // loadUserTools / loadAddresses foram migrados para react-query (useQuery) acima.

  // loadAddresses & selectCustomer now live in useCustomerSelection hook

  // Cart actions and pricing helpers (getProductPrice, getServicePrice,
  // addProductToCart, addTintProductToCart, addServiceToCart, updateServiceServico,
  // updateServiceNotes, updateServicePhotos) are now provided by the useCart hook
  // and the pricing-helpers block defined earlier in this hook.


  const getFilteredServicos = (tool: UserTool): OmieServico[] => {
    const categoryName = tool.tool_categories?.name?.toLowerCase().trim();
    if (!categoryName) return [];
    return servicos.filter(s => s.descricao.toLowerCase().includes(categoryName));
  };

  // Voice / Image handlers
  const handleVoiceItemsIdentified = (identifiedItems: IdentifiedItem[]) => {
    // A5: estas vias escrevem direto no setCart — mesma trava dos mutadores protegidos.
    if (submittingRef.current) { avisarCarrinhoTravado(); return; }
    const newItems: ServiceCartItem[] = identifiedItems.map((item) => {
      const tool = userTools.find(t => t.id === item.userToolId);
      const servico = servicos.find(s => s.omie_codigo_servico === item.omie_codigo_servico) || null;
      return {
        type: 'service' as const, userTool: tool!, servico, quantity: item.quantity,
        notes: item.notes, photos: [],
      };
    }).filter(item => item.userTool);

    const filteredNew = newItems.filter(
      newItem => !cart.some(c => c.type === 'service' && (c as ServiceCartItem).userTool.id === newItem.userTool.id)
    );

    if (filteredNew.length === 0) {
      toast.success('Ferramentas já adicionadas', { description: 'Todas as ferramentas identificadas já estão no pedido.' });
      return;
    }
    setCart([...cart, ...filteredNew]);
  };

  const handleImageCategoryIdentified = (categoryId: string) => {
    // A5: estas vias escrevem direto no setCart — mesma trava dos mutadores protegidos.
    if (submittingRef.current) { avisarCarrinhoTravado(); return; }
    const matchingTools = userTools.filter(t => t.tool_category_id === categoryId);
    if (matchingTools.length > 0) {
      let addedCount = 0;
      matchingTools.forEach(tool => {
        if (!cart.some(c => c.type === 'service' && (c as ServiceCartItem).userTool.id === tool.id)) {
          addServiceToCart(tool);
          addedCount++;
        }
      });
      if (addedCount > 0) {
        toast.success('Ferramenta encontrada!', { description: `${addedCount} ferramenta(s) adicionada(s) ao pedido` });
      }
    } else {
      toast.error('Ferramenta não cadastrada', { description: 'Nenhuma ferramenta dessa categoria foi encontrada no cadastro.' });
    }
  };

  // AI Customer handler
  const handleAICustomerSelect = useCallback(async (customer: AICustomerMatch): Promise<number | undefined> => {
    // #4413 (Codex r1 do PR 2): a busca do código no Omie abaixo leva tempo. Se o vendedor escolheu OUTRO
    // cliente nesse meio-tempo, esta seleção (mais velha) não pode atropelar a dele — nem levar o carrinho
    // dele para outro titular.
    const tokenNoClique = tokenDaSelecao();
    // E o carrinho que o vendedor via ao clicar (Codex r5 do PR 2): se ele adicionou itens enquanto a busca
    // demorava (para o cliente que terminou de carregar nesse meio-tempo), selecionar agora levaria essas
    // linhas — com o preço negociado para o outro — ao cliente da IA.
    const carrinhoNoClique = carrinhoRef.current;
    const tintaNoClique = tintaPendenteRef.current;
    // P0-B (item 3): NÃO confiar no codigo_cliente da IA — analyze não emite mais código cross-conta, e
    // mesmo que emitisse seria do espelho parcial (colacor rotulado como oben). A identidade
    // autoritativa é derivada no edge de qualquer forma.
    //
    // [P0-B-bis Fatia 5] O lookup por user_id no espelho `omie_clientes` foi REMOVIDO — e a remoção
    // é NO-OP de comportamento, não uma degradação. Ele filtrava `empresa_omie='oben'`, mas a coluna
    // é `DEFAULT 'colacor' NOT NULL` e nenhum writer jamais a setou: medido em prod (psql-ro,
    // 2026-07-18) são 6909/6909 linhas 'colacor', logo o filtro casava ZERO e `codigoCliente` já
    // saía sempre null daqui. Quem sempre resolveu de verdade é o fallback por documento na API
    // oben, logo abaixo — que continua idêntico.
    let codigoCliente: number | null = null;
    if (customer.cnpj_cpf) {
      try {
        const resposta = await supabase.functions.invoke('omie-vendas-sync', {
          body: { action: 'buscar_cliente', document: customer.cnpj_cpf, account: 'oben' },
        });
        // Contrato aninhado (`cliente.codigo_cliente`); erro do invoke — inclusive
        // OMIE_LOOKUP_DIVERGENTE — mantém o código vazio e o submit segue fail-closed.
        codigoCliente = codigoObenDoBuscarCliente(resposta);
        if (resposta.error) {
          logger.error('Omie customer lookup failed (AI flow)', {
            mode: 'staff',
            stage: 'ai_resolve_customer_omie',
            customerCnpjCpf: maskDocument(customer.cnpj_cpf),
            error: resposta.error,
          });
        }
      } catch (e) {
        logger.error('Failed to resolve customer via Omie (AI flow)', {
          mode: 'staff',
          stage: 'ai_resolve_customer_omie',
          customerCnpjCpf: maskDocument(customer.cnpj_cpf),
          error: e,
        });
      }
    }
    const omieCustomer: OmieCustomer = {
      codigo_cliente: codigoCliente || 0,
      razao_social: customer.razao_social,
      nome_fantasia: customer.nome_fantasia,
      cnpj_cpf: customer.cnpj_cpf,
      codigo_vendedor: null,
      local_user_id: customer.user_id || undefined,
    };
    // #4413 (P0-8): devolve o token da seleção que ESTA chamada abriu — o assistente só passa a valer o
    // resultado para ela se nenhuma outra seleção começou depois. `selectCustomer` carimba o token de
    // forma SÍNCRONA, antes do 1º await, então a leitura logo após a chamada é a dela.
    if (tokenDaSelecao() !== tokenNoClique) return undefined;
    if (carrinhoRef.current !== carrinhoNoClique || tintaPendenteRef.current !== tintaNoClique) {
      toast.info('O pedido mudou enquanto o cliente da IA carregava', { description: 'Confira o cliente e selecione de novo.' });
      return undefined;
    }
    const selecao = selectCustomer(omieCustomer);
    const token = tokenDaSelecao();
    await selecao;
    return token;
  }, [selectCustomer, tokenDaSelecao]);

  // Pré-seleção por user_id (deep-link "Novo pedido" do Customer 360).
  // Busca a identidade (profiles), monta o OmieCustomer e reusa o selectCustomer existente.
  // Falha → toast de aviso (não pré-seleciona; o vendedor escolhe no passo Cliente).
  //
  // [P0-B-bis Fatia 5] O lookup do código no espelho `omie_clientes` foi REMOVIDO. Como no
  // handleAICustomerSelect acima, ele era morto por construção — `.eq('empresa_omie','oben')` casa
  // 0 de 6909 linhas (a coluna é `DEFAULT 'colacor'` e nenhum writer a seta), então `omie` já vinha
  // SEMPRE null e `buildOmieCustomer` já produzia `codigo_cliente: 0`. Passar `null` explicitamente
  // preserva esse comportamento EXATO: sem código oben → codigo_cliente=0 → o preflight do submit
  // bloqueia (fail-closed), e o vendedor resolve o cliente no passo Cliente.
  //
  // ✅ FOLLOW-UP fechado em 2026-12-06: o código Oben vem de `omie_customer_account_map_fresco`
  // (account='oben', por user_id), aceito só com EXATAMENTE 1 linha válida (`mapeamentoObenUnico`). Prova de
  // conta certa: a view filtra `account`, e é a mesma proof que a busca usa no sentido código→user
  // (UNIQUE(código,account); medido em prod: 15.799 users, todos com 1 código Oben). Sem isso, todo
  // "Novo pedido" por atalho travava no preflight com item Oben.
  const selectCustomerByUserId = useCallback(async (userId: string) => {
    if (!userId) return;
    // #4413 (Codex r2 do PR 2): a leitura do perfil leva tempo. Se o vendedor escolheu OUTRO cliente nesse
    // meio-tempo (IA, busca), a pré-seleção atrasada não pode atropelar a escolha dele nem levar o carrinho
    // montado para B. Mesmo padrão do `tokenNoClique` do handleAICustomerSelect.
    const tokenNaChamada = tokenDaSelecao();
    try {
      // Onda D: staff montando pedido PARA o cliente lê o documento pelo contexto `novo_pedido`
      // (fora da carteira grava no ledger); o próprio cliente, pela view.
      const [{ data: identidade }, contato, mapaOben] = await Promise.all([
        supabase.from('profiles').select('razao_social, name').eq('user_id', userId).maybeSingle(),
        lerContatoNovoPedido(userId, userId === user?.id, 'novo_pedido'),
        // 2026-12-06 (follow-up acima, fechado): o código Oben vem da MESMA proof fresca que a busca usa no
        // sentido código→user. Só com exatamente 1 linha válida (mapeamentoObenUnico); erro/0/2+ → null →
        // codigo_cliente=0 → o preflight bloqueia como antes (fail-closed). limit(2) detecta ambiguidade.
        supabase.from('omie_customer_account_map_fresco')
          .select('omie_codigo_cliente, omie_codigo_vendedor')
          .eq('user_id', userId)
          .eq('account', 'oben')
          .limit(2),
      ]);
      if (mapaOben.error) logger.warn('Pré-seleção: mapa Oben ilegível — segue sem código', { stage: 'preselect_oben', error: mapaOben.error });
      const profile = identidade ? { ...identidade, document: contato?.document ?? null } : null;
      const omieCustomer = buildOmieCustomer(userId, profile, mapaOben.error ? null : mapeamentoObenUnico(mapaOben.data));
      if (tokenDaSelecao() !== tokenNaChamada) return;
      if (omieCustomer) await selectCustomer(omieCustomer);
      else toast.warning('Não consegui pré-selecionar o cliente — escolha-o no passo Cliente.');
    } catch (e) {
      // mantém o fluxo manual intacto, mas sem silêncio: o vendedor sabe que precisa escolher o cliente
      logger.warn('Pré-seleção de cliente falhou', { stage: 'preselect', error: e });
      if (tokenDaSelecao() === tokenNaChamada) toast.warning('Não consegui pré-selecionar o cliente — escolha-o no passo Cliente.');
    }
  }, [selectCustomer, tokenDaSelecao, user?.id]);

  // Unified AI handler — PR 3.1 ("IA honesta"): devolve o desfecho de CADA item (o assistente anuncia o
  // que entrou, não o que foi pedido), soma só na linha SEM cor e manda a base tintométrica para a
  // fila de cor (o caller a enfileira). A decisão é pura (unifiedOrder/adicao-ia.ts). A IA NÃO
  // precifica: o item nasce pela MESMA função da lista (nascerItemProduto + getProductPrice).
  const handleUnifiedAIResult = useCallback((result: AIOrderResult): RelatorioAdicaoIA => {
    // A5: estas vias escrevem direto no setCart — mesma trava dos mutadores protegidos.
    if (submittingRef.current) {
      avisarCarrinhoTravado();
      return relatorioTudoDescartado(result, 'o pedido está sendo enviado — tente de novo depois');
    }
    const plano = planejarAdicaoIA({
      carrinho: cart,
      resultado: result,
      catalogo: [...obenProducts, ...colacorProducts] as Product[],
      userTools,
      servicos,
      nascer: (product, quantidade) => nascerItemProduto(product, quantidade, getProductPrice),
    });
    if (plano.novas.length > 0 || plano.somas.size > 0) setCart(prev => aplicarAdicaoIA(prev, plano));
    return plano.relatorio;
  }, [obenProducts, colacorProducts, userTools, servicos, cart, getProductPrice, setCart]);

  // Preço com que um item da IA vai NASCER, pelo id do catálogo — o MESMO getProductPrice que o
  // handleUnifiedAIResult usa. O painel do assistente exibe ESTE número: a tela mostra o preço que o
  // carrinho vai gravar, não um "Preço cliente" vindo da edge (que deixou de mandar preço).
  // null = produto fora do catálogo carregado (o painel não inventa número).
  const precoNascimentoPorId = useCallback((productId: string): number | null => {
    const product = [...obenProducts, ...colacorProducts].find(p => p.id === productId);
    return product ? getProductPrice(product as Product) : null;
  }, [obenProducts, colacorProducts, getProductPrice]);

  // Generic cart actions and subtotals (updateQuantity, updateProductPrice,
  // removeFromCart, obenSubtotal, colacorProdSubtotal, serviceSubtotal,
  // totalEstimated) are provided by the useCart hook above.


  // isProductPreviouslyPurchased, getProductLastOrderDate, filteredObenProducts,
  // filteredColacorProducts now live in useProductCatalog hook (destructured above).


  const availableTools = useMemo(() =>
    userTools.filter(t => !cart.some(c => c.type === 'service' && (c as ServiceCartItem).userTool.id === t.id)),
    [userTools, cart]
  );

  const handleAddRecommendation = useCallback((item: RecommendationItem) => {
    const allProducts = [...obenProducts, ...colacorProducts];
    const product = allProducts.find(p => p.id === item.product_id);
    if (product) addProductToCart(product);
  }, [obenProducts, colacorProducts, addProductToCart]);

  // Create local profile
  const handleStaffAddTool = async () => {
    if (!selectedCustomer) return;
    if (customerUserId) { setAddToolDialogOpen(true); return; }
    // P0-4 (follow-up Codex do #4271): cada `await` abaixo é uma janela em que o vendedor pode trocar
    // de cliente. A resposta atrasada do cliente A não pode gravar o user de A sobre a seleção de B.
    const tokenInicial = tokenDaSelecao();
    const seTrocou = () => tokenDaSelecao() !== tokenInicial;
    setCreatingLocalProfile(true);
    try {
      // #11 (P0-B-bis PR-4): resolve codigo->user_id pela view fresca account=oben. selectedCustomer.codigo_cliente
      // é o código da conta OBEN; buscá-lo no espelho poluído SEM conta pegava o user ERRADO em colisão de código
      // entre contas (Codex P2 — anexa a ferramenta ao cliente errado). A fresca é UNIQUE(omie_codigo_cliente,
      // account) → resolve o user certo; miss (ausente/stale 7d) cai no fallback por documento abaixo (fail-closed).
      const { data: existingMapping } = await supabase
        .from('omie_customer_account_map_fresco').select('user_id')
        .eq('omie_codigo_cliente', selectedCustomer.codigo_cliente).eq('account', 'oben').maybeSingle();
      if (seTrocou()) return;
      // user_id da view é string|null (view nulável); null → trata como miss e cai no fallback por documento.
      if (existingMapping?.user_id) {
        setCustomerUserId(existingMapping.user_id);
        loadUserTools(existingMapping.user_id);
        setAddToolDialogOpen(true);
        return;
      }
      if (selectedCustomer.cnpj_cpf) {
        const docClean = chaveDocumentoParaBusca(selectedCustomer.cnpj_cpf);
        if (docClean) {
          // Onda D: filtro pelo documento na view MASCARADA — fora da carteira é miss e cai no
          // `criar_perfil_local`, que refaz a busca por documento no servidor (sem perfil duplicado).
          const { data: profile } = await supabase
            .from('v_perfil_contato').select('user_id').eq('document', docClean).maybeSingle();
          if (seTrocou()) return;
          if (profile?.user_id) {
            setCustomerUserId(profile.user_id);
            loadUserTools(profile.user_id);
            setAddToolDialogOpen(true);
            return;
          }
        }
      }
      const { data: result, error } = await supabase.functions.invoke('omie-cliente', {
        body: {
          action: 'criar_perfil_local',
          cliente: {
            codigo_cliente: selectedCustomer.codigo_cliente,
            razao_social: selectedCustomer.razao_social,
            nome_fantasia: selectedCustomer.nome_fantasia,
            cnpj_cpf: selectedCustomer.cnpj_cpf,
            codigo_vendedor: selectedCustomer.codigo_vendedor,
          },
        },
      });
      if (seTrocou()) return; // o perfil criado fica no servidor (idempotente por documento); só não carimba B
      if (error) throw error;
      const localUserId = result?.user_id;
      if (!localUserId) throw new Error('Falha ao criar perfil');
      setCustomerUserId(localUserId);
      setSelectedCustomer(prev => prev ? { ...prev, local_user_id: localUserId } : prev);
      toast.success('Perfil criado', { description: 'Agora cadastre as ferramentas.' });
      setAddToolDialogOpen(true);
    } catch (e) {
      if (seTrocou()) return; // erro do cliente anterior não vira toast na tela do cliente novo
      logger.error('Failed to prepare local profile for staff add-tool flow', {
        mode: 'staff',
        stage: 'create_local_profile',
        customerCnpjCpf: maskDocument(selectedCustomer.cnpj_cpf),
        codigoCliente: selectedCustomer.codigo_cliente,
        error: e,
      });
      toast.error('Erro', { description: 'Não foi possível preparar o cadastro.' });
    } finally {
      setCreatingLocalProfile(false);
    }
  };

  // B2 (rodada 2): o pedido gravado leva junto o que é DELE — observação, dia de entrega e OC. Antes só
  // as observações eram limpas; o dia de entrega e a OC vazavam para o próximo pedido do mesmo cliente.
  const limparCamposDoPedido = useCallback(() => {
    setNotes('');
    setReadyByDate('');
    setOrdemCompra('');
    setSelectedTimeSlot(''); // B6 (Codex P2): o horário da coleta é DESTA OS — não vaza para a próxima
    // #4413 (Codex r6 do PR 2): "Usar preço padrão" vale para o pedido gravado, não para o próximo.
    desfazerConfirmacaoDoPadrao();
  }, [desfazerConfirmacaoDoPadrao]);

  // C4 (rodada 2): "Novo pedido" após envio CONFIRMADO. Diferente do "Trocar cliente", NÃO toca a
  // persistência do envelope nem o rascunho: os dois são por USUÁRIO (compartilhados entre abas) e o
  // sucesso desta aba já os zerou — apagar de novo levaria o checkout pendente de OUTRA aba (Codex P1).
  // Fail-closed: envelope vivo aqui = envio não confirmado → não recomeça.
  const iniciarNovoPedido = useCallback((): boolean => {
    if (submittingRef.current) { avisarCarrinhoTravado(); return false; }
    if (checkoutEnvRef.current) return false;
    prazoDecisaoRef.current = {};
    if (!isCustomerMode) clearCustomerInternal();
    setCart([]);
    limparCamposDoPedido();
    // A OS seguinte não herda o prazo nem a modalidade de entrega da anterior (Codex P1).
    setAfiacaoPaymentMethod('a_vista');
    setDeliveryOption('coleta_entrega');
    setProductSearch('');
    setCustomerSearch('');
    return true;
  }, [isCustomerMode, clearCustomerInternal, setCart, limparCamposDoPedido, setProductSearch, setCustomerSearch]);

  // Submit — orchestrates state around the pure submit functions in services/orderSubmission
  // `aoGravar` amarra o RASCUNHO ao desfecho: null = tudo salvo (apagar), lista = carrinho que
  // sobrou após o parcial (gravar na hora). Roda ANTES do navigate — o rascunho não fica para trás.
  // 8.2: o staff só envia (ou salva orçamento) com o cadastro do cliente CONFIRMADO — senão o pedido
  // nascia no nome do VENDEDOR. Os services também barram `customerUserId` nulo fora do autoatendimento.
  // `confirmado` sem id (não deveria existir) conta como não identificado.
  const bloqueioDoCadastro = useCallback((): string | null => {
    if (isCustomerMode) return null;
    const estadoEfetivo = !customerUserId && estadoCadastro === 'confirmado' ? 'indisponivel' : estadoCadastro;
    return mensagemBloqueioCadastro(estadoEfetivo, !!checkoutEnvRef.current?.committed);
  }, [isCustomerMode, customerUserId, estadoCadastro]);

  const submitQuote = useCallback(async (opts?: { aoGravar?: (restante: CartItem[] | null) => void }) => {
    if (!selectedCustomer || cart.length === 0 || !user) return;
    // Ciclo único: com envio de PEDIDO pendente (parcial/bloqueado), o orçamento gravaria outra linha
    // da conta já enviada (convertê-la = 2º PV) e deixaria o envelope órfão (Codex P1). Fail-closed.
    // Relê o disco: o envio pendente de OUTRA aba para este cliente também barra o orçamento.
    sincronizarEnvelope();
    if (checkoutEnvRef.current) {
      toast.error('Há um envio de pedido pendente para este cliente', {
        description: 'Reenvie o pedido pendente ou use "Trocar e limpar" para começar um orçamento novo.',
      });
      return;
    }
    // 8.2: DEPOIS do aviso de pedido pendente (Codex r4 P0-3: antes, o bloqueio do cadastro tapava o aviso).
    const bloqueioCadastroOrc = bloqueioDoCadastro();
    if (bloqueioCadastroOrc) {
      toast.error(bloqueioCadastroOrc);
      return;
    }
    // #4413 (Codex r3 do PR 2): o orçamento GRAVA o preço, e "Converter em pedido" o envia como está — a
    // mesma trava de preço do envio novo, senão o orçamento vira a porta dos fundos do preço provisório.
    const bloqueioPrecoOrc = bloqueioDePrecoNoFechamento(entradaDaTravaDePreco);
    if (bloqueioPrecoOrc) {
      toast.error(bloqueioPrecoOrc.titulo, { description: bloqueioPrecoOrc.descricao });
      return;
    }
    // A3 (rodada 2): mesma trava por REF do submitOrder — o toque duplo gravava 2 orçamentos.
    await executarComTravaDeEnvio(submittingRef, setSubmitting, async () => {
      const result = await submitQuoteService({
        customer: selectedCustomer,
        customerUserId,
        isCustomerMode,
        user,
        cart: { obenProductItems, colacorProductItems },
        subtotals: { oben: obenSubtotal, colacor: colacorProdSubtotal },
        delivery: {
          option: deliveryOption,
          selectedAddress: addresses.find(a => a.id === selectedAddress),
        },
        meta: { notes },
        supabase,
      });
      const pendentes = result.contasPendentes ?? [];
      if (result.success && pendentes.length === 0) {
        toast.success('Orçamento salvo', { description: result.results.join(' | ') });
        opts?.aoGravar?.(null);
        clearCart();
        limparCamposDoPedido();
        navigate('/sales/quotes');
      } else if (result.success) {
        // A4 (rodada 2): orçamento misto com UMA conta falhando não é "salvo". Tira do carrinho só
        // as linhas da conta gravada (reenviar não a duplica) e mantém as pendentes — sem navegar.
        const salvas = result.contasSalvas ?? [];
        opts?.aoGravar?.(carrinhoAposOrcamentoParcial(cart, salvas));
        setCart(prev => carrinhoAposOrcamentoParcial(prev, salvas));
        toast.warning(mensagemOrcamentoParcial([...salvas], pendentes), {
          description: result.errors[0]?.message || 'Falha desconhecida',
        });
      } else {
        toast.error('Erro ao salvar orçamento', {
          description: result.errors[0]?.message || 'Falha desconhecida',
        });
      }
    });
  }, [
    selectedCustomer, user, customerUserId, isCustomerMode, bloqueioDoCadastro, sincronizarEnvelope,
    entradaDaTravaDePreco,
    obenProductItems, colacorProductItems, obenSubtotal, colacorProdSubtotal,
    deliveryOption, addresses, selectedAddress, notes,
    clearCart, limparCamposDoPedido, navigate, setCart, cart,
  ]);

  const submitOrder = useCallback(async (opts?: { atpBackorder?: { autorizado: true; motivo: string } }) => {
    if (!selectedCustomer || cart.length === 0 || !user) return;
    // Sensor do funil (9.1): toda chamada que chega aqui é um envio TENTADO — inclusive as barradas
    // pelas guardas abaixo (cada uma registra a própria falha, classe `validacao_local`).
    const sensor = sensorEnvioRef.current;
    const contasComItens = {
      oben: obenProductItems.length > 0, colacor: colacorProductItems.length > 0, afiacao: serviceItems.length > 0,
    };
    const tentativa = sensor?.envioTentado({
      contas: [contasComItens.oben && 'oben', contasComItens.colacor && 'colacor', contasComItens.afiacao && 'afiacao']
        .filter(Boolean).join('+'),
      atp_override: !!opts?.atpBackorder,
    }) ?? null;
    const falhouLocal = (motivo: string) => {
      if (tentativa) sensor?.envioFalhou(tentativa, 'validacao_local', { motivo });
    };
    // Seleção em andamento: o ensure desta seleção ainda nem foi retido (a ref
    // tem a promise placeholder) — o preflight fail-closed do service já
    // bloquearia, mas barrar aqui dá feedback melhor que o erro do preflight.
    if (loadingCustomer) {
      falhouLocal('cliente_carregando');
      toast.info('Aguarde — ainda carregando os dados do cliente.');
      return;
    }
    // 8.1: vendedor falha FECHADO também no CAMINHO DE ENVIO, não só no `disabled` do botão
    // (atalho, reenvio do ATP e "Enviar agora" da reconexão chegam aqui sem passar pelo botão).
    const bloqueioVendedor = mensagemBloqueioVendedor(estadoVendedor);
    if (bloqueioVendedor) {
      falhouLocal('vendedor');
      toast.error(bloqueioVendedor);
      return;
    }
    const bloqueioCadastro = bloqueioDoCadastro();
    if (bloqueioCadastro) {
      toast.error(bloqueioCadastro);
      return;
    }
    // Guard money-path da condição de pagamento: a listagem do Omie degradou para as 8
    // genéricas E este cliente usa condição que não está entre elas (prova pelo histórico
    // real de pedidos). Enviar gravaria um prazo diferente do combinado — DSO errado, ou
    // rejeição do Omie. Fail-closed no CAMINHO DE ENVIO, não só no `disabled` do botão.
    // Saída do vendedor: "Tentar de novo" (refetch) ou salvar como orçamento, que não
    // grava codigo_parcela.
    const bloqueioFormas = condicoesBloqueantesDoCarrinho([
      { temItens: obenProductItems.length > 0, estado: estadoFormasOben },
      { temItens: colacorProductItems.length > 0, estado: estadoFormasColacor },
    ]);
    if (bloqueioFormas.length > 0) {
      falhouLocal('condicao_pagamento');
      toast.error(mensagemCondicoesIndisponiveis(bloqueioFormas));
      return;
    }
    // Follow-up do #4068 (Codex P2): o seletor limpa a data na virada, mas o timer acorda com folga —
    // o clique logo após a meia-noite gravaria `ready_by_date` de ontem. Confere pelo relógio de agora.
    if (dataEntregaJaPassou(readyByDate)) {
      falhouLocal('dia_vencido');
      setReadyByDate('');
      toast.error('Dia de entrega vencido', { description: 'O dia escolhido já passou. Escolha o dia de novo e envie.' });
      return;
    }
    // A2 (rodada 2): a trava liga e desliga SÓ em executarComTravaDeEnvio — o ramo 'conflict'
    // abaixo fazia `return` sem soltar a ref e todo envio seguinte morria calado.
    await executarComTravaDeEnvio(submittingRef, setSubmitting, async () => {
      // Impressão digital do pedido de produto (oben+colacor) + cliente.
      // Chave ESTÁVEL do cliente (Codex r5 do #4236): o usuário confirmado, com o código Oben e o
      // vínculo da busca como aliases do formato antigo — a mesma seleção não vira `conflict`.
      const fpItems = itensDaFingerprintDoCarrinho([...obenProductItems, ...colacorProductItems]);
      // P0-6: decide sobre o DISCO relido agora (outra aba pode ter comprometido um envio deste cliente
      // depois da montagem) + o envelope em memória que o disco não tem mais (outra aba o removeu): o
      // checkoutId dele ainda é o que o servidor deduplica — ignorá-lo faria `new` → 2º PV.
      const noDisco = lerEnvelopesDoDisco();
      const emMemoria = checkoutEnvRef.current;
      const candidatos = emMemoria && !noDisco.some(e => e.checkoutId === emMemoria.checkoutId) ? [...noDisco, emMemoria] : noDisco;
      const { decision, fingerprint, envelope: doCliente } = decidirEnvelopeNaLista(candidatos, {
        customerUserId,
        localUserId: selectedCustomer.local_user_id,
        codigoCliente: selectedCustomer.codigo_cliente,
      }, fpItems);
      // B8 (P1): pelo recibo, o conflito NÃO barra — reusa o checkoutId do envelope em conflito e o servidor decide
      // (preparar_envio + resolver_recibo). Fora do recibo, a barreira antiga (regra em `passoDoEnvelope`).
      const passo = passoDoEnvelope(decision, reciboPorContaNoFront() && !isCustomerMode);
      const emConflito = passo === 'reusar_em_conflito';
      if (passo === 'barrar') {
        if (checkoutEnvRef.current?.checkoutId !== doCliente?.checkoutId) { checkoutEnvRef.current = doCliente; setVersaoEnvelope(v => v + 1); }
        if (tentativa) sensor?.envioFalhou(tentativa, 'conflito_envelope');
        toast.error('Há um envio pendente para este cliente com outro carrinho', {
          description: 'Reenvie o pedido pendente (mesmo carrinho) ou limpe o cliente para começar um novo.',
        });
        return;
      }
      // #4413 (P0-9 + Codex r2/r3 do PR 2): o envio NOVO só sai com o preço firme (`bloqueioDePrecoNoFechamento`:
      // praticado lido ou padrão confirmado, tier carregado, cada linha não editada no preço vigente do
      // catálogo). Fail-closed no CAMINHO DE ENVIO (atalho e reenvio chegam aqui sem passar pelo botão). O
      // reenvio (`reuse`) fica de fora: ele tem de sair idêntico ao envelope — é o congelamento de propósito.
      // B8: o conflito pelo recibo leva um carrinho EDITADO — a trava vale como no envio novo.
      if (decision === 'new' || emConflito) {
        const bloqueioPreco = bloqueioDePrecoNoFechamento(entradaDaTravaDePreco);
        if (bloqueioPreco) {
          falhouLocal(bloqueioPreco.motivo);
          toast.error(bloqueioPreco.titulo, { description: bloqueioPreco.descricao });
          return;
        }
      }
      // P0-7 (follow-up Codex do #4271): o envelope só protege se estiver no DISCO. Sem a gravação
      // (localStorage cheio/bloqueado), uma recarga no meio do envio perde o checkoutId e o
      // reenvio nasce com outro — 2º PV. Fail-closed: nada sai; a memória volta ao que era.
      const envelopeAnterior = checkoutEnvRef.current;
      if (decision === 'new') {
        // CONGELA a metadata da ponte UMA VEZ, na criação do envelope. Anti-troca-de-cliente:
        // a navegação SPA muda os query params sem remontar o estado do pedido, então uma ligação
        // ENTRANTE de B durante o pedido de A NÃO pode herdar origem/atendimento de A. O helper só
        // aplica a metadata da ligação quando ?customer== o cliente realmente selecionado; o submit
        // lê SEMPRE do envelope abaixo, nunca da URL ao vivo.
        const bridge = resolveBridgeMetadata({
          urlCustomer: searchParams.get('customer'),
          selectedCustomerUserId: customerUserId,
          urlOrigem: searchParams.get('origem'),
          urlAtendimento: searchParams.get('atendimento'),
          isCustomerMode,
        });
        checkoutEnvRef.current = {
          checkoutId: crypto.randomUUID(), fingerprint, committed: true,
          customerUserId: customerUserId ?? null,
          origem: bridge.origem,
          atendimentoId: bridge.atendimentoId,
        };
      } else {
        // reuse (e o conflito pelo recibo, B8): mantém o MESMO checkoutId E a metadata da ponte CONGELADA na criação (não
        // re-capturar da URL — o spread preserva origem/atendimento/customerUserId originais).
        // commit trava a fp (editar o carrinho depois = conflito).
        // A fp passa à chave canônica (migra o envelope do formato antigo, casado por alias) — o
        // mesmo pedido, só a forma da chave muda; o checkoutId é o que dá a idempotência.
        checkoutEnvRef.current = { ...doCliente, fingerprint, committed: true } as CheckoutEnvelope;
      }
      // Reenvio do MESMO envelope que já está no disco (mesmo checkoutId, comprometido): a proteção
      // já existe — barrar aqui só travaria o vendedor (revisão adversarial do PR). Só o envelope
      // NOVO (ou um que o disco não tem) exige a gravação.
      if (!persistCheckoutEnv(checkoutEnvRef.current) && !envioJaProtegidoNoDisco(checkoutEnvRef.current.checkoutId)) {
        checkoutEnvRef.current = envelopeAnterior;
        falhouLocal('envelope_nao_gravado');
        toast.error('Não foi possível proteger o envio contra duplicidade', {
          description: 'O navegador recusou gravar os dados do envio (armazenamento cheio ou bloqueado). Libere espaço ou saia da janela anônima e tente de novo — nada foi enviado.',
        });
        return;
      }
      cicloRascunhoRef.current.aoComprometer?.();
      const checkoutId = checkoutEnvRef.current.checkoutId;
      try {
        // Etapa 3 (spec preco-realtime): a seleção dispara o auto-cadastro em
        // BACKGROUND; o join é AQUI — garante os códigos por-conta antes do
        // envio, sem segurar o spinner da seleção. O retorno é o cliente
        // PÓS-ensure DA SELEÇÃO CORRENTE (token-stamp; null se a retenção é de
        // outra seleção) — a closure de selectedCustomer pode ser a cópia
        // anterior aos códigos criados. O preflight fail-closed do
        // submitOrderService segue como rede pra conta sem identidade.
        const ensuredCustomer = await waitForAccountEnsure();
        const effectiveCustomer = ensuredCustomer ?? selectedCustomer;
        const result = await submitOrderService({
          customer: effectiveCustomer,
          customerUserId,
          user,
          cart: { obenProductItems, colacorProductItems, serviceItems },
          subtotals: { oben: obenSubtotal, colacor: colacorProdSubtotal, service: serviceSubtotal },
          volumes: { oben: volumesOben, colacor: volumesColacor },
          payment: {
            parcelaOben: selectedParcelaOben,
            parcelaColacor: selectedParcelaColacor,
            afiacaoMethod: afiacaoPaymentMethod,
            formasPagamentoOben,
            formasPagamentoColacor,
          },
          delivery: {
            option: deliveryOption,
            selectedAddress: addresses.find(a => a.id === selectedAddress),
            timeSlot: selectedTimeSlot,
          },
          meta: { notes, readyByDate, ordemCompra },
          companyProfiles,
          defaultProductionAssigneeId,
          getServicePrice,
          supabase,
          isCustomerMode,
          checkoutId,
          // Lê do ENVELOPE congelado (nunca da URL ao vivo). Fallback defensivo p/ envelopes
          // legados (criados antes desta fase, sem os campos da ponte).
          origem: checkoutEnvRef.current.origem ?? (isCustomerMode ? 'web_customer' : 'web_staff'),
          atendimentoId: checkoutEnvRef.current.atendimentoId ?? null,
          atpBackorder: opts?.atpBackorder,
          prazoDecisao: prazoDecisaoRef.current,
          // B8 (P1): o service só deixa o envelope em conflito seguir pelo recibo (`legado` volta à barreira antiga).
          envelopeEmConflito: emConflito,
          // A1 (rodada 2): OS de Afiação já confirmada neste envelope → o service NÃO a recria.
          afiacaoJaEnviada: checkoutEnvRef.current.afiacaoOs ?? null,
          aoConfirmarOsAfiacao: (marca) => {
            // Grava na hora (antes do fim do envio): sobrevive a exceção posterior e a refresh.
            // Só no envelope DESTE envio — nunca carimbar um envelope trocado no meio.
            if (checkoutEnvRef.current?.checkoutId !== checkoutId) return;
            checkoutEnvRef.current = { ...checkoutEnvRef.current, afiacaoOs: marca, afiacaoPendente: false };
            persistCheckoutEnv(checkoutEnvRef.current);
          },
          // Follow-up Codex do #4042: OS possivelmente criada (a confirmação pode se perder).
          afiacaoPendente: checkoutEnvRef.current.afiacaoPendente ?? false,
          // false = não gravou: o service NÃO chama a edge (um refresh ressuscitaria o envelope
          // sem a marca e o pedido poderia ser confirmado sem a OS — Codex P2).
          aoIniciarOsAfiacao: () => {
            if (checkoutEnvRef.current?.checkoutId !== checkoutId) return false;
            const proximo: CheckoutEnvelope = { ...checkoutEnvRef.current, afiacaoPendente: true };
            // Só publica a marca na memória se ela foi GRAVADA: senão um pendente falso bloquearia
            // o vendedor por uma OS que nunca foi enviada (Codex P2).
            if (!persistCheckoutEnv(proximo)) return false;
            checkoutEnvRef.current = proximo;
            return true;
          },
        });
        // B8 (#5 da revisão): o service barrou o conflito (o servidor devolveu `legado`) — o envelope volta ao carrinho
        // que FOI comprometido. Sem isto, a fp nova já gravada faria o clique seguinte virar `reuse` e o carrinho novo
        // sairia pelo legado com o checkoutId do antigo.
        if (emConflito && doCliente && result.errors.some(e => e.step === 'conflito_envelope')) {
          checkoutEnvRef.current = doCliente;
          persistCheckoutEnv(doCliente);
          setVersaoEnvelope(v => v + 1);
        }
        // Antes do reset do envelope: o desfecho leva o checkout_id DESTE envio.
        if (tentativa) sensor?.envioDesfecho(tentativa, result, contasComItens, checkoutId);
        // B9/B10: "este cliente já tem pedido no Omie" — fixo na tela nos DOIS ramos abaixo (erro e sucesso parcial).
        const avisoAnterior = avisoDoAnteriorNoOmie(result.errors);
        const mostrarAvisoAnterior = (texto: string) => {
          // B9 (revisão Fable final, P2-1): o "parar 1x" só protege se o vendedor LER qual PV já existe. Título próprio e
          // fixo na tela (não some em 4 s); o clique seguinte neste envelope é a ciência de que este é OUTRO pedido.
          toast.error('Este cliente já tem pedido no Omie — confira antes de enviar', {
            description: texto,
            id: TOAST_ANTERIOR_NO_OMIE,   // um só na tela (não empilha) e fechado quando o pedido sai
            duration: Infinity,
            closeButton: true,
          });
        };
        if (result.success && result.lastOrderData && result.allConfirmed) {
          checkoutEnvRef.current = null; removerEnvelopeDoDisco(checkoutId); // sucesso TOTAL → próximo pedido = novo envelope (só ESTE)
          cicloRascunhoRef.current.aoConfirmarTudo?.();
        }
        if (result.success && result.lastOrderData) {
          // B10 (revisão Fable, A3): o dismiss seguido do aviso com o MESMO id apagaria o aviso novo — só fecha o velho
          // quando este envio não traz aviso.
          if (avisoAnterior === null) toast.dismiss(TOAST_ANTERIOR_NO_OMIE);
          setLastOrderData(result.lastOrderData);
          // A6 (rodada 2): o resumo e a limpeza do rascunho seguem o desfecho REAL do ERP.
          setUltimoEnvioConfirmado(result.allConfirmed);
          // ATP fase 2: recusa de estoque abre o painel de DECISÃO no lugar do
          // dialog de sucesso (o vendedor decide backorder ali; ao fechar, o
          // resumo do envio abre). Sem recusa → fluxo normal.
          const atp = result.bloqueioAtp ?? null;
          setBloqueioAtp(atp);
          if (atp) {
            track('venda.atp_bloqueio_exibido', {
              tipo: atp.tipo,
              recusas: atp.recusas.length,
              sem_override: atp.semOverride,
            });
          } else {
            setOrderSuccessOpen(true);
          }
          const bloqueios = result.bloqueiosCredito ?? [];
          setBloqueiosCredito(bloqueios);
          for (const b of bloqueios) {
            track('venda.bloqueio_credito_exibido', {
              account: b.account, vencido: b.vencido, titulos: b.titulos,
            });
          }
          if (result.allConfirmed) {
            clearCart();
            limparCamposDoPedido();
          } else if (bloqueios.length > 0) {
            // Trava de crédito: mensagem específica — "parcialmente enviado" esconderia a causa.
            toast.warning('Envio bloqueado por crédito', {
              description: 'O PV não foi criado no Omie. Um gestor pode aprovar uma exceção para este pedido — depois é só reenviar.',
            });
          } else if (result.errors.some(e => e.step.startsWith('afiacao_') || e.step === 'aguardar_os_afiacao')) {
            // Só a OS pede ação (o toast específico vai abaixo) — "reenvie" seria a instrução errada.
          } else {
            // Sucesso PARCIAL: NÃO limpar o carrinho nem resetar o envelope — o retry (mesma fp)
            // reusa a MESMA linha/chave e não duplica a conta de PRODUTO já enviada.
            toast.warning('Pedido parcialmente enviado', {
              description: serviceItems.length === 0
                ? 'Alguma conta ficou pendente no ERP. Reenvie — os produtos não duplicam.'
                : checkoutEnvRef.current?.afiacaoOs
                  ? 'Reenvie — nem os produtos nem a OS de afiação já criada duplicam.'
                  : 'Reenvie — os produtos não duplicam, e a OS de afiação que já tiver sido criada é reaproveitada.',
            });
          }
          // OS de Afiação que pede AÇÃO no Omie (divergente, sem confirmação, cancelada, excluída):
          // toast PRÓPRIO, independente do bloqueio de crédito/ATP do mesmo envio (Codex P2).
          const acoesOs = result.errors.filter(e => e.step.startsWith('afiacao_'));
          const aguardarOs = result.errors.filter(e => e.step === 'aguardar_os_afiacao');
          if (acoesOs.length > 0) {
            toast.error('OS de Afiação: confira no Omie', {
              description: acoesOs.map(e => e.message).join(' | '),
            });
          } else if (aguardarOs.length > 0) {
            // Uma instrução só, com o prazo (Codex P3): nem "parcialmente enviado" nem "criado com avisos".
            toast.warning('OS de Afiação em processamento', {
              description: aguardarOs.map(e => e.message).join(' | '),
            });
          }
          // Avisos não-bloqueio: "criado com avisos". Bloqueios (crédito/ATP/desconhecido)
          // ficam FORA deste toast de sucesso (o PV não foi criado — dizê-lo "criado"
          // seria mentira; o ATP já tem o painel de decisão).
          const avisos = result.errors.filter(e =>
            e.step !== PASSO_ANTERIOR_NO_OMIE && (avisoAnterior === null || !avisoAnterior.includes(e.message)) &&
            !e.step.startsWith('bloqueio_credito') &&
            !e.step.startsWith('bloqueio_atp') &&
            !e.step.startsWith('bloqueio_desconhecido') &&
            !e.step.startsWith('afiacao_') && e.step !== 'aguardar_os_afiacao');
          if (avisos.length > 0) {
            toast.success('Pedido criado com avisos', {
              description: avisos.map(e => e.message).join(' | '),
            });
          }
          // B10 (P3): a conta recusada cuja tentativa anterior já está no Omie não some num toast comum.
          if (avisoAnterior !== null) mostrarAvisoAnterior(avisoAnterior);
          // B10: o visto das contas no Omie é gravado DEPOIS de a tela mostrá-las (nunca antes do resumo).
          gravarVistosDepoisDeMostrar(supabase, result.recibosParaVisto);
        } else if (avisoAnterior !== null) {
          mostrarAvisoAnterior(avisoAnterior);
          // O que não é o aviso (outra conta com outro erro) não se perde atrás dele.
          const outros = result.errors.filter(e => e.step !== PASSO_ANTERIOR_NO_OMIE && !avisoAnterior.includes(e.message));
          if (outros.length > 0) {
            toast.error('Erro ao criar pedido', { description: outros.map(e => e.message).join(' | ') });
          }
        } else {
          toast.error('Erro ao criar pedido', {
            description: result.errors[0]?.message || 'Falha desconhecida',
          });
        }
      } catch (error) {
        if (tentativa) sensor?.envioFalhou(tentativa, 'excecao', { checkout_id: checkoutId });
        toast.error('Erro ao criar pedido', { description: mensagemDeErro(error) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.' });
      }
    });
  }, [
    selectedCustomer, cart, user, customerUserId,
    entradaDaTravaDePreco,
    obenProductItems, colacorProductItems, serviceItems,
    obenSubtotal, colacorProdSubtotal, serviceSubtotal,
    volumesOben, volumesColacor,
    selectedParcelaOben, selectedParcelaColacor, afiacaoPaymentMethod,
    formasPagamentoOben, formasPagamentoColacor,
    deliveryOption, addresses, selectedAddress, selectedTimeSlot,
    notes, readyByDate, ordemCompra, limparCamposDoPedido,
    companyProfiles, defaultProductionAssigneeId,
    getServicePrice, clearCart, isCustomerMode,
    waitForAccountEnsure, loadingCustomer, estadoVendedor, bloqueioDoCadastro, searchParams,
    estadoFormasOben, estadoFormasColacor,
  ]);

  // clearCustomer defined earlier (wraps useCustomerSelection.clearCustomer + clears cart/ordemCompra/userTools)

  // ── ATP fase 2: ações do painel de backorder ──
  // Autorizar = decisão EXPLÍCITA do vendedor; o motivo viaja ao edge e é
  // auditado server-side (atp_decisoes). O re-submit reusa o MESMO checkout
  // (mesma fingerprint → 'reuse'), então a validação de fingerprint do
  // override casa com o bloqueio registrado.
  const autorizarBackorderAtp = useCallback(async (motivo: string) => {
    setBloqueioAtp(null);
    track('venda.atp_backorder_autorizado', { motivo_len: motivo.trim().length });
    await submitOrder({ atpBackorder: { autorizado: true, motivo: motivo.trim() } });
  }, [submitOrder]);

  // "Tentar novamente" (verificação indisponível) e fechar sem decidir: o
  // resumo do envio (dialog de sucesso) abre ao fechar — o envio ACONTECEU
  // (contas não-Oben podem ter ido), só o Oben ficou bloqueado.
  const tentarNovamenteAtp = useCallback(async () => {
    setBloqueioAtp(null);
    await submitOrder();
  }, [submitOrder]);

  const fecharBloqueioAtp = useCallback(() => {
    setBloqueioAtp(null);
    setOrderSuccessOpen(true);
  }, []);



  return {
    // Auth
    authLoading, user, isStaff, isCustomerMode,
    // Customer
    customerSearch, setCustomerSearch, customers, selectedCustomer, searchingCustomers, customerSearchFalhou, tentarBuscaDeNovo,
    loadingCustomer, customerUserId, selectCustomer, selectCustomerByUserId, clearCustomer, tokenDaSelecao, iniciarNovoPedido,
    precosPraticados, precoTabelaConfirmado, recarregandoPrecos, tentarPrecosPraticadosDeNovo, confirmarPrecoDeTabela, envelopeDoRascunho, descartarEnvelope, cicloRascunhoRef, sensorEnvioRef,
    // Products
    obenProducts, colacorProducts, productSearch, setProductSearch,
    loadingObenProducts, loadingColacorProducts,
    estadoCatalogoOben, estadoCatalogoColacor, tentarCatalogoDeNovo,
    customerPricesOben, customerPricesColacor,
    filteredObenProducts, filteredColacorProducts,
    customerPurchaseHistory,
    precoPartidaLoading,
    // Services
    userTools, loadingTools, servicos, loadingServicos,
    addToolDialogOpen, setAddToolDialogOpen, creatingLocalProfile,
    toolCategories, getFilteredServicos,
    // Vendedor
    vendedorDivergencias, validatingVendedor, estadoVendedor,
    estadoCadastro,
    // 8.2: envio deste carrinho ainda sem confirmação (envelope comprometido) — "Trocar" pode duplicar o PV.
    envioPendente: !!checkoutEnvRef.current?.committed,
    // Payment
    sortedFormasPagamentoOben, sortedFormasPagamentoColacor,
    selectedParcelaOben, setSelectedParcelaOben,
    selectedParcelaColacor, setSelectedParcelaColacor, parcelasManuaisDaSelecao,
    registrarEstadoPrazo,
    loadingFormas, customerParcelaRankingOben, customerParcelaRankingColacor,
    estadoFormasOben, estadoFormasColacor, recarregarFormas, marcarParcelaRetirada,
    afiacaoPaymentMethod, setAfiacaoPaymentMethod,
    volumesOben, volumesColacor,
    ordemCompra, setOrdemCompra,
    isOrdemCompraCustomer: requiresPo,
    // Delivery
    deliveryOption, setDeliveryOption, addresses, selectedAddress, setSelectedAddress,
    selectedTimeSlot, setSelectedTimeSlot, showAddressOptions, setShowAddressOptions,
    // Cart
    cart, setCart, notes, setNotes, submitting, activeTab, setActiveTab,
    readyByDate, setReadyByDate,
    productItems, obenProductItems, colacorProductItems, serviceItems, cartProductIds,
    availableTools,
    addProductToCart, addTintProductToCart, addServiceToCart,
    tintPendingProduct, setTintPendingProduct,
    updateServiceServico, updateServiceNotes, updateServicePhotos,
    updateQuantity, updateProductPrice, updateTintDiscount, aplicarDescontoCores, removeFromCart,
    getProductPrice, getServicePrice,
    // Totals
    obenSubtotal, colacorProdSubtotal, serviceSubtotal, serviceSubtotalExibicao, totalEstimated,
    currentStep,
    // Handlers
    handleVoiceItemsIdentified, handleImageCategoryIdentified,
    handleAICustomerSelect, handleUnifiedAIResult, precoNascimentoPorId,
    handleAddRecommendation, handleStaffAddTool,
    submitOrder, submitQuote, loadUserTools,
    // Order success
    orderSuccessOpen, setOrderSuccessOpen, lastOrderData, bloqueiosCredito, ultimoEnvioConfirmado,
    bloqueioAtp, autorizarBackorderAtp, tentarNovamenteAtp, fecharBloqueioAtp,
    // Navigate
    navigate,
  };
}
