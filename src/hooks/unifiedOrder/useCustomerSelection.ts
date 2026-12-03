import { useState, useEffect, useCallback, useRef } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { useAuth } from '@/contexts/AuthContext';
import { clientePorDocumento, lerContatoNovoPedido } from '@/lib/contato-cliente';
import type { Json } from '@/integrations/supabase/types';
import { STATUS_NAO_VENDA_POSTGREST } from '@/lib/farmer/universo-pedidos';
import { toast } from 'sonner';
import { logger } from '@/lib/logger';
import { marcaParcelaManualVazia, podeSugerirParcela, parcelasManuaisParaRascunho, type MarcaParcelaManual } from './parcela-manual';
import { codigoParaParcelaColacor, type LookupClienteColacor } from './parcela-colacor';
import { maskDocument } from '@/lib/format';
import { chaveDocumentoParaBusca } from '@/lib/omie/documento-cliente';
import {
  avisoFalhaAutoCadastro,
  desfechoAutoCadastro,
  deveCriarClienteNaConta,
  payloadAutoCadastro,
  type ContaAutoCadastro,
  type DesfechoAutoCadastro,
} from './ensure-helpers';
import type { PrecosLocaisPorConta } from './precos-por-conta';
import { carregarPrecosPraticados, resolverPrecosLocaisPorConta } from './precos-praticados';
import { comPrazo, interpretarValidacaoVendedor, PRAZO_VALIDACAO_VENDEDOR_MS, type EstadoVendedor } from './validacao-vendedor';
import { interpretarCadastro, type EstadoCadastro } from './cadastro-cliente';
import type {
  OmieCustomer,
  AddressData,
} from './types';
import { revelarClienteSelecionado } from './revelar-cliente';

/** #4413 (Codex r4 do PR 2): o "Tentar de novo" do praticado não pode pendurar sem prazo. */
const PRAZO_TENTAR_PRECOS_MS = 20_000;
function comPrazoDeLeitura<T>(p: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const prazo = new Promise<never>((_, rejeitar) => {
    timer = setTimeout(() => rejeitar(new Error('prazo da leitura do praticado esgotado')), ms);
  });
  return Promise.race([p, prazo]).finally(() => clearTimeout(timer));
}

/* Types for purchase-history merge (jsonb items + price history rows) */
interface SalesOrderItemSnapshot {
  codigo?: string;
  product_code?: string;
  product_id?: string;
}

/** Os códigos de um item do jsonb `sales_orders.items` — só os campos de texto que o histórico usa. */
function codigosDoItem(item: Json): SalesOrderItemSnapshot {
  if (typeof item !== 'object' || item === null || Array.isArray(item)) return {};
  const texto = (v: Json | undefined) => (typeof v === 'string' ? v : undefined);
  return { codigo: texto(item.codigo), product_code: texto(item.product_code), product_id: texto(item.product_id) };
}

/* Shapes returned by `supabase.functions.invoke()` calls used here. */
interface FunctionInvokeResult<T = unknown> {
  data: T | null;
  error?: { message?: string } | null;
}

interface ParcelaRankingItem {
  codigo: string;
  count: number;
}

interface ParcelaResponse {
  ultima_parcela?: string | null;
  parcela_ranking?: ParcelaRankingItem[];
}

interface UseCustomerSelectionArgs {
  /** Called after a customer is selected and a local user id was resolved.
   *  The hook owner uses this to load tools, addresses, price history, etc. */
  onLocalUserResolved?: (localUserId: string) => void;
  /** Optional: re-load price history (from the parent's usePriceHistory hook) */
  reloadPriceHistory?: () => void;
}

export function useCustomerSelection({
  onLocalUserResolved,
  reloadPriceHistory,
}: UseCustomerSelectionArgs = {}) {
  const queryClient = useQueryClient();

  /* Token de geração: descarta conclusões de uma seleção antiga quando o
     usuário troca de cliente no meio (corrida A→B). Cada selectCustomer
     incrementa o token; awaits que voltam com token vencido não setam estado. */
  const selectionTokenRef = useRef(0);

  /* Promise RETIDA do auto-cadastro em background (Etapa 3 do spec
     preco-realtime): a seleção dispara o ensure SEM esperar (o spinner do
     cliente não paga mais ~2-4s de WRITE no Omie) e o submit faz JOIN nela
     via waitForAccountEnsure — recebendo o cliente PÓS-ensure (a closure de
     selectedCustomer pode ser a cópia anterior aos códigos criados). O
     preflight fail-closed do submit (Etapa 2a) segue como rede.
     TOKEN-STAMP (revisão adversarial): a retenção carrega o token da seleção
     que a criou — o join só devolve o cliente se ele ainda é a seleção
     CORRENTE. Identidade por documento NÃO serve de guard aqui: existem
     duplicatas mesmo-CNPJ em prod (plantadas pelo bug histórico de
     auto-criação) e o AI-flow monta cliente com documento vazio. */
  const ensureAccountsRef = useRef<{ token: number; promise: Promise<OmieCustomer | null> }>({
    token: 0,
    promise: Promise.resolve(null),
  });

  /* ─── State ─── */
  const [customerSearch, setCustomerSearch] = useState('');
  const [customers, setCustomers] = useState<OmieCustomer[]>([]);
  const [searchingCustomers, setSearchingCustomers] = useState(false);
  // Busca de cliente falhou (rede/edge) — ≠ "nenhum cliente encontrado" (ausente ≠ zero).
  const [customerSearchFalhou, setCustomerSearchFalhou] = useState(false);
  const [tentativaBusca, setTentativaBusca] = useState(0);
  const tentarBuscaDeNovo = useCallback(() => setTentativaBusca((n) => n + 1), []);

  const [selectedCustomer, setSelectedCustomer] = useState<OmieCustomer | null>(null);
  const [loadingCustomer, setLoadingCustomer] = useState(false);
  const [customerUserId, setCustomerUserId] = useState<string | null>(null);
  const [requiresPo, setRequiresPo] = useState<boolean>(false);

  const [customerPricesOben, setCustomerPricesOben] = useState<Record<number, number>>({});
  const [customerPricesColacor, setCustomerPricesColacor] = useState<Record<number, number>>({});
  // Data do último praticado por omie_code (order_date_kpi) — alimenta a janela de 180d
  // da partida por tier. Confinada por conta como o preço (colisão cross-account).
  const [customerPriceDatesOben, setCustomerPriceDatesOben] = useState<Record<number, string>>({});
  const [customerPriceDatesColacor, setCustomerPriceDatesColacor] = useState<Record<number, string>>({});
  // #4413 (P0-9) — política do Lucas (2026-12-02): "provisório + trava no fechar". Sem o praticado do
  // cliente (RPC ou mapeamento falhou), o preço de TABELA não é firme: a tela avisa, oferece tentar de
  // novo, e o PEDIDO só fecha com a leitura de volta ou com o vendedor confirmando "usar tabela".
  // 'carregando' (#4413, Codex r4 do PR 2): entre o início da seleção e a leitura do praticado os mapas estão
  // vazios — o preço exibido é a tabela, e nada pode gravá-lo como firme.
  const [precosPraticados, setPrecosPraticados] = useState<'ok' | 'indisponivel' | 'carregando'>('ok');
  // Geração da leitura do praticado (Codex r6 do PR 2): a 1ª leitura (presa ao Promise.allSettled da seleção)
  // não pode sobrescrever o que um "Tentar de novo" posterior já publicou para o MESMO cliente.
  const leituraPraticadoRef = useRef(0);
  const [precoTabelaConfirmado, setPrecoTabelaConfirmado] = useState(false);
  const [recarregandoPrecos, setRecarregandoPrecos] = useState(false);

  const [selectedParcelaOben, setSelectedParcelaOben] = useState<string>('999');
  const [selectedParcelaColacor, setSelectedParcelaColacor] = useState<string>('999');
  // A7 (rodada 2): escolha MANUAL por conta, carimbada com o token da seleção (ver parcela-manual.ts).
  // Os setters EXPORTADOS (só a tela os chama) marcam; os resets/sugestões internos usam os crus.
  const parcelaManualRef = useRef<MarcaParcelaManual>(marcaParcelaManualVazia());
  // Follow-up do #4068 (Codex): confirmar à mão o prazo que JÁ aparece selecionado não muda o state
  // da parcela (mesmo valor → o React não re-renderiza) — só a ref mudava, o memo do rascunho seguia
  // sem a marca "manual" e, após um refresh, a `ultima_parcela` do histórico vencia a escolha
  // explícita. A marca tem um espelho em STATE (objeto novo a cada escolha manual → re-render e memo
  // do rascunho invalidado); a ref segue para as leituras assíncronas (sugestão do histórico).
  const [marcaManual, setMarcaManual] = useState<MarcaParcelaManual>(marcaParcelaManualVazia);
  const escolherParcelaOben = useCallback((v: string) => {
    parcelaManualRef.current = { ...parcelaManualRef.current, oben: selectionTokenRef.current };
    setMarcaManual(parcelaManualRef.current);
    setSelectedParcelaOben(v);
  }, []);
  const escolherParcelaColacor = useCallback((v: string) => {
    parcelaManualRef.current = { ...parcelaManualRef.current, colacor: selectionTokenRef.current };
    setMarcaManual(parcelaManualRef.current);
    setSelectedParcelaColacor(v);
  }, []);
  // B7 (rodada 2): o rascunho grava só o prazo escolhido à mão NESTA seleção (lido na hora — a ref
  // não re-renderiza; o espelho `marcaManual` é quem re-dispara o memo do rascunho a cada escolha).
  const parcelasManuaisDaSelecao = useCallback(
    () => parcelasManuaisParaRascunho(marcaManual, selectionTokenRef.current, {
      oben: selectedParcelaOben, colacor: selectedParcelaColacor,
    }),
    [marcaManual, selectedParcelaOben, selectedParcelaColacor],
  );
  const [customerParcelaRankingOben, setCustomerParcelaRankingOben] = useState<string[]>([]);
  const [customerParcelaRankingColacor, setCustomerParcelaRankingColacor] = useState<string[]>([]);

  /* ─── Addresses (react-query, 5min stale) ─── */
  // Endereço de entrega (onda D): o próprio cliente lê pela view; staff pelo contexto `novo_pedido`
  // (objeto = o cliente do pedido em montagem; fora da carteira grava no ledger). Falha LANÇA.
  const { user: authUser } = useAuth();
  const { data: addresses = [] } = useQuery<AddressData[]>({
    queryKey: ['customer-addresses', customerUserId, authUser?.id],
    enabled: !!customerUserId,
    staleTime: 5 * 60 * 1000,
    queryFn: async () => {
      const contato = await lerContatoNovoPedido(customerUserId!, customerUserId === authUser?.id, 'novo_pedido');
      return (contato?.enderecos ?? []).map((addr) => ({
        id: addr.id, label: addr.label ?? '', street: addr.street ?? '', number: addr.number ?? '',
        complement: addr.complement, neighborhood: addr.neighborhood ?? '', city: addr.city ?? '',
        state: addr.state ?? '', zipCode: addr.zip_code ?? '',
      }));
    },
  });
  const [selectedAddress, setSelectedAddress] = useState<string>('');

  // Auto-select first address when list loads and none is selected
  useEffect(() => {
    if (addresses.length > 0 && !selectedAddress) {
      setSelectedAddress(addresses[0].id);
    }
  }, [addresses, selectedAddress]);

  /* ─── Purchase history (react-query, 2min stale) ─────────────────────────
     Fase 1: SÓ fontes LOCAIS (rápidas, estáveis):
       a) sales_orders local (últimas 100 ordens) → códigos de produto
       b) sales_price_history local → product_id (formato `pid:<uuid>`)
     O histórico do Omie (`historico_produtos_cliente`, até 5 ListarPedidos/conta)
     foi REMOVIDO daqui — era o maior gerador da colisão de rate-limit (~40s). A
     completude do Omie volta na Fase 2 (chamada atômica account-aware).
     A key inclui os códigos do cliente para reagir a auto-create. */
  const codigoOben = selectedCustomer?.codigo_cliente ?? null;
  const codigoColacor = selectedCustomer?.codigo_cliente_colacor ?? null;
  const { data: customerPurchaseHistory = {} } = useQuery<Record<string, string>>({
    queryKey: ['customer-purchase-history', customerUserId, codigoOben, codigoColacor],
    enabled: !!customerUserId || !!codigoOben || !!codigoColacor,
    staleTime: 2 * 60 * 1000,
    queryFn: async () => {
      const localOrdersPromise = customerUserId
        ? supabase.from('sales_orders')
            .select('items, created_at')
            .eq('customer_user_id', customerUserId)
            // "Já comprou" é pergunta de venda: o universo canônico. O `.neq('orcamento')` que
            // estava aqui deixava cancelado/rascunho marcarem o produto (19 clientes, 29 pedidos
            // cancelados dentro do corte de 100 — medido 2026-10-01).
            .not('status', 'in', STATUS_NAO_VENDA_POSTGREST)
            .is('deleted_at', null)
            .order('created_at', { ascending: false })
            .limit(100)
        : Promise.resolve({ data: null });
      const localPricePromise = customerUserId
        ? supabase.from('sales_price_history')
            .select('product_id, created_at')
            .eq('customer_user_id', customerUserId)
            .order('created_at', { ascending: false })
        : Promise.resolve({ data: null });

      const [ordersSettled, priceSettled] = await Promise.allSettled([
        localOrdersPromise,
        localPricePromise,
      ]);

      const history: Record<string, string> = {};

      if (ordersSettled.status === 'fulfilled' && ordersSettled.value?.data) {
        for (const order of ordersSettled.value.data) {
          if (Array.isArray(order.items)) {
            for (const item of order.items.map(codigosDoItem)) {
              const code = item.codigo || item.product_code || '';
              if (code && !history[code]) history[code] = order.created_at;
              const pid = item.product_id || '';
              if (pid && !history[`pid:${pid}`]) history[`pid:${pid}`] = order.created_at;
            }
          }
        }
      }

      if (priceSettled.status === 'fulfilled' && priceSettled.value?.data) {
        for (const row of priceSettled.value.data) {
          if (!history[`pid:${row.product_id}`]) history[`pid:${row.product_id}`] = row.created_at;
        }
      }

      return history;
    },
  });

  const [vendedorDivergencias, setVendedorDivergencias] = useState<string[]>([]);
  // 8.1: 4 estados em vez de um booleano — falha da validação NÃO é "sem divergência".
  const [estadoVendedor, setEstadoVendedor] = useState<EstadoVendedor>('nao_verificado');
  const validatingVendedor = estadoVendedor === 'validando';
  // 8.2: o cadastro local do cliente — falha da busca NÃO é "sem cadastro" e nunca vira o vendedor.
  const [estadoCadastro, setEstadoCadastro] = useState<EstadoCadastro>('nao_verificado');

  /* ─── Customer search (debounced) ─── */
  useEffect(() => {
    setCustomerSearchFalhou(false);
    if (customerSearch.length < 2) { setCustomers([]); return; }
    // Resposta de um termo ANTERIOR (mais lenta que a do atual) não pode sobrescrever a lista.
    let cancelado = false;
    const timeout = setTimeout(async () => {
      setSearchingCustomers(true);
      try {
        const { data, error } = await supabase.functions.invoke('omie-vendas-sync', {
          body: { action: 'listar_clientes', search: customerSearch },
        });
        if (!error && data?.clientes) {
          const clientes = data.clientes as OmieCustomer[];
          if (clientes.length > 0) {
            const codigos = clientes.map(c => c.codigo_cliente);
            const { data: mappings } = await supabase
              .from('omie_customer_account_map_fresco')
              .select('user_id, omie_codigo_cliente')
              // Fatia 3 (épico-drop): resolve o código OBEN -> user_id pela proof fresca account-correta.
              // UNIQUE(código,account) → sem colisão cross-conta. Miss → sem mapa → match por documento.
              .eq('account', 'oben')
              .in('omie_codigo_cliente', codigos);
            if (mappings) {
              for (const c of clientes) {
                const m = mappings.find(mm => mm.omie_codigo_cliente === c.codigo_cliente);
                if (m) c.local_user_id = m.user_id;
              }
            }
          }
          if (!cancelado) setCustomers(clientes);
        } else if (!cancelado) {
          setCustomers([]);
          setCustomerSearchFalhou(true);
        }
      } catch (e) {
        if (!cancelado) { setCustomers([]); setCustomerSearchFalhou(true); }
        logger.error('Customer search failed', {
          stage: 'customer_search',
          searchTermLength: customerSearch.length,
          error: e,
        });
      }
      finally { if (!cancelado) setSearchingCustomers(false); }
    }, 500);
    return () => { cancelado = true; clearTimeout(timeout); setSearchingCustomers(false); };
  }, [customerSearch, tentativaBusca]);

  /* ─── Helpers ─── */

  // loadAddresses agora é o useQuery acima (key: ['customer-addresses', customerUserId])


  /** Resolve o user_id local pelo mapping Omie ou pelo documento (RPC de identidade).
   *  Também captura requires_po do perfil resolvido. */
  const resolveLocalUserId = useCallback(async (cust: OmieCustomer): Promise<string | null> => {
    let localUserId = cust.local_user_id || null;
    let erroMapeamento: unknown = null;
    if (!localUserId) {
      const { data: mapping, error: mappingError } = await supabase
        .from('omie_customer_account_map_fresco')
        .select('user_id')
        .eq('omie_codigo_cliente', cust.codigo_cliente)
        // Fatia 3 (épico-drop): resolve o slot OBEN (cust.codigo_cliente) -> user_id pela proof fresca
        // account-correta. UNIQUE(código,account) → sem colisão. Miss → cai no match por documento abaixo.
        .eq('account', 'oben')
        .maybeSingle();
      // 8.2: erro da leitura NÃO para aqui — o documento abaixo ainda pode achar o cliente (como na main);
      // mas, se nada achar, o erro LANÇA no fim: "não achei" com o mapa ilegível ≠ "sem cadastro".
      erroMapeamento = mappingError ?? null;
      if (mapping?.user_id) localUserId = mapping.user_id;
    }
    if (!localUserId && cust.cnpj_cpf) {
      const docClean = chaveDocumentoParaBusca(cust.cnpj_cpf);
      if (docClean) {
        // Onda D fatia 3: profiles.document não é legível pela API — o vínculo sai pela RPC de
        // identidade (erro LANÇA para o catch do selectCustomer; nunca vira "cliente novo").
        localUserId = await clientePorDocumento([docClean, cust.cnpj_cpf]);
      }
    }
    if (!localUserId && erroMapeamento) throw erroMapeamento;
    // requires_po (identidade, coluna aberta) de quem foi resolvido — por mapping OU por documento
    if (localUserId) {
      const { data: poProfile } = await supabase
        .from('profiles')
        .select('requires_po')
        .eq('user_id', localUserId)
        .maybeSingle();
      if (poProfile?.requires_po) setRequiresPo(true);
    }
    return localUserId;
  }, []);

  /** Auto-create customer in Colacor and Afiação if missing. Mutates `cust` in place.
   *  Tri-state (deveCriarClienteNaConta): conta cujo LOOKUP falhou NÃO cria às
   *  cegas — ausência não confirmada; criar em cima de erro de leitura
   *  duplicaria no Omie um cliente que já existe.
   *  Devolve as FALHAS por conta (com o motivo real da edge) para quem chamou
   *  avisar o vendedor — o invoke não rejeita em erro, então sem isto o motivo
   *  sumia e o submit só dizia "provável falha temporária do Omie". */
  const autoCreateInMissingAccounts = useCallback(async (
    cust: OmieCustomer,
    lookupFailed: { colacor: boolean; afiacao: boolean },
  ): Promise<Extract<DesfechoAutoCadastro, { ok: false }>[]> => {
    const customerPayload = payloadAutoCadastro(cust);

    const falhas: Extract<DesfechoAutoCadastro, { ok: false }>[] = [];
    const contas: Array<{
      conta: ContaAutoCadastro;
      deveCriar: boolean;
      invocar: () => Promise<{ data: unknown; error: unknown }>;
      aplicar: (codigoCliente: number, codigoVendedor: number | null) => void;
      rotulo: string;
    }> = [
      {
        conta: 'colacor',
        deveCriar: deveCriarClienteNaConta({
          codigoExistente: cust.codigo_cliente_colacor,
          temDocumento: !!cust.cnpj_cpf,
          lookupFalhou: lookupFailed.colacor,
        }),
        invocar: () => supabase.functions.invoke('omie-vendas-sync', {
          body: { action: 'criar_cliente', account: 'colacor', ...customerPayload },
        }),
        aplicar: (codigo, vendedor) => {
          cust.codigo_cliente_colacor = codigo;
          cust.codigo_vendedor_colacor = vendedor;
        },
        rotulo: 'Colacor Vendas',
      },
      {
        conta: 'afiacao',
        deveCriar: deveCriarClienteNaConta({
          codigoExistente: cust.codigo_cliente_afiacao,
          temDocumento: !!cust.cnpj_cpf,
          lookupFalhou: lookupFailed.afiacao,
        }),
        invocar: () => supabase.functions.invoke('omie-sync', {
          body: { action: 'criar_cliente_afiacao', ...customerPayload },
        }),
        aplicar: (codigo, vendedor) => {
          cust.codigo_cliente_afiacao = codigo;
          cust.codigo_vendedor_afiacao = vendedor;
        },
        rotulo: 'Colacor Afiação',
      },
    ];

    await Promise.all(contas.filter(c => c.deveCriar).map(async (c) => {
      let desfecho: DesfechoAutoCadastro;
      try {
        desfecho = await desfechoAutoCadastro(c.conta, await c.invocar());
      } catch (e) {
        // Rejeição do invoke (rede/throw): mesmo tratamento da falha com corpo.
        desfecho = {
          ok: false,
          conta: c.conta,
          motivo: e instanceof Error && e.message ? e.message : 'falha de rede ao chamar o cadastro',
          razaoMascarada: false,
        };
      }
      if (desfecho.ok) {
        c.aplicar(desfecho.codigoCliente, desfecho.codigoVendedor);
        logger.info(`Customer auto-created on ${c.rotulo}`, {
          stage: `auto_create_${c.conta}`,
          customerCnpjCpf: maskDocument(cust.cnpj_cpf),
          codigoCliente: desfecho.codigoCliente,
        });
        return;
      }
      falhas.push(desfecho);
      logger.warn(`Auto-create customer on ${c.rotulo} failed (continuing)`, {
        stage: `auto_create_${c.conta}`,
        customerCnpjCpf: maskDocument(cust.cnpj_cpf),
        motivo: desfecho.motivo,
        razaoMascarada: desfecho.razaoMascarada,
      });
    }));
    return falhas;
  }, []);

  // Purchase history (local + Omie) agora vem do useQuery acima
  // (key: ['customer-purchase-history', customerUserId, codigoOben, codigoColacor])

  /* ─── Public actions ─── */

  /** 8.1: valida o vendedor nos Omies e grava o estado FECHADO (falha → indisponível, bloqueia). */
  const validarVendedor = useCallback(async (
    cust: Pick<OmieCustomer, 'cnpj_cpf' | 'codigo_cliente'>,
    isStale: () => boolean,
  ) => {
    setEstadoVendedor('validando');
    setVendedorDivergencias([]);
    let data: unknown = null;
    let error: unknown = null;
    try {
      // Com prazo: pendurada, a chamada deixava `validando` para sempre (envio travado sem saída).
      const r = await comPrazo(supabase.functions.invoke('omie-cliente', {
        body: { action: 'validar_vendedor', cnpj_cpf: cust.cnpj_cpf },
      }), PRAZO_VALIDACAO_VENDEDOR_MS);
      data = r.data;
      error = r.error;
    } catch (err) {
      error = err;
    }
    if (isStale()) return;
    const resultado = interpretarValidacaoVendedor(data, error);
    if (resultado.estado === 'indisponivel') {
      logger.error('Vendedor validation unavailable', {
        stage: 'validate_vendedor',
        customerCnpjCpf: maskDocument(cust.cnpj_cpf),
        codigoCliente: cust.codigo_cliente,
        error,
      });
    }
    setVendedorDivergencias(resultado.divergencias);
    setEstadoVendedor(resultado.estado);
  }, []);

  const selectCustomer = useCallback(async (cust: OmieCustomer) => {
    // Token desta seleção. Se o usuário trocar de cliente no meio, conclusões
    // atrasadas desta chamada são descartadas (não sobrescrevem o cliente novo).
    const myToken = ++selectionTokenRef.current;
    const isStale = () => selectionTokenRef.current !== myToken;

    // Fecha a janela da seleção ANTERIOR: até esta seleção reter o próprio
    // ensure (após os lookups, ~1-10s), o join do submit NÃO pode devolver o
    // ensure do cliente antigo — devolve null e o submit usa o preflight
    // fail-closed como rede.
    ensureAccountsRef.current = { token: myToken, promise: Promise.resolve(null) };

    setLoadingCustomer(true);
    setCustomerSearch('');
    setCustomers([]);
    setVendedorDivergencias([]);
    setEstadoVendedor('nao_verificado');
    setEstadoCadastro('resolvendo');
    setSelectedAddress('');
    setRequiresPo(false);
    // Limpa estado do cliente ANTERIOR — não deve aparecer preço/parcela/vínculo
    // do cliente antigo enquanto os dados do novo carregam.
    setCustomerUserId(null);
    setCustomerPricesOben({});
    setCustomerPricesColacor({});
    setCustomerPriceDatesOben({});
    setCustomerPriceDatesColacor({});
    setPrecosPraticados('carregando');
    const minhaLeitura = ++leituraPraticadoRef.current;
    // A 1ª leitura espera TODAS as consultas da seleção (parcela, cadastros por conta): uma pendurada deixava o
    // praticado em 'carregando' sem saída (Codex r5 do PR 2). No prazo, vira 'indisponivel' — com "Tentar de
    // novo" e "Usar preço padrão"; se a leitura voltar depois, ela publica o estado real.
    setTimeout(() => {
      if (!isStale()) setPrecosPraticados(atual => (atual === 'carregando' ? 'indisponivel' : atual));
    }, PRAZO_TENTAR_PRECOS_MS);
    setPrecoTabelaConfirmado(false);
    // A nova tentativa do cliente anterior não pode deixar o botão preso em "Carregando…" (Codex r1 do PR 2).
    setRecarregandoPrecos(false);
    setSelectedParcelaOben('999');
    setSelectedParcelaColacor('999');
    setCustomerParcelaRankingOben([]);
    setCustomerParcelaRankingColacor([]);
    try {
      // Onda D 4b-3: cliente fora da carteira chega da busca sem documento/contato; o cadastro inteiro vem
      // da `revelar_cliente` (ledger `novo_pedido` no servidor). Falha LANÇA para o catch: a seleção para.
      try {
        cust = await revelarClienteSelecionado(cust);
      } catch (e) {
        // Sem cliente pela metade: o anterior não fica na tela com o vínculo já limpo.
        if (!isStale()) { setSelectedCustomer(null); setEstadoCadastro('nao_verificado'); }
        throw e;
      }
      if (isStale()) return;
      setSelectedCustomer(cust);

      // 8.2: a busca do cadastro grava o PRÓPRIO desfecho (`indisponivel` bloqueia o envio; saída "Trocar").
      // Falhou → relança para o catch abaixo, como na main: a seleção PARA aqui, antes do autocadastro
      // (Codex r2 P0-4: seguir abria corrida de criar_cliente_afiacao).
      let localUserId: string | null = null;
      let erroCadastro: unknown = null;
      try {
        localUserId = await resolveLocalUserId(cust);
      } catch (e) {
        erroCadastro = e ?? new Error('busca do cadastro falhou');
        logger.warn('Busca do cadastro local do cliente falhou', {
          stage: 'resolve_local_user', customerCnpjCpf: maskDocument(cust.cnpj_cpf), error: e,
        });
      }
      if (isStale()) return;
      setEstadoCadastro(interpretarCadastro(localUserId, erroCadastro));
      if (erroCadastro) throw erroCadastro;

      if (localUserId) {
        setCustomerUserId(localUserId);
        // addresses + user-tools + purchase-history são carregados automaticamente via useQuery
        reloadPriceHistory?.();
        onLocalUserResolved?.(localUserId);
      }

      // ── Fase 1: preço-cliente = ÚLTIMO PREÇO PRATICADO (fonte LOCAL) ──
      // O `buscar_precos_cliente` (Omie ListarPedidos) foi REMOVIDO do caminho de
      // seleção. Causava ~40s + preço pulando: o app disparava várias ListarPedidos
      // CONCORRENTES na mesma conta (preço + parcela + histórico×5páginas), o Omie
      // barrava com "Já existe uma requisição desse método" e o callOmieVendasApi
      // re-tentava 5-15s×3 → empilhava. Agora o preço vem de `order_items` via a RPC
      // `get_ultimos_precos_cliente` (FONTE DE VERDADE, ordenada por order_date_kpi). NÃO
      // mais `sales_price_history`: o writer legado omie-analytics-sync (aposentado) poluiu
      // a sph com created_at = data de CARGA, e a leitura por created_at mascarava o preço
      // real (456 grupos; migration 20260625120000). A `buscar_ultima_parcela` fica
      // (1 ListarPedidos/conta, já sem colisão) p/ preservar a sugestão de prazo.
      const lookupClienteColacor = cust.cnpj_cpf
        ? supabase.functions.invoke('omie-vendas-sync', {
            body: { action: 'buscar_cliente', document: cust.cnpj_cpf, account: 'colacor' },
          })
        : Promise.resolve({ data: null });
      // Prazo COLACOR: consulta com o código da PRÓPRIA Colacor, resolvido ANTES pelo lookup
      // por documento (serial: ListarClientes → ListarPedidos, métodos diferentes). NUNCA o
      // código Oben — as contas colidem (ver parcela-colacor.ts). Sem código → não consulta.
      const parcelaColacorPromise = (async () => {
        const lookup = await lookupClienteColacor.then(
          (r) => (r && !('error' in r && r.error) ? (r.data as LookupClienteColacor | null) : null),
          () => null,
        );
        // Seleção trocada durante o lookup: não gasta ListarPedidos da Colacor por cliente velho.
        if (isStale()) return { data: null };
        const codigoParcelaColacor = codigoParaParcelaColacor(lookup, cust.codigo_cliente_colacor);
        if (codigoParcelaColacor === null) return { data: null };
        return supabase.functions.invoke('omie-vendas-sync', {
          body: { action: 'buscar_ultima_parcela', codigo_cliente: codigoParcelaColacor, account: 'colacor' },
        });
      })();
      const settledResults = await Promise.allSettled([
        supabase.functions.invoke('omie-vendas-sync', {
          body: { action: 'buscar_ultima_parcela', codigo_cliente: cust.codigo_cliente, account: 'oben' },
        }),
        parcelaColacorPromise,
        localUserId
          ? supabase.rpc('get_ultimos_precos_cliente', { p_customer: localUserId })
          : Promise.resolve({ data: null }),
        lookupClienteColacor,
        cust.cnpj_cpf
          ? supabase.functions.invoke('omie-sync', {
              body: { action: 'buscar_cliente_por_documento', document: cust.cnpj_cpf },
            })
          : Promise.resolve({ data: null }),
      ]);
      if (isStale()) return;

      const labels = [
        'última parcela Oben',
        'última parcela Colacor',
        'histórico de preço local',
        'cliente Colacor',
        'cliente Afiação',
      ];
      const failedParts: string[] = [];
      // Índices falhos registrados À PARTE dos labels: o tri-state do
      // auto-cadastro deriva DAQUI (por posição no allSettled), não das
      // strings de log — renomear um label não pode desarmar o guard
      // anti-duplicação silenciosamente (revisão adversarial).
      const failedIdxs = new Set<number>();
      const getResult = <T = unknown>(idx: number): FunctionInvokeResult<T> => {
        const r = settledResults[idx];
        if (r.status === 'fulfilled') {
          const val = r.value as FunctionInvokeResult<T> | null | undefined;
          if (val && val.error) {
            logger.warn('selectCustomer: settled call returned error (tolerated)', {
              stage: 'select_customer_settle',
              part: labels[idx],
              customerCnpjCpf: maskDocument(cust.cnpj_cpf),
              codigoCliente: cust.codigo_cliente,
              error: val.error,
            });
            failedParts.push(labels[idx]);
            failedIdxs.add(idx);
            return { data: null };
          }
          return val ?? { data: null };
        }
        logger.warn('selectCustomer: settled call rejected (tolerated)', {
          stage: 'select_customer_settle',
          part: labels[idx],
          customerCnpjCpf: maskDocument(cust.cnpj_cpf),
          codigoCliente: cust.codigo_cliente,
          error: r.reason,
        });
        failedParts.push(labels[idx]);
        failedIdxs.add(idx);
        return { data: null };
      };

      const parcelaOben = getResult<ParcelaResponse>(0);
      const parcelaColacor = getResult<ParcelaResponse>(1);
      const localPriceResult = getResult<Array<{ product_id: string; unit_price: number; ultimo_praticado_em?: string | null }>>(2);
      const colacorClientResult = getResult<{
        cliente?: { codigo_cliente?: number | null; codigo_vendedor?: number | null };
      }>(3);
      const afiacaoClientResult = getResult<{
        codigo_cliente?: number | null;
        codigo_vendedor?: number | null;
      }>(4);

      // Aviso SÓ pra falha que afeta o preço na tela agora. As falhas dos lookups de
      // CÓDIGO por-conta ('cliente Colacor'/'cliente Afiação') NÃO alarmam na seleção:
      //  • o preço-cliente vem do histórico LOCAL (não dessas chamadas);
      //  • o submit fail-closed (Etapa 2a) bloqueia com mensagem PRECISA se você fechar
      //    pedido NAQUELA conta sem a identidade resolvida (é onde o aviso é acionável).
      // 'última parcela ...' também não alarma — a sugestão de prazo cai no padrão, e o
      // vendedor confirma o prazo no fluxo do pedido. (Todas as falhas seguem logadas.)
      let praticadoIndisponivel = failedParts.includes('histórico de preço local');

      if (colacorClientResult?.data?.cliente) {
        cust.codigo_cliente_colacor = colacorClientResult.data.cliente.codigo_cliente;
        cust.codigo_vendedor_colacor = colacorClientResult.data.cliente.codigo_vendedor || null;
      }
      if (afiacaoClientResult?.data?.codigo_cliente) {
        cust.codigo_cliente_afiacao = afiacaoClientResult.data.codigo_cliente;
        cust.codigo_vendedor_afiacao = afiacaoClientResult.data.codigo_vendedor || null;
      }

      // ── Publica preço (LOCAL) + parcela ANTES do auto-cadastro ──
      // Fase 1: o preço-cliente = último preço praticado lido de `order_items` (FONTE DE VERDADE,
      // via RPC get_ultimos_precos_cliente — NÃO mais `sales_price_history`, poluída pelo writer
      // legado aposentado). Rápido, estável, determinístico. Sem overlay do Omie (removido p/ matar
      // a colisão de rate-limit). ACCOUNT-AWARE (Fase 2): cada conta recebe SÓ os preços praticados
      // nela — omie_codigo_produto colide entre Oben e Colacor (contas Omie separadas), então
      // achatar num mapa só vazaria o preço de uma conta no produto de mesmo código da outra.
      // `estrito` (#4413, P0-9): a falha do mapeamento produto→conta LANÇA — antes os mapas vinham
      // vazios e a tabela virava preço firme sem aviso, embora a RPC tivesse devolvido o praticado.
      let precosPorConta: PrecosLocaisPorConta;
      try {
        precosPorConta = await resolverPrecosLocaisPorConta(localPriceResult.data ?? null, { estrito: true });
      } catch (error) {
        logger.warn('selectCustomer: mapeamento do preço praticado falhou (preço provisório)', {
          stage: 'resolve_local_prices_omie_map', customerCnpjCpf: maskDocument(cust.cnpj_cpf), error,
        });
        praticadoIndisponivel = true;
        precosPorConta = { oben: {}, colacor: {}, datasOben: {}, datasColacor: {} };
      }
      if (isStale()) return;
      if (leituraPraticadoRef.current === minhaLeitura) {
        setPrecosPraticados(praticadoIndisponivel ? 'indisponivel' : 'ok');
        if (praticadoIndisponivel) {
          toast.warning('Últimos preços do cliente não carregaram', {
            description: 'Os preços estão pela tabela e são PROVISÓRIOS — tente de novo antes de fechar o pedido.',
          });
        }
        setCustomerPricesOben({ ...precosPorConta.oben });
        setCustomerPricesColacor({ ...precosPorConta.colacor });
        setCustomerPriceDatesOben({ ...precosPorConta.datasOben });
        setCustomerPriceDatesColacor({ ...precosPorConta.datasColacor });
      }

      if (parcelaOben.data?.ultima_parcela && podeSugerirParcela(parcelaManualRef.current.oben, myToken)) {
        setSelectedParcelaOben(parcelaOben.data.ultima_parcela);
      }
      if (parcelaOben.data?.parcela_ranking) setCustomerParcelaRankingOben(parcelaOben.data.parcela_ranking.map((r: ParcelaRankingItem) => r.codigo));
      if (parcelaColacor.data?.ultima_parcela && podeSugerirParcela(parcelaManualRef.current.colacor, myToken)) {
        setSelectedParcelaColacor(parcelaColacor.data.ultima_parcela);
      }
      if (parcelaColacor.data?.parcela_ranking) setCustomerParcelaRankingColacor(parcelaColacor.data.parcela_ranking.map((r: ParcelaRankingItem) => r.codigo));

      // Reflete os códigos por-conta já resolvidos pelos lookups (preço já visível).
      setSelectedCustomer({ ...cust });

      // Save customer segment/tags to DB in background (fire-and-forget)
      if (cust.codigo_cliente && (cust.tags?.length || cust.atividade)) {
        supabase.functions.invoke('omie-vendas-sync', {
          body: {
            action: 'salvar_segmento_cliente',
            codigo_cliente: cust.codigo_cliente,
            account: 'oben',
            tags: cust.tags || [],
            atividade: cust.atividade || '',
          },
        }).catch(() => {});
      }

      // ── Etapa 3 (spec preco-realtime): auto-cadastro em BACKGROUND ──
      // A promise fica retida em ensureAccountsRef e o submit faz join nela —
      // a seleção não espera mais o WRITE no Omie (~2-4s no caminho do
      // spinner). Tri-state: conta cujo lookup FALHOU não cria às cegas (o
      // preflight fail-closed do submit bloqueia a conta, se usada).
      // Índices 3/4 = posições dos lookups de cliente no Promise.allSettled acima.
      const LOOKUP_IDX_CLIENTE_COLACOR = 3;
      const LOOKUP_IDX_CLIENTE_AFIACAO = 4;
      const lookupFailed = {
        colacor: failedIdxs.has(LOOKUP_IDX_CLIENTE_COLACOR),
        afiacao: failedIdxs.has(LOOKUP_IDX_CLIENTE_AFIACAO),
      };
      ensureAccountsRef.current = {
        token: myToken,
        promise: autoCreateInMissingAccounts(cust, lookupFailed)
          .then((falhas) => {
            // Reflete códigos recém-criados (purchase-history reage à key);
            // conclusão atrasada de cliente trocado não sobrescreve (guard) —
            // nem avisa falha de um cliente que o vendedor já trocou.
            if (!isStale()) {
              setSelectedCustomer({ ...cust });
              for (const falha of falhas) {
                const { titulo, descricao } = avisoFalhaAutoCadastro(falha);
                toast.error(titulo, { description: descricao, duration: 15000 });
              }
            }
            return cust;
          })
          .catch((e) => {
            // autoCreate já isola falhas por conta; este catch é só pra ref
            // nunca rejeitar sem handler (o join do submit trata null).
            logger.warn('Ensure de cadastro em background falhou', {
              stage: 'ensure_accounts_background',
              customerCnpjCpf: maskDocument(cust.cnpj_cpf),
              error: e,
            });
            return cust;
          }),
      };
    } catch (error) {
      const message = error instanceof Error ? error.message : 'Erro desconhecido';
      if (!isStale()) toast.error('Erro', { description: message });
      // A seleção caiu antes de ler o praticado: 'carregando' para sempre prenderia o vendedor sem saída —
      // vira 'indisponivel' (aviso com "Tentar de novo"/"Usar preço padrão").
      if (!isStale()) setPrecosPraticados(atual => (atual === 'carregando' ? 'indisponivel' : atual));
    } finally {
      // Só apaga o "Buscando…" se esta ainda é a seleção corrente.
      if (!isStale()) setLoadingCustomer(false);
    }

    if (isStale()) return;
    if (cust.cnpj_cpf) await validarVendedor(cust, isStale);
  }, [
    resolveLocalUserId, autoCreateInMissingAccounts,
    onLocalUserResolved, reloadPriceHistory, validarVendedor,
  ]);

  /** Join da Etapa 3: o submit espera o ensure em background terminar e
   *  recebe o cliente com os códigos por-conta atualizados — SÓ se a retenção
   *  ainda é da seleção corrente (token-stamp); senão null (e o preflight
   *  fail-closed do submit cobre). */
  const waitForAccountEnsure = useCallback(async (): Promise<OmieCustomer | null> => {
    const retained = ensureAccountsRef.current;
    const cliente = await retained.promise;
    return retained.token === selectionTokenRef.current ? cliente : null;
  }, []);

  /** Token da seleção corrente — quem grava DEPOIS de um await compara com o token que leu antes
   *  (P0-4 do #4271: resposta atrasada de um fluxo do cliente A não pode carimbar o cliente B). */
  const tokenDaSelecao = useCallback(() => selectionTokenRef.current, []);

  /** #4413 (P0-9): relê o praticado do cliente (RPC + mapeamento, estrito). Só aplica se a seleção é a mesma. */
  const tentarPrecosPraticadosDeNovo = useCallback(async () => {
    if (!customerUserId) {
      // O cadastro do cliente não resolveu: não há de quem ler o praticado (Codex r5 do PR 2).
      toast.error('O cadastro deste cliente não carregou', { description: 'Troque e selecione o cliente de novo.' });
      return;
    }
    const token = selectionTokenRef.current;
    const minhaLeitura = ++leituraPraticadoRef.current;
    setRecarregandoPrecos(true);
    try {
      // Com prazo (Codex r4 do PR 2): a leitura pendurada travava "Usar preço padrão" sem saída.
      const precos = await comPrazoDeLeitura(carregarPrecosPraticados(customerUserId), PRAZO_TENTAR_PRECOS_MS);
      if (selectionTokenRef.current !== token || leituraPraticadoRef.current !== minhaLeitura) return;
      setCustomerPricesOben({ ...precos.oben });
      setCustomerPricesColacor({ ...precos.colacor });
      setCustomerPriceDatesOben({ ...precos.datasOben });
      setCustomerPriceDatesColacor({ ...precos.datasColacor });
      setPrecosPraticados('ok');
      setPrecoTabelaConfirmado(false);
      toast.success('Últimos preços do cliente carregados');
    } catch (error) {
      if (selectionTokenRef.current !== token) return;
      logger.warn('tentarPrecosPraticadosDeNovo: falhou de novo', { stage: 'preco_praticado_retry', error });
      toast.error('Os últimos preços ainda não carregaram', { description: 'Tente de novo em instantes.' });
    } finally {
      if (selectionTokenRef.current === token) setRecarregandoPrecos(false);
    }
  }, [customerUserId]);

  /** #4413 (P0-9): o vendedor assume o preço de tabela para ESTE cliente (vale até trocar de cliente). */
  const confirmarPrecoDeTabela = useCallback(() => setPrecoTabelaConfirmado(true), []);
  /** O pedido foi gravado: a confirmação do padrão era para ELE, não para o próximo (Codex r6 do PR 2). */
  const desfazerConfirmacaoDoPadrao = useCallback(() => setPrecoTabelaConfirmado(false), []);

  const clearCustomer = useCallback(() => {
    // Invalida qualquer selectCustomer em voo: suas conclusões viram stale e não
    // ressuscitam o cliente que estamos limpando. Como o finally da seleção pula
    // o setLoadingCustomer(false) quando stale, zeramos os flags de loading aqui.
    selectionTokenRef.current++;
    ensureAccountsRef.current = { token: selectionTokenRef.current, promise: Promise.resolve(null) };
    setSelectedCustomer(null);
    setLoadingCustomer(false);
    setEstadoVendedor('nao_verificado');
    setEstadoCadastro('nao_verificado');
    setCustomerUserId(null);
    setCustomerPricesOben({});
    setCustomerPricesColacor({});
    setCustomerPriceDatesOben({});
    setCustomerPriceDatesColacor({});
    setPrecosPraticados('ok');
    setPrecoTabelaConfirmado(false);
    // A nova tentativa do cliente anterior não pode deixar o botão preso em "Carregando…" (Codex r1 do PR 2).
    setRecarregandoPrecos(false);
    setSelectedParcelaOben('999');
    setSelectedParcelaColacor('999');
    setCustomerParcelaRankingOben([]);
    setCustomerParcelaRankingColacor([]);
    setVendedorDivergencias([]);
    setSelectedAddress('');
    setRequiresPo(false);
    // Limpa o cache de endereços, ferramentas e histórico do cliente anterior
    queryClient.removeQueries({ queryKey: ['customer-addresses'] });
    queryClient.removeQueries({ queryKey: ['user-tools'] });
    queryClient.removeQueries({ queryKey: ['customer-purchase-history'] });
  }, [queryClient]);

  return {
    // Search
    customerSearch, setCustomerSearch,
    customers, searchingCustomers, customerSearchFalhou, tentarBuscaDeNovo,
    // Selection
    selectedCustomer, setSelectedCustomer,
    loadingCustomer,
    customerUserId, setCustomerUserId,
    requiresPo,
    // Prices
    customerPricesOben, setCustomerPricesOben,
    customerPricesColacor, setCustomerPricesColacor,
    // Datas do último praticado (janela 180d da partida por tier)
    customerPriceDatesOben, customerPriceDatesColacor,
    // Parcelas
    selectedParcelaOben, setSelectedParcelaOben: escolherParcelaOben,
    selectedParcelaColacor, setSelectedParcelaColacor: escolherParcelaColacor,
    parcelasManuaisDaSelecao,
    customerParcelaRankingOben,
    customerParcelaRankingColacor,
    // Addresses (lista vem do useQuery; selectedAddress permanece como state)
    addresses,
    selectedAddress, setSelectedAddress,
    // History (vem do useQuery; sem setter público)
    customerPurchaseHistory,
    // Vendedor
    vendedorDivergencias, validatingVendedor, estadoVendedor,
    estadoCadastro,
    // Actions
    selectCustomer, clearCustomer, waitForAccountEnsure, tokenDaSelecao,
    // #4413 (P0-9): preço praticado indisponível = tabela provisória, trava no fechar
    precosPraticados, precoTabelaConfirmado, recarregandoPrecos,
    tentarPrecosPraticadosDeNovo, confirmarPrecoDeTabela, desfazerConfirmacaoDoPadrao,
  };
}
