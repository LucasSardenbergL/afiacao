import type { Tables } from '@/integrations/supabase/types';
import { linhasCom, type ComColunas } from '@/lib/reposicao/linha-view';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from '@/components/ui/collapsible';
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
  AlertDialogTrigger,
} from '@/components/ui/alert-dialog';
import { AlertTriangle, ChevronDown, ChevronRight, Clock, CloudDownload, Eye, Loader2, Search, XCircle, Zap } from 'lucide-react';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { estadoDeLeitura, naoConsegui, desatualizado, type EstadoSemLeitura } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { toast } from 'sonner';
import { useMutationComRegistro } from '@/components/execucoes/useMutationComRegistro';
import { AvisoGrupoRetratoAntigo } from '@/components/reposicao/pedidos/AvisoGrupoRetratoAntigo';
import { UltimaExecucao } from '@/components/execucoes/UltimaExecucao';
import { format } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { PedidoSugerido } from '@/components/reposicao/pedidos/types';
import { RecebeEmCalendario } from '@/components/reposicao/pedidos/RecebeEmCalendario';
import { EMPRESA, edgeSyncOk, formatBRL, frescorEstoque, interpretarRespostaDisparo, particionarCicloHoje, pedidosVisiveis, contarSuprimidosPorMotivo, resumoSyncRecalc, selecionarUltimoRunSuprimido, type RespostaDisparo } from '@/components/reposicao/pedidos/shared';
import { StatusCiclo } from '@/components/reposicao/pedidos/StatusCiclo';
import { comprasPausadas, soSayerlackNoCalculo, portalSayerlackFechado } from '@/components/reposicao/pedidos/ciclo-agenda';
import { ContadoresPendencias } from '@/components/reposicao/pedidos/ContadoresPendencias';
import { montarContadores, type ChaveContador, type Leitura } from '@/components/reposicao/pedidos/contadores';
import { usePainelPortal } from '@/components/reposicao/pedidos/usePainelPortal';
import { useUrlState } from '@/hooks/useUrlState';
import { PedidoRow } from '@/components/reposicao/pedidos/PedidoRow';
import { BarraLote } from '@/components/reposicao/pedidos/BarraLote';
import { LoteRevisaoDialog } from '@/components/reposicao/pedidos/LoteRevisaoDialog';
import { StatusComMotivo, PortalBadge } from '@/components/reposicao/pedidos/badges';
import { CaixaCompraCard } from '@/components/reposicao/pedidos/CaixaCompraCard';
import { DetalhesModal } from '@/components/reposicao/pedidos/DetalhesModal';
import { CancelarModal } from '@/components/reposicao/pedidos/CancelarModal';
import { PortalDrawer } from '@/components/reposicao/pedidos/PortalDrawer';
import { CiclosAnteriores } from '@/components/reposicao/pedidos/CiclosAnteriores';
import { OverrideMinimoButton } from '@/components/reposicao/pedidos/OverrideMinimoButton';
import { acaoLinhaAtencao, particionarAtencao, pedidoPrecisaAtencao } from '@/components/reposicao/pedidos/shared';
import { aprovadoSemDesfecho, semDesfecho, useFalhasRecompradas } from '@/components/reposicao/pedidos/falha-recomprada';
import { AvisoRecomprado, AvisoSemDesfecho } from '@/components/reposicao/pedidos/AvisoRecomprado';
import { AvisarFornecedorCard } from '@/components/reposicao/pedidos/AvisarFornecedorCard';
import { AbaixoMinimoCard } from '@/components/reposicao/pedidos/AbaixoMinimoCard';
import { PoSumidoCard } from '@/components/reposicao/pedidos/PoSumidoCard';
import { PoABaixarCard } from '@/components/reposicao/pedidos/PoABaixarCard';
import { fetchAllPages } from '@/lib/postgrest';
import { ehAcessoNegadoFila, normalizarFila, ordenarFila, type ItemPoABaixar } from '@/components/reposicao/pedidos/po-a-baixar';
import { useDecisaoPoABaixar } from '@/components/reposicao/pedidos/useDecisaoPoABaixar';
import { PedidosPortalCard } from '@/components/reposicao/pedidos/PedidosPortalCard';
import { ehAcessoNegado, frescorDoDetector, normalizarCandidatos, normalizarMarcador, ordenarCandidatos, type Frescor, type MarcadorPos, type PoCandidato } from '@/components/reposicao/pedidos/po-sumido';
import { useAuth } from '@/contexts/AuthContext';
import { AvisoSoMaster } from '@/components/reposicao/AvisoSoMaster';
import { usePodeEscreverCompras } from '@/components/reposicao/escrita-compras';
import { track } from '@/lib/analytics';
import { createLeadingTrailingThrottle } from '@/lib/leading-trailing-throttle';
import { afetadaPorEventoDePedido, intervaloDeContingencia } from '@/components/reposicao/pedidos/cadencia';
import { mesclarAprovadosSemDisparo, ordenarFilaDoDia, resumirFilaDoDia } from '@/components/reposicao/pedidos/fila-do-dia';
import { DataHealthBanner } from '@/components/dataHealth/DataHealthBanner';
import { ForaDoMotorBadge } from '@/components/reposicao/foraDoMotor/ForaDoMotorBadge';
import { BaixoGiroBadge } from '@/components/reposicao/BaixoGiroBadge';

type SkuSemFornecedor = ComColunas<Pick<Tables<"v_reposicao_sku_sem_fornecedor">, "sku_codigo_omie" | "sku_descricao" | "estoque_efetivo" | "ponto_pedido">, "sku_codigo_omie">;

/* ─── Relógio isolado ───
 * O tick de minuto vivia como state da PÁGINA: a cada 60s o setNow re-renderizava
 * a árvore inteira (~500 linhas de pedidos) só pra atualizar data/ciclo/frescor no
 * header. Isolado aqui, cada tick re-renderiza apenas estes componentes minúsculos. */
function useNowMinuto() {
  const [now, setNow] = useState(() => new Date());
  useEffect(() => {
    const t = setInterval(() => setNow(new Date()), 60_000);
    return () => clearInterval(t);
  }, []);
  return now;
}

function DataDeHojeLive() {
  const now = useNowMinuto();
  return <>{format(now, 'dd/MM/yyyy', { locale: ptBR })}</>;
}

function StatusCicloLive({ ultimoCalculo }: { ultimoCalculo: Leitura<string | null> }) {
  const now = useNowMinuto();
  return <StatusCiclo ultimoCalculo={ultimoCalculo} agora={now} />;
}

/** Carimbo do RETRATO de estoque (max `sku_estoque_atual.ultima_sincronizacao`) — não é o cálculo nem o botão. */
function FrescorEstoqueLive({ ultimaSync, semLeitura }: { ultimaSync: string | null | undefined; semLeitura?: boolean }) {
  const now = useNowMinuto();
  if (semLeitura) {
    return (
      <span className="inline-flex items-center gap-1 text-xs text-status-warning" data-testid="frescor-estoque">
        <Clock className="w-3.5 h-3.5" /> Estoque Omie: sem leitura
      </span>
    );
  }
  const frescor = frescorEstoque(ultimaSync, now);
  const cor = { ok: 'text-muted-foreground', warning: 'text-status-warning', error: 'text-status-error' }[frescor.tone];
  // Horário exato VISÍVEL no texto (dd/MM HH:mm) + segundos no tooltip — o "há X" arredonda e
  // deixava o founder na dúvida do minuto certo.
  const d = ultimaSync ? new Date(ultimaSync) : null;
  const quando = d && !Number.isNaN(d.getTime()) ? format(d, 'dd/MM HH:mm', { locale: ptBR }) : null;
  return (
    <span
      className={`inline-flex items-center gap-1 text-xs ${cor}`}
      title={d && quando ? `Retrato de estoque do Omie de ${format(d, "dd/MM 'às' HH:mm:ss", { locale: ptBR })}` : undefined}
      data-testid="frescor-estoque"
    >
      <Clock className="w-3.5 h-3.5" /> Estoque Omie: {frescor.label}{quando ? ` · ${quando}` : ''}
    </span>
  );
}

/** Marca no `history.state` da entrada que ESTA tela empurrou ao abrir o detalhe. */
const DETALHE_EMPILHADO = 'detalhePedidoEmpilhado';

/**
 * Card do PO sumido COM o relógio do frescor do detector. O tique de 60s mora AQUI, não na página:
 * antes, `setAgoraMs` na página re-renderizava a tela inteira (fila, atenção, portal) a cada minuto só
 * para a idade deste card andar (revisão Codex 2026-12-19, velocidade). O cálculo é o mesmo.
 */
function PoSumidoCardLive({
  candidatos,
  falhaApuracao,
  apurando,
  negado,
  posSumidos,
  marcador,
  marcadorFalhou,
  listaAtualizadaEm,
  marcadorAtualizadoEm,
}: {
  candidatos: PoCandidato[];
  falhaApuracao: boolean;
  apurando: boolean;
  negado: boolean;
  posSumidos: PoCandidato[] | undefined;
  marcador: MarcadorPos | null | undefined;
  marcadorFalhou: boolean;
  listaAtualizadaEm: number;
  marcadorAtualizadoEm: number;
}) {
  // [FRESCOR] Tique próprio para a idade do marcador AVANÇAR sem depender de resposta do servidor.
  // O TanStack pausa o polling quando a aba fica oculta ou a rede cai — a query fica `paused`, NÃO
  // vira `error`, e o dado anterior permanece; refetch-on-focus está desligado no app inteiro. Sem
  // este tique, o card exibiria "22h" indefinidamente enquanto o detector envelhece de verdade.
  // 60s é a granularidade do refetch e sobra para uma medida em horas.
  // O estado É o relógio (e não um contador de tiques): assim ele é usado de verdade no cálculo.
  const [agoraMs, setAgoraMs] = useState(() => Date.now());
  useEffect(() => {
    const id = setInterval(() => setAgoraMs(Date.now()), 60_000);
    return () => clearInterval(id);
  }, []);

  // Há quanto tempo a resposta mais VELHA das duas chegou (relógio local dos dois lados, então imune
  // ao offset da máquina). A mais velha, e não a da fonte exata, de propósito: quando divergem, o
  // pessimista grita mais cedo — o lado certo para errar aqui. `dataUpdatedAt` é 0 antes da primeira
  // resposta; aí não há deriva a somar.
  const carimbos = [listaAtualizadaEm, marcadorAtualizadoEm].filter((t) => t > 0);
  // `Math.max(0, …)` porque `agoraMs` só anda de 60 em 60s: numa resposta recém-chegada ele ainda é
  // o relógio do tique anterior, e a diferença sairia negativa.
  const derivaLocalMs = carimbos.length > 0 ? Math.max(0, agoraMs - Math.min(...carimbos)) : 0;
  const frescor: Frescor = negado
    ? { estado: 'nao_autorizado' }
    : frescorDoDetector(
        // Com a lista em FALHA, o carimbo que veio com ela descreve o passado: `apurado_em` ficou
        // congelado no cache da última apuração bem-sucedida, então a idade calculada seria a
        // DAQUELE instante e subestimaria a de agora — justamente quando o detector está pior.
        // Aí só o marcador, lido nesta rodada, responde.
        falhaApuracao ? [] : (posSumidos ?? []),
        marcadorFalhou ? null : (marcador ?? null),
        derivaLocalMs,
      );
  return (
    <PoSumidoCard candidatos={candidatos} frescor={frescor} falhaApuracao={falhaApuracao} apurando={apurando} />
  );
}

/* ─── Página principal ─── */
const SEM_PEDIDOS: PedidoSugerido[] = [];

export default function AdminReposicaoPedidos() {
  const queryClient = useQueryClient();
  // Override do mínimo de faturamento é privilegiado: só gestor comercial/master. A tela é
  // RequireStaff (employee|master), então gateamos o botão aqui (o edge reforça no servidor).
  const { isMaster, isGestorComercial, user } = useAuth();
  // Escrita em compras é só do master (o servidor recusa o resto). Funcionário vê a fila, sem os botões.
  const podeEscrever = usePodeEscreverCompras();
  // O override do mínimo passa pela mesma edge de disparo → sem escrita, não há override a oferecer.
  const podeOverride = podeEscrever && (isMaster || isGestorComercial);
  const [searchParams, setSearchParams] = useSearchParams();
  // Card do portal recolhido por padrão (a fila de compras cabe no 1º viewport); ?portal=1 abre e sobrevive ao F5.
  const [urlPortal, setUrlPortal] = useUrlState<{ portal: boolean }>({ portal: false });
  const painelPortal = usePainelPortal();
  const location = useLocation();
  const navigate = useNavigate();
  const [detalhesPedido, setDetalhesPedido] = useState<PedidoSugerido | null>(null);
  const [cancelarPedido, setCancelarPedido] = useState<PedidoSugerido | null>(null);
  const [portalPedido, setPortalPedido] = useState<PedidoSugerido | null>(null);
  const [historicoData, setHistoricoData] = useState<string>(() => format(new Date(), 'yyyy-MM-dd'));
  // Prévia de itens aberta na linha (só-leitura), por pedido.
  const [itensAbertos, setItensAbertos] = useState<ReadonlySet<number>>(() => new Set());
  // useCallback (e os demais callbacks das linhas): o `PedidoRow` é `memo` — com função nova a cada
  // render, abrir a prévia de UMA linha re-renderizava todas (plano v4, lote 10 — C8).
  const alternarItens = useCallback((id: number) => {
    setItensAbertos((atual) => {
      const novo = new Set(atual);
      const abrir = !novo.has(id);
      if (abrir) novo.add(id);
      else novo.delete(id);
      track('reposicao.itens_inline_toggle', { pedido_id: id, abrir });
      return novo;
    });
  }, []);
  const [histAberto, setHistAberto] = useState(false);
  // Marcados para aprovar em lote: id → fornecedor (o motor troca os ids, e o nome serve para avisar o que saiu).
  const [marcados, setMarcados] = useState<ReadonlyMap<number, string>>(() => new Map());
  const [revisandoLote, setRevisandoLote] = useState(false);
  const alternarMarcado = useCallback((p: PedidoSugerido) => {
    setMarcados((atual) => {
      const novo = new Map(atual);
      if (!novo.delete(p.id)) novo.set(p.id, p.fornecedor_nome);
      return novo;
    });
  }, []);
  const limparMarcados = useCallback(() => setMarcados(new Map()), []);

  // Vira a queryKey na meia-noite SEM re-render por minuto: setState com a MESMA
  // string faz o React pular o re-render (bailout) nos outros 1.439 ticks do dia.
  // O relógio visual do header vive nos componentes *Live acima, isolados.
  const [dataHoje, setDataHoje] = useState(() => format(new Date(), 'yyyy-MM-dd'));
  useEffect(() => {
    const t = setInterval(() => {
      const novaData = format(new Date(), 'yyyy-MM-dd');
      setDataHoje((atual) => (atual === novaData ? atual : novaData));
    }, 60_000);
    return () => clearInterval(t);
  }, []);

  // Estado do canal Realtime (efeito mais abaixo). Enquanto ele está de pé, o polling das leituras
  // que ele cobre vira contingência espaçada; caído ou ainda conectando, volta à cadência curta.
  const [realtimeConectado, setRealtimeConectado] = useState(false);

  const { data: pedidos, isLoading, status: statusPedidos, fetchStatus: fetchPedidos } = useQuery({
    queryKey: ['pedidos-ciclo', dataHoje],
    queryFn: async () => {
      // Revisão 2026-12-19: as duas leituras rodam em PARALELO (antes, em sequência) e a de hoje
      // também pagina — sem `range` o PostgREST corta em 1.000 linhas calado.
      // Aprovado sem disparo de ciclo ANTERIOR continua sendo trabalho de hoje (ver
      // mesclarAprovadosSemDisparo). Falhar aqui falha a lista inteira — sumir com ele calado
      // é exatamente o defeito que esta leitura corrige.
      const [data, anteriores] = await Promise.all([
        fetchAllPages(
          (de, ate) =>
            supabase
              .from('pedido_compra_sugerido')
              .select('*')
              .eq('empresa', EMPRESA)
              .eq('data_ciclo', dataHoje)
              .order('fornecedor_nome', { ascending: true })
              .order('id', { ascending: true })
              .range(de, ate),
          'pedido_compra_sugerido/ciclo-de-hoje',
        ),
        fetchAllPages(
          (de, ate) =>
            supabase
              .from('pedido_compra_sugerido')
              .select('*')
              .eq('empresa', EMPRESA)
              .eq('status', 'aprovado_aguardando_disparo')
              .lt('data_ciclo', dataHoje)
              .order('data_ciclo', { ascending: false })
              .order('id', { ascending: true })
              .range(de, ate),
          'pedido_compra_sugerido/aprovados-sem-disparo-anteriores',
        ),
      ]);
      return mesclarAprovadosSemDisparo(
        data as PedidoSugerido[],
        anteriores as PedidoSugerido[],
        dataHoje,
      );
    },
    refetchInterval: intervaloDeContingencia(realtimeConectado, 30_000),
  });
  // A FATIA, não a query: `estadoDeLeitura` é estrutural (`{status, fetchStatus}`) de propósito, e
  // guardar o resultado inteiro num `const q = useQuery(…)` custaria caro por um motivo que não é
  // de estilo — o detector do gate `erro-colapsado-em-vazio` casa o alias de `data` NA
  // DESESTRUTURAÇÃO da chamada. Trocá-la por `q.data` some com o sítio inteiro da contagem (medido:
  // este arquivo caía de 2 para 1 sem que uma linha de silêncio tivesse sido corrigida).
  const fatiaPedidos = { status: statusPedidos, fetchStatus: fetchPedidos };

  // Fila CROSS-CICLO de "precisa de atenção": pedidos que exigem ação humana em
  // QUALQUER ciclo (a lista de hoje não pega travado de ciclo passado). Critério
  // espelha pedidoPrecisaAtencao() de shared.ts. Os valores do .or() são literais
  // estáticos (sem interpolação) → seguro e lint-clean. Filtramos cancelados, que
  // por construção não precisam mais de ação.
  // Key sob o prefixo 'pedidos-ciclo' de propósito: todo mutation da tela invalida
  // ['pedidos-ciclo'] (disparo/conciliação/aprovação) e o React Query casa por prefixo
  // → a fila de atenção se atualiza junto, sem precisar editar cada componente filho.
  const { data: atencao, isError: atencaoFalhou, isLoading: atencaoCarregando, refetch: refetchAtencao } = useQuery({
    queryKey: ['pedidos-ciclo', 'atencao', EMPRESA],
    queryFn: async () => {
      // Paginada (revisão 2026-12-19): a fila é cross-ciclo e acumula — sem `range` o PostgREST
      // corta em 1.000 linhas calado e a tela afirmaria uma fila menor do que é.
      const data = await fetchAllPages(
        (de, ate) =>
          supabase
            .from('pedido_compra_sugerido')
            .select('*')
            .eq('empresa', EMPRESA)
            .or(
              'status.eq.falha_envio,and(status.eq.aprovado_aguardando_disparo,disparo_claim_em.not.is.null),status_envio_portal.in.(aceito_portal_sem_protocolo,indeterminado_requer_conciliacao,falha_envio_portal,erro_nao_retentavel)',
            )
            .order('data_ciclo', { ascending: false })
            .order('fornecedor_nome', { ascending: true })
            .order('id', { ascending: true })
            .range(de, ate),
        'pedido_compra_sugerido/fila-atencao',
      );
      // Defesa em profundidade: re-filtra cancelados (caso um caia num estado de
      // portal de atenção residual depois de cancelado).
      return (data as PedidoSugerido[]).filter(
        (p) =>
          p.status !== 'cancelado' && p.status !== 'cancelado_humano' &&
          // Aprovado com disparo aberto há pouco é run em andamento, não problema (a menos que o portal também peça atenção).
          (pedidoPrecisaAtencao(p) || aprovadoSemDesfecho(p)),
      ) as PedidoSugerido[];
    },
    refetchInterval: intervaloDeContingencia(realtimeConectado, 30_000),
    staleTime: 15_000,
  });

  // Falhas cujos itens já estão em pedido mais novo. A fila de atenção traz TODA falha_envio, inclusive a de hoje.
  const recompradas = useFalhasRecompradas(atencao ?? SEM_PEDIDOS);

  // Lista "ciclo de hoje" exibida: esconde os pais de split (status='split_em_filhos').
  // O pai não tem ação útil e seu valor_total é a SOMA dos filhos → exibi-lo junto dos
  // filhos dobraria o "valor do ciclo". Os filhos (status normal) seguem visíveis.
  // Usar essa lista derivada tanto no render quanto no contador (consistente).
  // Memoizado (revisão 2026-12-19, velocidade): ordenar/particionar só quando a LISTA muda — não a cada
  // render da página (abrir uma prévia, um diálogo) — e `ativos` estável deixa o `PedidoRow` memo agir.
  const pedidosCiclo = useMemo(() => pedidosVisiveis(pedidos ?? []), [pedidos]);

  // Separa os pedidos do dia em ativos (lista principal) e terminais (Histórico de hoje,
  // recolhido). Os terminais — cancelado/cancelado_humano/expirado_sem_aprovacao — são o
  // "lixo do dia" que a geração não varre; tirá-los da lista principal limpa a poluição
  // sem apagar nada do banco.
  // Ordem do que falta fazer (a aprovar → falhou → aprovado sem disparo → disparado), não alfabética.
  const { ativos, historico, resumo } = useMemo(() => {
    const { ativos: ativosBrutos, historico: hist } = particionarCicloHoje(pedidosCiclo);
    const ordenados = ordenarFilaDoDia(ativosBrutos);
    return { ativos: ordenados, historico: hist, resumo: resumirFilaDoDia(ordenados) };
  }, [pedidosCiclo]);

  // Realtime: o cron de geração, o disparo e o retorno do portal mudam `pedido_compra_sugerido`
  // por fora desta tela. Sem isso a lista esperava o poll de 30s — e um botão "Enviando…" ficava
  // travado depois de o portal já ter respondido. Throttle leading+trailing: a geração mexe em
  // LOTE e cada linha é um evento; o flush colapsa a rajada numa revalidação por janela de 2,5s.
  // Revisão 2026-12-19 (velocidade): o evento recarrega SÓ o que lê pedido (cadencia.ts) — antes ia o
  // prefixo inteiro, inclusive o marcador do sync de POs e a fila de PO a baixar, que não mudam com
  // pedido. E o estado do canal governa o polling: de pé, contingência espaçada; caído, cadência curta.
  // Ao RECONECTAR revalida uma vez: os eventos da queda se perderam.
  useEffect(() => {
    const throttle = createLeadingTrailingThrottle(() => {
      void queryClient.invalidateQueries({ predicate: (q) => afetadaPorEventoDePedido(q.queryKey) });
    }, 2500);
    let jaConectou = false;
    const channel = supabase
      .channel('gerir-pedidos-realtime')
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'pedido_compra_sugerido', filter: `empresa=eq.${EMPRESA}` },
        () => throttle.fire(),
      )
      .subscribe((status: string) => {
        if (status === 'SUBSCRIBED') {
          if (jaConectou) throttle.fire();
          jaConectou = true;
          setRealtimeConectado(true);
        } else {
          setRealtimeConectado(false);
        }
      });
    return () => {
      throttle.cancel();
      void supabase.removeChannel(channel);
    };
  }, [queryClient]);

  const abrirDetalhes = useCallback((p: PedidoSugerido, origem: 'fila' | 'historico_hoje' | 'atencao' | 'abaixo_minimo') => {
    track('reposicao.pedido_detalhes_aberto', { pedido_id: p.id, status: p.status, origem });
    setDetalhesPedido(p);
    // O detalhe aberto MORA na URL (?id=N), empurrado como entrada nova de histórico: o "voltar"
    // do celular tira o ?id e o efeito abaixo fecha o modal (QA 8.3, 375×812). A marca no state
    // diz ao fechar-pelo-X que a entrada é nossa → navigate(-1) em vez de deixar um "voltar" morto.
    setSearchParams(
      (atual) => {
        const next = new URLSearchParams(atual);
        next.delete('pedido');
        next.set('id', String(p.id));
        return next;
      },
      { state: { [DETALHE_EMPILHADO]: true } },
    );
  }, [setSearchParams]);
  const abrirDetalhesFila = useCallback((p: PedidoSugerido) => abrirDetalhes(p, 'fila'), [abrirDetalhes]);
  const abrirDetalhesHistorico = useCallback((p: PedidoSugerido) => abrirDetalhes(p, 'historico_hoje'), [abrirDetalhes]);

  // A fila de atenção é cross-ciclo; o pai split (status='split_em_filhos') por
  // construção nunca entra (pedidoPrecisaAtencao só dispara em falha_envio/portal),
  // mas filtramos por defesa em profundidade — coerente com o render do ciclo.
  const atencaoVisivel = useMemo(() => pedidosVisiveis(atencao ?? []), [atencao]);
  // A′ (Codex xhigh): parte a fila em ação-real (vermelho) × barrado-por-mínimo
  // (neutro, benigno). O alarme do topo conta SÓ a vermelha — gate de mínimo de
  // faturamento não é pendência que exige o founder (o motor re-sugere sozinho).
  const { vermelha: atencaoVermelha, abaixoMinimo: atencaoAbaixoMinimo } = useMemo(
    () => particionarAtencao(atencaoVisivel),
    [atencaoVisivel],
  );
  const atencaoCount = atencaoVermelha.length;

  // Deep link cross-ciclo: aceita ?id=N (ou ?pedido=N como alias usado por links do
  // portal). Se o pedido não está na lista de hoje, busca o pedido único por id.
  const idParamRaw = searchParams.get('id') ?? searchParams.get('pedido');
  const idNum = idParamRaw !== null && idParamRaw !== '' ? Number(idParamRaw) : NaN;
  const deepLinkId = Number.isInteger(idNum) && idNum > 0 ? idNum : null;

  const limparDeepLink = () => {
    if (searchParams.has('id') || searchParams.has('pedido')) {
      const next = new URLSearchParams(searchParams);
      next.delete('id');
      next.delete('pedido');
      setSearchParams(next, { replace: true });
    }
  };

  // O pedido do deep-link pode já estar carregado (lista de hoje ou fila de atenção).
  const pedidoLocalDoLink =
    deepLinkId !== null
      ? (pedidos ?? []).find((p) => p.id === deepLinkId) ??
        (atencao ?? []).find((p) => p.id === deepLinkId) ??
        null
      : null;

  // Fallback: busca o pedido único por id (empresa-scoped) quando não está local.
  // Só dispara quando o id é válido, ainda não está aberto e não foi achado local.
  const precisaBuscarPorId =
    deepLinkId !== null && detalhesPedido?.id !== deepLinkId && !pedidoLocalDoLink;

  const { data: pedidoPorId, isLoading: carregandoPedidoPorId } = useQuery({
    queryKey: ['pedido-por-id', deepLinkId],
    queryFn: async () => {
      const { data, error } = await supabase
        .from('pedido_compra_sugerido')
        .select('*')
        .eq('empresa', EMPRESA)
        .eq('id', deepLinkId!)
        .maybeSingle();
      if (error) throw error;
      return (data as PedidoSugerido | null) ?? null;
    },
    enabled: precisaBuscarPorId,
    staleTime: 15_000,
  });

  useEffect(() => {
    if (deepLinkId === null) return;
    if (detalhesPedido?.id === deepLinkId) return;
    // 1) já carregado localmente → abre na hora
    if (pedidoLocalDoLink) {
      setDetalhesPedido(pedidoLocalDoLink);
      return;
    }
    // 2) buscando por id → espera resolver
    if (carregandoPedidoPorId) return;
    if (pedidoPorId) {
      setDetalhesPedido(pedidoPorId);
    } else {
      // id válido mas inexistente nessa empresa → limpa o param
      toast.error(`Pedido #${deepLinkId} não encontrado`);
      limparDeepLink();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [deepLinkId, pedidoLocalDoLink, pedidoPorId, carregandoPedidoPorId, detalhesPedido?.id]);

  // "Voltar" (popstate) tirou o ?id/?pedido da URL → fecha o detalhe aberto.
  // `voltandoRef` segura um 2º fechar (duplo Esc/X) entre o navigate(-1) e o popstate — senão
  // seriam DOIS passos para trás e o usuário sairia da tela.
  const voltandoRef = useRef(false);
  useEffect(() => {
    if (deepLinkId !== null) return;
    voltandoRef.current = false;
    if (detalhesPedido !== null) setDetalhesPedido(null);
  }, [deepLinkId, detalhesPedido]);

  const handleCloseDetalhes = (open: boolean) => {
    if (open) return;
    const empilhadoPorNos =
      (location.state as Record<string, unknown> | null)?.[DETALHE_EMPILHADO] === true;
    if (empilhadoPorNos && deepLinkId !== null) {
      // A entrada é nossa: desfaz o push. NÃO zera o estado aqui — o ?id ainda está na URL até o
      // popstate, e o efeito do deep link reabriria; o efeito acima fecha quando a URL mudar.
      if (voltandoRef.current) return;
      voltandoRef.current = true;
      navigate(-1);
      return;
    }
    // Deep link vindo de fora (1ª entrada da aba, link do portal): voltar sairia da tela → replace.
    setDetalhesPedido(null);
    limparDeepLink();
  };

  // [GATE estoque-não-confirmado] fila de exceção PÓS-geração: o que o motor EFETIVAMENTE suprimiu, gravado em
  // reposicao_estoque_nao_confirmado_log pela RPC (append-only, run-stamped). count exato p/ o total 24h (honesto
  // mesmo com a lista capada em 500). Key sob 'pedidos-ciclo' de propósito: syncRecalcMutation invalida
  // ['pedidos-ciclo'] → re-busca após recalcular. A fila ANCORA no último run do motor (reposicao_motor_run, abaixo)
  // — não no último run COM supressão daqui; senão a mensagem grudava por 24h após o sync confirmar (Codex 2026-07-08).
  const { data: suprimidos } = useQuery({
    queryKey: ['pedidos-ciclo', 'estoque-nao-confirmado-log', EMPRESA],
    queryFn: async () => {
      const desde = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
      const { data, count, error } = await supabase
        .from('reposicao_estoque_nao_confirmado_log')
        .select('sku_codigo_omie, sku_descricao, motivo, grupo_codigo, criado_em, run_id', { count: 'exact' })
        .eq('empresa', EMPRESA)
        .gte('criado_em', desde)
        .order('criado_em', { ascending: false })
        .limit(500);
      if (error) throw error;
      return { linhas: data ?? [], total24h: count ?? 0 };
    },
    // Escrita pela MESMA geração que muda os pedidos → o evento de pedido a revalida.
    refetchInterval: intervaloDeContingencia(realtimeConectado, 60_000),
    staleTime: 30_000,
  });

  // [GATE PO-sumido] pedidos `disparado` cujo PO NÃO apareceu no último run VÁLIDO do sync do Omie — o PO foi
  // excluído lá e aqui o pedido seguiu disparado (dentro de 7d isso infla o em_transito e some o item do cockpit).
  // A RPC é a fonte: ela decide quem é candidato E carrega a evidência (protocolo/canal), com gate próprio.
  // `retry: false` de propósito: o gate nega com 42501 e repetir 3x só gera ruído — quem não pode ver não vê.
  // Distinguir NEGADO de FALHOU importa: falha vira aviso visível (ver PoSumidoCard), nunca ausência silenciosa.
  const {
    data: posSumidos,
    error: erroPosSumidos,
    isLoading: apurandoPosSumidos,
    dataUpdatedAt: listaAtualizadaEm,
  } = useQuery({
    // A chave inclui o USUÁRIO porque o app não limpa o queryClient no signOut: sem isso, A (autorizado)
    // popula o cache, B entra na mesma sessão de app e vê a carteira de A até a negativa do servidor
    // chegar — e, no sentido inverso, o `refetchInterval: false` de um 42501 grudaria na chave e
    // deixaria o próximo usuário AUTORIZADO sem polling. Chave por principal resolve os dois.
    queryKey: ['pedidos-ciclo', 'pos-candidatos', EMPRESA, user?.id],
    queryFn: async (): Promise<PoCandidato[]> => {
      const { data, error } = await supabase.rpc('reposicao_pos_candidatos', {
        p_empresa: EMPRESA,
      });
      if (error) throw error;
      // Normaliza na FRONTEIRA: a resposta entra por cast (a RPC não está no types.ts gerado), então
      // um valor não-finito passaria direto e viraria total NaN / ordenação embaralhada em silêncio.
      return normalizarCandidatos((data) ?? []);
    },
    // Sem principal, NÃO consulta: durante o boot do AuthContext `user` é undefined, e disparar aqui
    // criaria uma entrada de cache sob a chave [...,undefined] — uma chamada a mais e, pior, um balde
    // sem dono que poderia ser reapresentado no próximo boot antes de qualquer negativa chegar.
    // Com `enabled` falso a query fica pending+idle para sempre, então quem alimenta o "apurando" é
    // `isLoading` (pending E buscando), não `isPending` — senão o card diria "apurando…" eternamente
    // para quem nem tem sessão.
    enabled: Boolean(user?.id),
    retry: false,
    // Negado uma vez, negado sempre nesta sessão: sem isto o poll repetiria o 42501 a cada minuto,
    // por aba, para sempre. Falha de apuração continua repolando — essa a gente QUER que se recupere.
    refetchInterval: (q) => (ehAcessoNegado(q.state.error) ? false : 60_000),
    staleTime: 30_000,
  });

  // [FRESCOR] Quão velha é a BASE de comparação do detector acima. Consulta separada porque coluna é
  // por linha: com zero candidatos a RPC da lista devolve zero linhas e, portanto, carimbo nenhum —
  // e "zero candidatos" é exatamente o caso em que a pergunta importa. Sem isto, o card sumia, e
  // card que some afirma "não há nada a reconciliar" mesmo quando ninguém olhou.
  //
  // ⚠️ LIMITAÇÃO CONHECIDA E ACEITA (achada no review adversarial): são DUAS leituras, não uma
  // atômica. Na janela entre elas um run pode ser promovido a marcador — a lista sai vazia sob o
  // marcador VELHO, a consulta avulsa lê o NOVO, e o card se cala por até um ciclo de poll (60s)
  // achando que está tudo fresco. Fechar isso exigiria uma RPC única devolvendo marcador + lista
  // agregada, o que muda o contrato da RPC de candidatos e o desenho do card — escopo maior que
  // esta fatia. O trade-off é explícito: troca-se um silêncio PERMANENTE (o bug) por um silêncio de
  // até 60s numa transição em que o detector, note-se, acabou de voltar a funcionar.
  const {
    data: marcadorPos,
    error: erroMarcador,
    isLoading: apurandoMarcador,
    dataUpdatedAt: marcadorAtualizadoEm,
  } = useQuery({
    queryKey: ['pedidos-ciclo', 'pos-marcador', EMPRESA, user?.id],
    queryFn: async (): Promise<MarcadorPos | null> => {
      const { data, error } = await supabase.rpc('reposicao_pos_marcador', {
        p_empresa: EMPRESA,
      });
      if (error) throw error;
      // A RPC devolve SEMPRE 1 linha (LEFT JOIN sobre linha sintética), mas o PostgREST entrega
      // array — e a normalização na fronteira cobre a janela em que este código já está publicado e
      // a migration ainda não rodou (os dois deploys são manuais e separados neste projeto).
      return normalizarMarcador(Array.isArray(data) ? data[0] : data);
    },
    enabled: Boolean(user?.id),
    retry: false,
    refetchInterval: (q) => (ehAcessoNegado(q.state.error) ? false : 60_000),
    staleTime: 30_000,
  });

  // [PO A BAIXAR] Fila só-leitura: PO que o motor conta "a caminho" com NF já recebida + NF pendente no Omie
  // com proposta da sombra (spec baixa-pedido-compra §19). Mesmo contrato de leitura do bloco acima: chave
  // por principal, sem retry, negado para de polar, falha vira aviso (nunca ausência).
  const {
    data: filaPoABaixar,
    error: erroPoABaixar,
    isLoading: apurandoPoABaixar,
  } = useQuery({
    queryKey: ['pedidos-ciclo', 'po-a-baixar', EMPRESA, user?.id],
    queryFn: async (): Promise<ItemPoABaixar[]> => {
      // Paginada: a capa de 1.000 do PostgREST vale para .rpc(). Ordem ESTÁVEL entre páginas: (tipo, chave)
      // é única — cada PO aparece 1x como contado, cada NF 1x como pendente. v2 = v1 + pares/proposta/decisão.
      const linhas = await fetchAllPages(
        (de, ate) =>
          supabase
            .rpc('reposicao_po_a_baixar_v2', { p_empresa: EMPRESA })
            .order('tipo', { ascending: true })
            .order('chave', { ascending: true })
            .range(de, ate),
        'reposicao_po_a_baixar_v2/pedidos',
      );
      return ordenarFila(normalizarFila(linhas));
    },
    enabled: Boolean(user?.id),
    retry: false,
    refetchInterval: (q) => (ehAcessoNegadoFila(q.state.error) ? false : 5 * 60_000),
    staleTime: 60_000,
  });
  const falhouPoABaixar = erroPoABaixar != null && !ehAcessoNegadoFila(erroPoABaixar);
  const decisaoPoABaixar = useDecisaoPoABaixar(EMPRESA);

  const negadoPosSumidos = ehAcessoNegado(erroPosSumidos) || ehAcessoNegado(erroMarcador);
  const falhouListaPos = erroPosSumidos != null && !ehAcessoNegado(erroPosSumidos);
  // [FILA] o ÚLTIMO recálculo do motor (limpo OU com supressão), carimbado em reposicao_motor_run pela RPC. A fila
  // ancora AQUI: se o último run teve suprimidos_n=0 (sync já confirmou), a mensagem some na hora — em vez de mostrar
  // o último run que teve supressão, que só grava exceções e ficava preso na janela de 24h. Codex 2026-07-08 (Opção 2).
  const { data: ultimoRunMotor, isError: motorRunFalhou, isSuccess: motorRunLido } = useQuery({
    queryKey: ['pedidos-ciclo', 'motor-run', EMPRESA],
    queryFn: async (): Promise<{ run_id: string; suprimidos_n: number; criado_em: string } | null> => {
      const { data, error } = await supabase
        .from('reposicao_motor_run')
        .select('run_id, suprimidos_n, criado_em')
        .eq('empresa', EMPRESA)
        .order('criado_em', { ascending: false })
        .limit(1)
        .maybeSingle();
      if (error) throw error;
      return (data) ?? null;
    },
    // Idem: o run do motor nasce na geração do ciclo, junto com os pedidos.
    refetchInterval: intervaloDeContingencia(realtimeConectado, 60_000),
    staleTime: 30_000,
  });

  // Frescor do snapshot que o Recalcular usa (max ultima_sincronizacao da empresa).
  // isSuccess evita o flash de "nunca sincronizado" enquanto a query carrega.
  const { data: ultimaSyncEstoque, isSuccess: frescorCarregado, isError: frescorFalhou } = useQuery({
    queryKey: ['estoque-frescor', EMPRESA],
    queryFn: async (): Promise<string | null> => {
      const { data, error } = await supabase
        .from('sku_estoque_atual')
        .select('ultima_sincronizacao')
        .eq('empresa', EMPRESA)
        .order('ultima_sincronizacao', { ascending: false })
        .limit(1)
        .maybeSingle();
      if (error) throw error;
      return data?.ultima_sincronizacao ?? null;
    },
    refetchInterval: 60_000,
  });

  // ÚNICO botão de ação da tela — "Sincronizar e recalcular": SALDO (omie-sync-estoque) + STATUS
  // ativo/inativo (omie-sync-status-produtos) em paralelo e, SÓ SE ambas deram certo, recalcula o
  // ciclo (RPC gerar_pedidos_sugeridos_ciclo). Consolidou os 3 botões antigos (sincronizar / atualizar
  // lista / recalcular) num só, a pedido do founder — a lista tem refetchInterval 30s (atualiza
  // sozinha). Se uma sync falhar, NÃO recalcula (regenerar com saldo/status velho = pedido errado,
  // money-path); o resumoSyncRecalc reporta e o usuário reexecuta. Idempotente. ~1–2 min.
  // Escritor do slug: frontend (orquestração client-side de 2 edges + RPC). Os crons diários
  // rodam as EDGES isoladas (outra ação); o composto "sincronizar E recalcular" só existe aqui.
  // Revisão 2026-12-19 (Codex): o registro só fecha 'sucesso' se o RECÁLCULO aconteceu. Sync parcial
  // (sem recálculo) ou recálculo recusado fecham 'erro' — antes a caption dizia ✓ sobre um ciclo que
  // não foi regerado. Os detalhes seguem com o resultado de cada etapa; o toast não muda.
  const syncRecalcMutation = useMutationComRegistro({
    acao: 'reposicao.sincronizar_recalcular',
    resultadoFalhou: ({ recalc }) => recalc?.ok !== true,
    detalhes: ({ estoqueOk, statusOk, recalc }) => ({
      estoque_ok: estoqueOk,
      status_ok: statusOk,
      recalculou: recalc?.ok ?? false,
      pedidos: recalc?.pedidos ?? 0,
    }),
    mutationFn: async () => {
      const [estoque, status] = await Promise.allSettled([
        supabase.functions.invoke('omie-sync-estoque', { body: { empresa: EMPRESA } }),
        supabase.functions.invoke('omie-sync-status-produtos', { body: { empresa: EMPRESA } }),
      ]);
      // edgeSyncOk exige invoke-ok E corpo {ok:true} — HTTP 200 com {ok:false} da edge NÃO é sucesso.
      const estoqueOk = edgeSyncOk(estoque);
      const statusOk = edgeSyncOk(status);
      let recalc: { ok: boolean; pedidos: number; erro?: string } | null = null;
      if (estoqueOk && statusOk) {
        const { data, error } = await supabase.rpc('gerar_pedidos_sugeridos_ciclo', {
          p_empresa: EMPRESA,
          p_data_ciclo: dataHoje,
        });
        if (error) {
          // Preserva o motivo (lock/permissão/timeout) — o toast e a telemetria não achatam (Codex).
          recalc = { ok: false, pedidos: 0, erro: error.message };
        } else {
          const r = Array.isArray(data) ? data[0] : data;
          const n = Number(r?.pedidos_gerados);
          recalc = { ok: true, pedidos: Number.isFinite(n) ? n : 0 };
        }
      }
      return { estoqueOk, statusOk, recalc };
    },
    onSuccess: ({ estoqueOk, statusOk, recalc }) => {
      const { tone, message } = resumoSyncRecalc(estoqueOk, statusOk, recalc, portalSayerlackFechado(new Date()));
      if (tone === 'error') toast.error(message);
      else if (tone === 'warning') toast.warning(message);
      else toast.success(message);
      track('reposicao.sync_recalc_manual', { empresa: EMPRESA, estoqueOk, statusOk, recalculou: recalc?.ok ?? false });
      queryClient.invalidateQueries({ queryKey: ['estoque-frescor'] });
      // 'pedidos-ciclo' cobre por prefixo a fila de suprimidos E o marcador de run (ambos keyed sob ela).
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
      queryClient.invalidateQueries({ queryKey: ['pedido-itens'] });
    },
    onError: (e: Error) => {
      track('reposicao.sync_recalc_manual', { empresa: EMPRESA, estoqueOk: false, statusOk: false, recalculou: false });
      toast.error(`Erro ao sincronizar Omie: ${e.message}`);
    },
  });

  const dispararMutation = useMutation({
    mutationFn: async (pedidoId: number) => {
      const { data, error } = await supabase.functions.invoke('disparar-pedidos-aprovados', {
        body: { empresa: EMPRESA, pedido_id: pedidoId },
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (data, pedidoId) => {
      const { tone, message } = interpretarRespostaDisparo(data as RespostaDisparo, pedidoId);
      if (tone === 'error') toast.error(message);
      else if (tone === 'warning') toast.warning(message);
      else if (tone === 'info') toast.info(message);
      else toast.success(message);
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
    },
    onError: (e: Error) => {
      toast.error(`Erro ao disparar: ${e.message}`);
    },
  });

  // "Conferir no Omie": a mesma edge com `so_consulta`, que nunca cria pedido de compra, nem se a recompra sumir antes do clique.
  const conferirMutation = useMutation({
    mutationFn: async (pedidoId: number) => {
      const { data, error } = await supabase.functions.invoke('disparar-pedidos-aprovados', {
        body: { empresa: EMPRESA, pedido_id: pedidoId, so_consulta: true },
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (data, pedidoId) => {
      const { tone, message } = interpretarRespostaDisparo(data as RespostaDisparo, pedidoId);
      if (tone === 'error') toast.error(message);
      else if (tone === 'warning') toast.warning(message);
      else if (tone === 'info') toast.info(message);
      else toast.success(message);
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
    },
    onError: (e: Error) => {
      toast.error(`Erro ao conferir no Omie: ${e.message}`);
    },
  });

  // Override do gate de mínimo de faturamento (gestor/master). Mesma edge, com ignorar_minimo.
  // Separada da dispararMutation pra não confundir o estado de loading por linha; o edge
  // reforça gestor/master no servidor (403 se não autorizado → cai no onError).
  const dispararOverrideMutation = useMutation({
    mutationFn: async (pedidoId: number) => {
      const { data, error } = await supabase.functions.invoke('disparar-pedidos-aprovados', {
        body: { empresa: EMPRESA, pedido_id: pedidoId, ignorar_minimo: true },
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (data, pedidoId) => {
      const { tone, message } = interpretarRespostaDisparo(data as RespostaDisparo, pedidoId);
      if (tone === 'error') toast.error(message);
      else if (tone === 'warning') toast.warning(message);
      else if (tone === 'info') toast.info(message);
      else toast.success(message);
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
    },
    onError: (e: Error) => {
      toast.error(`Erro ao disparar: ${e.message}`);
    },
  });

  // Estado de disparo por linha cobre AMBAS as mutações (normal + override) — o botão da
  // linha trava enquanto qualquer disparo daquele pedido está em voo.
  const disparandoLinha = (pedidoId: number) =>
    (dispararMutation.isPending && dispararMutation.variables === pedidoId) ||
    (conferirMutation.isPending && conferirMutation.variables === pedidoId) ||
    (dispararOverrideMutation.isPending && dispararOverrideMutation.variables === pedidoId);

  // `mutate` é estável no TanStack Query v5 — o objeto da mutação, não.
  const { mutate: dispararPedido } = dispararMutation;
  const { mutate: dispararPedidoOverride } = dispararOverrideMutation;
  const { mutate: conferirPedido } = conferirMutation;
  const disparar = useCallback((p: PedidoSugerido) => dispararPedido(p.id), [dispararPedido]);
  const conferir = useCallback((p: PedidoSugerido) => conferirPedido(p.id), [conferirPedido]);
  const dispararIgnorandoMinimo = useCallback((p: PedidoSugerido) => dispararPedidoOverride(p.id), [dispararPedidoOverride]);

  const bloqueados = (pedidos ?? []).filter((p) => p.status === 'bloqueado_guardrail');

  // [erro-colapsado-em-vazio] O `?? []` acima é o que converte "não consegui ler" em
  // `bloqueados = []` — e o alerta de guardrail SOME, calado, na tela em que se aperta
  // "Disparar". A ausência do alerta é lida como "nada bloqueado" logo antes da compra;
  // por isso a leitura que não aconteceu precisa FALAR aqui (docs/historico/
  // a-forma-que-some-e-a-forma-que-mente.md, sítio #2 por dano medido).
  const estadoPedidos = estadoDeLeitura(fatiaPedidos);
  // Sem NADA em mãos, o aviso é o único conteúdo possível.
  const pedidosSemLeitura: EstadoSemLeitura | null =
    naoConsegui(estadoPedidos) && !pedidos ? estadoPedidos : null;
  // COM o ciclo no cache e um refetch que falhou (refetchInterval de 30s → é o caso
  // comum), apagar os pedidos vivos trocaria um defeito por outro: a lista fica, com o
  // aviso de que está velha.
  const pedidosVelhos = desatualizado(fatiaPedidos, Boolean(pedidos));

  // SKUs abaixo do ponto que NÃO geram pedido por falta de fornecedor cadastrado.
  // A RPC (20260604170000) passou a exigir fornecedor — esses ficavam como
  // cabeçalho-fantasma na fila; agora aparecem aqui, pra não sumirem em silêncio.
  const { data: semFornecedor, status: statusSemFornecedor, fetchStatus: fetchSemFornecedor } = useQuery({
    queryKey: ['reposicao-sku-sem-fornecedor', EMPRESA],
    queryFn: async (): Promise<SkuSemFornecedor[]> => {
      const { data, error } = await supabase
        .from('v_reposicao_sku_sem_fornecedor')
        .select('sku_codigo_omie, sku_descricao, estoque_efetivo, ponto_pedido')
        .eq('empresa', EMPRESA)
        .order('sku_descricao', { ascending: true });
      if (error) throw error;
      return linhasCom(data, ['sku_codigo_omie'], 'v_reposicao_sku_sem_fornecedor');
    },
    refetchInterval: 60_000,
    staleTime: 30_000,
  });
  const fatiaSemFornecedor = { status: statusSemFornecedor, fetchStatus: fetchSemFornecedor };
  // [erro-colapsado-em-vazio] Mesmo defeito, outra fonte: `semFornecedor` undefined apaga
  // o alerta e a tela afirma que nada ficou de fora da compra por falta de fornecedor.
  const estadoSemFornecedor = estadoDeLeitura(fatiaSemFornecedor);
  const semFornecedorSemLeitura: EstadoSemLeitura | null =
    naoConsegui(estadoSemFornecedor) && !semFornecedor ? estadoSemFornecedor : null;
  const semFornecedorVelho = desatualizado(fatiaSemFornecedor, Boolean(semFornecedor));

  // [GATE estoque-não-confirmado] suprimidos do ÚLTIMO recálculo do motor (reflete os pedidos na tela) + contexto
  // 24h (crônico?). ultimoRunId vem do carimbo em reposicao_motor_run (o último recálculo REAL, limpo ou não) — não
  // de supLinhas[0] (último run do LOG, que só grava exceções → a mensagem grudava 24h). Fallback legado se o
  // marcador ainda não populou. Run limpo ⇒ ultimoRunId sem linhas no log ⇒ supUltimoRun vazio ⇒ mensagem some.
  const supLinhas = suprimidos?.linhas ?? [];
  const { runId: ultimoRunId, linhas: supUltimoRun } = selecionarUltimoRunSuprimido(ultimoRunMotor, supLinhas);
  // [RETRATO FORA DO SYNC] os motivos novos entram no mesmo caminho (linha/grupo) e numa fatia de causa à parte.
  const {
    linha: supLinhaQtd,
    grupo: supGrupoQtd,
    retrato: supRetratoQtd,
  } = contarSuprimidosPorMotivo(supUltimoRun);
  // Grupo travado por membro fora do sync: Sincronizar NÃO resolve (o sync não renova membro que saiu da listagem nem o que tem saldo ou item de PO ilegível).
  const ancorasGrupoRetrato = supUltimoRun
    .filter((s) => s.motivo === 'grupo_membro_retrato_fora_do_sync')
    .map((s) => String(s.sku_codigo_omie));
  const supTotal24h = suprimidos?.total24h ?? 0;
  const ultimoSupEm = supUltimoRun[0]?.criado_em ?? null;

  // Telemetria: quantos o gate suprimiu por recálculo — detecta sync cronicamente atrasado (Codex consult
  // 019f0a38). A ref garante 1 disparo por run distinto mesmo com o effect reativo a todas as deps (lint-clean).
  const runTelemetradoRef = useRef<string | null>(null);
  useEffect(() => {
    if (supUltimoRun.length > 0 && ultimoRunId && runTelemetradoRef.current !== ultimoRunId) {
      runTelemetradoRef.current = ultimoRunId;
      track('reposicao.gate_estoque_nao_confirmado', {
        empresa: EMPRESA,
        run_id: ultimoRunId,
        suprimidos_ultimo_run: supUltimoRun.length,
        por_linha: supLinhaQtd,
        por_grupo: supGrupoQtd,
        por_retrato_fora_do_sync: supRetratoQtd,
        total_24h: supTotal24h,
      });
    }
  }, [ultimoRunId, supUltimoRun.length, supLinhaQtd, supGrupoQtd, supRetratoQtd, supTotal24h]);

  // PO sumido só sobe para "Precisa de ação" quando há candidato ou a apuração falhou; sem nada, o
  // card (que mostra o frescor do detector) fica nos avisos.
  const poSumidoCandidatos = negadoPosSumidos ? [] : ordenarCandidatos(posSumidos ?? []);
  const poSumidoPedeAcao = poSumidoCandidatos.length > 0 || falhouListaPos;
  // ACESSO NEGADO esconde os dados: o servidor acabou de dizer que este usuário não pode vê-los, e
  // o react-query preserva o `data` do último sucesso — deixá-lo na tela seria falha ABERTA.
  // FALHA DE APURAÇÃO (rede, RPC quebrada) mantém a última lista BOA e mostra o aviso junto: como a
  // chave é escopada pelo usuário, esses dados são dele mesmo, e apagá-los tiraria da tela pedido,
  // protocolo e valor legítimos por causa de um erro transitório. Sumir não é mais honesto que
  // avisar — o card diz que a informação pode estar desatualizada.
  const poSumidoCard = (
    <PoSumidoCardLive
      candidatos={poSumidoCandidatos}
      negado={negadoPosSumidos}
      posSumidos={posSumidos}
      marcador={marcadorPos}
      marcadorFalhou={erroMarcador != null}
      listaAtualizadaEm={listaAtualizadaEm}
      marcadorAtualizadoEm={marcadorAtualizadoEm}
      falhaApuracao={falhouListaPos}
      // As DUAS apurações entram no "apurando…": se a lista já voltou vazia mas o marcador ainda
      // está em voo, o frescor seria lido como não-apurado e o card diria "não foi possível
      // conferir" sobre uma consulta que apenas não terminou. Carregando não é falha.
      apurando={apurandoPosSumidos || apurandoMarcador}
    />
  );

  // Contadores do cabeçalho (revisão Codex 2026-12-19): um por categoria, sem contar o mesmo pedido duas vezes, e
  // "Tudo em dia" só com fila de atenção, portal e pedido de compra sumido LIDOS e zerados (contadores.ts).
  const { contadores, tudoEmDia } = montarContadores({
    travados: atencaoFalhou && !atencao ? { estado: 'sem_leitura' }
      : atencaoCarregando ? { estado: 'carregando' } : { estado: 'ok', valor: atencaoVermelha.map((p) => p.id) },
    abaixoMinimo: atencaoAbaixoMinimo.map((p) => p.id),
    portal: painelPortal.error && !painelPortal.data ? { estado: 'sem_leitura' }
      : painelPortal.data ? { estado: 'ok', valor: painelPortal.data } : { estado: 'carregando' },
    poSumido: negadoPosSumidos ? { estado: 'negado' }
      : falhouListaPos ? { estado: 'sem_leitura' }
      : apurandoPosSumidos || !posSumidos ? { estado: 'carregando' }
      : { estado: 'ok', valor: posSumidos.map((c) => c.pedido_id) },
  });
  const irParaContador = (chave: ChaveContador, n: number | null) => {
    track('reposicao.contador_ir', { chave, n });
    if (chave === 'travados' && n === null) { void refetchAtencao(); return; }
    if (chave === 'portal') {
      setUrlPortal({ portal: true });
      // Espera o card abrir antes de rolar (o conteúdo muda a altura).
      setTimeout(() => document.getElementById('pedidos-portal')?.scrollIntoView({ behavior: 'smooth', block: 'start' }), 50);
      return;
    }
    document.getElementById('precisa-de-acao')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  };
  const ultimoCalculo: Leitura<string | null> = motorRunFalhou && ultimoRunMotor === undefined ? { estado: 'sem_leitura' }
    : motorRunLido || ultimoRunMotor !== undefined ? { estado: 'ok', valor: ultimoRunMotor?.criado_em ?? null }
    : { estado: 'carregando' };

  // Sem escrita, a linha de atenção fica só com "Detalhes" (cancelar/disparar seriam recusados).
  const acaoDaLinhaAtencao = (p: PedidoSugerido) => (podeEscrever ? acaoLinhaAtencao(p, podeOverride, !!recompradas[p.id]) : null);

  return (
    <div className="container mx-auto py-6 space-y-6 max-w-7xl">
      <div className="flex flex-col md:flex-row md:items-start md:justify-between gap-3">
        <div className="space-y-2">
          <h1 className="text-2xl font-bold tracking-tight">
            Pedidos de compra — CICLO DE HOJE (<DataDeHojeLive />)
          </h1>
          {/* Três carimbos DISTINTOS (revisão Codex 2026-12-19): retrato do estoque, cálculo do motor e o botão manual —
              cada um com o seu dado, nenhum emprestando a hora do outro. */}
          <div className="flex flex-wrap items-center gap-x-4 gap-y-1" data-testid="carimbos">
            {(frescorCarregado || frescorFalhou) && (
              <FrescorEstoqueLive ultimaSync={ultimaSyncEstoque} semLeitura={frescorFalhou && ultimaSyncEstoque === undefined} />
            )}
            <StatusCicloLive ultimoCalculo={ultimoCalculo} />
            <UltimaExecucao acao="reposicao.sincronizar_recalcular" titulo="Última sincronização manual" />
          </div>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <ContadoresPendencias contadores={contadores} tudoEmDia={tudoEmDia} onIr={irParaContador} />
          <AlertDialog>
            <AlertDialogTrigger asChild>
              <Button
                variant="outline"
                disabled={!podeEscrever || syncRecalcMutation.isPending}
                title={podeEscrever
                  ? 'Puxa do Omie o saldo E o status ativo/inativo dos produtos (~1–2 min) e recalcula as sugestões de hoje.'
                  : 'Só o master recalcula o ciclo de compras.'}
              >
                {syncRecalcMutation.isPending ? <Loader2 className="w-4 h-4 mr-1 animate-spin" /> : <CloudDownload className="w-4 h-4 mr-1" />}
                {syncRecalcMutation.isPending ? 'Sincronizando…' : 'Sincronizar e recalcular'}
              </Button>
            </AlertDialogTrigger>
            <AlertDialogContent>
              <AlertDialogHeader>
                <AlertDialogTitle>Sincronizar Omie e recalcular?</AlertDialogTitle>
                <AlertDialogDescription>
                  Puxa do Omie o saldo e o status ativo/inativo dos produtos (~1–2 min) e recalcula as
                  sugestões de hoje — remove itens inativados e usa o estoque atualizado. Regenera os
                  pedidos pendentes ainda não aprovados; se você já ajustou algum item manualmente,
                  refaça o ajuste depois.
                </AlertDialogDescription>
              </AlertDialogHeader>
              <AlertDialogFooter>
                <AlertDialogCancel>Voltar</AlertDialogCancel>
                <AlertDialogAction
                  disabled={syncRecalcMutation.isPending}
                  onClick={() => syncRecalcMutation.mutate()}
                >
                  Sincronizar e recalcular
                </AlertDialogAction>
              </AlertDialogFooter>
            </AlertDialogContent>
          </AlertDialog>
        </div>
      </div>

      {!podeEscrever && (
        <AvisoSoMaster complemento="Você acompanha os pedidos; as ações ficam com o master." />
      )}

      {/* Portal Sayerlack: importar pelo número, o que a varredura importou e o que ficou pendente. */}
      <PedidosPortalCard aberto={urlPortal.portal} onAbertoChange={(v) => setUrlPortal({ portal: v })} />

      {/* Vindos do cockpit "Ciclo diário" (aposentado): frescor das fontes + SKUs que o motor não vê. */}
      <DataHealthBanner source="reposicao_sugestoes" />
      <DataHealthBanner source="estoque_inventario" />
      {pedidosSemLeitura && (
        <AvisoLeituraFalhou
          oque="os pedidos deste ciclo — inclusive os bloqueados por guardrail"
          estado={pedidosSemLeitura}
          testId="aviso-leitura-pedidos"
          className="mb-0"
        />
      )}
      {pedidosVelhos && (
        <AvisoLeituraFalhou
          oque="a leitura mais recente dos pedidos deste ciclo"
          estado={pedidosVelhos}
          testId="aviso-leitura-pedidos"
          className="mb-0"
        />
      )}

      {bloqueados.length > 0 && (
        <Alert variant="destructive">
          <AlertTriangle className="h-4 w-4" />
          <AlertTitle>Atenção</AlertTitle>
          <AlertDescription>
            {bloqueados.length} pedido(s) bloqueado(s) por guardrail. Revise antes do disparo.
          </AlertDescription>
        </Alert>
      )}

      {/* Precisa de ação — UMA seção, sempre visível quando há algo: o que trava dinheiro e espera o
          humano (fila de atenção cross-ciclo, barrados pelo mínimo, PO que sumiu do Omie). Cada bloco
          mantém a SUA regra de ação (ex.: `acaoLinhaAtencao`, que nunca oferece disparo em recusa
          definitiva do portal — #3169); juntar as tabelas numa só mudaria essa regra. */}
      {(atencaoCount > 0 || atencaoAbaixoMinimo.length > 0 || poSumidoPedeAcao) && (
        <section id="precisa-de-acao" className="space-y-4 scroll-mt-4" aria-labelledby="precisa-de-acao-titulo">
          <h2 id="precisa-de-acao-titulo" className="text-sm font-medium text-status-warning">Precisa de ação</h2>
        {atencaoCount > 0 && (
          <Card className="border-status-warning/40">
            <CardHeader>
              <CardTitle className="text-base flex items-center gap-2">
                <AlertTriangle className="w-4 h-4 text-status-warning" />
                Precisam de atenção ({atencaoCount}) — todos os ciclos
              </CardTitle>
              <p className="text-sm text-muted-foreground">
                Pedidos travados que exigem ação humana (falha no Omie, conciliação do portal ou
                falha definitiva), de qualquer ciclo. Abra os detalhes para resolver — a conciliação
                do portal está em "Ver portal". Recusa definitiva do portal: cancele (o ciclo regrava
                os itens que ainda faltarem) — não dispare de novo.
              </p>
            </CardHeader>
            <CardContent>
              <Table>
                <TableHeader>
                  <TableRow>
                    <TableHead>Ciclo</TableHead>
                    <TableHead>Status</TableHead>
                    <TableHead>Fornecedor / Grupo</TableHead>
                    <TableHead className="text-right">Nº SKUs</TableHead>
                    <TableHead className="text-right">Valor</TableHead>
                    <TableHead>Portal</TableHead>
                    <TableHead className="text-right">Ações</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {atencaoVermelha.map((p) => (
                    <TableRow key={p.id}>
                      <TableCell className="text-xs tabular-nums whitespace-nowrap">
                        {format(new Date(p.data_ciclo + 'T12:00:00'), 'dd/MM/yyyy')}
                      </TableCell>
                      <TableCell>
                        <StatusComMotivo pedido={p} />
                      </TableCell>
                      <TableCell>
                        <div className="font-medium">{p.fornecedor_nome}</div>
                        <div className="text-xs text-muted-foreground">{p.grupo_codigo ?? '—'}</div>
                        <RecebeEmCalendario pedido={p} />
                      </TableCell>
                      <TableCell className="text-right tabular-nums">{p.num_skus}</TableCell>
                      <TableCell className="text-right tabular-nums font-medium">{formatBRL(p.valor_total)}</TableCell>
                      <TableCell>
                        <PortalBadge pedido={p} onClick={() => setPortalPedido(p)} />
                      </TableCell>
                      <TableCell>
                        <div className="flex justify-end gap-1">
                          <Button size="sm" variant="ghost" onClick={() => abrirDetalhes(p, 'atencao')}>
                            <Eye className="w-4 h-4 mr-1" />Detalhes
                          </Button>
                          {recompradas[p.id] && <AvisoRecomprado recompra={recompradas[p.id]} disparoPendente={!!p.disparo_claim_em} />}
                          {!recompradas[p.id] && aprovadoSemDesfecho(p) && <AvisoSemDesfecho aprovado />}
                          {!recompradas[p.id] && semDesfecho(p) && (
                            <>
                              <AvisoSemDesfecho comProtocolo={!!p.portal_protocolo} />
                              {podeEscrever && !p.portal_protocolo && (
                                <Button size="sm" variant="outline" onClick={() => conferirMutation.mutate(p.id)} disabled={disparandoLinha(p.id)}>
                                  <Search className="w-4 h-4 mr-1" />Conferir no Omie
                                </Button>
                              )}
                            </>
                          )}
                          {acaoDaLinhaAtencao(p) === 'cancelar' ? (
                            // Recusa definitiva do portal, ou itens já recomprados: a saída é cancelar. NUNCA
                            // "Disparar" aqui — ver acaoLinhaAtencao (#3169).
                            <Button size="sm" variant="outline" onClick={() => setCancelarPedido(p)}>
                              <XCircle className="w-4 h-4 mr-1" />Cancelar
                            </Button>
                          ) : acaoDaLinhaAtencao(p) === 'conferir' ? (
                            <Button size="sm" variant="outline" onClick={() => conferirMutation.mutate(p.id)} disabled={disparandoLinha(p.id)}>
                              <Search className="w-4 h-4 mr-1" />Conferir no Omie
                            </Button>
                          ) : acaoDaLinhaAtencao(p) === 'override' ? (
                            // Preso pelo gate de mínimo de faturamento → "Disparar mesmo assim"
                            // no lugar do "Re-disparar" (que só re-bateria no gate).
                            <OverrideMinimoButton
                              fornecedorNome={p.fornecedor_nome}
                              valorTotal={p.valor_total}
                              onConfirm={() => dispararOverrideMutation.mutate(p.id)}
                              disabled={disparandoLinha(p.id) || p.status_envio_portal === 'enviando_portal'}
                            />
                          ) : acaoDaLinhaAtencao(p) === 'disparar' ? (
                            <Button
                              size="sm"
                              variant={p.status === 'falha_envio' ? 'outline' : 'default'}
                              onClick={() => dispararMutation.mutate(p.id)}
                              disabled={
                                disparandoLinha(p.id) ||
                                p.status_envio_portal === 'enviando_portal'
                              }
                            >
                              {disparandoLinha(p.id) ||
                              p.status_envio_portal === 'enviando_portal' ? (
                                <Loader2 className="w-4 h-4 mr-1 animate-spin" />
                              ) : (
                                <Zap className="w-4 h-4 mr-1" />
                              )}
                              {p.status === 'falha_envio' ? 'Re-disparar' : 'Disparar'}
                            </Button>
                          ) : null}
                        </div>
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </CardContent>
          </Card>
        )}
        <AbaixoMinimoCard
          pedidos={atencaoAbaixoMinimo}
          podeOverride={podeOverride}
          onDetalhes={(p) => abrirDetalhes(p, 'abaixo_minimo')}
          onOverride={(id) => dispararOverrideMutation.mutate(id)}
          disparandoLinha={disparandoLinha}
          recompradas={recompradas}
          onCancelar={podeEscrever ? setCancelarPedido : undefined}
          onConferir={podeEscrever ? (p) => conferirMutation.mutate(p.id) : undefined}
        />
          {poSumidoPedeAcao && poSumidoCard}
        </section>
      )}

      <AvisarFornecedorCard podeEscrever={podeEscrever} />

      <Tabs defaultValue="hoje" onValueChange={(aba) => track('reposicao.pedidos_aba', { aba })}>
        <TabsList>
          <TabsTrigger value="hoje">Ciclo de hoje</TabsTrigger>
          <TabsTrigger value="historico">Ciclos anteriores</TabsTrigger>
        </TabsList>

        <TabsContent value="hoje">
          <Card>
            <CardHeader>
              <CardTitle className="text-base">Pedidos do dia ({ativos.length})</CardTitle>
              {!isLoading && ativos.length > 0 && (
                // Resumo de 1 linha: responde "o que falta e o que já saiu" sem varrer a tabela.
                <p className="text-sm text-muted-foreground tabular-nums" data-testid="resumo-fila-do-dia">
                  <span className="text-foreground font-medium">{resumo.aAprovar} a aprovar</span>
                  {resumo.aAprovar > 0 && (
                    <>
                      {' '}
                      ({resumo.valorAAprovar == null
                        ? 'valor indisponível'
                        : `${resumo.valorAAprovarParcial ? 'ao menos ' : ''}${formatBRL(resumo.valorAAprovar)}`})
                    </>
                  )}
                  {resumo.falhou > 0 && (
                    <>
                      {' · '}
                      <span className="text-status-error">{resumo.falhou} com falha no envio</span>
                    </>
                  )}
                  {' · '}
                  {resumo.aguardandoDisparo} aprovado{resumo.aguardandoDisparo === 1 ? '' : 's'} sem disparo
                  {' · '}
                  {resumo.disparados} disparado{resumo.disparados === 1 ? '' : 's'} hoje
                </p>
              )}
            </CardHeader>
            <CardContent>
              {/* `pedidos` LIDO: sem leitura, tudo que está marcado pareceria ter saído da lista. */}
              {podeEscrever && pedidos && (
                <BarraLote
                  pedidos={ativos}
                  marcados={marcados}
                  onMarcarTodos={() => setMarcados(new Map(ativos.filter((p) => p.status === 'pendente_aprovacao').map((p) => [p.id, p.fornecedor_nome])))}
                  onLimpar={limparMarcados}
                  onRevisar={() => setRevisandoLote(true)}
                />
              )}
              {isLoading ? (
                <PageSkeleton variant="list" />
              ) : ativos.length === 0 ? (
                <div className="text-center py-12 text-muted-foreground">
                  {ultimoCalculo.estado === 'ok' && comprasPausadas(ultimoCalculo.valor)
                    ? 'Compras pausadas no fim de semana (até segunda 6h): o último cálculo não sugeriu nada para nenhum fornecedor.'
                    : ultimoCalculo.estado === 'ok' && soSayerlackNoCalculo(ultimoCalculo.valor)
                    ? 'No sábado só a Sayerlack recebe sugestão, até 12h, e o último cálculo não sugeriu nada dela. Os outros fornecedores voltam na segunda.'
                    : historico.length > 0
                    ? 'Nenhum pedido ativo hoje — veja o Histórico de hoje abaixo.'
                    : 'Nenhum pedido gerado para o ciclo de hoje. Use "Sincronizar e recalcular" para criar.'}
                </div>
              ) : (
                <Table>
                  <TableHeader>
                    <TableRow>
                      <TableHead>Status</TableHead>
                      <TableHead>Fornecedor / Grupo</TableHead>
                      <TableHead className="text-right">Nº SKUs</TableHead>
                      <TableHead className="text-right">Valor</TableHead>
                      <TableHead>Portal</TableHead>
                      <TableHead>Aprovado em</TableHead>
                      <TableHead className="text-right">Ações</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {ativos.map((p) => (
                      <PedidoRow
                        key={p.id}
                        p={p}
                        onVerDetalhes={abrirDetalhesFila}
                        onCancelar={setCancelarPedido}
                        onVerPortal={setPortalPedido}
                        onDisparar={disparar}
                        onConferir={conferir}
                        onDispararIgnorandoMinimo={podeOverride ? dispararIgnorandoMinimo : undefined}
                        disparando={disparandoLinha(p.id)}
                        somenteLeitura={!podeEscrever}
                        expandido={itensAbertos.has(p.id)}
                        onAlternarItens={alternarItens}
                        colunas={7}
                        cicloDeHoje={dataHoje}
                        recompra={recompradas[p.id]}
                        marcado={marcados.has(p.id)}
                        onMarcar={podeEscrever ? alternarMarcado : undefined}
                      />
                    ))}
                  </TableBody>
                </Table>
              )}

              {!isLoading && historico.length > 0 && (
                <Collapsible
                  open={histAberto}
                  onOpenChange={(v) => {
                    track('reposicao.historico_hoje_toggle', { abrir: v, n: historico.length });
                    setHistAberto(v);
                  }}
                  className="mt-4 border-t pt-2"
                >
                  <CollapsibleTrigger asChild>
                    <button
                      type="button"
                      className="w-full flex items-center justify-between py-2 text-sm text-muted-foreground hover:text-foreground transition-colors"
                    >
                      <span className="font-medium">Histórico de hoje ({historico.length})</span>
                      {histAberto ? <ChevronDown className="h-4 w-4" /> : <ChevronRight className="h-4 w-4" />}
                    </button>
                  </CollapsibleTrigger>
                  <CollapsibleContent>
                    <p className="text-xs text-muted-foreground pb-2">
                      Pedidos cancelados ou expirados de hoje. Ficam aqui só pra registro — não saem do banco.
                    </p>
                    <Table>
                      <TableHeader>
                        <TableRow>
                          <TableHead>Status</TableHead>
                          <TableHead>Fornecedor / Grupo</TableHead>
                          <TableHead className="text-right">Nº SKUs</TableHead>
                          <TableHead className="text-right">Valor</TableHead>
                          <TableHead>Portal</TableHead>
                          <TableHead>Aprovado em</TableHead>
                          <TableHead className="text-right">Ações</TableHead>
                        </TableRow>
                      </TableHeader>
                      <TableBody>
                        {historico.map((p) => (
                          <PedidoRow
                            key={p.id}
                            p={p}
                            onVerDetalhes={abrirDetalhesHistorico}
                            onCancelar={setCancelarPedido}
                            onVerPortal={setPortalPedido}
                            onDisparar={disparar}
                            onConferir={conferir}
                            onDispararIgnorandoMinimo={podeOverride ? dispararIgnorandoMinimo : undefined}
                            disparando={disparandoLinha(p.id)}
                            somenteLeitura={!podeEscrever}
                          />
                        ))}
                      </TableBody>
                    </Table>
                  </CollapsibleContent>
                </Collapsible>
              )}
            </CardContent>
          </Card>
        </TabsContent>

        <TabsContent value="historico">
          <CiclosAnteriores data={historicoData} onChange={setHistoricoData} />
        </TabsContent>
      </Tabs>

      {/* Avisos do ciclo — ABAIXO da fila de propósito: a tela abre para decidir o que dispara, e a
          fila era o último bloco da página (passava-se por ~10 cartões antes dela). O que trava a
          decisão (leitura falha, guardrail, fila de atenção, saúde das fontes) segue acima. */}
      <section className="space-y-4" aria-labelledby="avisos-do-ciclo">
        <h2 id="avisos-do-ciclo" className="text-sm font-medium text-muted-foreground">Avisos do ciclo</h2>
      {/* empty:hidden — sem nenhum aviso, a div vazia não ganha o espaçamento do space-y. */}
      <div className="flex items-center gap-2 flex-wrap empty:hidden">
        <ForaDoMotorBadge />
        <BaixoGiroBadge />
      </div>

      {semFornecedorSemLeitura && (
        <AvisoLeituraFalhou
          oque="os SKUs abaixo do ponto que ficam fora da compra por falta de fornecedor"
          estado={semFornecedorSemLeitura}
          testId="aviso-leitura-sem-fornecedor"
          className="mb-0"
        />
      )}
      {semFornecedorVelho && (
        <AvisoLeituraFalhou
          oque="a leitura mais recente dos SKUs sem fornecedor"
          estado={semFornecedorVelho}
          testId="aviso-leitura-sem-fornecedor"
          className="mb-0"
        />
      )}

      {semFornecedor && semFornecedor.length > 0 && (
        <Alert>
          <AlertTriangle className="h-4 w-4" />
          <AlertTitle>
            {semFornecedor.length} SKU{semFornecedor.length > 1 ? 's' : ''} abaixo do ponto sem fornecedor — não entra{semFornecedor.length > 1 ? 'm' : ''} em compra
          </AlertTitle>
          <AlertDescription>
            <p className="mb-2">
              Estão habilitados na reposição e abaixo do ponto de pedido, mas sem fornecedor cadastrado —
              então não geram pedido. Cadastre o fornecedor (Cadastros → Cadeia Logística) para incluí-los:
            </p>
            <ul className="list-disc pl-5 space-y-0.5 text-sm">
              {semFornecedor.slice(0, 10).map((s) => (
                <li key={s.sku_codigo_omie}>
                  {s.sku_descricao ?? s.sku_codigo_omie}
                  <span className="text-muted-foreground font-mono text-xs"> · {s.sku_codigo_omie}</span>
                </li>
              ))}
            </ul>
            {semFornecedor.length > 10 && (
              <p className="mt-1 text-xs text-muted-foreground">+{semFornecedor.length - 10} outro(s)</p>
            )}
          </AlertDescription>
        </Alert>
      )}

      {supUltimoRun.length > 0 && (
        <Alert className="border-status-warning/40 bg-status-warning/5">
          <AlertTriangle className="h-4 w-4 text-status-warning" />
          <AlertTitle className="text-status-warning">
            {supUltimoRun.length} SKU{supUltimoRun.length > 1 ? 's' : ''} fora da compra — estoque não confirmado pelo sync
          </AlertTitle>
          <AlertDescription>
            <p className="mb-1">
              No último recálculo{ultimoSupEm ? ` (${format(new Date(ultimoSupEm), "dd/MM 'às' HH:mm", { locale: ptBR })})` : ''} o
              motor <strong>pulou</strong> estes SKUs: o estoque não tinha confirmação recente do ListarPosEstoque —
              vinha só do cold-start (catálogo) ou de um retrato mais de 24 h anterior ao último sync (SKU que ficou
              fora do sync, como um recém-habilitado). Isso vale também quando o número antigo está acima do ponto de
              pedido: ele não prova que há estoque, e comprar por cima dele seria chute.
            </p>
            {(supLinhaQtd > 0 || supGrupoQtd > 0) && (
              <p className="mb-2 text-xs text-muted-foreground">
                {supLinhaQtd > 0 && `${supLinhaQtd} por estoque do próprio SKU`}
                {supLinhaQtd > 0 && supGrupoQtd > 0 && ' · '}
                {supGrupoQtd > 0 && `${supGrupoQtd} por estoque de um equivalente (mesmo galão)`}
                {supRetratoQtd > 0 && ` (desse total, ${supRetratoQtd} com retrato antigo, fora do sync)`}
              </p>
            )}
            <p className="mb-2 text-sm">
              <strong>O que fazer:</strong> clique em <em>Sincronizar e recalcular</em> (puxa o estoque do Omie e regenera). Os
              que tiverem saldo real entram no ciclo; os genuinamente zerados voltam a comprar sozinhos assim que o
              sync confirmar.
            </p>
            <AvisoGrupoRetratoAntigo empresa={EMPRESA} ancoras={ancorasGrupoRetrato} />
            <ul className="list-disc pl-5 space-y-0.5 text-sm">
              {supUltimoRun.slice(0, 10).map((s) => (
                <li key={s.sku_codigo_omie}>
                  {s.sku_descricao ?? s.sku_codigo_omie}
                  <span className="text-muted-foreground font-mono text-xs"> · {s.sku_codigo_omie}</span>
                  {s.grupo_codigo && <span className="text-muted-foreground text-xs"> · grupo {s.grupo_codigo}</span>}
                </li>
              ))}
            </ul>
            {supUltimoRun.length > 10 && (
              <p className="mt-1 text-xs text-muted-foreground">+{supUltimoRun.length - 10} outro(s)</p>
            )}
            {supTotal24h > supUltimoRun.length && (
              <p className="mt-2 text-xs text-muted-foreground">
                {supTotal24h} no total nas últimas 24h (vários ciclos). Se isso se repete, o sync de estoque pode
                estar atrasando — vale checar a saúde do sync.
              </p>
            )}
          </AlertDescription>
        </Alert>
      )}

      <CaixaCompraCard pedidos={pedidos ?? []} />

      {!poSumidoPedeAcao && poSumidoCard}

      <PoABaixarCard
        itens={filaPoABaixar ?? []}
        falhaApuracao={falhouPoABaixar}
        apurando={apurandoPoABaixar}
        onDecidir={decisaoPoABaixar.decidir}
        decidindo={decisaoPoABaixar.decidindo}
      />

      </section>

      {/* Sem `podeEscrever` aqui: papel relido no meio do lote apagaria os resultados. A gravação confere a permissão. */}
      {revisandoLote && (
        <LoteRevisaoDialog marcados={marcados} onFechar={() => setRevisandoLote(false)} onConcluido={limparMarcados} />
      )}
      <DetalhesModal
        pedido={detalhesPedido}
        open={!!detalhesPedido}
        onOpenChange={handleCloseDetalhes}
        onApproved={() => handleCloseDetalhes(false)}
      />
      <CancelarModal
        pedido={cancelarPedido}
        open={!!cancelarPedido}
        onOpenChange={(v) => !v && setCancelarPedido(null)}
      />
      <PortalDrawer
        pedido={portalPedido}
        open={!!portalPedido}
        onOpenChange={(v) => !v && setPortalPedido(null)}
      />
    </div>
  );
}
