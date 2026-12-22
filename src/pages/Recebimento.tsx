import { useState, useEffect } from 'react';
import { useNavigate } from 'react-router-dom';
import { useInfiniteQuery, useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { FileCheck, Plus, Loader2, PackageCheck, RefreshCw, Search } from 'lucide-react';
import { EmptyState } from '@/components/EmptyState';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { cn } from '@/lib/utils';
import { toast } from 'sonner';
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogFooter,
} from '@/components/ui/dialog';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { interpretarRespostaEfetivacao, interpretarRespostaEncerramento } from '@/lib/recebimento/efetivacao-resposta';
import { interpretarImportacaoPorChave } from '@/lib/recebimento/importacao-resposta';
import { resolverArmazem, useArmazensAtivos, type ArmazemRecebimento } from '@/lib/recebimento/armazem';
import { contarAbertasPorArmazem, STATUS_ABERTOS, TETO_FILA } from '@/lib/recebimento/fila';
import { filtroDeBusca, ordemPadrao, paginaSeguinte, TAMANHO_PAGINA } from '@/lib/recebimento/lista';
import { COLUNAS_LISTA, TabelaRecebimentos, type NfeDaLista } from '@/components/recebimento/TabelaRecebimentos';
import { useUrlState } from '@/hooks/useUrlState';
import { useDebouncedValue } from '@/hooks/useDebouncedValue';
import { useInfiniteScroll } from '@/hooks/useInfiniteScroll';
import { hojeSP } from '@/lib/time/sp-day';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { UltimaExecucao } from '@/components/execucoes/UltimaExecucao';
import { ULTIMA_EXECUCAO_QUERY_KEY } from '@/components/execucoes/tipos';
import { SaudeRecebimento } from '@/components/recebimento/SaudeRecebimento';
import { AceiteDivergenciaDialog } from '@/components/recebimento/AceiteDivergenciaDialog';
import { EncerrarCanceladaDialog } from '@/components/recebimento/EncerrarCanceladaDialog';
import type { PropostaAceite, PropostaEncerramento } from '@/lib/recebimento/aceite-divergencia';
import { track } from '@/lib/analytics';

/**
 * Slug do registro da sync — quem ESCREVE é a edge `omie-nfe-recebimento-sync` (cron = automática,
 * botão = manual; 1 escritor). Aqui só se LÊ: o clique NÃO usa useMutationComRegistro (esconderia o
 * cron, decidido no 0.2).
 */
const ACAO_SYNC = 'recebimento.sincronizar_omie';

type NfePendingRow = { warehouse_id: string; status: string };

/**
 * `warehouseId` presente = modo CONTROLADO: o shell `/admin/estoque/recebimento` é dono da empresa
 * (URL) e a lista não exibe seletor próprio — antes ela auto-selecionava `warehouses[0]` (CC) e
 * divergia do seletor do topo (spec 2026-12-13, D6). Ausente = rota avulsa `/recebimento`, com os
 * chips de armazém.
 *
 * `mostrarAcoes` (default true): Importar/Sincronizar são ações GLOBAIS — no shell elas aparecem
 * só na aba NF-es, em vez de repetidas nas três abas (spec 2026-12-13, D8).
 */
export default function Recebimento({
  statusFilter,
  warehouseId,
  mostrarAcoes = true,
  somenteConsulta = false,
}: { statusFilter?: string[]; warehouseId?: string; mostrarAcoes?: boolean; somenteConsulta?: boolean } = {}) {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const controlado = warehouseId !== undefined;
  const [escolhaLocal, setEscolhaLocal] = useState<string | null>(null);
  const [importOpen, setImportOpen] = useState(false);
  const [chaveAcesso, setChaveAcesso] = useState('');
  const [importing, setImporting] = useState(false);
  const [efetivando, setEfetivando] = useState<string | null>(null);
  const [syncing, setSyncing] = useState(false);
  // Aceite de divergência: o diálogo decide o que mostrar pelo papel; a edge e o banco conferem de novo.
  const [aceite, setAceite] = useState<{ nfeId: string; numero: string; proposta: PropostaAceite; aviso: string | null } | null>(null);
  const [aceitando, setAceitando] = useState(false);
  const [cancelada, setCancelada] = useState<{ nfeId: string; numero: string; proposta: PropostaEncerramento; aviso: string | null } | null>(null);
  const [encerrando, setEncerrando] = useState(false);
  // A0 — diagnóstico read-only do estado real no Omie (destrava o mapeamento de campos da Fase A1)
  const [diagnosticando, setDiagnosticando] = useState<string | null>(null);
  const [diagOpen, setDiagOpen] = useState(false);
  const [diagResult, setDiagResult] = useState('');
  const [diagTitle, setDiagTitle] = useState('');

  const armazensQuery = useArmazensAtivos();
  const warehouses = armazensQuery.data;
  // Falha na leitura dos armazéns NÃO pode virar "nenhum chip" calado: avisa (gate erro-colapsado-em-vazio).
  const estadoArmazens = estadoDeLeitura(armazensQuery);
  // Rota avulsa: sem escolha explícita, o MESMO padrão do shell (OB), não `warehouses[0]`.
  const selectedWarehouse: string | null = controlado
    ? warehouseId
    : (escolhaLocal ?? resolverArmazem(warehouses, null)?.id ?? null);

  // Busca na URL (compartilhável, sobrevive a F5); a query só dispara quando a digitação pausa.
  const [{ q: buscaUrl }, setBuscaUrl] = useUrlState({ q: '' });
  const [busca, setBusca] = useState(buscaUrl);
  const buscaDebounced = useDebouncedValue(busca);
  useEffect(() => {
    if (buscaDebounced !== buscaUrl) setBuscaUrl({ q: buscaDebounced });
  }, [buscaDebounced, buscaUrl, setBuscaUrl]);
  // Sensor (Fase 0): a busca é usada? Dispara quando a busca ESTABILIZA (URL), não a cada tecla.
  useEffect(() => {
    if (buscaUrl.trim()) track('recebimento.busca', { tamanho: buscaUrl.trim().length });
  }, [buscaUrl]);
  const filtro = filtroDeBusca(buscaUrl);
  const ordem = ordemPadrao(statusFilter);
  const hoje = hojeSP();

  // Paginada por `.range()` + ordem ESTÁVEL (data, depois id): sem isso o PostgREST corta em
  // 1.000 linhas sem avisar e o histórico, em ASC, escondia justamente as NF-es mais novas.
  const listaQuery = useInfiniteQuery({
    queryKey: ['nfe_recebimentos', selectedWarehouse, statusFilter, ordem, filtro],
    initialPageParam: 0,
    queryFn: async ({ pageParam }): Promise<NfeDaLista[]> => {
      if (!selectedWarehouse) return [];
      let query = supabase
        .from('nfe_recebimentos')
        .select(COLUNAS_LISTA)
        .eq('warehouse_id', selectedWarehouse);
      if (statusFilter && statusFilter.length > 0) {
        query = query.in('status', statusFilter);
      } else {
        // Sem filtro, a lista mostra tudo MENOS o descartado: ele não é recebimento a conferir.
        // `status` é NOT NULL, então o `neq` não esconde linha por NULL.
        query = query.neq('status', 'descartado');
      }
      if (filtro) query = query.or(filtro);
      const inicio = pageParam * TAMANHO_PAGINA;
      const { data, error } = await query
        .order('data_emissao', { ascending: ordem === 'antigas', nullsFirst: false })
        .order('id', { ascending: true })
        .range(inicio, inicio + TAMANHO_PAGINA - 1);
      if (error) throw error;
      // `data` nulo SEM erro é resposta malformada: ausência, não "nenhuma NF-e".
      if (!data) throw new Error('lista de NF-es: resposta sem linhas');
      return data as unknown as NfeDaLista[];
    },
    getNextPageParam: (ultima, todas) => paginaSeguinte(ultima.length, todas.length),
    enabled: !!selectedWarehouse,
  });
  const nfes = listaQuery.data?.pages.flat();
  const estadoLista = estadoDeLeitura(listaQuery);
  const sentinelaRef = useInfiniteScroll(
    () => listaQuery.fetchNextPage(),
    !!listaQuery.hasNextPage && !listaQuery.isFetchingNextPage,
  );

  // Chip de empresa = fila aberta, pela MESMA classificação dos cards do shell (spec 2026-12-13, 0.3).
  const { data: pendingCounts } = useQuery({
    queryKey: ['nfe_pending_counts'],
    queryFn: async () => {
      const { data, error } = await supabase
        .from('nfe_recebimentos')
        .select('warehouse_id, status')
        .in('status', [...STATUS_ABERTOS])
        // ordem estável + teto explícito: o PostgREST corta em 1.000 sem avisar (gate G7)
        .order('id', { ascending: true })
        .range(0, TETO_FILA - 1);
      if (error) throw error;
      if (!data) throw new Error('contagem da fila por empresa: resposta sem linhas');
      return contarAbertasPorArmazem(data as NfePendingRow[]);
    },
  });

  // Realtime subscription
  useEffect(() => {
    const channel = supabase
      .channel('nfe_recebimentos_changes')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'nfe_recebimentos' }, () => {
        queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
        queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
      })
      .subscribe();

    return () => { supabase.removeChannel(channel); };
  }, [queryClient]);

  const handleCardClick = (nfe: NfeDaLista) => {
    if (nfe.status === 'pendente' || nfe.status === 'em_conferencia') {
      track('recebimento.nfe_aberta', { status: nfe.status });
      navigate(`/recebimento/${nfe.id}`);
    }
  };

  const handleEfetivar = async (nfeId: string, acao: 'efetivar' | 'reconciliar') => {
    // Efetivar e reprocessar (falha/parcial) são o mesmo botão: o status de antes os separa no sensor.
    const statusAntes = nfes?.find((n) => n.id === nfeId)?.status ?? 'desconhecido';
    setEfetivando(nfeId);
    try {
      const { data: { session } } = await supabase.auth.getSession();
      // `acao` explícita: escrever no Omie exige "efetivar"; "Já recebida no Omie?" só consulta (PR 1.4).
      const res = await supabase.functions.invoke('omie-nfe-recebimento', {
        body: { nfe_recebimento_id: nfeId, acao },
        headers: { Authorization: `Bearer ${session?.access_token}` },
      });
      // Veredito pelo CORPO (`success`/`modo`). A edge responde 502/429 na falha desde o M-01,
      // e o helper lê o corpo do ≠2xx (`error.context`) — `res.error` sozinho perderia o `erro`.
      const veredito = await interpretarRespostaEfetivacao(res);
      track('recebimento.efetivar', {
        status_antes: statusAntes,
        acao,
        resultado: veredito.tipo === 'sucesso' ? veredito.modo : (veredito.modo ?? veredito.tipo),
      });
      // 1.5: com a escrita do app desligada, o caminho é receber no Omie (re-verificação Codex P2).
      if (veredito.modo === 'aberta_no_omie') toast.info('A NF-e ainda não foi recebida no Omie — receba-a no Omie e use "Já recebida no Omie?" de novo.');
      // 1.5: escrita do app no Omie desligada — a NF segue conferida; recebimento é no Omie (P1.1).
      else if (veredito.modo === 'escrita_desligada') toast.info('Escrita no Omie pelo app ainda desligada: receba a NF no Omie e use "Já recebida no Omie?".');
      else if (veredito.tipo === 'parcial' && veredito.aceite) {
        setAceite({ nfeId, numero: nfes?.find((n) => n.id === nfeId)?.numero_nfe ?? '', proposta: veredito.aceite, aviso: null });
      }
      else if (veredito.tipo === 'falha' && veredito.encerramento) {
        setCancelada({ nfeId, numero: nfes?.find((n) => n.id === nfeId)?.numero_nfe ?? '', proposta: veredito.encerramento, aviso: null });
      }
      else if (veredito.tipo === 'falha') toast.error('Não efetivada: ' + veredito.mensagem);
      else if (veredito.tipo === 'parcial') toast.warning('Efetivação parcial: ' + veredito.mensagem);
      else if (veredito.modo === 'reconciliado') toast.success('NF-e reconciliada — já estava recebida no Omie.');
      else if (veredito.modo === 'divergencia_aceita') toast.success('NF-e já efetivada com divergência aceita — o Omie segue igual ao aceito.');
      else toast.success('NF-e efetivada no Omie!');
      queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
      queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
    } catch (err) {
      track('recebimento.efetivar', { status_antes: statusAntes, resultado: 'excecao' });
      const message = mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro ao efetivar: ' + (message || 'Tente novamente'));
    } finally {
      setEfetivando(null);
    }
  };

  const handleAceitar = async (justificativa: string, cienteIncompleta: boolean) => {
    if (!aceite) return;
    setAceitando(true);
    try {
      const { data: { session } } = await supabase.auth.getSession();
      const veredito = await interpretarRespostaEfetivacao(await supabase.functions.invoke('omie-nfe-recebimento', {
        body: { nfe_recebimento_id: aceite.nfeId, acao: 'aceitar_divergencia', justificativa, impressao: aceite.proposta.impressao, ...(aceite.proposta.incompleta ? { ciente_incompleta: cienteIncompleta } : {}) },
        headers: { Authorization: `Bearer ${session?.access_token}` },
      }));
      track('recebimento.aceitar_divergencia', { resultado: veredito.modo ?? veredito.tipo });
      if (veredito.tipo === 'sucesso') {
        setAceite(null);
        toast.success(veredito.modo === 'divergencia_aceita' ? 'Divergência aceita e registrada.' : 'O Omie agora bate com o pedido: NF-e reconciliada, sem aceite.');
      } else {
        // Trégua ou recusa: o diálogo fica, com a justificativa e o motivo. Números novos zeram a justificativa (a `key`).
        const nova = veredito.aceite;
        setAceite((a) => a && { ...a, proposta: nova ?? a.proposta, aviso: veredito.mensagem });
      }
      queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
      queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
    } catch (err) {
      track('recebimento.aceitar_divergencia', { resultado: 'excecao' });
      setAceite((a) => a && { ...a, aviso: mensagemDeErro(err) ?? 'Não sei se o aceite foi gravado. Feche e use "Já recebida no Omie?" para conferir.' });
    } finally {
      setAceitando(false);
    }
  };

  const handleEncerrar = async (justificativa: string) => {
    if (!cancelada) return;
    setEncerrando(true);
    try {
      const { data: { session } } = await supabase.auth.getSession();
      const veredito = await interpretarRespostaEncerramento(await supabase.functions.invoke('omie-nfe-recebimento', {
        body: { nfe_recebimento_id: cancelada.nfeId, acao: 'encerrar_cancelada', justificativa },
        headers: { Authorization: `Bearer ${session?.access_token}` },
      }));
      track('recebimento.encerrar_cancelada', { resultado: veredito.tipo === 'falha' ? (veredito.modo ?? 'falha') : veredito.tipo });
      if (veredito.tipo === 'falha') {
        setCancelada((c) => c && { ...c, proposta: veredito.encerramento ?? c.proposta, aviso: veredito.mensagem });
      } else {
        setCancelada(null);
        toast.success(veredito.tipo === 'encerrada' ? 'NF-e cancelada encerrada: saiu do recebimento.' : 'Esta NF-e já estava descartada no app.');
      }
      queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
      queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
    } catch (err) {
      track('recebimento.encerrar_cancelada', { resultado: 'excecao' });
      setCancelada((c) => c && { ...c, aviso: mensagemDeErro(err) ?? 'Não sei se o encerramento foi gravado. Espere 1 minuto e atualize a lista.' });
    } finally {
      setEncerrando(false);
    }
  };

  // Diagnóstico read-only: lê o estado real do recebimento no Omie (ConsultarRecebimento)
  // sem escrever nada. Pro founder me colar o JSON e eu mapear os campos da Fase A1.
  const handleDiagnosticar = async (nfeId: string, numero: string) => {
    setDiagnosticando(nfeId);
    track('recebimento.diagnostico');
    try {
      const { data: { session } } = await supabase.auth.getSession();
      const res = await supabase.functions.invoke('omie-nfe-recebimento', {
        body: { nfe_recebimento_id: nfeId, diagnostico: true },
        headers: { Authorization: `Bearer ${session?.access_token}` },
      });
      if (res.error) throw res.error;
      setDiagTitle(`Diagnóstico — NF-e ${numero}`);
      setDiagResult(JSON.stringify(res.data, null, 2));
      setDiagOpen(true);
    } catch (err) {
      const message = mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro no diagnóstico: ' + (message || 'Tente novamente'));
    } finally {
      setDiagnosticando(null);
    }
  };

  const handleImport = async () => {
    const clean = chaveAcesso.replace(/\s/g, '');
    if (clean.length !== 44) {
      toast.error('A chave de acesso deve ter 44 dígitos');
      return;
    }
    if (!selectedWarehouse) {
      toast.error('Selecione o armazém da NF-e antes de importar');
      return;
    }
    setImporting(true);
    try {
      // Pela sync (gate de staff), que consulta a NF-e no Omie do armazém escolhido — não pelo
      // `omie-nfe-webhook`, que exige o segredo do Omie e dava 401 sempre no browser.
      const res = await supabase.functions.invoke('omie-nfe-recebimento-sync', {
        body: { chave_acesso: clean, warehouse_id: selectedWarehouse },
      });
      const veredito = await interpretarImportacaoPorChave(res);
      track('recebimento.importar', { resultado: veredito.tipo });
      if (veredito.tipo === 'sucesso') toast.success(veredito.mensagem);
      else if (veredito.tipo === 'info') toast.info(veredito.mensagem);
      else if (veredito.tipo === 'aviso') toast.warning(veredito.mensagem);
      else toast.error('Erro ao importar: ' + veredito.mensagem);
      if (veredito.fecharDialogo) {
        setImportOpen(false);
        setChaveAcesso('');
        queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
        queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
      }
    } finally {
      setImporting(false);
    }
  };

  // A chave da NF-e não identifica o destinatário: a importação consulta o Omie do armazém selecionado.
  const armazemSelecionado = (warehouses ?? []).find((wh: ArmazemRecebimento) => wh.id === selectedWarehouse);

  return (
    <div className="max-w-4xl mx-auto space-y-4">
      {/* Header — no shell admin o título já está no topo da página: aqui só as ações (D8). */}
      {(!controlado || mostrarAcoes) && (
      <div className={cn('flex items-center', controlado ? 'justify-end' : 'justify-between')}>
        {!controlado && (
        <div className="flex items-center gap-2">
          <FileCheck className="h-6 w-6 text-primary" />
          <h1 className="text-xl font-bold text-foreground">Recebimento de NF-e</h1>
        </div>
        )}
        {mostrarAcoes && (
        <div className="flex items-center gap-2">
        <Button
          variant="outline"
          size="sm"
          className="hidden lg:inline-flex"
          onClick={() => setImportOpen(true)}
        >
          <Plus className="h-4 w-4 mr-1" />
          Importar NF-e
        </Button>
        <Button
          variant="outline"
          size="sm"
          disabled={syncing}
          onClick={async () => {
            setSyncing(true);
            try {
              const { data, error } = await supabase.functions.invoke('omie-nfe-recebimento-sync', { body: {} });
              if (error) throw error;
              // A edge sinaliza sincronização PARCIAL em success:false + errors[] (página do
              // Omie perdida, detalhe que falhou). Sem ler isso, o toast dizia "concluída" e a
              // NF-e faltante virava fila-fantasma no painel (money-path §7: a correção só
              // termina na tela).
              const resultado = data as { success?: boolean; errors?: string[] } | null;
              track('recebimento.sincronizar', {
                resultado: resultado?.success === false ? 'parcial' : 'sucesso',
                erros: resultado?.errors?.length ?? 0,
              });
              if (resultado && resultado.success === false) {
                toast.warning(
                  `Sincronização parcial — ${resultado.errors?.length ?? 0} falha(s) no Omie. Algumas NF-es podem faltar; rode de novo em instantes.`,
                );
              } else {
                toast.success('Sincronização concluída!');
              }
              queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
              queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
            } catch (err) {
              track('recebimento.sincronizar', { resultado: 'erro', erros: 0 });
              const message = mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
              toast.error('Erro na sincronização: ' + (message || 'Tente novamente'));
            } finally {
              setSyncing(false);
              // A edge fechou o registro (sucesso/erro): a caption relê.
              queryClient.invalidateQueries({ queryKey: [ULTIMA_EXECUCAO_QUERY_KEY] });
            }
          }}
        >
          <RefreshCw className={cn('h-4 w-4 mr-1', syncing && 'animate-spin')} />
          Sincronizar Omie
        </Button>
        </div>
        )}
      </div>
      )}
      {/* Saúde da importação (D-0.5): última execução da sync (cron × botão), última NF-e e estacionadas. */}
      {mostrarAcoes && (
        <div className="flex flex-wrap items-center justify-end gap-x-4 gap-y-1">
          <UltimaExecucao acao={ACAO_SYNC} />
          {selectedWarehouse && <SaudeRecebimento warehouseId={selectedWarehouse} />}
        </div>
      )}

      {/* Warehouse selector — só na rota avulsa; no shell admin a empresa vem do topo. */}
      {!controlado && naoConsegui(estadoArmazens) && (
        <AvisoLeituraFalhou oque="os armazéns" estado={estadoArmazens} testId="aviso-receb-lista-armazens" />
      )}
      {!controlado && (
      <div className="flex gap-2">
        {(warehouses ?? []).map((wh: ArmazemRecebimento) => {
          const count = pendingCounts?.[wh.id] ?? 0;
          const isSelected = selectedWarehouse === wh.id;
          return (
            <button
              key={wh.id}
              onClick={() => setEscolhaLocal(wh.id)}
              className={cn(
                'flex items-center gap-2 px-4 py-2 rounded-lg border text-sm font-medium transition-colors',
                isSelected
                  ? 'bg-primary text-primary-foreground border-primary'
                  : 'bg-card text-foreground border-border hover:bg-accent'
              )}
            >
              {wh.name} ({wh.code})
              {count > 0 && (
                <Badge variant="secondary" className={cn(
                  'text-xs',
                  isSelected ? 'bg-primary-foreground/20 text-primary-foreground' : ''
                )}>
                  {count}
                </Badge>
              )}
            </button>
          );
        })}
      </div>
      )}

      <div className="relative max-w-md">
        <Search className="absolute left-2.5 top-2.5 h-4 w-4 text-muted-foreground" />
        <Input
          value={busca}
          onChange={(e) => setBusca(e.target.value)}
          placeholder="Buscar por nº, fornecedor, chave ou CNPJ"
          aria-label="Buscar NF-e"
          className="pl-8"
        />
      </div>

      {/* NF-e list */}
      {naoConsegui(estadoLista) ? (
        // Falha na leitura NÃO é "nenhuma NF-e": avisa (gate erro-colapsado-em-vazio).
        <AvisoLeituraFalhou oque="as NF-es" estado={estadoLista} testId="aviso-receb-lista" />
      ) : listaQuery.isLoading ? (
        <PageSkeleton variant="list" />
      ) : !nfes || nfes.length === 0 ? (
        filtro ? (
          <Card>
            <CardContent className="p-0">
              <EmptyState
                icon={Search}
                tone="operational"
                title="Nenhuma NF-e encontrada"
                description="Nenhuma NF-e desta lista bate com a busca. Confira o número, o fornecedor ou a chave."
                actionLabel="Limpar busca"
                onAction={() => setBusca('')}
              />
            </CardContent>
          </Card>
        ) : (
        <Card>
          <CardContent className="p-0">
            <EmptyState
              icon={PackageCheck}
              title="Nenhuma NF-e neste armazém"
              // O caminho real é o cron horário da sync (o webhook do Omie não tem tráfego) — D15.
              description="As NF-es de entrada chegam do Omie automaticamente, a cada hora. Para trazer uma agora, use Importar NF-e ou Sincronizar Omie."
              // No shell a aba Manual já está ao lado; na rota avulsa, leva até ela.
              actionLabel={controlado ? undefined : 'Processar NF-e manualmente'}
              onAction={controlado ? undefined : () => navigate('/admin/estoque/recebimento?tab=manual')}
            />
          </CardContent>
        </Card>
        )
      ) : (
        <div className="space-y-2">
          <TabelaRecebimentos
            nfes={nfes}
            hoje={hoje}
            efetivando={efetivando}
            diagnosticando={diagnosticando}
            onAbrir={handleCardClick}
            onEfetivar={handleEfetivar}
            onDiagnosticar={handleDiagnosticar}
            somenteConsulta={somenteConsulta}
          />
          <div ref={sentinelaRef} className="flex justify-center py-2 text-xs text-muted-foreground">
            {listaQuery.isFetchingNextPage ? (
              <Loader2 className="h-4 w-4 animate-spin" aria-label="Carregando mais NF-es" />
            ) : listaQuery.hasNextPage ? (
              <Button variant="ghost" size="sm" onClick={() => listaQuery.fetchNextPage()}>
                Carregar mais
              </Button>
            ) : (
              <span>{nfes.length} {nfes.length === 1 ? 'NF-e' : 'NF-es'}</span>
            )}
          </div>
        </div>
      )}

      {/* FAB - Import manual (mobile) — ação global: segue `mostrarAcoes`, como os botões do topo. */}
      {mostrarAcoes && (
      <button
        onClick={() => setImportOpen(true)}
        className="fixed bottom-6 right-6 z-40 h-14 w-14 rounded-full bg-primary text-primary-foreground shadow-lg flex lg:hidden items-center justify-center hover:bg-primary/90 transition-colors"
        aria-label="Importar NF-e"
      >
        <Plus className="h-6 w-6" />
      </button>
      )}

      {/* Import dialog */}
      <Dialog open={importOpen} onOpenChange={setImportOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Importar NF-e por Chave de Acesso</DialogTitle>
          </DialogHeader>
          <div className="space-y-3 py-2">
            <Label htmlFor="chave">Chave de Acesso (44 dígitos)</Label>
            <Input
              id="chave"
              value={chaveAcesso}
              onChange={(e) => setChaveAcesso(e.target.value.replace(/\D/g, '').slice(0, 44))}
              placeholder="00000000000000000000000000000000000000000000"
              maxLength={44}
              className="font-mono text-sm"
            />
            <p className="text-xs text-muted-foreground">
              {chaveAcesso.length}/44 dígitos
            </p>
            <p className="text-xs text-muted-foreground">
              {armazemSelecionado
                ? `A NF-e é buscada no Omie de ${armazemSelecionado.name} (${armazemSelecionado.code}) — o armazém selecionado.`
                : 'Selecione o armazém da NF-e: a busca é feita no Omie dele.'}
            </p>
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setImportOpen(false)}>Cancelar</Button>
            <Button onClick={handleImport} disabled={importing || chaveAcesso.length !== 44}>
              {importing ? <Loader2 className="h-4 w-4 animate-spin mr-2" /> : null}
              Importar
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {aceite && (
        <AceiteDivergenciaDialog
          key={`${aceite.nfeId}:${aceite.proposta.impressao}`} numero={aceite.numero} proposta={aceite.proposta} aviso={aceite.aviso}
          enviando={aceitando} onAceitar={handleAceitar} onFechar={() => setAceite(null)}
        />
      )}

      {cancelada && (
        <EncerrarCanceladaDialog
          key={cancelada.nfeId} numero={cancelada.numero} proposta={cancelada.proposta} aviso={cancelada.aviso}
          enviando={encerrando} onEncerrar={handleEncerrar} onFechar={() => setCancelada(null)}
        />
      )}

      {/* Diagnóstico read-only do Omie (Fase A0) */}
      <Dialog open={diagOpen} onOpenChange={setDiagOpen}>
        <DialogContent className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>{diagTitle}</DialogTitle>
          </DialogHeader>
          <div className="space-y-2 py-1">
            <p className="text-xs text-muted-foreground">
              Estado real do recebimento no Omie (read-only — não alterou Omie, estoque, NF-e nem itens; só registrou auditoria). Copie e cole pra mapear os campos da efetivação completa.
            </p>
            <pre className="text-xs bg-muted rounded p-3 max-h-[50vh] overflow-auto font-mono whitespace-pre-wrap break-words">
              {diagResult}
            </pre>
          </div>
          <DialogFooter>
            <Button
              variant="outline"
              onClick={() => { navigator.clipboard?.writeText(diagResult); toast.success('JSON copiado'); }}
            >
              Copiar JSON
            </Button>
            <Button onClick={() => setDiagOpen(false)}>Fechar</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
