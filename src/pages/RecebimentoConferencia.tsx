import { useState, useMemo, useEffect } from 'react';
import { decodeHtmlEntities } from '@/lib/utils';
import { useParams, useNavigate } from 'react-router-dom';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import type { Tables } from '@/integrations/supabase/types';
import {
  ArrowLeft, Truck, Plus, Loader2, ScanLine, Keyboard, Copy,
  AlertTriangle, CheckCircle2, ChevronDown, ChevronUp, PackageCheck,
} from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { Progress } from '@/components/ui/progress';
import { cn } from '@/lib/utils';
import { toast } from 'sonner';
import {
  Dialog, DialogContent, DialogHeader, DialogTitle, DialogFooter,
} from '@/components/ui/dialog';
import {
  Sheet, SheetContent, SheetHeader, SheetTitle,
} from '@/components/ui/sheet';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import LoteScannerOCR from '@/components/recebimento/LoteScannerOCR';
import { useOfflineMutation } from '@/hooks/useOfflineMutation';
import {
  registrarContagem, novaContagem, KIND_CONTAGEM_EVENTO,
  lerEstornoIncerto, marcarEstornoIncerto, limparEstornoIncerto, lerDecisoesEstorno, marcarDecisaoEstorno, limparDecisaoEstorno, type DecisaoEstorno, anularEventoPendente, recusaSemGravacao, type ContagemEventoVars, type ResultadoContagem,
} from '@/services/recebimento-contagem';
import { reportDivergencia, type ReportDivergenciaVars } from '@/services/recebimento-divergencia';
import { addCte, type AddCteVars } from '@/services/recebimento-cte';
import { listarLotesDaConferencia, type LoteConferido } from '@/services/recebimento-lotes';
import { QuantidadeRecebida } from '@/components/recebimento/QuantidadeRecebida';
import { EstornoContagem, type OpcaoEstorno } from '@/components/recebimento/EstornoContagem';
import { interpretarQuantidade, descreverQuantidade } from '@/lib/recebimento/quantidade-recebida';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { finalizarConferencia, pendenciasOfflineDaNf } from '@/services/recebimento-finalizar';
import { interpretarRespostaEfetivacao } from '@/lib/recebimento/efetivacao-resposta';
import { estadoDeRegistro, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { EmptyState } from '@/components/EmptyState';
import { RotuloItensDaNf } from '@/components/recebimento/RotuloItensDaNf';
import { situacaoConversao } from '@/lib/recebimento/conversao';
import { decidirUnidade, usePoliticaLote, type CategoriaLote } from '@/lib/recebimento/politica-lote';
import {
  EXPLICACAO_RECEBIDA_FORA_DO_APP,
  ROTULO_ITENS_NAO_CARREGADOS,
  ROTULO_RECEBIDA_FORA_DO_APP,
  situacaoItensNf,
} from '@/lib/recebimento/itens-da-nf';

type ItemStatus = 'pendente' | 'em_conferencia' | 'conferido' | 'divergencia';

/** Status em que a conferência aceita evento novo (as regras do banco, 1.3 + 1.2). */
const NF_EDITAVEL = new Set(['pendente', 'em_conferencia', 'divergencia']);

// O shape vem dos types gerados do Supabase: a tela renderizava um campo `descricao_produto`
// (coluna de OUTRA tabela) e o `[k: string]: unknown` escondia o erro — descrição em branco
// em TODOS os itens da conferência, dos dois writers (webhook e sync).
type NfeItemRow = Tables<'nfe_recebimento_itens'>;
type NfeItem = Pick<
  NfeItemRow,
  | 'id' | 'codigo_produto' | 'descricao' | 'quantidade_esperada' | 'quantidade_conferida'
  | 'quantidade_nfe' | 'quantidade_convertida' | 'unidade_estoque' | 'unidade_nfe' | 'produto_omie_id'
> & {
  status_item?: ItemStatus | null;
  // Recebimento 1.1 (db/2026-12-14-recebimento-conversao-versionada.sql); ainda fora do types.ts gerado.
  conversao_status?: string | null;
};

interface CteAssociado {
  id: string;
  numero_cte?: string | null;
  chave_acesso_cte?: string | null;
  razao_social_transportadora?: string | null;
  valor_frete?: number | null;
  status?: string | null;
  [k: string]: unknown;
}

interface NfeRecebimento {
  id: string;
  numero_nfe: string;
  razao_social_emitente: string | null;
  data_emissao: string | null;
  valor_total: number | null;
  status: string;
  /** Armazém da NF (OB/CC) — decide a conta do cache da política de lote (1.5). */
  warehouses?: { code?: string | null } | null;
  nfe_recebimento_itens?: NfeItem[];
  cte_associados?: CteAssociado[];
  [k: string]: unknown;
}

const STATUS_COLORS: Record<ItemStatus, string> = {
  pendente: 'bg-muted text-muted-foreground',
  em_conferencia: 'bg-status-info-bg text-status-info-foreground',
  conferido: 'bg-status-success-bg text-status-success-foreground',
  divergencia: 'bg-status-error-bg text-status-error-foreground',
};

const STATUS_LABELS: Record<ItemStatus, string> = {
  pendente: 'Pendente',
  em_conferencia: 'Em conferência',
  conferido: 'Conferido',
  divergencia: 'Divergência',
};

function formatCurrency(v: number | null) {
  if (v == null) return '—';
  return new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' }).format(v);
}

function formatDate(d: string | null) {
  if (!d) return '—';
  return new Date(d).toLocaleDateString('pt-BR');
}

export default function RecebimentoConferencia() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const queryClient = useQueryClient();

  // State
  const [activeItemId, setActiveItemId] = useState<string | null>(null);
  const [scannerOpen, setScannerOpen] = useState(false);
  const [manualMode, setManualMode] = useState(false);
  const [lote, setLote] = useState('');
  const [fabricacao, setFabricacao] = useState('');
  const [validade, setValidade] = useState('');
  const [metodo, setMetodo] = useState<'ocr' | 'manual'>('manual');
  const [saving, setSaving] = useState(false);
  // "Recebi N" (1.2): por item ou por embalagem (N × M lido no rótulo).
  const [qtdTexto, setQtdTexto] = useState('1');
  const [porEmbalagem, setPorEmbalagem] = useState(false);
  const [unidadesEmbalagemTexto, setUnidadesEmbalagemTexto] = useState('');
  // Último lote POR ITEM (Codex 1.5 P2): o "mesmo lote" de outro produto não pode ser reaproveitado.
  const [lastLote, setLastLote] = useState<{ itemId: string; numero_lote: string; data_fabricacao: string; data_validade: string } | null>(null);
  const [divergenciaItemId, setDivergenciaItemId] = useState<string | null>(null);
  const [divergenciaText, setDivergenciaText] = useState('');
  const [cteModalOpen, setCteModalOpen] = useState(false);
  const [cteChave, setCteChave] = useState('');
  const [cteXml, setCteXml] = useState('');
  const [cteSaving, setCteSaving] = useState(false);
  const [finalizing, setFinalizing] = useState(false);
  // Estorno de resultado INCERTO (enviado, sem resposta conhecida). A verdade fica no localStorage por NF
  // (sobrevive a sair e voltar — Codex review 2); este estado é o espelho para a tela. Enquanto existir, a
  // finalização fica bloqueada e nenhum estorno novo sai; resolve-se VERIFICANDO o evento no banco.
  const [estornoPendente, setEstornoPendente] = useState<ContagemEventoVars | null>(() => (id ? lerEstornoIncerto(id) : null));
  // Mutação de conferência em voo (contagem, estorno, divergência) ou estorno incerto: não finaliza por
  // cima (Codex review P0 — o estorno chegaria depois do congelamento e levaria REC20).
  // Estorno pedido e ainda esperando a trava entre abas: já ocupa a conferência (finalizar não o ultrapassa,
  // Codex review 5).
  const [aguardandoTrava, setAguardandoTrava] = useState(false);
  // Decisão terminal ainda sem ciência do conferente: fica na tela (e bloqueia) até "Entendi" (Codex review 8).
  const [decisoesEstorno, setDecisoesEstorno] = useState<DecisaoEstorno[]>(() => (id ? lerDecisoesEstorno(id) : []));
  const conferenciaOcupada = saving || aguardandoTrava || estornoPendente !== null || decisoesEstorno.length > 0;
  // Espelho da tela ← storage, as DUAS chaves juntas (escrita na mesma aba não dispara `storage`, review 9).
  const sincronizarEstorno = (nfeId: string) => {
    setEstornoPendente(lerEstornoIncerto(nfeId));
    setDecisoesEstorno(lerDecisoesEstorno(nfeId));
  };
  // Outra aba desta NF pode criar ou resolver a pendência: o espelho acompanha o storage (Codex review 3).
  useEffect(() => {
    if (!id) return;
    const sincronizar = () => sincronizarEstorno(id);
    window.addEventListener('storage', sincronizar);
    return () => window.removeEventListener('storage', sincronizar);
  }, [id]);
  const [expandedItems, setExpandedItems] = useState<Set<string>>(new Set());

  // Fetch NF-e
  const { data: nfe, isLoading, status: statusNfe, fetchStatus: fetchNfe, error: erroNfe } = useQuery({
    queryKey: ['nfe_conferencia', id],
    queryFn: async () => {
      const { data, error } = await supabase
        .from('nfe_recebimentos')
        .select(`
          *,
          warehouses(code),
          nfe_recebimento_itens(*, nfe_conferencia_eventos(event_id)),
          cte_associados(*)
        `)
        .eq('id', id!)
        .single();
      if (error) throw error;
      return data;
    },
    enabled: !!id,
  });
  // `status`/`error` nomeados na desestruturação: um `const q = useQuery(…)` tiraria o sítio
  // do gate da classe por CEGUEIRA, não por conserto.
  // `.single()` LANÇA PGRST116 quando não acha a NF-e, e isso chegava aqui idêntico a uma
  // queda de rede. Conferência é passo de RECEBIMENTO: "NF-e não encontrada" durante uma
  // falha manda o operador procurar um documento que EXISTE.
  const estadoNfe = estadoDeRegistro({ status: statusNfe, fetchStatus: fetchNfe, error: erroNfe }, nfe != null);

  // Fetch scanned lotes grouped
  const { data: lotes, isSuccess: lotesCarregados, isFetching: lotesAtualizando } = useQuery<LoteConferido[]>({
    queryKey: ['nfe_lotes', id],
    queryFn: () => listarLotesDaConferencia(id!),
    enabled: !!id,
  });

  // Contagem como evento (1.2): o eventId nasce no toque e viaja congelado na fila offline.
  const confirmMutation = useOfflineMutation<ResultadoContagem, ContagemEventoVars>({
    kind: KIND_CONTAGEM_EVENTO,
    mutationFn: (v) => registrarContagem(v),
  });

  // Offline-aware mutation pra handleReportDivergencia
  const divergenciaMutation = useOfflineMutation<{ ok: true }, ReportDivergenciaVars>({
    kind: 'recebimento.report-divergencia',
    mutationFn: reportDivergencia,
  });

  // Offline-aware mutation pra handleAddCte
  const addCteMutation = useOfflineMutation<{ ok: true }, AddCteVars>({
    kind: 'recebimento.add-cte',
    mutationFn: addCte,
  });

  // Handlers de flush offline são registrados centralmente no boot (src/lib/offline-handlers.ts),
  // não por página — assim reconectar em qualquer tela drena a fila (antes ficava preso ao sair daqui).

  // Lotes por item: o SALDO vem agregado do banco (soma dos eventos, estornos incluídos).
  const lotesPerItem = useMemo(() => {
    const map = new Map<string, Map<string, { saldo: number; val: string | null; validadesDistintas: number }>>();
    (lotes ?? []).forEach((l) => {
      if (!map.has(l.nfe_recebimento_item_id)) map.set(l.nfe_recebimento_item_id, new Map());
      map.get(l.nfe_recebimento_item_id)!.set(l.numero_lote, {
        saldo: l.saldo, val: l.data_validade, validadesDistintas: l.validades_distintas,
      });
    });
    return map;
  }, [lotes]);

  // Compute globals
  const nfeTyped = nfe as NfeRecebimento | undefined;
  const items = (nfeTyped?.nfe_recebimento_itens ?? []) as NfeItem[];
  // Sem item no app não há progresso a mostrar: "0 de 0 unidades" afirmaria uma nota vazia.
  const situacaoItens = situacaoItensNf(nfeTyped?.status, items);
  // Só itens CONTÁVEIS entram no progresso: esperada desconhecida nunca vira 0 (conversao.ts).
  const itensContaveis = items.filter((i) => situacaoConversao(i).contavel);
  const totalEsperada = itensContaveis.reduce((s: number, i) => s + (i.quantidade_esperada ?? 0), 0);
  const totalConferida = itensContaveis.reduce((s: number, i) => s + (i.quantidade_conferida ?? 0), 0);
  const progressPct = totalEsperada > 0 ? Math.round((totalConferida / totalEsperada) * 100) : 0;

  const allConferido = items.length > 0 && items.every((i) => i.status_item === 'conferido');
  const hasDivergencia = items.some((i) => i.status_item === 'divergencia');
  const canFinalize = allConferido || hasDivergencia;

  // Active item
  const activeItem = items.find((i) => i.id === activeItemId);
  const activeContavel = activeItem ? situacaoConversao(activeItem).contavel : false;
  const activeConferida = activeItem?.quantidade_conferida ?? 0;
  // Revisão do item (nº de eventos), lida no MESMO snapshot do total: a resposta da última RPC, senão a
  // lista embutida na consulta da NF. Ausente → null → o banco recusa o estorno (REC32) e pede releitura.
  const revisaoDoItem = (it: unknown): number | null => {
    const r = it as { eventos_item?: unknown; nfe_conferencia_eventos?: unknown } | undefined;
    // Propriedade PRESENTE (mesmo null) vem da última RPC e vence a lista antiga (Codex review 7).
    if (r && 'eventos_item' in r) return typeof r.eventos_item === 'number' ? r.eventos_item : null;
    return Array.isArray(r?.nfe_conferencia_eventos) ? r.nfe_conferencia_eventos.length : null;
  };
  const activeEsperada = activeItem?.quantidade_esperada ?? 0;

  // Política de lote por CATEGORIA (1.5): obrigatório só para produto que controla lote no cadastro.
  // Cache = UX; quem decide se a NF vai ao Omie é a edge, consultando o Omie ao vivo.
  const politicaQuery = usePoliticaLote(
    nfeTyped?.warehouses?.code ?? null,
    items.map((i) => i.produto_omie_id).filter((p): p is number => p != null),
  );
  const { data: politicaLote, isLoading: politicaCarregando } = politicaQuery;
  // Sem política (erro, ou offline com a consulta PAUSADA e sem cache — `isLoading` é false aí):
  // o produto vira "desconhecida" = lote opcional, por desenho (tela offline-first; a edge confere
  // o Omie ao vivo). Mas a tela AVISA, em vez de parecer que o produto não controla lote (Codex
  // código 1.5 P2.2).
  const politicaIndisponivel =
    politicaQuery.isError || (politicaQuery.fetchStatus === 'paused' && politicaLote === undefined);
  const categoriaAtiva: CategoriaLote =
    activeItem?.produto_omie_id != null ? politicaLote?.get(activeItem.produto_omie_id) ?? 'desconhecida' : 'desconhecida';
  const loteObrigatorio = categoriaAtiva === 'controla_lote';
  // Enquanto o cache carrega, "desconhecida" seria um palpite (Codex 1.5 P2): não confirma nada ainda.
  const decisaoUnidade = politicaCarregando
    ? ({ ok: false, motivo: 'carregando' } as const)
    : decidirUnidade(categoriaAtiva, { lote, validade });
  const loteDoItem = lastLote && lastLote.itemId === activeItemId ? lastLote : null;
  const nfEditavel = NF_EDITAVEL.has(nfeTyped?.status ?? '');
  const quantidadeInformada = interpretarQuantidade({
    texto: qtdTexto, porEmbalagem, unidadesPorEmbalagemTexto: unidadesEmbalagemTexto,
  });
  const rotuloQuantidade = quantidadeInformada.ok ? descreverQuantidade(quantidadeInformada) : 'unidades';
  // Grupos estornáveis do item ativo: cada lote com saldo, e o resto (sem lote) = total − lotes.
  const opcoesEstorno: OpcaoEstorno[] = (() => {
    if (!activeItemId) return [];
    const doItem = Array.from(lotesPerItem.get(activeItemId)?.entries() ?? []);
    const somaLotes = doItem.reduce((s, [, info]) => s + info.saldo, 0);
    const semLote = activeConferida - somaLotes;
    return [
      ...doItem.map(([loteNum, info]) => ({ lote: loteNum, saldo: info.saldo })),
      ...(semLote > 0 ? [{ lote: null, saldo: semLote }] : []),
    ];
  })();

  // Reset scan form when opening item
  const openItemSheet = (itemId: string) => {
    const alvo = items.find((i) => i.id === itemId);
    if (!alvo || !situacaoConversao(alvo).contavel) return;
    setActiveItemId(itemId);
    setQtdTexto('1');
    setPorEmbalagem(false);
    setUnidadesEmbalagemTexto('');
    resetScanForm();
    setManualMode(false);
    setScannerOpen(false);
  };

  const resetScanForm = () => {
    setLote('');
    setFabricacao('');
    setValidade('');
    setMetodo('manual');
  };

  // Handle OCR result
  const handleOcrResult = (dados: { numero_lote: string; data_fabricacao: string | null; data_validade: string | null; metodo_leitura: 'ocr' | 'manual' }) => {
    setLote(dados.numero_lote);
    setFabricacao(dados.data_fabricacao ?? '');
    setValidade(dados.data_validade ?? '');
    setMetodo(dados.metodo_leitura);
    setScannerOpen(false);
    setManualMode(true);
  };

  // Repeat last lote
  const handleRepeatLote = () => {
    if (!loteDoItem) return;
    setLote(loteDoItem.numero_lote);
    setFabricacao(loteDoItem.data_fabricacao);
    setValidade(loteDoItem.data_validade);
    setMetodo('manual');
    setManualMode(true);
  };

  // Espelha no cache de LEITURA o que o BANCO devolveu (total materializado da soma dos eventos).
  const aplicarResultado = (itemId: string, r: Pick<ResultadoContagem, 'quantidadeConferida' | 'statusItem' | 'statusNf' | 'eventosItem'>) => {
    queryClient.setQueryData(['nfe_conferencia', id], (old: unknown) => {
      const prev = old as NfeRecebimento | undefined;
      if (!prev?.nfe_recebimento_itens) return old;
      return {
        ...prev,
        status: r.statusNf,
        nfe_recebimento_itens: prev.nfe_recebimento_itens.map((it) =>
          it.id === itemId
            ? { ...it, quantidade_conferida: r.quantidadeConferida, status_item: r.statusItem as ItemStatus, eventos_item: r.eventosItem }
            : it,
        ),
      };
    });
  };

  // "Recebi N" (1.2): UM evento com eventId gerado aqui, no toque. Online grava na hora; offline vai à fila
  // com o MESMO eventId (o reenvio conta uma vez). O total é sempre o que o banco devolveu.
  const handleConfirmUnit = async () => {
    if (!decisaoUnidade.ok || !activeItemId || !id || !activeContavel || finalizing) return;
    if (!quantidadeInformada.ok) {
      toast.error(quantidadeInformada.motivo);
      return;
    }
    const gravarLote = decisaoUnidade.gravarLote;
    const itemId = activeItemId;
    setSaving(true);
    try {
      const vars = novaContagem({
        nfeId: id,
        itemId,
        quantidade: quantidadeInformada.quantidade,
        embalagens: quantidadeInformada.embalagens,
        unidadesPorEmbalagem: quantidadeInformada.unidadesPorEmbalagem,
        // Sem lote (categoria que não exige): o evento vai sem lote.
        lote: gravarLote ? lote.trim() : null,
        fabricacao: gravarLote ? fabricacao || null : null,
        validade: gravarLote ? validade || null : null,
        metodo,
      });

      // mutateAsync retorna o dado quando PERSISTIU (online) e `null` quando ENFILEIROU (offline / erro de
      // rede). Enfileirado NÃO avança o cache: o contador e o `canFinalize` só refletem o que o banco tem.
      const result = await confirmMutation.mutateAsync(vars);
      if (result !== null) aplicarResultado(itemId, result);

      if (gravarLote) setLastLote({ itemId, numero_lote: lote.trim(), data_fabricacao: fabricacao, data_validade: validade });
      void queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', id] });
      void queryClient.invalidateQueries({ queryKey: ['nfe_lotes', id] });

      if (result === null) {
        toast.info('Salvo offline — sincroniza quando reconectar');
      } else if (result.resultado === 'repetido') {
        toast.info(`Esta contagem já estava registrada — total ${result.quantidadeConferida}/${activeEsperada}`);
      } else if (result.quantidadeConferida > activeEsperada) {
        toast.warning(`Contado ${result.quantidadeConferida} de ${activeEsperada}: ${result.quantidadeConferida - activeEsperada} a mais. Estorne o excesso ou reporte a divergência.`);
      } else if (result.statusItem === 'conferido') {
        toast.success(`Item conferido! ${result.quantidadeConferida}/${activeEsperada} unidades`);
        setActiveItemId(null);
      }
      setQtdTexto('1');
      resetScanForm();
      setManualMode(false);
    } catch (err) {
      // Erro PLANO do PostgREST (ex.: REC20 conferência congelada) não é `Error`: sem isto o conferente
      // lia só "Tente novamente" diante de uma NF definitivamente congelada.
      toast.error('Erro ao salvar: ' + (mensagemDeErro(err) ?? 'Tente novamente'));
    } finally {
      setSaving(false);
    }
  };

  // Estorno (1.2): evento NEGATIVO no mesmo lote, SÓ ONLINE (fora da fila: um estorno recusado poderia
  // ser aceito depois e consumir uma contagem posterior — Codex desenho P1.7).
  // Reserva + envio sob exclusão ENTRE ABAS (Web Locks): o storage sozinho não serializa leitura e escrita,
  // e duas abas podiam sobrescrever a pendência uma da outra (Codex review 4). Sem a API não há estorno:
  // a pendência de uma aba podia ser apagada pela outra e a decisão terminal ficaria inacessível (review 5).
  // Finalizar pega a MESMA trava, e a ocupação é marcada ANTES de pedi-la.
  const travasDoNavegador = () =>
    typeof navigator !== 'undefined' ? (navigator as Navigator & { locks?: LockManager }).locks : undefined;
  const comTravaDeEstorno = async (nfeId: string, fn: () => Promise<void>) => {
    const locks = travasDoNavegador();
    if (!locks) {
      toast.error('Este navegador não permite estorno com segurança. Atualize o navegador ou use outro aparelho.');
      return;
    }
    setAguardandoTrava(true);
    try {
      await locks.request(`recebimento-estorno:${nfeId}`, fn);
    } finally {
      setAguardandoTrava(false);
    }
  };
  const enviarEstorno = (vars: ContagemEventoVars) => comTravaDeEstorno(vars.nfeId, () => enviarEstornoTravado(vars));
  const enviarEstornoTravado = async (vars: ContagemEventoVars) => {
    if (typeof navigator !== 'undefined' && !navigator.onLine) {
      toast.error('Estorno exige conexão. Conecte e tente de novo.');
      return;
    }
    // Dentro da trava: outra aba pode ter reservado entre o clique e aqui.
    const existente = lerEstornoIncerto(vars.nfeId);
    const semCiencia = lerDecisoesEstorno(vars.nfeId);
    if (existente || semCiencia.length) {
      sincronizarEstorno(vars.nfeId);
      toast.error(existente
        ? 'Há um estorno sem confirmação nesta NF (outra aba?). Resolva aquele antes.'
        : 'Há uma decisão de estorno aguardando o seu "Entendi". Confira antes de estornar.');
      return;
    }
    // A pendência é gravada ANTES do envio: se a tela sair no meio, quem voltar vê que há o que verificar.
    if (!marcarEstornoIncerto(vars)) {
      toast.error('Não consegui registrar o estorno neste aparelho (armazenamento cheio). Nada foi enviado.');
      return;
    }
    setEstornoPendente(vars);
    setSaving(true);
    try {
      const r = await registrarContagem(vars);
      limparEstornoIncerto(vars.nfeId, vars.eventId);
      setEstornoPendente(null);
      aplicarResultado(vars.itemId, r);
      toast.success(`Estornado ${-vars.quantidade}${vars.lote ? ` do lote ${vars.lote}` : ''} — total ${r.quantidadeConferida}`);
    } catch (err) {
      if (recusaSemGravacao(err)) {
        // Recusa levantada ANTES de gravar (validação/regra/trava): o evento não existe. Outro código
        // qualquer (PGRST*, COMMIT sem confirmação) é indeterminado e fica para resolver (Codex review 3).
        limparEstornoIncerto(vars.nfeId, vars.eventId);
        setEstornoPendente(null);
        toast.error('Estorno recusado: ' + (mensagemDeErro(err) ?? 'tente novamente'));
      } else {
        toast.error('Estorno sem confirmação do banco. Use "Resolver estorno" antes de continuar.');
      }
    } finally {
      void queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', vars.nfeId] });
      void queryClient.invalidateQueries({ queryKey: ['nfe_lotes', vars.nfeId] });
      setSaving(false);
    }
  };
  // "Entendi" também sob a trava da NF: ler-filtrar-gravar a lista fora dela podia apagar uma decisão que
  // outra aba gravou no meio (Codex review 10). Sem a API não há estorno, logo não há quem grave junto.
  const handleCienciaDecisao = async (eventId: string) => {
    if (!id) return;
    const nfeId = id;
    const ciencia = async () => {
      limparDecisaoEstorno(nfeId, eventId);
      sincronizarEstorno(nfeId);
    };
    const locks = travasDoNavegador();
    if (locks) await locks.request(`recebimento-estorno:${nfeId}`, ciencia);
    else await ciencia();
  };
  const handleEstorno = async (quantidade: number, loteEstorno: string | null, revisaoNaAbertura: number | null) => {
    if (!activeItemId || !id || finalizing || conferenciaOcupada) return;
    if (estornoPendente || lerEstornoIncerto(id)) {
      toast.error('Há um estorno sem confirmação nesta NF. Resolva aquele antes.');
      return;
    }
    let vars: ContagemEventoVars;
    try {
      vars = {
        ...novaContagem({
          nfeId: id, itemId: activeItemId, quantidade: -quantidade, embalagens: null, unidadesPorEmbalagem: null,
          lote: loteEstorno, fabricacao: null, validade: null, metodo: 'manual',
        }),
        // O lote EXATO do grupo que o banco devolveu (sem o trim da digitação): "\tA" e "A" são grupos
        // distintos no banco (Codex review 2).
        lote: loteEstorno,
        // O total que a tela mostra: o banco recusa (REC32) se ele já mudou (Codex review 4).
        totalVisto: activeConferida,
        // E o saldo do grupo que o seletor mostrava: consultas de instantes diferentes (total novo, lotes
        // velhos) não autorizam tirar de novo (Codex review 5).
        saldoVisto: opcoesEstorno.find((o) => o.lote === loteEstorno)?.saldo ?? null,
        // A revisão de quando o formulário ABRIU: o que o conferente olhou ao decidir (Codex review 8).
        revisaoVista: revisaoNaAbertura,
      };
    } catch (err) {
      toast.error('Estorno inválido: ' + (mensagemDeErro(err) ?? ''));
      return;
    }
    await enviarEstorno(vars);
  };
  // Nunca reenvia: uma recusa (REC30) não deixa rastro, e o mesmo evento reenviado depois poderia consumir
  // uma contagem posterior. Resolve com a decisão TERMINAL do banco (anular_evento_pendente): ou o evento já
  // existe ('aplicado'), ou fica uma lápide e ele nunca mais entra ('anulado') — "não achei" por SELECT não
  // servia, a RPC podia estar em voo (Codex review 3, P0).
  const handleResolverEstorno = async () => {
    if (id) await comTravaDeEstorno(id, resolverEstornoTravado);
  };
  const resolverEstornoTravado = async () => {
    if (!id) return;
    const pendente = lerEstornoIncerto(id);
    // A tela mostra UMA pendência; se o storage tem outra (outra aba resolveu e criou outra), não resolve
    // a errada: só atualiza o que a tela mostra (Codex review 3).
    if (!pendente || pendente.eventId !== estornoPendente?.eventId) {
      sincronizarEstorno(id);
      toast.warning('A pendência de estorno mudou (outra aba). Confira antes de resolver.');
      return;
    }
    setSaving(true);
    try {
      const r = await anularEventoPendente(pendente);
      // A decisão é COMUNICADA antes de a pendência sair do aparelho: apagar primeiro e travar na releitura
      // perdia o vínculo local com a decisão (Codex review 7). A releitura não é mais o que protege o saldo
      // (a revisão vista é conferida no banco), então corre sem segurar a tela.
      aplicarResultado(pendente.itemId, r);
      // A decisão fica guardada ANTES de a pendência sair: se não couber, a pendência fica (resolver de novo
      // devolve a mesma decisão — o banco é terminal).
      if (!marcarDecisaoEstorno(pendente.nfeId, {
        eventId: pendente.eventId, itemId: pendente.itemId, resultado: r.resultado, quantidadeConferida: r.quantidadeConferida,
      })) {
        toast.error('Não consegui guardar a decisão neste aparelho (armazenamento cheio). Resolva de novo.');
        return;
      }
      if (r.resultado === 'aplicado') toast.success(`O estorno foi aplicado — total ${r.quantidadeConferida}.`);
      else toast.warning(`O estorno foi anulado e não vale mais — total ${r.quantidadeConferida}. Estorne de novo, se ainda for preciso.`);
      limparEstornoIncerto(pendente.nfeId, pendente.eventId);
      // Relê em vez de zerar: outra aba pode ter criado outra pendência (Codex review 4).
      sincronizarEstorno(pendente.nfeId);
      void Promise.allSettled([
        queryClient.refetchQueries({ queryKey: ['nfe_conferencia', pendente.nfeId] }),
        queryClient.refetchQueries({ queryKey: ['nfe_lotes', pendente.nfeId] }),
      ]);
    } catch (err) {
      toast.error((mensagemDeErro(err) ?? 'Não consegui resolver o estorno') + '. Tente de novo com conexão.');
    } finally {
      setSaving(false);
    }
  };

  // Report divergence
  const handleReportDivergencia = async () => {
    if (!divergenciaItemId || !divergenciaText.trim() || !id || finalizing) return;
    setSaving(true);
    try {
      const vars: ReportDivergenciaVars = {
        itemId: divergenciaItemId,
        nfeId: id,
        observacao: divergenciaText.trim(),
      };

      await divergenciaMutation.mutateAsync(vars);

      setDivergenciaItemId(null);
      setDivergenciaText('');
      queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', id] });

      if (divergenciaMutation.queued) {
        toast.info('Salvo offline — sincroniza quando reconectar');
      } else {
        toast.success('Divergência registrada');
      }
    } catch (err) {
      toast.error('Erro: ' + (mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.'));
    } finally {
      setSaving(false);
    }
  };

  // Add CT-e
  const handleAddCte = async () => {
    const clean = cteChave.replace(/\s/g, '');
    if (clean.length !== 44 && !cteXml.trim()) {
      toast.error('Informe a chave de acesso (44 dígitos) ou o XML');
      return;
    }
    if (!id) return;
    setCteSaving(true);
    try {
      const vars: AddCteVars = {
        nfeId: id,
        chaveAcesso: clean || `XML-${Date.now()}`,
        xmlCte: cteXml.trim() || null,
      };

      await addCteMutation.mutateAsync(vars);

      setCteModalOpen(false);
      setCteChave('');
      setCteXml('');
      queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', id] });

      if (addCteMutation.queued) {
        toast.info('Salvo offline — sincroniza quando reconectar');
      } else {
        toast.success('CT-e vinculado');
      }
    } catch (err) {
      toast.error('Erro: ' + (mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.'));
    } finally {
      setCteSaving(false);
    }
  };

  // Finalize
  // Sob a mesma trava do estorno: um estorno de outra aba termina (ou fica pendente) antes; a pendência é
  // relida dentro da trava (Codex review 5). Sem a API não há estorno, então não há com quem disputar.
  const handleFinalize = async () => {
    const locks = travasDoNavegador();
    if (!id || !locks) return finalizarTravado();
    if (conferenciaOcupada || finalizing) return finalizarTravado();
    await locks.request(`recebimento-estorno:${id}`, finalizarTravado);
  };
  const finalizarTravado = async () => {
    // Relidos DENTRO da trava: pendência e decisões sem ciência (Codex review 9).
    const incerto = id ? lerEstornoIncerto(id) : null;
    const semCiencia = id ? lerDecisoesEstorno(id) : [];
    if (id) sincronizarEstorno(id);
    if (semCiencia.length) {
      toast.error('Há uma decisão de estorno aguardando o seu "Entendi". Confira antes de finalizar.');
      return;
    }
    if (conferenciaOcupada || finalizing || incerto) {
      toast.error(estornoPendente || incerto
        ? 'Há um estorno sem confirmação do banco. Resolva o estorno antes de finalizar.'
        : 'Aguarde a contagem em andamento terminar antes de finalizar.');
      return;
    }
    if (typeof navigator !== 'undefined' && !navigator.onLine) {
      toast.error('Finalizar exige conexão (sincroniza com Omie). Conecte e tente novamente.');
      return;
    }
    // Leituras DESTA NF ainda na fila offline deste aparelho, de qualquer conferente: finalizar agora
    // congelaria a NF e elas ficariam recusadas para sempre (Codex 1.3 P1). Espera a fila drenar.
    const pendentes = pendenciasOfflineDaNf(id!);
    if (pendentes > 0) {
      toast.error(`Há ${pendentes} leitura(s) desta NF-e ainda não sincronizada(s) neste aparelho. Aguarde a sincronização e finalize de novo.`);
      return;
    }
    setFinalizing(true);
    try {
      // 1.3 + P0.1: o BANCO decide o desfecho e congela a conferência (RPC `finalizar_conferencia`).
      // A tela manda o desfecho que MOSTROU ao conferente; se o banco chegou a outro (outro conferente
      // mexeu no meio), a RPC recusa (REC24) — "Finalizar com Divergência" nunca vira efetivação.
      const desfecho = await finalizarConferencia(id!, hasDivergencia ? 'divergencia' : 'conferido');
      queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', id] });

      if (desfecho === 'conferido') {
        // Call efetivação
        const { data: { session } } = await supabase.auth.getSession();
        const res = await supabase.functions.invoke('omie-nfe-recebimento', {
          body: { nfe_recebimento_id: id, acao: 'efetivar' },
          headers: { Authorization: `Bearer ${session?.access_token}` },
        });
        // Money-path: o veredito vem do CORPO (`success`/`modo`), não do transporte. A edge
        // respondia 200 com `success:false` e este toast dizia "efetivada" sobre uma falha (M-01).
        const veredito = await interpretarRespostaEfetivacao(res);
        // A edge já gravou o status final (efetivado/parcial/falha) na NF: refletir em TODA saída,
        // inclusive na lista (/recebimento) para onde navegamos — o cache dela é global (Codex P2).
        queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', id] });
        queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
        queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
        if (veredito.modo === 'escrita_desligada') {
          // 1.5: a escrita do app no Omie está desligada (allowlist vazia na edge). A conferência
          // FOI gravada (conferido) — não é erro: o recebimento é feito no Omie e a lista oferece
          // "Já recebida no Omie?" para fechar aqui (Codex código 1.5 P1.1).
          toast.info(`NF-e ${nfeTyped?.numero_nfe}: conferência concluída. Receba a NF no Omie e depois use "Já recebida no Omie?" na lista.`);
          navigate('/recebimento');
          return;
        }
        if (veredito.tipo === 'falha') throw new Error(veredito.mensagem);
        if (veredito.tipo === 'parcial') {
          toast.warning(`NF-e ${nfeTyped?.numero_nfe}: efetivação PARCIAL — ${veredito.mensagem}. Reprocesse na lista.`);
        } else {
          // Sem totais do cache da tela: podem estar atrás do que o banco finalizou (Codex código 1.3 P0.4).
          const verbo = veredito.modo === 'reconciliado' ? 'reconciliada (já estava recebida no Omie)' : 'efetivada';
          toast.success(`NF-e ${nfeTyped?.numero_nfe} ${verbo}.`);
        }
      } else {
        toast.warning('Conferência finalizada com divergências. Aguardando resolução.');
      }

      navigate('/recebimento');
    } catch (err) {
      // Recusa do banco (ex.: a conferência mudou) → recarrega o que está persistido para nova decisão.
      void queryClient.invalidateQueries({ queryKey: ['nfe_conferencia', id] });
      toast.error('Erro ao finalizar: ' + (mensagemDeErro(err) ?? 'Tente novamente'));
    } finally {
      setFinalizing(false);
    }
  };

  const toggleExpand = (itemId: string) => {
    setExpandedItems(prev => {
      const next = new Set(prev);
      if (next.has(itemId)) next.delete(itemId);
      else next.add(itemId);
      return next;
    });
  };

  // ANTES do loading: no PWA de campo sem rede a query fica pending+paused, `isLoading` é
  // FALSE, e a tela caía direto no "NF-e não encontrada".
  if (naoConsegui(estadoNfe)) {
    return (
      <div className="max-w-lg mx-auto py-20 px-4">
        <AvisoLeituraFalhou oque="esta NF-e" estado={estadoNfe} variante="bloco" />
      </div>
    );
  }

  if (isLoading) {
    // PageSkeleton (não Loader2 full-page): o Suspense da rota já mostrou um
    // skeleton — regredir pra spinner vazio fazia o layout sumir e voltar.
    return <PageSkeleton variant="detail" />;
  }

  if (!nfe) {
    return (
      <div className="max-w-lg mx-auto py-20 text-center text-muted-foreground">
        NF-e não encontrada
      </div>
    );
  }

  const ctes = (nfeTyped?.cte_associados ?? []) as CteAssociado[];

  // Scanner full-screen overlay
  if (scannerOpen) {
    return (
      <LoteScannerOCR
        onLoteCapturado={handleOcrResult}
        onCancelar={() => setScannerOpen(false)}
      />
    );
  }

  return (
    <div className="max-w-2xl mx-auto pb-32">
      {/* Header */}
      <div className="sticky top-topo-conteudo z-30 bg-background border-b border-border px-4 py-3 space-y-3">
        <div className="flex items-center gap-3">
          <Button variant="ghost" size="icon" onClick={() => navigate('/recebimento')}>
            <ArrowLeft className="h-5 w-5" />
          </Button>
          <div className="flex-1 min-w-0">
            <h1 className="text-lg font-bold text-foreground truncate">
              NF-e {nfeTyped?.numero_nfe}
            </h1>
            <p className="text-xs text-muted-foreground truncate">
              {decodeHtmlEntities(nfeTyped?.razao_social_emitente ?? '')} · {formatDate(nfeTyped?.data_emissao ?? null)} · {formatCurrency(nfeTyped?.valor_total ?? null)}
            </p>
          </div>
        </div>

        {/* Global progress */}
        {situacaoItens === 'com_itens' ? (
          <div className="space-y-1">
            <div className="flex justify-between text-sm">
              <span className="font-medium text-foreground">{totalConferida} de {totalEsperada} unidades</span>
              <span className="text-muted-foreground">{progressPct}%</span>
            </div>
            <Progress value={progressPct} className="h-3" />
          </div>
        ) : (
          <div className="text-sm">
            <RotuloItensDaNf situacao={situacaoItens} />
          </div>
        )}
      </div>

      <div className="px-4 space-y-4 mt-4">
        {/* Transport section */}
        <div>
          <h2 className="text-sm font-semibold text-muted-foreground mb-2">Transporte</h2>
          {ctes.length > 0 ? (
            <div className="space-y-2">
              {ctes.map((cte) => (
                <Card key={cte.id}>
                  <CardContent className="p-3 flex items-center gap-3">
                    <Truck className="h-5 w-5 text-muted-foreground shrink-0" />
                    <div className="flex-1 min-w-0">
                      <p className="text-sm font-medium truncate">
                        CT-e {cte.numero_cte || cte.chave_acesso_cte?.slice(-8)}
                      </p>
                      <p className="text-xs text-muted-foreground truncate">
                        {decodeHtmlEntities(cte.razao_social_transportadora) || 'Transportadora'} · {formatCurrency(cte.valor_frete ?? null)}
                      </p>
                    </div>
                    <Badge className={cn('text-xs', cte.status === 'efetivado' ? 'bg-muted text-muted-foreground' : 'bg-status-warning-bg text-status-warning-foreground')}>
                      {cte.status}
                    </Badge>
                  </CardContent>
                </Card>
              ))}
            </div>
          ) : (
            <Button variant="outline" size="sm" className="gap-2" onClick={() => setCteModalOpen(true)}>
              <Plus className="h-4 w-4" /> Vincular CT-e
            </Button>
          )}
        </div>

        {/* Items */}
        <div>
          <h2 className="text-sm font-semibold text-muted-foreground mb-2">
            {situacaoItens === 'com_itens' ? `Itens (${items.length})` : 'Itens'}
          </h2>
          {situacaoItens !== 'com_itens' && (
            <Card>
              <CardContent className="p-0">
                {situacaoItens === 'recebida_fora_do_app' ? (
                  <EmptyState
                    icon={PackageCheck}
                    title={ROTULO_RECEBIDA_FORA_DO_APP}
                    description={EXPLICACAO_RECEBIDA_FORA_DO_APP}
                  />
                ) : (
                  <EmptyState
                    icon={PackageCheck}
                    title={ROTULO_ITENS_NAO_CARREGADOS}
                    description='Os itens desta NF-e ainda não vieram do Omie. Use "Sincronizar Omie" na lista de recebimento antes de conferir.'
                  />
                )}
              </CardContent>
            </Card>
          )}
          <div className="space-y-3">
            {items.map((item) => {
              const conv = situacaoConversao(item);
              const esperada = conv.esperada;
              const conferida = item.quantidade_conferida ?? 0;
              const pct = esperada ? Math.round((conferida / esperada) * 100) : 0;
              const status = (item.status_item ?? 'pendente') as ItemStatus;
              const itemLotes = lotesPerItem.get(item.id);
              const isExpanded = expandedItems.has(item.id);
              // Item conferido também abre (1.2): estorno e "contei a mais" enquanto a NF for editável.
              const isClickable = conv.contavel && nfEditavel;

              return (
                <Card key={item.id} className={cn(isClickable && 'cursor-pointer hover:border-primary/50')}>
                  <CardContent className="p-3 space-y-2">
                    {/* Item header */}
                    <div className="flex items-start justify-between gap-2" onClick={() => isClickable && openItemSheet(item.id)}>
                      <div className="flex-1 min-w-0">
                        <p className="text-sm font-medium text-foreground truncate">
                          {item.descricao}
                        </p>
                        <p className="text-xs text-muted-foreground">
                          Cód: {item.codigo_produto}
                        </p>
                      </div>
                      <div className="text-right shrink-0">
                        <p className="text-lg font-bold text-foreground">
                          {esperada === null ? '—' : `${esperada} ${item.unidade_estoque ?? 'UN'}`}
                        </p>
                        {conv.detalhe && (
                          <p className="text-[10px] text-muted-foreground leading-tight">{conv.detalhe}</p>
                        )}
                        {conv.badge && (
                          <Badge variant="outline" className="mt-1 text-[10px] px-1.5 py-0 text-status-warning border-status-warning/40">
                            {conv.badge}
                          </Badge>
                        )}
                      </div>
                    </div>

                    {/* Progress */}
                    <div className="flex items-center gap-2">
                      <Progress value={pct} className="h-2 flex-1" />
                      <span className="text-xs font-medium text-muted-foreground whitespace-nowrap">
                        {conferida}/{esperada ?? '—'}
                      </span>
                      <Badge className={cn('text-[10px] px-1.5 py-0', STATUS_COLORS[status])}>
                        {STATUS_LABELS[status]}
                      </Badge>
                    </div>

                    {/* Lotes list */}
                    {itemLotes && itemLotes.size > 0 && (
                      <div>
                        <button
                          onClick={(e) => { e.stopPropagation(); toggleExpand(item.id); }}
                          className="flex items-center gap-1 text-xs text-primary font-medium"
                        >
                          {isExpanded ? <ChevronUp className="h-3 w-3" /> : <ChevronDown className="h-3 w-3" />}
                          {itemLotes.size} {itemLotes.size === 1 ? 'lote' : 'lotes'}
                        </button>
                        {isExpanded && (
                          <div className="mt-1 space-y-1 pl-4">
                            {Array.from(itemLotes.entries()).filter(([, info]) => info.saldo > 0).map(([loteNum, info]) => (
                              <p key={loteNum} className="text-xs text-muted-foreground">
                                Lote <span className="font-mono font-medium text-foreground">{loteNum}</span>
                                {' — '}{info.saldo} un — val: {formatDate(info.val)}
                                {info.validadesDistintas > 1 && (
                                  <span className="text-status-warning"> (contado com {info.validadesDistintas} validades diferentes)</span>
                                )}
                              </p>
                            ))}
                          </div>
                        )}
                      </div>
                    )}

                    {/* Divergence button */}
                    {/* Avaria vista depois de contar tudo também se reporta (1.2: contagem nunca apaga divergência). */}
                    {status !== 'divergencia' && nfEditavel && (
                      <Button
                        variant="ghost" size="sm"
                        className="text-xs text-destructive h-7 px-2"
                        onClick={(e) => { e.stopPropagation(); setDivergenciaItemId(item.id); }}
                      >
                        <AlertTriangle className="h-3 w-3 mr-1" /> Reportar Divergência
                      </Button>
                    )}
                  </CardContent>
                </Card>
              );
            })}
          </div>
        </div>
      </div>

      {/* Estorno incerto numa NF que não é mais editável (outro aparelho finalizou): o item não abre, mas a
          decisão terminal continua no banco e precisa ser alcançável (Codex review 6). */}
      {decisoesEstorno.map((d) => (
        <div key={d.eventId} className="mx-4 mb-4 rounded-md border border-status-info/40 p-3 text-sm">
          <p className="mb-2">
            {d.resultado === 'aplicado'
              ? `O estorno sem confirmação foi APLICADO — total do item ${d.quantidadeConferida}.`
              : `O estorno sem confirmação foi ANULADO e não vale — total do item ${d.quantidadeConferida}. Estorne de novo, se ainda for preciso.`}
          </p>
          <Button size="touch" variant="outline" onClick={() => void handleCienciaDecisao(d.eventId)}>Entendi</Button>
        </div>
      ))}

      {estornoPendente && !nfEditavel && (
        <div className="mx-4 mb-4 rounded-md border border-status-warning/40 p-3 text-sm">
          <p className="mb-2">Há um estorno sem confirmação do banco nesta NF.</p>
          <Button size="touch" variant="outline" onClick={handleResolverEstorno} disabled={saving || aguardandoTrava}>
            Resolver estorno
          </Button>
        </div>
      )}

      {/* Finalize button */}
      {canFinalize && (
        <div className="fixed bottom-0 left-0 right-0 z-30 p-4 pl-[calc(1rem+env(safe-area-inset-left))] pr-[calc(1rem+env(safe-area-inset-right))] pb-[calc(1rem+env(safe-area-inset-bottom))] bg-background border-t border-border">
          <Button
            className={cn(
              'w-full h-14 text-base font-semibold',
              hasDivergencia
                ? 'bg-destructive/80 hover:bg-destructive text-destructive-foreground'
                : 'bg-primary hover:bg-primary/90 text-primary-foreground'
            )}
            onClick={handleFinalize}
            disabled={finalizing || conferenciaOcupada}
          >
            {finalizing ? (
              <Loader2 className="h-5 w-5 animate-spin mr-2" />
            ) : hasDivergencia ? (
              <AlertTriangle className="h-5 w-5 mr-2" />
            ) : (
              <CheckCircle2 className="h-5 w-5 mr-2" />
            )}
            {hasDivergencia ? 'Finalizar com Divergência' : 'Finalizar Conferência'}
          </Button>
        </div>
      )}

      {/* ===== SCANNING SHEET ===== */}
      <Sheet open={!!activeItemId} onOpenChange={(open) => { if (!open) setActiveItemId(null); }}>
        <SheetContent side="bottom" className="max-h-[85vh] overflow-y-auto rounded-t-2xl">
          {activeItem && (
            <div className="space-y-5 pb-4">
              <SheetHeader>
                <SheetTitle className="text-sm text-muted-foreground truncate">
                  {activeItem.descricao}
                </SheetTitle>
              </SheetHeader>

              {/* Big unit counter */}
              <div className="text-center py-2">
                <p className="text-5xl font-black text-foreground leading-none">
                  {activeConferida}
                </p>
                <p className="text-lg text-muted-foreground mt-1">
                  de {activeEsperada} unidades
                </p>
                <Progress
                  value={Math.min(100, Math.round((activeConferida / activeEsperada) * 100))}
                  className="h-2 mt-3 max-w-xs mx-auto"
                />
              </div>

              {activeConferida >= activeEsperada ? (
                <div className="text-center py-6">
                  {activeConferida > activeEsperada ? (
                    <>
                      <AlertTriangle className="h-16 w-16 text-status-warning mx-auto mb-3" />
                      <p className="text-lg font-semibold text-foreground" role="status">
                        {activeConferida - activeEsperada} a mais que o esperado
                      </p>
                      <p className="text-sm text-muted-foreground">Estorne o excesso ou reporte a divergência.</p>
                    </>
                  ) : (
                    <>
                      <CheckCircle2 className="h-16 w-16 text-status-success mx-auto mb-3" />
                      <p className="text-lg font-semibold text-foreground">Todas as unidades conferidas!</p>
                    </>
                  )}
                  <Button className="mt-4" onClick={() => setActiveItemId(null)}>Fechar</Button>
                </div>
              ) : (
                <>
                  <QuantidadeRecebida
                    texto={qtdTexto} onTexto={setQtdTexto}
                    porEmbalagem={porEmbalagem} onPorEmbalagem={setPorEmbalagem}
                    unidadesPorEmbalagem={unidadesEmbalagemTexto} onUnidadesPorEmbalagem={setUnidadesEmbalagemTexto}
                    unidadeEstoque={activeItem.unidade_estoque ?? 'UN'}
                    interpretada={quantidadeInformada}
                  />
                  {/* Action buttons */}
                  {!manualMode && (
                    <div className="space-y-2">
                      <Button
                        className="w-full h-14 text-base gap-3"
                        onClick={() => setScannerOpen(true)}
                      >
                        <ScanLine className="h-5 w-5" />
                        Escanear Etiqueta (OCR)
                      </Button>

                      <Button
                        variant="outline"
                        className="w-full h-12 text-base gap-3"
                        onClick={() => setManualMode(true)}
                      >
                        <Keyboard className="h-5 w-5" />
                        Digitar Manualmente
                      </Button>

                      {!loteObrigatorio && (
                        <Button
                          variant="outline"
                          className="w-full h-12 text-base gap-3"
                          disabled={saving || finalizing || !decisaoUnidade.ok || !quantidadeInformada.ok}
                          onClick={handleConfirmUnit}
                        >
                          <CheckCircle2 className="h-5 w-5" />
                          Confirmar {rotuloQuantidade} sem lote
                        </Button>
                      )}

                      {loteObrigatorio && (
                        <p className="text-xs text-muted-foreground" role="status">
                          Produto com controle de lote no Omie: lote e validade são obrigatórios, e a efetivação
                          desta NF é feita no Omie até o envio de lote existir.
                        </p>
                      )}

                      {loteDoItem && (
                        <Button
                          variant="secondary"
                          className="w-full h-12 text-base gap-3"
                          onClick={handleRepeatLote}
                        >
                          <Copy className="h-5 w-5" />
                          Mesmo lote ({loteDoItem.numero_lote})
                        </Button>
                      )}
                    </div>
                  )}

                  {/* Manual form */}
                  {manualMode && (
                    <div className="space-y-4">
                      <div className="space-y-2">
                        <Label className="text-sm font-medium">
                          Número do Lote {loteObrigatorio ? '*' : <span className="text-muted-foreground">(opcional)</span>}
                        </Label>
                        <Input
                          value={lote}
                          onChange={(e) => setLote(e.target.value)}
                          placeholder="Ex: 04540624"
                          className="text-lg h-12"
                          autoFocus
                        />
                      </div>

                      <div className="grid grid-cols-2 gap-3">
                        <div className="space-y-2">
                          <Label className="text-sm font-medium">Fabricação</Label>
                          <Input
                            type="date"
                            value={fabricacao}
                            onChange={(e) => setFabricacao(e.target.value)}
                            className="h-12"
                          />
                        </div>
                        <div className="space-y-2">
                          <Label className="text-sm font-medium">
                            Validade {loteObrigatorio ? '*' : <span className="text-muted-foreground">(opcional)</span>}
                          </Label>
                          <Input
                            type="date"
                            value={validade}
                            onChange={(e) => setValidade(e.target.value)}
                            className="h-12"
                          />
                        </div>
                      </div>

                      <div className="flex gap-2">
                        <Button
                          variant="outline"
                          className="flex-1 h-12"
                          onClick={() => { resetScanForm(); setManualMode(false); }}
                        >
                          Voltar
                        </Button>
                        <Button
                          className="flex-1 h-14 text-base font-semibold"
                          disabled={!decisaoUnidade.ok || !quantidadeInformada.ok || saving || finalizing}
                          onClick={handleConfirmUnit}
                        >
                          {saving ? <Loader2 className="h-5 w-5 animate-spin mr-2" /> : null}
                          Confirmar {rotuloQuantidade}
                        </Button>
                      </div>

                      {decisaoUnidade.ok && politicaIndisponivel && (
                        <p className="text-xs text-status-warning" role="status">
                          Controle de lote não verificado (sem conexão ou falha na consulta): se este produto controla lote, informe lote e validade.
                        </p>
                      )}

                      {!decisaoUnidade.ok && (
                        <p className="text-xs text-muted-foreground" role="status">
                          {decisaoUnidade.motivo === 'carregando'
                            ? 'Conferindo o controle de lote deste produto…'
                            : decisaoUnidade.motivo === 'lote_obrigatorio'
                              ? 'Este produto controla lote no Omie: informe lote e validade.'
                              : 'Validade sem lote não tem a que se ligar: informe o lote ou apague a validade.'}
                        </p>
                      )}

                      {loteDoItem && lote !== loteDoItem.numero_lote && (
                        <Button
                          variant="ghost" size="sm"
                          className="w-full text-xs"
                          onClick={handleRepeatLote}
                        >
                          <Copy className="h-3 w-3 mr-1" />
                          Usar último lote ({loteDoItem.numero_lote})
                        </Button>
                      )}
                    </div>
                  )}
                </>
              )}

              {(activeConferida > 0 || estornoPendente?.itemId === activeItem.id) && nfEditavel && (
                <EstornoContagem
                  key={activeItem.id}
                  opcoes={opcoesEstorno}
                  // Saldos por lote ainda não chegaram (ou estão sendo recontados): o "sem lote" seria o
                  // total inteiro e o estorno poderia sair do grupo errado (Codex review P1).
                  carregando={!lotesCarregados || lotesAtualizando}
                  desabilitado={saving || finalizing || aguardandoTrava || decisoesEstorno.length > 0}
                  revisao={revisaoDoItem(activeItem)}
                  pendente={estornoPendente && estornoPendente.itemId === activeItem.id
                    ? { quantidade: -estornoPendente.quantidade, lote: estornoPendente.lote } : null}
                  // Estorno incerto noutro item: este não estorna até aquele ser verificado (Codex review 2).
                  bloqueadoPorOutro={estornoPendente !== null && estornoPendente.itemId !== activeItem.id}
                  onEstornar={handleEstorno}
                  onVerificarPendente={handleResolverEstorno}
                />
              )}
            </div>
          )}
        </SheetContent>
      </Sheet>

      {/* ===== DIVERGENCE DIALOG ===== */}
      <Dialog open={!!divergenciaItemId} onOpenChange={(open) => { if (!open) setDivergenciaItemId(null); }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle className="flex items-center gap-2">
              <AlertTriangle className="h-5 w-5 text-destructive" />
              Reportar Divergência
            </DialogTitle>
          </DialogHeader>
          <div className="space-y-3 py-2">
            <Label>Descreva o problema</Label>
            <Textarea
              value={divergenciaText}
              onChange={(e) => setDivergenciaText(e.target.value)}
              placeholder="Ex: Faltam 3 unidades, 2 latas danificadas..."
              rows={3}
            />
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setDivergenciaItemId(null)}>Cancelar</Button>
            <Button
              variant="destructive"
              disabled={!divergenciaText.trim() || saving || finalizing}
              onClick={handleReportDivergencia}
            >
              Registrar Divergência
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {/* ===== CT-e DIALOG ===== */}
      <Dialog open={cteModalOpen} onOpenChange={setCteModalOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Vincular CT-e</DialogTitle>
          </DialogHeader>
          <div className="space-y-4 py-2">
            <div className="space-y-2">
              <Label>Chave de Acesso (44 dígitos)</Label>
              <Input
                value={cteChave}
                onChange={(e) => setCteChave(e.target.value.replace(/\D/g, '').slice(0, 44))}
                placeholder="00000000000000000000000000000000000000000000"
                maxLength={44}
                className="font-mono text-sm"
              />
              <p className="text-xs text-muted-foreground">{cteChave.length}/44</p>
            </div>
            <div className="space-y-2">
              <Label>ou cole o XML do CT-e</Label>
              <Textarea
                value={cteXml}
                onChange={(e) => setCteXml(e.target.value)}
                placeholder="<cteProc>...</cteProc>"
                rows={4}
                className="font-mono text-xs"
              />
            </div>
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setCteModalOpen(false)}>Cancelar</Button>
            <Button onClick={handleAddCte} disabled={cteSaving || (cteChave.length !== 44 && !cteXml.trim())}>
              {cteSaving ? <Loader2 className="h-4 w-4 animate-spin mr-2" /> : null}
              Vincular
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
