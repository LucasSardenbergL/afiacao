// Lógica da listagem de pedidos de venda — sobre a view order_feed (read model único).
//
// A view tem ~32 k pedidos. A listagem abre com uma página de FEED_PAGE_SIZE (ordem estável:
// created_at desc, origin, id) e carrega mais ao rolar, por CURSOR (keyset) — não por offset; aba de empresa e busca vão como filtro
// pro servidor, então a busca alcança TODOS os pedidos. Antes a tela drenava 5 × 1.000 linhas a
// cada abertura (1,19 MB) e filtrava em JS — a busca não achava pedido fora desse recorte
// (plano v4, lote 8 — C3). A busca compara com a coluna `busca` da view (migration 20261101221452).
// Spec original da view: docs/superpowers/specs/2026-06-06-order-feed-view-unificada-design.md
import { useState, useEffect, useMemo, useRef } from 'react';
import { useNavigate } from 'react-router-dom';
import { keepPreviousData, useInfiniteQuery, useQuery, useQueryClient, type InfiniteData } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { travasReciboDoCupom } from '@/components/sales/print/travaRecibo';
import { useAuth } from '@/contexts/AuthContext';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { useUrlState } from '@/hooks/useUrlState';
import { toast } from 'sonner';
import { shareOrderViaWhatsApp } from '@/utils/whatsappShare';
import { formatarDataPedido } from '@/lib/pedido/data-pedido';
import { hojeSP } from '@/lib/time/sp-day';
import {
  mensagemDoLote,
  type Account,
  type CursorFeed,
  type OrderFeedRow,
  type PaginaFeed,
  type SalesOrder,
} from './types';
import {
  COLUNAS_PAGINA_FEED, corteDoPeriodoDoDia, cursorDaPagina, dedupeFeedRows, ehFiltroStatus, ehOrdem, ehPeriodo, feedRowDaLinha, filtroDaPaginaFeed,
  filtrosDoRecorte, orDoCorte, padraoBuscaFeed, paramsTotalDoRecorte, termoBuscaFeed, valorDaResposta,
  type FiltroStatusFeed, type OrdemFeed, type PeriodoFeed, type RecorteFeed, type ValorRecorte,
} from './feed';
import { track } from '@/lib/analytics';
import { registrarSucessoNoDestino } from '@/lib/nav/sensor-clientes';
import { estadoDaNavegacaoAtual } from '@/lib/nav/origem-atual';
import { contatoDoPedidoQueryKey, fetchContatoDoPedido, fetchOrderDetail, orderDetailQueryKey, type ContatoDoPedido } from './useSalesOrderDetail';
import { AVISO_JANELA_BLOQUEADA, ehAppInstalado, fecharJanela, reservarJanela } from './janela';
import { descontosItensQueryKey } from './useDescontosItensPedido';
import { softDeleteOrder } from './soft-delete';
import { DOCUMENTO_NAO_LIDO, empresaDoDocumento, MOTIVO_TOTAL_NAO_APURADO, motivoSemDocumento, printSalesOrder } from './print';
import { montarCompartilhamento } from './compartilhar';
import { buscarDescontosItens } from '@/components/sales/print/buscarDescontosItens';
import { leituraDoPedido, mensagemAvisoDesconto, type LeituraDescontosItens } from '@/components/sales/print/descontoCupom';
import { codigoDaCondicao } from '@/components/sales/print/condicaoDoCupom';
import { FORMAS_IMPRESSAO_QUERY_KEY, FORMAS_IMPRESSAO_STALE_MS, lerFormasDaImpressao } from '@/components/sales/print/formasDaImpressao';
import { descricaoDaParcela } from '@/components/sales/print/parcelas';
import { ehFalhaDePagina } from '@/lib/postgrest';
import { mensagemDoErroEdge } from '@/lib/invoke-function';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { chunk } from '@/lib/lotes';
import { isLensActive } from '@/lib/impersonation/lens-write-guard';

export const FEED_PAGE_SIZE = 50;
// ~37 bytes por uuid na URL: 100 ids ficam bem abaixo do limite do proxy (o mesmo lote de buscarDescontosItens).
const IDS_POR_LOTE_EXCLUSAO = 100;
// Ordem do feed: [total DESC NULLS LAST,] created_at DESC, origin, id (a do cursor, em feed.ts).
const DESC = { ascending: false } as const;
const ASC = { ascending: true } as const;
const NULOS_NO_FIM = { ascending: false, nullsFirst: false } as const;

const EMPRESAS: readonly Account[] = ['all', 'oben', 'colacor', 'colacor_sc'];
const ehEmpresa = (v: string): v is Account => (EMPRESAS as readonly string[]).includes(v);

const FILTROS_PADRAO = { q: '', empresa: 'all', status: 'todos', periodo: 'tudo', ordem: 'recentes', customer: '', meus: '' };

/** `?customer=` válido (uuid do `customer_user_id`) ou `null`. Valor torto cai no padrão (todos). */
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
function clienteDoFiltro(v: string | null | undefined): string | null {
  const t = (v ?? '').trim();
  return UUID.test(t) ? t.toLowerCase() : null;
}

/** 'yyyy-MM-dd' de `agora` em São Paulo (o mesmo de `corteDoPeriodoDoDia` e `agruparPorDia`), não no fuso do navegador. */
const diaLocal = (agora: Date): string => hojeSP(agora);

/**
 * O dia de hoje em São Paulo, que MUDA sozinho na virada. Checagem periódica (60 s) e ao voltar à aba, não um
 * timeout único até a meia-noite: com o Mac suspenso o relógio do timer para (a tampa fechada às 18h
 * só disparava às 15h do dia seguinte), e um disparo adiantado (ajuste de relógio) matava o timer.
 */
export function useDiaDeHoje(): string {
  const [dia, setDia] = useState(() => diaLocal(new Date()));
  useEffect(() => {
    const conferir = () => setDia(diaLocal(new Date())); // mesmo valor = sem re-render
    const t = setInterval(conferir, 60_000);
    document.addEventListener('visibilitychange', conferir);
    window.addEventListener('focus', conferir);
    return () => {
      clearInterval(t);
      document.removeEventListener('visibilitychange', conferir);
      window.removeEventListener('focus', conferir);
    };
  }, []);
  return dia;
}

export function useSalesOrders() {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const { user, isStaff, loading: authLoading, role } = useAuth();
  // "Meus pedidos" é LEITURA: na lente "Ver como", é o vendedor efetivo (impersonation.md). A
  // autorização da RPC segue sendo do usuário real.
  const { effectiveUserId } = useImpersonation();
  // Filtros na URL (compartilháveis, sobrevivem ao F5). `q` chega aqui já com debounce: quem segura
  // a digitação é a toolbar, para cada tecla não re-renderizar a lista inteira.
  const [filtros, setFiltros] = useUrlState(FILTROS_PADRAO);
  const search = filtros.q;
  // Valor desconhecido na URL (link velho, digitado à mão) cai no padrão — nunca num filtro torto.
  const accountFilter: Account = ehEmpresa(filtros.empresa) ? filtros.empresa : 'all';
  const statusFilter: FiltroStatusFeed = ehFiltroStatus(filtros.status) ? filtros.status : 'todos';
  const periodo: PeriodoFeed = ehPeriodo(filtros.periodo) ? filtros.periodo : 'tudo';
  const ordem: OrdemFeed = ehOrdem(filtros.ordem) ? filtros.ordem : 'recentes';
  // Pedidos de UM cliente (a ficha manda `/sales?customer=<id>`): antes o parâmetro era ignorado e o
  // "Ver todos" do cliente abria todos os pedidos da empresa.
  const clienteFiltro = clienteDoFiltro(filtros.customer);
  // `?meus=1`: só os pedidos em que o usuário (efetivo) é o vendedor identificado no Omie.
  const meus = filtros.meus === '1';
  const setMeus = (ligado: boolean) => {
    track('sales.lista_filtro', { tipo: 'meus', valor: ligado ? '1' : '0' });
    setFiltros({ meus: ligado ? '1' : '' });
  };
  const limparCliente = () => setFiltros({ customer: '' });
  const setSearch = (q: string) => setFiltros({ q });
  const setAccountFilter = (empresa: Account) => {
    track('sales.lista_filtro', { tipo: 'empresa', valor: empresa });
    setFiltros({ empresa });
  };
  const setStatusFilter = (status: FiltroStatusFeed) => {
    track('sales.lista_filtro', { tipo: 'status', valor: status });
    setFiltros({ status });
  };
  const setPeriodo = (p: PeriodoFeed) => {
    track('sales.lista_filtro', { tipo: 'periodo', valor: p });
    setFiltros({ periodo: p });
  };
  const setOrdem = (o: OrdemFeed) => {
    track('sales.lista_filtro', { tipo: 'ordem', valor: o });
    setFiltros({ ordem: o });
  };
  // Uma escrita só: TODAS as chaves voltam ao padrão juntas na URL. O contador avisa a toolbar para
  // apagar também a digitação que ainda não subiu (revisão /sales #42).
  const [limpezas, setLimpezas] = useState(0);
  const limparFiltros = () => {
    setFiltros(FILTROS_PADRAO);
    setLimpezas((n) => n + 1);
  };
  const comFiltro = !!search.trim() || accountFilter !== 'all' || statusFilter !== 'todos' || periodo !== 'tudo' || !!clienteFiltro || meus;
  // Seleção guarda a LINHA, não só o id: trocar a busca tira o pedido da tela, e o bulk delete ainda
  // precisa dele (omie_pedido_id, origin).
  const [selecionados, setSelecionados] = useState<Map<string, OrderFeedRow>>(new Map());
  const selectedIds = useMemo(() => new Set(selecionados.keys()), [selecionados]);

  useEffect(() => {
    if (!authLoading && role !== null && !isStaff) navigate('/', { replace: true });
  }, [authLoading, role, isStaff, navigate]);

  /* ─── Feed paginado no servidor ─── */
  // userId na key: troca de sessão não serve cache do usuário anterior. O prefixo (sem filtros) é o
  // que o optimistic e a reconciliação do delete varrem.
  const feedKeyBase = useMemo(() => ['order-feed', user?.id] as const, [user?.id]);
  const padrao = padraoBuscaFeed(search);
  // O corte do período entra na key já calculado: virar o dia muda o corte e a key (sem cache velho).
  // `hoje` re-renderiza a tela na meia-noite local: sem ele, "Hoje" seguia o dia de quando a tela
  // renderizou por último (revisão /sales #31).
  const hoje = useDiaDeHoje();
  const corte = useMemo(() => corteDoPeriodoDoDia(periodo, hoje), [periodo, hoje]);
  const cortePeriodo = orDoCorte(corte);
  // "Meus" sem usuário efetivo (lente carregando) NÃO consulta: mandar vendedor nulo abriria o
  // recorte inteiro com o rótulo "Meus" (Codex).
  const vendedor = meus ? effectiveUserId : null;
  const recortePronto = !meus || !!vendedor;
  // Na CHAVE, "Meus" em espera não é "Todos" (vendedor nulo nos dois): com a chave igual, o cache do
  // recorte geral aparecia sob o rótulo "Meus" (revisão /sales #14).
  const vendedorDaChave = meus ? (vendedor ?? 'meus-aguardando') : null;
  // UMA fonte para a página E para o valor do recorte: a soma não diverge dos filtros da lista.
  const recorte: RecorteFeed = {
    empresa: accountFilter, status: statusFilter, corte, cliente: clienteFiltro, busca: termoBuscaFeed(search), vendedor,
  };
  const feedQuery = useInfiniteQuery({
    queryKey: [...feedKeyBase, accountFilter, padrao, statusFilter, cortePeriodo, ordem, clienteFiltro, vendedorDaChave],
    enabled: isStaff && !!user && recortePronto,
    staleTime: 60_000,
    // Trocar a busca mantém a lista anterior na tela até a nova chegar (sem piscar o skeleton).
    placeholderData: keepPreviousData,
    initialPageParam: null as CursorFeed | null,
    queryFn: async ({ pageParam }): Promise<PaginaFeed> => {
      // "Meus": a MESMA projeção da view, restrita pela função do vendedor (a coluna do vendedor é
      // fechada para `authenticated`; migration 20261123120000). Filtros, ordem e cursor iguais.
      // Ordem estável + janela junto da fonte (a rpc set-returning também tem a capa de 1.000).
      // "Maior valor": total ausente (null) vai pro FIM — nunca é lido como zero nem sobe na frente.
      const fonte = vendedor
        ? supabase.rpc('order_feed_do_vendedor', { p_vendedor: vendedor }).select(COLUNAS_PAGINA_FEED)
        : supabase.from('order_feed').select(COLUNAS_PAGINA_FEED);
      let query = (ordem === 'valor' ? fonte.order('total', NULOS_NO_FIM) : fonte)
        .order('created_at', DESC).order('origin', ASC).order('id', ASC).range(0, FEED_PAGE_SIZE - 1);
      for (const f of filtrosDoRecorte(recorte)) {
        if (f.op === 'eq') query = query.eq(f.coluna, f.valor);
        else if (f.op === 'in') query = query.in(f.coluna, [...f.valores]);
        else if (f.op === 'lt') query = query.lt(f.coluna, f.valor);
        else if (f.op === 'neq') query = query.neq(f.coluna, f.valor);
        else query = query.ilike(f.coluna, f.padrao);
      }
      // Corte do período e/ou "depois da última linha lida" (keyset) — um `.or()` só.
      const predicado = filtroDaPaginaFeed(pageParam, ordem, cortePeriodo);
      if (predicado) query = query.or(predicado);
      const { data, error } = await query;
      if (error) throw error;
      // data nulo sem erro não é "acabou": encerraria a rolagem com a lista parcial.
      if (!data) throw new Error('order_feed: página sem dados e sem erro');
      const linhas = data;
      return {
        // Sem `count: 'exact'`: a contagem do recorte vem de `order_feed_total`, que já a faz — o
        // count daqui era um 2º scan do mesmo recorte (revisão /sales #34).
        rows: linhas.map(({ total_cursor: _cursor, ...linha }) => feedRowDaLinha(linha)),
        cursor: cursorDaPagina(linhas),
        cheia: linhas.length === FEED_PAGE_SIZE,
      };
    },
    // Cursor (keyset), não offset: excluir um pedido de uma página já lida deslocaria as seguintes e
    // a próxima começaria uma linha adiante — o pedido sumiria (Codex). Página parcial = acabou; o
    // `cheia`/`cursor` vêm da LEITURA, então o optimistic da exclusão não encerra nem recua a rolagem.
    getNextPageParam: (ultima) => (ultima.cheia ? ultima.cursor : undefined),
  });

  /* ─── Valor do recorte (mesmos filtros; ordem e cursor não entram) ─── */
  // Prefixo PRÓPRIO: o optimistic da exclusão varre `feedKeyBase` lendo `.pages`.
  const totalKeyBase = useMemo(() => ['order-feed-total', user?.id] as const, [user?.id]);
  const totalQuery = useQuery({
    queryKey: [...totalKeyBase, accountFilter, padrao, statusFilter, cortePeriodo, clienteFiltro, vendedorDaChave],
    enabled: isStaff && !!user && recortePronto,
    staleTime: 60_000,
    queryFn: async () => {
      const { data, error } = await supabase.rpc('order_feed_total', paramsTotalDoRecorte(recorte));
      if (error) throw error;
      return valorDaResposta(data);
    },
  });
  // Carregando, erro ou dado de OUTRO recorte: nunca um número — a tela mostra "—".
  const valorRecorte: ValorRecorte = totalQuery.isError
    ? { estado: 'erro' }
    : totalQuery.data && !totalQuery.isPlaceholderData ? totalQuery.data : { estado: 'carregando' };

  const orders = useMemo(
    () => dedupeFeedRows(feedQuery.data?.pages.flatMap((p) => p.rows) ?? []),
    [feedQuery.data],
  );
  // Total do recorte (o `pedidos` da RPC do valor, mesmos filtros); null enquanto carrega ou se falhou.
  // Com a lista do recorte ANTERIOR na tela (placeholder), o total do novo não descreve essas linhas.
  const totalCount = !feedQuery.isPlaceholderData && valorRecorte.estado === 'ok' ? valorRecorte.pedidos : null;
  // Filtro/aba nova a caminho com as linhas da anterior na tela (keepPreviousData): elas NÃO são do
  // filtro atual, então seleção e ações ficam suspensas até a resposta chegar (Codex, 2ª rodada).
  const emTransicao = feedQuery.isPlaceholderData;

  // Sensor de Clientes (onda C): "Ver pedidos" de uma ficha só é SUCESSO quando o feed DESTE cliente foi
  // lido (não no clique). 1x por montagem; o state some num F5, e aí não há de onde ter vindo.
  const verPedidosMedido = useRef(false);
  const feedDoClienteLido = !!clienteFiltro && feedQuery.isSuccess && !emTransicao;
  useEffect(() => {
    if (!feedDoClienteLido || verPedidosMedido.current) return;
    verPedidosMedido.current = true;
    registrarSucessoNoDestino(estadoDaNavegacaoAtual(), 'ver_pedidos');
  }, [feedDoClienteLido]);

  // Medição da busca: só se ela achou algo — o TERMO nunca sai daqui. 1 evento por termo assentado.
  const buscaMedida = useRef<string | null>(null);
  const buscaAssentada = !!padrao && feedQuery.isSuccess && !emTransicao;
  useEffect(() => {
    if (!buscaAssentada || buscaMedida.current === padrao) return;
    buscaMedida.current = padrao;
    track('sales.lista_busca', { tem_resultado: orders.length > 0 });
  }, [buscaAssentada, padrao, orders.length]);

  /* ─── Logos das empresas (cupom de impressão) — cache 24h ─── */
  const logosQuery = useQuery({
    queryKey: ['sales-orders-company-logos'],
    enabled: isStaff,
    staleTime: 1000 * 60 * 60 * 24,
    queryFn: async () => {
      try {
        const { data } = await supabase.functions.invoke('omie-cliente', {
          body: { action: 'buscar_logos_empresas' },
        });
        return (data?.logos || {}) as Record<string, string | null>;
      } catch {
        return {};
      }
    },
  });
  const companyLogos = logosQuery.data || {};

  /* ─── Detalhe sob demanda (cache compartilhado com o painel via queryKey) ─── */
  const getDetail = (row: Pick<OrderFeedRow, 'origin' | 'id'> & { customer_name?: string | null }) =>
    queryClient.fetchQuery({
      queryKey: orderDetailQueryKey(user?.id, row.origin, row.id),
      queryFn: () => fetchOrderDetail(row.origin, row.id, row.customer_name),
      staleTime: 60_000,
    });

  /* ─── Contato do cupom: lido SÓ no clique de imprimir (revisão /sales #39) ─── */
  // A RPC operacional grava no ledger quem leu o contato de quem: aquecer no hover ou abrir o painel (que
  // não mostra contato) registrava leituras que ninguém pediu. A falha não fica em cache (a query lança).
  // `null` = não se leu (≠ "sem contato"): o cupom sai sem esses campos e a tela avisa.
  const getContato = async (row: Pick<OrderFeedRow, 'origin' | 'id'>, customerUserId: string): Promise<ContatoDoPedido | null> => {
    try {
      return await queryClient.fetchQuery({
        queryKey: contatoDoPedidoQueryKey(user?.id, row.origin, row.id),
        queryFn: () => fetchContatoDoPedido(row.origin, row.id, customerUserId, isStaff),
        staleTime: 60_000,
        retry: false,
      });
    } catch (e) {
      console.warn('[useSalesOrders] contato do cliente indisponível (cupom sem endereço/documento):', e);
      return null;
    }
  };

  /* ─── Desconto dos itens (order_items.desconto_valor) — o cupom, a mensagem de WhatsApp e o painel de detalhe ─── */
  // Mesma chave do painel (`descontosItensQueryKey`): o hover da listagem aquece o cupom, a mensagem e o painel.
  // Falha de LEITURA (página assinada pelo fetchAllPages) vira `falhou` — o cupom e a mensagem saem
  // como hoje e a tela avisa; qualquer outra exceção é bug e sobe crua, sem se disfarçar de "indisponível".
  const getDescontosItens = async (row: Pick<OrderFeedRow, 'origin' | 'id'>): Promise<LeituraDescontosItens> => {
    if (row.origin !== 'sales') return { estado: 'nao-se-aplica' };
    try {
      const porPedido = await queryClient.fetchQuery({
        queryKey: descontosItensQueryKey(user?.id, row.id),
        queryFn: () => buscarDescontosItens([row.id]),
        staleTime: 60_000,
      });
      return leituraDoPedido(porPedido, row.id);
    } catch (e) {
      if (!ehFalhaDePagina(e)) throw e;
      console.warn('[useSalesOrders] desconto dos itens indisponível (cupom e mensagem sem a quebra de desconto):', e);
      return { estado: 'falhou' };
    }
  };

  // Aquece o cache do detalhe (e do desconto dos itens) no hover (catch silencioso — é só
  // otimização). Também mitiga o popup-blocker: com cache quente, o window.open da impressão
  // e do WhatsApp roda imediato no clique (dentro da user activation).
  // Quem adia é a linha (SalesOrderCard: só após ATRASO_PREFETCH_MS de permanência); aqui, o que está
  // fresco em cache (dentro do staleTime de 60 s) ou já a caminho não sai de novo. Dado VENCIDO sai:
  // é o aquecimento que deixa o clique de imprimir/compartilhar instantâneo (popup-blocker).
  const jaAquecido = (queryKey: readonly unknown[]) => {
    const estado = queryClient.getQueryState(queryKey);
    if (!estado) return false;
    if (estado.fetchStatus === 'fetching') return true;
    return estado.data !== undefined && !estado.isInvalidated && Date.now() - estado.dataUpdatedAt < 60_000;
  };
  const prefetchDetail = (row: OrderFeedRow) => {
    if (!jaAquecido(orderDetailQueryKey(user?.id, row.origin, row.id))) void getDetail(row).catch(() => {});
    if (row.origin === 'sales' && !jaAquecido(descontosItensQueryKey(user?.id, row.id))) {
      void getDescontosItens(row).catch(() => {});
    }
  };

  // Descrição da condição do cupom pelo mapa de formas DA CONTA (leva 10). `semDescricao` = a conta está degradada ou
  // a leitura falhou: o papel leva o código cru e a equipe é avisada. Código fora do mapa com a conta lida = cru, sem
  // aviso (o mesmo do /sales/print).
  const descricaoDoPrazo = async (order: SalesOrder): Promise<{ descricao?: string; semDescricao: boolean }> => {
    const codigo = codigoDaCondicao(order.condicao_cupom);
    if (!codigo || !isStaff) return { semDescricao: false };
    try {
      const formas = await queryClient.fetchQuery({
        queryKey: FORMAS_IMPRESSAO_QUERY_KEY,
        queryFn: lerFormasDaImpressao,
        staleTime: FORMAS_IMPRESSAO_STALE_MS,
      });
      const descricao = descricaoDaParcela(formas.mapa, order.account ?? '', codigo);
      return { descricao, semDescricao: !descricao && formas.contasDegradadas.includes(order.account ?? '') };
    } catch (e) {
      console.warn('[useSalesOrders] formas de pagamento indisponíveis (prazo sai com o código):', e);
      return { semDescricao: true };
    }
  };

  // Imprime o cupom (mesmo layout de /sales/print). Espera o detalhe completo
  // (itens com codigo/unidade/tint, payload de parcelas, endereço) e o desconto
  // dos itens ANTES de escrever — na janela aberta NO CLIQUE (#47).
  const printOrder = async (row: OrderFeedRow) => {
    // Antes do 1º await: ainda dentro do gesto do usuário, o bloqueador de pop-up deixa abrir.
    const janela = reservarJanela();
    if (!janela) {
      toast.error(AVISO_JANELA_BLOQUEADA.titulo, { description: AVISO_JANELA_BLOQUEADA.descricao });
      return;
    }
    try {
      const [d, descontos] = await Promise.all([getDetail(row), getDescontosItens(row)]);
      // Itens que não se leram ou empresa não reconhecida: nada de cupom vazio ou com o CNPJ de outra.
      const recusa = motivoSemDocumento(d.order);
      if (recusa) {
        fecharJanela(janela);
        toast.error('Cupom não impresso', { description: recusa });
        return;
      }
      // 2.2 · B3: pedido com recibo não confirmado não reimprime como confirmado (gate desligado: nem consulta).
      const travaRecibo = (await travasReciboDoCupom(supabase, [d.order.id])).get(d.order.id);
      if (travaRecibo) {
        fecharJanela(janela);
        toast.error('Cupom não impresso', { description: travaRecibo });
        return;
      }
      // Leva 9 (N2, revisão): sem o payload a via sai sem "Prazo"/"Vencimentos" — igual à de um pedido à vista. Ausente ≠
      // à vista: não imprime. Só a EQUIPE lê esse canal (o cliente não, por desenho). O detalhe sem payload não pode
      // ficar 60 s em cache: o "tente de novo" leria a mesma falha.
      if (d.payloadIndisponivel && isStaff) {
        fecharJanela(janela);
        void queryClient.invalidateQueries({ queryKey: orderDetailQueryKey(user?.id, row.origin, row.id) });
        toast.error('Cupom não impresso', {
          description: 'Não consegui ler a condição de pagamento deste pedido — a via sairia sem o prazo, como se fosse à vista. Tente de novo em instantes.',
        });
        return;
      }
      const contato = await getContato(row, d.order.customer_user_id);
      // Leva 10: a DESCRIÇÃO do prazo pelo mesmo mapa de formas do /sales/print (cache de 30 min). Sem ela, o código cru.
      const prazo = await descricaoDoPrazo(d.order);
      // Cópia: o pedido em cache (painel, WhatsApp) não ganha o contato.
      const pedido = contato
        ? { ...d.order, customer_address: contato.endereco, customer_phone: contato.telefone }
        : d.order;
      const aviso = mensagemAvisoDesconto([
        printSalesOrder(pedido, d.customerName, contato ? contato.documento ?? undefined : DOCUMENTO_NAO_LIDO, companyLogos, descontos, janela, prazo.descricao),
      ]);
      // Aviso da EQUIPE, não do papel: o cupom saiu sem a quebra de um desconto que existe
      // ou que não se conseguiu ler.
      if (aviso) toast.warning(aviso.titulo, { description: aviso.descricao });
      // Aviso da EQUIPE: o "Prazo" saiu com o código do Omie, ou com "condição não lida" (o papel já diz isso).
      if (prazo.semDescricao) {
        toast.warning('Cupom impresso com o código da condição de pagamento', {
          description: 'Não consegui ler a descrição das condições de pagamento agora — o prazo saiu com o código do Omie.',
        });
      }
      if (d.order.condicao_cupom?.tipo === 'nao_lida') {
        toast.warning('Cupom impresso com "condição não lida"', {
          description: 'O sync ainda não leu a condição de pagamento deste pedido no Omie. Confira o prazo no Omie.',
        });
      }
      // Contato que não se leu sai em branco no papel — "não li" não pode passar por "não tem".
      if (!contato && isLensActive()) {
        // Na lente a leitura do contato (que grava o ledger) é barrada por desenho: tentar de novo não resolve.
        toast.warning('Cupom impresso sem o contato do cliente', {
          description: 'Na lente "Ver como" o contato do cliente não é lido.',
        });
      } else if (!contato) {
        // A falha não ficou em cache: o próximo clique lê de novo.
        toast.warning('Cupom impresso sem o contato do cliente', {
          description: 'Não consegui ler endereço, telefone e documento agora. Tente imprimir de novo em instantes.',
        });
      }
    } catch (e) {
      fecharJanela(janela);
      console.error(e);
      toast.error('Não foi possível carregar o pedido para imprimir');
    }
  };

  // Compartilha por WhatsApp. Espera o detalhe e o desconto dos itens ANTES de abrir: quando a régua
  // do cupom confere o desconto, as linhas vão líquidas e a mensagem ganha Subtotal/Desconto
  // (./compartilhar); senão, sai a mensagem de sempre.
  const handleShareOrder = async (row: OrderFeedRow) => {
    // Antes do 1º await (#47) — ver printOrder. No app instalado, sem reserva (ver ehAppInstalado).
    const instalado = ehAppInstalado();
    const janela = instalado ? null : reservarJanela();
    if (!janela && !instalado) {
      toast.error(AVISO_JANELA_BLOQUEADA.titulo, { description: AVISO_JANELA_BLOQUEADA.descricao });
      return;
    }
    try {
      const [d, descontos] = await Promise.all([getDetail(row), getDescontosItens(row)]);
      const recusa = motivoSemDocumento(d.order);
      const empresa = empresaDoDocumento(d.order.account);
      if (recusa || !empresa) {
        fecharJanela(janela);
        toast.error('Mensagem não compartilhada', { description: recusa ?? 'Empresa do pedido não reconhecida.' });
        return;
      }
      // 2.2 · B3: a mesma trava do cupom — recibo não confirmado deixaria as linhas do carrinho com o total do ERP
      // (o `confirmar_recibo` grava o total também na divergente). Gate desligado: nem consulta.
      const travaRecibo = (await travasReciboDoCupom(supabase, [d.order.id])).get(d.order.id);
      if (travaRecibo) {
        fecharJanela(janela);
        toast.error('Mensagem não compartilhada', { description: travaRecibo });
        return;
      }
      const totalDoPedido = d.order.total;
      // `motivoSemDocumento` já recusa o total não apurado; isto só estreita o tipo (nunca R$ 0,00 ao cliente).
      if (totalDoPedido === null) {
        fecharJanela(janela);
        toast.error('Mensagem não compartilhada', { description: MOTIVO_TOTAL_NAO_APURADO });
        return;
      }
      const { items, quebraDesconto, itensAOrcar, aviso } = montarCompartilhamento(d.order, descontos);
      const orderNumbers = d.order.omie_numero_pedido
        ? [d.order.omie_numero_pedido.replace(/^0+/, '') || '0']
        : [];
      shareOrderViaWhatsApp({
        empresa: empresa.nome,
        customerName: d.customerName,
        items,
        total: totalDoPedido,
        orderNumbers,
        // String já formatada: pedido do sync (data-pura UTC) sai sem hora
        // fabricada e no dia certo na mensagem ao cliente.
        date: formatarDataPedido(d.order.created_at),
        quebraDesconto,
        itensAOrcar,
        ...(row.origin === 'sales' ? { rotuloTotal: 'produtos' as const } : {}),
        janela,
      });
      // Aviso da EQUIPE, não da mensagem: ela saiu sem as linhas de um desconto que existe ou que
      // não se conseguiu ler.
      if (aviso) toast.warning(aviso.titulo, { description: aviso.descricao });
    } catch (e) {
      fecharJanela(janela);
      console.error(e);
      toast.error('Não foi possível carregar o pedido para compartilhar');
    }
  };

  /* ─── Soft-delete + Omie exclude (optimistic no cache do feed) ─── */
  // Tira as linhas de TODAS as páginas de TODAS as buscas em cache. Não há rollback por snapshot
  // (codex P1: restaurar um snapshot integral ressuscitaria deleções concorrentes que já tinham
  // sucedido): em falha, a reconciliação com o servidor devolve o que de fato continua vivo.
  const tirarDoCache = (ids: Set<string>) => {
    queryClient.setQueriesData<InfiniteData<PaginaFeed>>({ queryKey: feedKeyBase }, (old) => {
      if (!old) return old;
      return {
        ...old,
        pages: old.pages.map((p) => ({ ...p, rows: p.rows.filter((r) => !(r.origin === 'sales' && ids.has(r.id))) })),
      };
    });
  };
  const reconciliar = () => Promise.all([
    queryClient.invalidateQueries({ queryKey: feedKeyBase }),
    // A exclusão muda o valor do recorte também.
    queryClient.invalidateQueries({ queryKey: totalKeyBase }),
  ]);

  // Trava por pedido, COMPARTILHADA entre a exclusão individual e a em lote, e adquirida antes do
  // 1º await: duas exclusões do MESMO pedido não se sobrepõem (cada uma re-carimbaria deleted_at e
  // o rollback de uma brigaria com o desfecho da outra). O ref é a trava (síncrona); o estado só
  // pinta o "Excluindo…" na UI.
  const travaExclusao = useRef(new Set<string>());
  const [excluindoIds, setExcluindoIds] = useState<ReadonlySet<string>>(() => new Set());
  const travar = (ids: string[]): string[] => {
    const livres = ids.filter((id) => !travaExclusao.current.has(id));
    livres.forEach((id) => travaExclusao.current.add(id));
    if (livres.length > 0) setExcluindoIds(new Set(travaExclusao.current));
    return livres;
  };
  const soltar = (ids: string[]) => {
    ids.forEach((id) => travaExclusao.current.delete(id));
    setExcluindoIds(new Set(travaExclusao.current));
  };

  const deleteOrder = async (row: OrderFeedRow) => {
    if (travar([row.id]).length === 0) return; // já há uma exclusão deste pedido em voo
    try {
      await excluirUm(row);
    } catch (e) {
      falhaInesperadaNaExclusao(e);
    } finally {
      soltar([row.id]);
    }
  };

  // Rejeição fora do `{ error }` (o guard da lente, rede, bug): as linhas já saíram do cache pelo
  // optimistic — sem reconciliar, ficariam sumidas da tela sem terem sido excluídas (revisão /sales #20).
  const falhaInesperadaNaExclusao = (e: unknown) => {
    console.error(e);
    void reconciliar();
    toast.error('Erro ao excluir', { description: mensagemDeErro(e) ?? 'A lista foi recarregada com o estado do servidor.' });
  };

  const excluirUm = async (row: OrderFeedRow) => {
    // Cancela refetch em voo: uma resposta antiga chegando após o optimistic
    // recolocaria o pedido excluído (codex P1).
    await queryClient.cancelQueries({ queryKey: feedKeyBase });
    tirarDoCache(new Set([row.id]));
    setSelecionados((prev) => {
      const next = new Map(prev);
      next.delete(row.id);
      return next;
    });

    const result = await softDeleteOrder({ id: row.id, omie_pedido_id: row.omie_pedido_id });
    // Reconcilia com o servidor nos dois desfechos: no sucesso confirma; na falha devolve o pedido.
    void reconciliar();
    if (result.ok) {
      toast.success('Pedido excluído');
      return;
    }
    toast.error('Erro ao excluir pedido', { description: (result as { message: string }).message });
  };

  // Bulk delete — sequencial pra não floodar o Omie. Mostra progresso.
  const deleteSelected = async () => {
    if (selecionados.size === 0) return;
    const candidatos = [...selecionados.values()].filter((r) => r.origin === 'sales');
    // Pedido com exclusão já em voo fica com ela; o lote só leva os livres (e solta só os seus).
    const livres = new Set(travar(candidatos.map((o) => o.id)));
    const toDelete = candidatos.filter((o) => livres.has(o.id));
    if (toDelete.length === 0) {
      setSelecionados(new Map());
      return;
    }
    try {
      await excluirLote(toDelete);
    } catch (e) {
      falhaInesperadaNaExclusao(e);
    } finally {
      soltar([...livres]);
    }
  };

  const excluirLote = async (toDelete: OrderFeedRow[]) => {
    const deleteIds = new Set(toDelete.map((o) => o.id));
    // Cancela refetch em voo (resposta antiga reporia os excluídos — codex P1).
    await queryClient.cancelQueries({ queryKey: feedKeyBase });
    tirarDoCache(deleteIds);
    setSelecionados(new Map());

    // 1. Soft-delete em LOTES de ids (`.in()` com centenas de uuids estoura a URL do proxy — revisão
    // /sales #36). Lote que falha não foi gravado: os pedidos dele não vão ao Omie e contam como falha.
    const nowIso = new Date().toISOString();
    const marcados = new Set<string>();
    const motivos: string[] = [];
    // Desfaz SÓ a marca deste carimbo (nunca a de outra exclusão) — idempotente: lote não gravado não muda.
    const desmarcar = async (ids: string[]): Promise<string | null> => {
      let falha: string | null = null;
      for (const lote of chunk(ids, IDS_POR_LOTE_EXCLUSAO)) {
        const { error } = await supabase.from('sales_orders').update({ deleted_at: null }).in('id', lote).eq('deleted_at', nowIso);
        if (error) falha = error.message;
      }
      return falha;
    };
    try {
      for (const lote of chunk([...deleteIds], IDS_POR_LOTE_EXCLUSAO)) {
        const { error: softErr } = await supabase.from('sales_orders').update({ deleted_at: nowIso }).in('id', lote);
        // 55P03 = o trigger recusou UMA linha em edição no Omie, e o UPDATE inteiro do lote desfez (revisão final
        // Fable, P2-10: um pedido em edição derrubava os 100). A recusa veio do PRÓPRIO comando — nada gravou —, então
        // o lote é refeito pedido a pedido: só o que está em edição fica de fora.
        if (softErr && softErr.code === '55P03' && lote.length > 1) {
          for (const id of lote) {
            const { error: umErr } = await supabase.from('sales_orders').update({ deleted_at: nowIso }).eq('id', id);
            if (umErr) {
              console.error(umErr);
              motivos.push(umErr.message);
              // Fora o 55P03 (recusa do próprio comando), `{ error }` não prova que nada gravou: desfaz pelo carimbo.
              if (umErr.code !== '55P03') await desmarcar([id]);
              continue;
            }
            marcados.add(id);
          }
          continue;
        }
        if (softErr) {
          console.error(softErr);
          motivos.push(softErr.message);
          // `{ error }` não prova que NADA gravou (504 do proxy depois do commit): desfaz pelo carimbo, senão
          // o lote ficaria oculto sem ir ao Omie e sem rollback.
          await desmarcar(lote);
          continue;
        }
        lote.forEach((id) => marcados.add(id));
      }
    } catch (e) {
      // Exceção no meio da marcação: os lotes já marcados não chegaram ao Omie — desfaz todos pelo carimbo.
      await desmarcar([...deleteIds]).catch(() => null);
      throw e;
    }

    if (marcados.size === 0) {
      void reconciliar(); // nada foi gravado: o servidor devolve os pedidos
      toast.error(`Erro ao excluir pedidos`, { description: [...new Set(motivos)].join(' · ') || undefined });
      return;
    }

    // 2. Omie exclude sequencial (não floodar). Rollback do deleted_at em falhas.
    const failedIds: string[] = [];
    let success = 0;
    for (const o of toDelete) {
      if (!marcados.has(o.id)) continue;
      try {
        const { error } = await supabase.functions.invoke('omie-vendas-sync', {
          body: {
            action: 'excluir_pedido',
            sales_order_id: o.id,
            omie_pedido_id: o.omie_pedido_id,
          },
        });
        if (error) throw error;
        success++;
      } catch (e) {
        failedIds.push(o.id);
        // o texto da edge (ex.: "o pedido existe no Omie — cancele lá") vem no corpo, não no message
        motivos.push((await mensagemDoErroEdge(e)) ?? mensagemDeErro(e) ?? 'falha ao excluir no Omie');
        console.error(e);
      }
    }
    // Os que nem chegaram a ser marcados (lote do passo 1 que falhou) também falharam.
    const failed = failedIds.length + (deleteIds.size - marcados.size);

    // Rollback do soft-delete só pros que falharam no Omie
    const rollbackFalhou = failedIds.length > 0 ? await desmarcar(failedIds) : null;
    const detalhe = [
      ...new Set(motivos),
      ...(rollbackFalhou ? [`Os que falharam ficaram OCULTOS no app (falha ao desfazer: ${rollbackFalhou}) — avise o suporte.`] : []),
    ].join(' · ') || undefined;

    const toastDoLote = mensagemDoLote(success, failed);
    if (failed === 0) toast.success(toastDoLote);
    else if (success === 0) toast.error(toastDoLote, { description: detalhe });
    else toast.warning(toastDoLote, { description: detalhe });
    // Reconcilia com o servidor em qualquer desfecho do bulk: os que falharam (deleted_at já
    // revertido) voltam à lista; os que ficaram ocultos por falha do rollback, não — é o estado real.
    void reconciliar();
  };

  const toggleSelect = (row: OrderFeedRow, checked: boolean) => {
    if (emTransicao) return; // linha da aba/filtro anterior: não entra nem sai da seleção agora
    setSelecionados((prev) => {
      const next = new Map(prev);
      if (checked) next.set(row.id, row);
      else next.delete(row.id);
      return next;
    });
  };

  const clearSelection = () => setSelecionados(new Map());

  return {
    navigate,
    authLoading,
    loading: feedQuery.isLoading,
    loadError: feedQuery.isError,
    // A causa, para a tela dizer o que houve (`mensagemDoErroDaLista`), não "o servidor não respondeu" sempre.
    erroDaLista: feedQuery.error,
    // Refetch de FUNDO que falhou com o cache na tela (a lista segue, a tela avisa discretamente).
    refetchError: feedQuery.isRefetchError,
    // Sem rede e sem cache: a query PAUSA (networkMode 'online') com isLoading=false e lista vazia —
    // sem isto a tela diria "Nenhum pedido ainda".
    pausadoSemDados: feedQuery.isPending && feedQuery.fetchStatus === 'paused',
    // Quando os dados na tela chegaram do servidor (faixa "Sem conexão — mostrando dados de HH:MM").
    dataUpdatedAt: feedQuery.dataUpdatedAt,
    refetch: feedQuery.refetch,
    // Busca/aba nova a caminho com a lista anterior na tela (placeholderData): seleção e ações suspensas.
    buscando: emTransicao,
    // Qualquer leitura do feed em voo (inclusive a reconciliação da exclusão): a rolagem espera. O
    // `fetchNextPage` cancelaria o refetch e anexaria a próxima página pelo cursor VELHO — um pedido
    // cuja exclusão falhou ficaria fora da lista (Codex, PR C).
    atualizando: feedQuery.isFetching,
    hasNextPage: feedQuery.hasNextPage,
    fetchNextPage: feedQuery.fetchNextPage,
    isFetchingNextPage: feedQuery.isFetchingNextPage,
    nextPageError: feedQuery.isFetchNextPageError,
    accountFilter,
    setAccountFilter,
    statusFilter,
    setStatusFilter,
    periodo,
    setPeriodo,
    // Dia local de hoje (vira sozinho à meia-noite): rótulos "Hoje"/"Ontem" e o corte do período.
    hoje,
    ordem,
    setOrdem,
    search,
    setSearch,
    limparFiltros,
    limpezas,
    comFiltro,
    clienteFiltro,
    limparCliente,
    meus,
    setMeus,
    // "Meus" ligado sem usuário efetivo ainda (lente carregando): as consultas esperam.
    meusAguardando: meus && !vendedor,
    valorRecorte,
    selectedIds,
    // As LINHAS selecionadas (inclusive as que a busca/aba atual tirou da tela) — o diálogo de
    // exclusão em lote mostra o alcance real, não só a contagem.
    linhasSelecionadas: [...selecionados.values()],
    toggleSelect,
    clearSelection,
    orders,
    totalCount,
    deleteOrder,
    deleteSelected,
    excluindoIds,
    handleShareOrder,
    printOrder,
    prefetchDetail,
  };
}
