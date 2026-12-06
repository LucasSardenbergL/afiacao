import { useState, useMemo, useRef } from 'react';
import { useNavigate } from 'react-router-dom';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { supabase } from '@/integrations/supabase/client';
import { travasReciboDoCupom } from '@/components/sales/print/travaRecibo';
import type { Json } from '@/integrations/supabase/types';
import { STATUS_NAO_VENDA_POSTGREST } from '@/lib/farmer/universo-pedidos';
import { useQuery } from '@tanstack/react-query';
import { Printer, ArrowLeft } from 'lucide-react';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { format } from 'date-fns';
import { dataDoSeletor, diaDoSeletor, janelaQueryDiaCivil, pedidoNoDiaCivil } from '@/lib/pedido/dia-civil';
import { hojeSP } from '@/lib/time/sp-day';
import { openPrintOrder, type PrintOrderData } from '@/components/OrderPrintLayout';
import {
  COMPANY_LABELS, COMPANY_COLORS, getPeriod,
  type CompanyFilter, type SalesOrderRow,
  type EnrichedOrder, itemDaOsParaImpressao, itensOuIlegivel, algumSemPayload, NOME_CLIENTE_AUSENTE,
} from '@/components/sales/print/types';
import { omiePayloadDoJson } from '@/lib/pedido/itens-json';
import { FORMAS_IMPRESSAO_QUERY_KEY, FORMAS_IMPRESSAO_STALE_MS, lerFormasDaImpressao } from '@/components/sales/print/formasDaImpressao';
import { AvisoFormasPagamento } from '@/components/sales/AvisoFormasPagamento';
import { buildPrintData, buildSingleOrderHtml, buildPrintDocument, MOTIVO_TOTAL_OS_NAO_APURADO } from '@/components/sales/print/buildPrintHtml';
import { lerContatoDaImpressao, type ContatoDaImpressao } from '@/components/sales/print/contatoDaImpressao';
import { AVISO_JANELA_BLOQUEADA, fecharJanela, reservarJanela } from '@/components/salesOrders/janela';
import { buscarDescontosItens } from '@/components/sales/print/buscarDescontosItens';
import { leituraDoPedido, mensagemAvisoDesconto, type LeituraDescontosItens } from '@/components/sales/print/descontoCupom';
import { PrintFilters } from '@/components/sales/print/PrintFilters';
import { OrderGroup } from '@/components/sales/print/OrderGroup';
import { toast } from 'sonner';
import { descricaoDaParcela } from '@/components/sales/print/parcelas';
import { codigoDaCondicao, condicaoDaLinha, resolverCondicaoDoCupom } from '@/components/sales/print/condicaoDoCupom';
import { coletarEmLotesConcorrente, CONCORRENCIA_LOTES } from '@/lib/lotes';
import { fetchAllPages } from '@/lib/postgrest';
import { hashDaImportadaDoRecibo, semReciboComImportadaViva } from '@/components/sales/print/semGemeoDoApp';

// #36: `.in('user_id', ids)` com o dia inteiro de clientes estoura a URL do PostgREST (~8 KB) em dia cheio —
// a leitura falhava inteira. Mesmo lote de `IDS_POR_LOTE_EXCLUSAO` (useSalesOrders): 100 UUIDs ≈ 3,7 KB.
const IDS_POR_LOTE = 100;
// A RPC de payload vai por POST (sem teto de URL); o lote só a mantém abaixo do corte de 1.000 linhas.
const PAYLOADS_POR_LOTE = 500;
// Hashes por `.in()`: cada lote devolve no máximo 1 linha por hash (índice único) — bem abaixo do teto de 1.000.
const HASHES_POR_LOTE = 200;

const SalesPrintDashboard = () => {
  const navigate = useNavigate();
  // "Hoje" é o dia civil de SÃO PAULO (leva 6, P2-A), não o do navegador: fora de SP, perto da virada,
  // a folha abria no dia errado.
  const [selectedDate, setSelectedDate] = useState<Date>(() => dataDoSeletor(hojeSP()));
  const [selectedCompanies, setSelectedCompanies] = useState<CompanyFilter[]>(['oben', 'colacor', 'afiacao']);
  const [selectedPeriod, setSelectedPeriod] = useState<'all' | 'manha' | 'tarde'>('all');
  const [selectedOrders, setSelectedOrders] = useState<Set<string>>(new Set());
  const [imprimindo, setImprimindo] = useState(false);
  const imprimindoRef = useRef(false);
  // P2-4 (revisão final): trocar a data, a empresa ou o período ZERA a seleção — o "N selecionado(s)" não conta
  // pedido que saiu da tela, e o "Selecionar todos" não decide pelo tamanho de uma seleção de outro recorte.
  const trocarData = (d: Date) => { setSelectedOrders(new Set()); setSelectedDate(d); };
  const trocarPeriodo = (p: 'all' | 'manha' | 'tarde') => { setSelectedOrders(new Set()); setSelectedPeriod(p); };

  // Janela de query = união do dia de SP (pedidos do wizard) com o dia UTC (pedidos do
  // sync Omie, created_at data-pura à meia-noite UTC). Mais larga que o dia exibido —
  // o pertencimento real é re-decidido em filteredOrders via pedidoNoDiaCivil.
  const diaSelecionado = diaDoSeletor(selectedDate);
  const { inicioIso: dayStart, fimIso: dayEnd } = janelaQueryDiaCivil(diaSelecionado);
  const salesQueryKey = ['sales-print', 'sales', dayStart];

  // Fetch company logos from Omie
  const { data: companyLogos = {} } = useQuery({
    queryKey: ['sales-print-company-logos'],
    queryFn: async () => {
      try {
        const { data } = await supabase.functions.invoke('omie-cliente', {
          body: { action: 'buscar_logos_empresas' },
        });
        return (data?.logos || {}) as Record<string, string | null>;
      } catch (_) { return {}; }
    },
    staleTime: 1000 * 60 * 60 * 24, // cache 24h
  });

  // Fetch sales_orders for the selected date
  // Fetch payment terms map (code -> description)
  // O mapa código→descrição rotula a condição de pagamento na VIA IMPRESSA que vai ao
  // cliente. Sob degradação (edge #1597), as "formas" são 8 genéricas HARDCODED, não as
  // do Omie — usá-las aqui fabricaria um rótulo ("30/60 dias") para um código cuja
  // descrição real ninguém leu. Money-path §2, ausente ≠ zero: a conta degradada não entra
  // no mapa, o código cru aparece na via (dado bruto verdadeiro) e a tela avisa o porquê.
  const { data: formasPagamento, isError: formasFalharam, isPending: formasPendentes, refetch: recarregarFormas } = useQuery({
    queryKey: FORMAS_IMPRESSAO_QUERY_KEY,
    queryFn: lerFormasDaImpressao,
    staleTime: FORMAS_IMPRESSAO_STALE_MS,
  });
  // useMemo estabiliza a referência: `?? {}` criaria um objeto novo a cada render e
  // invalidaria o useMemo de `filteredOrders`, que tem `formasMap` nas deps.
  const formasMap = useMemo(() => formasPagamento?.mapa ?? {}, [formasPagamento]);
  // L2-d: a query que FALHOU (sem `data`) é as duas contas sem descrição — nunca "nenhuma degradada".
  const contasComFormasDegradadas = formasFalharam ? ['oben', 'colacor'] : (formasPagamento?.contasDegradadas ?? []);

  const { data: salesOrders = [], isLoading: loadingSales, error: erroSales, refetch: recarregarSales } = useQuery({
    queryKey: salesQueryKey,
    queryFn: async () => {
      // Colunas explícitas (PR0.0-bis): omie_payload fechado à leitura de `authenticated` —
      // um `.select('*')` daria 42501 (o * inteiro cai).
      // Paginado (leva 6): o PostgREST capa em 1.000 linhas EM SILÊNCIO — a folha sairia truncada.
      // `.order` estável (+id) para a paginação não pular nem repetir linha. Página que falha LANÇA.
      const data = await fetchAllPages(
        (de, ate) => supabase
          .from('sales_orders')
          .select('id, customer_user_id, account, omie_numero_pedido, created_at, items, subtotal, total, discount, notes, status, order_date_kpi, hash_payload, omie_pedido_id')
          .gte('created_at', dayStart)
          .lte('created_at', dayEnd)
          // Imprime o que foi VENDIDO no dia: o universo canônico. O `.neq('cancelado')` deixava
          // orçamento e rascunho saírem na folha, e o pedido apagado também.
          .not('status', 'in', STATUS_NAO_VENDA_POSTGREST)
          .is('deleted_at', null)
          .order('created_at', { ascending: true })
          .order('id', { ascending: true })
          .range(de, ate),
        'sales-print/sales_orders',
      );
      // O contato (documento, telefone, endereço) NÃO se lê aqui: só no clique de imprimir, dos pedidos que vão
      // ao papel (revisão final /sales, P2-3 — cada leitura grava o ledger LGPD).
      // Leva 11: o recibo do app cujo PV tem importada VIVA não sai — o PV sai pela importada (a autoridade),
      // no dia e com o status dela. A existência é lida À PARTE, sem filtro de dia/status: importada
      // cancelada ou de outro dia também descarta o recibo. Leitura que falha LANÇA (nunca imprime o recibo
      // velho por falta de dado).
      const hashesRecibo = [...new Set(data.map(hashDaImportadaDoRecibo).filter((h): h is string => h !== null))];
      const vivas = await coletarEmLotesConcorrente(hashesRecibo, HASHES_POR_LOTE, CONCORRENCIA_LOTES, async (lote) => {
        const r = await supabase.from('sales_orders').select('hash_payload').in('hash_payload', lote).is('deleted_at', null);
        if (r.error) throw r.error;
        return r.data ?? [];
      });
      const hashesVivos = new Set(vivas.map((v) => v.hash_payload).filter((h): h is string => typeof h === 'string'));
      const rows: SalesOrderRow[] = semReciboComImportadaViva(data, hashesVivos).map(({ omie_pedido_id: _pid, ...r }) => ({
        ...r,
        ...itensOuIlegivel(r.items, `sales_orders ${r.id}`),
        // A coluna é `discount`; o cupom lê `desconto` — sem isto o desconto do cabeçalho sumia (Codex).
        desconto: r.discount ?? undefined,
      }));
      // A impressão lê a condição de pagamento (colunas `condicao_*`, leva 10 — ou o payload do pedido do app) e
      // cabecalho.codigo_cliente do payload — recupera em LOTE pelo canal staff SECDEF e re-injeta em cada linha.
      const ids = rows.map((r) => r.id);
      if (ids.length === 0) return rows;
      // Em lotes (leva 6): o `.rpc()` também capa em 1.000 linhas — sem isto o pedido além do corte
      // sairia sem a condição de pagamento E sem a marca de falha.
      let pl: Array<{ id: string; omie_payload: Json | null; condicao_parcela_codigo: string | null; condicao_qtde_parcelas: number | null; condicao_lida_em: string | null }> = [];
      let plErr: unknown = null;
      try {
        pl = await coletarEmLotesConcorrente(ids, PAYLOADS_POR_LOTE, CONCORRENCIA_LOTES, async (lote) => {
          const r = await supabase.rpc('staff_get_sales_order_impressao', { p_order_ids: lote });
          if (r.error) throw r.error;
          return r.data ?? [];
        });
      } catch (e) {
        plErr = e;
      }
      if (plErr) {
        // Degrada honestamente: impressão sem codigo_parcela/codigo_cliente (supabase.rpc RETORNA o
        // erro, não lança). Cada linha sai MARCADA (leva 6, P2-B): o clique de impressão avisa a equipe
        // e derruba este cache — senão o "tente de novo" reimprimia a mesma falha por 60 s.
        console.warn('[SalesPrintDashboard] payload staff indisponível (impressão sem parcela):', plErr);
        return rows.map((r) => ({ ...r, payloadIndisponivel: true as const }));
      }
      const porId = new Map(pl.map((p) => [p.id, p]));
      // A RPC devolve uma linha para TODO pedido existente. Id que não voltou é leitura incompleta, não "sem condição":
      // marca, e a impressão espera (leva 9, revisão do N2). Payload NULL é a regra do importado (leva 10): a condição
      // dele vem das colunas `condicao_*` — sem leitura, "não lida", nunca o papel de um pedido à vista.
      return rows.map(({ hash_payload, ...r }) => {
        const linha = porId.get(r.id);
        if (!linha) return { ...r, payloadIndisponivel: true as const };
        const payload = omiePayloadDoJson(linha.omie_payload, `sales_orders ${r.id}`) ?? undefined;
        return {
          ...r,
          omie_payload: payload,
          condicao_cupom: resolverCondicaoDoCupom({
            origemOmie: typeof hash_payload === 'string' && hash_payload.startsWith('omie_'),
            status: r.status,
            condicao: condicaoDaLinha(linha),
            codigoDoPayload: payload?.cabecalho?.codigo_parcela,
          }),
        };
      });
    },
  });

  // Fetch afiação orders for the selected date
  const { data: afiacaoOrders = [], isLoading: loadingAfiacao, error: erroAfiacao, refetch: recarregarAfiacao } = useQuery({
    queryKey: ['sales-print', 'afiacao', dayStart],
    queryFn: async () => {
      // Paginado como a leitura de vendas (leva 6): sem isto, > 1.000 OS no dia sairiam truncadas caladas.
      const data = await fetchAllPages(
        (de, ate) => supabase
          .from('orders')
          // Onda D 4b-3: só o que a folha usa. O `*` trazia `orders.address` (rua da OS) para o navegador
          // ANTES do ledger; o endereço impresso da OS vem dos `enderecos` da `contato_cliente_operacional`
          // (ordem_servico/lista_os, abaixo), que registra a exceção fora da carteira.
          .select('id, user_id, created_at, items, subtotal, total, notes, status')
          .gte('created_at', dayStart)
          .lte('created_at', dayEnd)
          .neq('status', 'cancelado')
          .order('created_at', { ascending: true })
          .order('id', { ascending: true })
          .range(de, ate),
        'sales-print/orders',
      );
      // `orders` (afiação) NÃO tem `customer_user_id` nem `omie_numero_pedido`: antes um cast a
      // vestia de `SalesOrderRow` e os dois chegavam `undefined`. O cliente é `user_id` (os
      // consumidores já liam `customer_user_id || user_id`).
      return data.map((o): SalesOrderRow => {
        const lido = itensOuIlegivel(o.items, `orders ${o.id}`);
        return {
          ...o,
          customer_user_id: o.user_id,
          omie_numero_pedido: null,
          ...lido,
          items: lido.items.map(itemDaOsParaImpressao),
          account: 'afiacao',
          // Sem `o.total || 0` (leva 5, P2-4): subtotal 0 com total ≠ 0 é o DEFAULT não preenchido → "—".
          subtotal: o.subtotal === 0 && o.total !== 0 ? null : o.subtotal,
          // Espelho (revisão final, P2-2): total 0 com subtotal ≠ 0 é o DEFAULT não preenchido — a OS não sai com
          // "TOTAL R$ 0,00"; fica "a orçar" na lista e a impressão recusa (como o /sales, feed.ts).
          total: o.total === 0 && o.subtotal !== 0 ? null : o.total,
        };
      });
    },
  });

  // Enrich orders with customer profile data
  // Empresa do cupom vem do pedido (revisão /sales #26): antes `colacor ? colacor : oben`, e qualquer
  // outra conta saía com o CNPJ da Oben. Conta que não é oben/colacor e pedido de itens ilegíveis
  // (#27) ficam FORA da folha — contados no aviso, nunca impressos como outra empresa ou vazios.
  // (`colacor_sc` em sales_orders: 0 linhas em 2026-11-27; aqui não vira 'afiacao' porque essa chave
  // também desliga a leitura do desconto de item, que é da venda.)
  const { allOrdersRaw, foraDaImpressao } = useMemo(() => {
    const fora: string[] = [];
    const sales: EnrichedOrder[] = [];
    // Só o dia civil escolhido entra no aviso — a janela da query inclui horas dos dias vizinhos (Codex).
    for (const o of salesOrders.filter((p) => pedidoNoDiaCivil(p.created_at, diaSelecionado))) {
      if (o.itensIlegiveis) fora.push(`${o.omie_numero_pedido ?? o.id.slice(0, 8)}: itens ilegíveis`);
      else if (o.account === 'oben' || o.account === 'colacor') sales.push({ ...o, _company: o.account });
      else fora.push(`${o.omie_numero_pedido ?? o.id.slice(0, 8)}: empresa não reconhecida (${o.account ?? 'vazia'})`);
    }
    const afiacao: EnrichedOrder[] = [];
    for (const o of afiacaoOrders.filter((p) => pedidoNoDiaCivil(p.created_at, diaSelecionado))) {
      if (o.itensIlegiveis) fora.push(`OS ${o.id.slice(0, 8)}: itens ilegíveis`);
      else afiacao.push({ ...o, _company: 'afiacao' });
    }
    return { allOrdersRaw: [...sales, ...afiacao], foraDaImpressao: fora };
  }, [salesOrders, afiacaoOrders, diaSelecionado]);

  // Fetch customer profiles
  const customerIds = useMemo(() => {
    const ids = new Set<string>();
    allOrdersRaw.forEach(o => {
      if (o.customer_user_id) ids.add(o.customer_user_id);
      if (o.user_id) ids.add(o.user_id);
    });
    return [...ids];
  }, [allOrdersRaw]);

  const { data: nomes = [], isError: nomesFalharam, isPending: nomesPendentes, refetch: recarregarNomes } = useQuery({
    queryKey: ['sales-print-profiles', customerIds],
    queryFn: async () => {
      if (customerIds.length === 0) return [];
      // L2-d: o erro LANÇA — antes `{ data }` sem `error` virava [] e a folha saía com "Cliente" no lugar do nome.
      return coletarEmLotesConcorrente(customerIds, IDS_POR_LOTE, CONCORRENCIA_LOTES, async (lote) => {
        const { data, error } = await supabase
          .from('profiles')
          .select('user_id, name')
          .in('user_id', lote);
        if (error) throw error;
        return data ?? [];
      });
    },
    enabled: customerIds.length > 0,
  });
  // Código do cliente (conta colacor_sc) p/ address lookup — via view fresca account-correta.
  const { data: omieClientes = [], isError: codigosOmieFalharam, refetch: recarregarCodigosOmie } = useQuery({
    queryKey: ['sales-print-omie-map-fresco', customerIds],
    queryFn: async () => {
      if (customerIds.length === 0) return [];
      // P0-B-bis PR-4 (#12): o código é usado p/ consultar endereço via `omie-cliente` (que bate na conta
      // colacor_sc) → lê da view fresca omie_customer_account_map_fresco com account=colacor_sc
      // (document-first, TTL 7d). O filtro antigo .eq('empresa_omie','colacor') era inócuo (o espelho é
      // 100% 'colacor' rotulado). Miss na fresca → sem código → cai no fallback por documento (fail-closed).
      return coletarEmLotesConcorrente(customerIds, IDS_POR_LOTE, CONCORRENCIA_LOTES, async (lote) => {
        const { data, error } = await supabase
          .from('omie_customer_account_map_fresco')
          .select('user_id, omie_codigo_cliente')
          .eq('account', 'colacor_sc')
          .in('user_id', lote);
        if (error) throw error;
        return data ?? [];
      });
    },
    enabled: customerIds.length > 0,
  });

  const nomePorCliente = useMemo(() => {
    const m = new Map<string, string | null>();
    nomes.forEach((p) => m.set(p.user_id, p.name));
    return m;
  }, [nomes]);

  // Build omie codigo_cliente map from omie_clientes table + order payloads as fallback
  const omieClienteMap = useMemo(() => {
    const m = new Map<string, number>();
    // view fresca é nulável (user_id/omie_codigo_cliente string|null / number|null) → guarda os dois;
    // linha sem par completo cai no fallback por payload/documento abaixo (fail-closed).
    omieClientes.forEach(oc => {
      if (oc.user_id != null && oc.omie_codigo_cliente != null) m.set(oc.user_id, oc.omie_codigo_cliente);
    });
    // Fallback: extract codigo_cliente from order payloads for customers not in omie_clientes
    allOrdersRaw.forEach(o => {
      const custId = o.customer_user_id || o.user_id;
      if (custId && !m.has(custId)) {
        const cc = o.omie_payload?.cabecalho?.codigo_cliente;
        if (typeof cc === 'number' && cc) m.set(custId, cc);
      }
    });
    return m;
  }, [omieClientes, allOrdersRaw]);

  // Enriched and filtered orders
  const filteredOrders = useMemo(() => {
    return allOrdersRaw
      // A janela de query é a união dos dois regimes (pega pedidos de dias vizinhos
      // na borda) — aqui cada pedido é atribuído ao SEU dia civil, sem duplicação.
      .filter(o => pedidoNoDiaCivil(o.created_at, diaSelecionado))
      .filter(o => selectedCompanies.includes(o._company))
      .filter(o => {
        if (selectedPeriod === 'all') return true;
        return getPeriod(o.created_at) === selectedPeriod;
      })
      .map(o => {
        const custId = o.customer_user_id || o.user_id || '';

        // Descrição da condição pelo mapa de formas DA CONTA; sem ela, o código cru (buildPrintData).
        const parcelaCode = o.condicao_cupom ? codigoDaCondicao(o.condicao_cupom) : o.omie_payload?.cabecalho?.codigo_parcela;
        const condPagamento = o.cond_pagamento
          || descricaoDaParcela(formasMap, o._company, parcelaCode)
          || parcelaCode
          || undefined;

        return {
          ...o,
          customer_name: o.customer_name || nomePorCliente.get(custId) || NOME_CLIENTE_AUSENTE,
          cond_pagamento: condPagamento,
        };
      });
  }, [allOrdersRaw, diaSelecionado, selectedCompanies, selectedPeriod, nomePorCliente, formasMap]);

  // Group by company then period
  const grouped = useMemo(() => {
    const result: Record<CompanyFilter, { manha: typeof filteredOrders; tarde: typeof filteredOrders }> = {
      oben: { manha: [], tarde: [] },
      colacor: { manha: [], tarde: [] },
      afiacao: { manha: [], tarde: [] },
    };
    filteredOrders.forEach(o => {
      const period = getPeriod(o.created_at);
      result[o._company][period].push(o);
    });
    return result;
  }, [filteredOrders]);

  const toggleCompany = (c: CompanyFilter) => {
    setSelectedOrders(new Set());
    setSelectedCompanies(prev =>
      prev.includes(c) ? prev.filter(x => x !== c) : [...prev, c]
    );
  };

  const toggleOrder = (id: string) => {
    setSelectedOrders(prev => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  const selectAll = () => {
    if (selectedOrders.size === filteredOrders.length) {
      setSelectedOrders(new Set());
    } else {
      setSelectedOrders(new Set(filteredOrders.map(o => o.id)));
    }
  };

  // Desconto de cada item (order_items.desconto_valor): o jsonb `items`, de onde saem as linhas do
  // cupom, é BRUTO. Lido em lote para os pedidos de venda da janela; afiação (tabela `orders`) não
  // tem order_items. Leitura que ainda não aconteceu vira AVISO na impressão, nunca "sem desconto".
  const salesOrderIds = useMemo(() => salesOrders.map((o) => o.id), [salesOrders]);
  const descontosQuery = useQuery({
    queryKey: ['sales-print', 'descontos-itens', salesOrderIds],
    queryFn: () => buscarDescontosItens(salesOrderIds),
    enabled: salesOrderIds.length > 0,
  });
  const leituraDescontosDo = (o: EnrichedOrder): LeituraDescontosItens =>
    o._company === 'afiacao' ? { estado: 'nao-se-aplica' } : leituraDoPedido(descontosQuery.data, o.id);

  // O aviso é da EQUIPE, não do papel: saiu cupom sem a quebra de um desconto que existe ou que não
  // se conseguiu ler (ex.: cabeçalho ainda bruto até o deploy/reprocess do #2469 alcançá-lo).
  const avisarDescontos = (avisos: Array<string | undefined>) => {
    const aviso = mensagemAvisoDesconto(avisos);
    if (aviso) toast.warning(aviso.titulo, { description: aviso.descricao });
  };


  // L2-d: sem o nome (profiles) a via sairia com "Cliente" — a impressão espera a leitura, em vez de imprimir o que
  // não leu. Enquanto a leitura ainda corre (1ª carga ou as novas tentativas do react-query) também espera — `isError`
  // só acende quando as tentativas acabam (revisão Caminho B, P3-1). `isPending` de query DESLIGADA (sem ids) é true
  // para sempre: só conta com a query habilitada. O contato (documento/endereço) é lido NO CLIQUE (P2-3).
  const lendoNomes = customerIds.length > 0 && nomesPendentes;
  // Formas de pagamento (revisão Fable pós-leva 6): enquanto a edge do Omie ainda responde, `formasMap` é `{}` e
  // nenhuma conta está degradada — a via de venda sairia com "Prazo: 001" (código cru) sem aviso. Espera também.
  const lendoFormas = salesOrders.length > 0 && formasPendentes;
  // Leva 9 (N2): sem o payload a via sai SEM "Prazo"/"Vencimentos" — igual à de um pedido à vista. Ausente ≠
  // à vista: a impressão espera a leitura (como os nomes), em vez de imprimir e avisar depois do papel na mão.
  const payloadFalhou = algumSemPayload(salesOrders);
  const bloqueioImpressao = nomesFalharam
    ? 'Não consegui ler o nome dos clientes — a folha sairia sem esse dado. Tente de novo antes de imprimir.'
    : payloadFalhou
      ? 'Não consegui ler a condição de pagamento dos pedidos — a via sairia sem o prazo, como se fosse à vista. Tente de novo antes de imprimir.'
    : lendoNomes
      ? 'Ainda estou lendo o nome dos clientes. Aguarde um instante para imprimir.'
      : lendoFormas
        ? 'Ainda estou lendo as condições de pagamento. Aguarde um instante para imprimir.'
        : null;

  const comContato = (o: EnrichedOrder, contato: ContatoDaImpressao): EnrichedOrder => {
    const c = contato.porPedido.get(o.id);
    return {
      ...o,
      customer_document: c?.documento ?? '',
      customer_phone: c?.telefone ?? '',
      customer_address: c?.endereco ?? '',
    };
  };

  /**
   * Fluxo ÚNICO do clique (lote e avulso). A janela abre ANTES do 1º `await` (senão o bloqueador de pop-up a barra
   * calado); bloqueada → avisa e NÃO lê o contato nem diz que imprimiu (P2-4). O contato é lido aqui, uma vez, só dos
   * pedidos que vão ao papel (P2-3); falhou → fecha a janela e nada sai.
   */
  const imprimir = async (pedidos: EnrichedOrder[], escrever: (janela: Window, vias: PrintOrderData[]) => boolean) => {
    if (bloqueioImpressao) { toast.error(bloqueioImpressao); return; }
    if (imprimindoRef.current) return;
    // OS com o total no DEFAULT (P2-2): não vai ao papel com "TOTAL R$ 0,00".
    const semTotal = pedidos.filter((o) => o.total === null);
    const toPrint = pedidos.filter((o) => o.total !== null);
    if (semTotal.length > 0) {
      toast.error(semTotal.length === 1 ? 'Uma OS ficou fora da impressão' : `${semTotal.length} OS ficaram fora da impressão`, {
        description: MOTIVO_TOTAL_OS_NAO_APURADO,
      });
    }
    if (toPrint.length === 0) return;
    const janela = reservarJanela();
    if (!janela) {
      toast.error(AVISO_JANELA_BLOQUEADA.titulo, { description: AVISO_JANELA_BLOQUEADA.descricao });
      return;
    }
    imprimindoRef.current = true;
    setImprimindo(true);
    let contato: ContatoDaImpressao;
    try {
      contato = await lerContatoDaImpressao(toPrint, omieClienteMap);
    } catch (e) {
      console.warn('[SalesPrintDashboard] contato do cliente não carregou:', e);
      fecharJanela(janela);
      toast.error('Não consegui ler o documento, o telefone e o endereço dos clientes', {
        description: 'Nada foi impresso — a folha sairia sem esses dados. Tente de novo em instantes.',
      });
      return;
    } finally {
      imprimindoRef.current = false;
      setImprimindo(false);
    }
    // 2.2 · B3: pedido com recibo não confirmado fica fora da folha (gate desligado: nem consulta, mapa vazio).
    const travas = await travasReciboDoCupom(supabase, toPrint.map((o) => o.id));
    if (travas.size > 0) {
      const n = travas.size;
      toast.error(n === 1 ? '1 pedido não impresso' : `${n} pedidos não impressos`, {
        description: [...new Set(travas.values())].join(' '),
      });
    }
    const liberados = travas.size > 0 ? toPrint.filter((o) => !travas.has(o.id)) : toPrint;
    if (liberados.length === 0) { fecharJanela(janela); return; }
    const prontos = liberados.map((o) => comContato(o, contato));
    let escreveu: boolean;
    let vias: PrintOrderData[];
    try {
      vias = prontos.map((o) => buildPrintData(o, o._company, companyLogos, leituraDescontosDo(o)));
      escreveu = escrever(janela, vias);
    } catch (e) {
      // Falha ao MONTAR a via (não é pop-up): fecha o "Preparando…" e diz o que houve — nada foi impresso.
      console.warn('[SalesPrintDashboard] não consegui montar a impressão:', e);
      fecharJanela(janela);
      toast.error('Não consegui montar a impressão', { description: 'Nada foi impresso. Recarregue a página e tente de novo.' });
      return;
    }
    if (!escreveu) {
      // O usuário fechou a janela enquanto o contato carregava: nada foi impresso.
      toast.error(AVISO_JANELA_BLOQUEADA.titulo, { description: AVISO_JANELA_BLOQUEADA.descricao });
      return;
    }
    avisarDescontos(vias.map((d) => d.avisoDesconto));
    if (contato.enderecosOmieSemLeitura > 0) {
      const n = contato.enderecosOmieSemLeitura;
      toast.warning(n === 1 ? '1 endereço do Omie não carregou' : `${n} endereços do Omie não carregaram`, {
        description: 'A via desses clientes saiu sem endereço. Tente imprimir de novo em instantes.',
      });
    }
  };

  const printSelected = () => imprimir(filteredOrders.filter((o) => selectedOrders.has(o.id)), (janela, vias) => {
    const paginas = vias.map((d) => buildSingleOrderHtml(d));
    const html = buildPrintDocument(paginas, format(selectedDate, 'dd/MM/yyyy'));
    if (janela.closed) return false;
    // Sobre o "Preparando…" já fechado, o `write` reabre e zera o documento (como o `openPrintOrder`). Se lançar,
    // o `imprimir` fecha a janela e avisa que não montou (não é "pop-up bloqueado").
    janela.document.write(html);
    janela.document.close();
    return true;
  });

  const printSingle = (order: EnrichedOrder) => imprimir([order], (janela, [via]) => openPrintOrder(via, janela));

  const isLoading = loadingSales || loadingAfiacao;
  // L2-d: a falha de qualquer das duas leituras do dia NÃO é "Nenhum pedido encontrado".
  const leiturasDoDiaFalharam = [
    erroSales ? 'pedidos de venda' : null,
    erroAfiacao ? 'ordens de serviço de afiação' : null,
  ].filter((x): x is string => x !== null);
  const avisosDeLeitura = [
    nomesFalharam ? { chave: 'nomes', texto: 'Os nomes dos clientes não carregaram.', recarregar: recarregarNomes } : null,
    payloadFalhou ? { chave: 'condicao', texto: 'A condição de pagamento dos pedidos não carregou: a impressão fica travada até ler.', recarregar: recarregarSales } : null,
    codigosOmieFalharam ? { chave: 'codigos', texto: 'Os códigos Omie dos clientes não carregaram: o endereço do Omie pode faltar na folha.', recarregar: recarregarCodigosOmie } : null,
  ].filter((x): x is NonNullable<typeof x> => x !== null);

  return (
    <div className="max-w-4xl mx-auto space-y-6 pb-6">
      <main className="space-y-6">
        {/* Header */}
        <div className="flex items-center gap-3">
          <Button variant="ghost" size="icon" onClick={() => navigate('/sales')}>
            <ArrowLeft className="h-5 w-5" />
          </Button>
          <div>
            <h1 className="text-xl font-bold">Impressão de Pedidos</h1>
            <p className="text-sm text-muted-foreground">Selecione a data e empresa para imprimir</p>
          </div>
        </div>

        {/* Degradação da listagem de condições: a via impressa sai com o CÓDIGO da parcela
            em vez da descrição — melhor um código cru verdadeiro que um rótulo genérico
            errado no documento que vai ao cliente. */}
        <AvisoFormasPagamento
          degradado={contasComFormasDegradadas.length > 0}
          onRecarregar={() => { void recarregarFormas(); }}
          texto={
            'Condições do Omie indisponíveis para '
            + contasComFormasDegradadas.map((c) => (c === 'oben' ? 'Oben' : 'Colacor')).join(' e ')
            + '. A impressão mostra o CÓDIGO da condição no lugar da descrição, para não '
            + 'imprimir um prazo que não foi conferido.'
          }
        />

        {leiturasDoDiaFalharam.length > 0 && (
          <div role="alert" data-testid="leitura-do-dia-falhou" className="rounded-md border border-status-error/40 p-3 text-sm text-status-error space-y-2">
            <p>
              Não consegui ler os {leiturasDoDiaFalharam.join(' e as ')} deste dia — a lista abaixo está incompleta
              {leiturasDoDiaFalharam.length === 2 ? ' (vazia)' : ''}, não é "sem pedido".
            </p>
            <Button variant="outline" size="sm" onClick={() => { if (erroSales) void recarregarSales(); if (erroAfiacao) void recarregarAfiacao(); }}>
              Tentar de novo
            </Button>
          </div>
        )}

        {avisosDeLeitura.map((a) => (
          <div key={a.chave} role="alert" data-testid={`aviso-leitura-${a.chave}`} className="rounded-md border border-status-warning/40 p-3 text-sm text-status-warning flex items-center justify-between gap-3">
            <span>{a.texto}</span>
            <Button variant="outline" size="sm" onClick={() => { void a.recarregar(); }}>Tentar de novo</Button>
          </div>
        ))}

        {foraDaImpressao.length > 0 && (
          <div role="alert" data-testid="fora-da-impressao" className="rounded-md border border-status-warning/40 p-3 text-sm text-status-warning">
            {foraDaImpressao.length === 1 ? '1 pedido do dia ficou' : `${foraDaImpressao.length} pedidos do dia ficaram`} fora
            da impressão: {foraDaImpressao.join(' · ')}.
          </div>
        )}

        {/* Filters */}
        <PrintFilters
          selectedDate={selectedDate}
          setSelectedDate={trocarData}
          selectedPeriod={selectedPeriod}
          setSelectedPeriod={trocarPeriodo}
          selectedCompanies={selectedCompanies}
          toggleCompany={toggleCompany}
        />

        {/* Actions bar */}
        <div className="flex items-center justify-between">
          <Button variant="outline" size="sm" onClick={selectAll}>
            {selectedOrders.size === filteredOrders.length && filteredOrders.length > 0 ? 'Desmarcar todos' : 'Selecionar todos'}
          </Button>
          <div className="flex items-center gap-2">
            <span className="text-sm text-muted-foreground">{selectedOrders.size} selecionado(s)</span>
            <Button onClick={() => { void printSelected(); }} disabled={selectedOrders.size === 0 || bloqueioImpressao !== null || imprimindo} className="gap-2">
              <Printer className="h-4 w-4" />
              Imprimir selecionados
            </Button>
          </div>
        </div>

        {/* Orders grouped by company + period */}
        {isLoading ? (
          <PageSkeleton variant="list" />
        ) : filteredOrders.length === 0 && leiturasDoDiaFalharam.length === 0 ? (
          <Card>
            <CardContent className="py-12 text-center text-muted-foreground">
              Nenhum pedido encontrado para esta data e filtros.
            </CardContent>
          </Card>
        ) : (
          selectedCompanies.map(company => {
            const companyOrders = [...grouped[company].manha, ...grouped[company].tarde];
            if (companyOrders.length === 0) return null;
            return (
              <Card key={company}>
                <CardHeader className="pb-3">
                  <CardTitle className="flex items-center gap-2 text-base">
                    <Badge variant="outline" className={COMPANY_COLORS[company]}>{COMPANY_LABELS[company]}</Badge>
                    <span className="text-muted-foreground text-sm font-normal">{companyOrders.length} pedido(s)</span>
                  </CardTitle>
                </CardHeader>
                <CardContent className="space-y-4">
                  <OrderGroup company={company} period="manha" orders={grouped[company].manha} selectedOrders={selectedOrders} onToggleOrder={toggleOrder} onPrintSingle={(o) => { void printSingle(o); }} />
                  <OrderGroup company={company} period="tarde" orders={grouped[company].tarde} selectedOrders={selectedOrders} onToggleOrder={toggleOrder} onPrintSingle={(o) => { void printSingle(o); }} />
                </CardContent>
              </Card>
            );
          })
        )}
      </main>
    </div>
  );
};

export default SalesPrintDashboard;
