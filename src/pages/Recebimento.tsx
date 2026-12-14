import { useState, useEffect } from 'react';
import { decodeHtmlEntities } from '@/lib/utils';
import { useNavigate } from 'react-router-dom';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { FileCheck, Truck, Plus, Loader2, PackageCheck, RefreshCw, Stethoscope, MoreHorizontal } from 'lucide-react';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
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
import type { Tables } from '@/integrations/supabase/types';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { interpretarRespostaEfetivacao } from '@/lib/recebimento/efetivacao-resposta';
import { interpretarImportacaoPorChave } from '@/lib/recebimento/importacao-resposta';
import { situacaoItensNf } from '@/lib/recebimento/itens-da-nf';
import { RotuloItensDaNf } from '@/components/recebimento/RotuloItensDaNf';
import { resolverArmazem, useArmazensAtivos, type ArmazemRecebimento } from '@/lib/recebimento/armazem';
import { contarAbertasPorArmazem, STATUS_ABERTOS, TETO_FILA } from '@/lib/recebimento/fila';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';

// `descartado`: cabeçalho que não é recebimento de mercadoria (ex.: CT-e de frete importado como NF-e
// até a v1.5 da omie-nfe-recebimento-sync). Fica no banco, com o motivo em `observacoes`, mas sai da
// lista de conferência e de toda contagem de pendência (docs/historico/nfe-recebimento-ignora-cte.md).
type NfeStatus = 'pendente' | 'em_conferencia' | 'divergencia' | 'conferido' | 'efetivado' | 'falha_efetivacao' | 'efetivacao_parcial' | 'descartado';

type NfeRecebimento = Tables<'nfe_recebimentos'>;
type NfeItem = Pick<
  Tables<'nfe_recebimento_itens'>,
  'id' | 'status_item' | 'quantidade_conferida' | 'quantidade_esperada'
>;
type CteAssociado = Pick<Tables<'cte_associados'>, 'id' | 'valor_frete'>;

type NfeWithRelations = NfeRecebimento & {
  nfe_recebimento_itens: NfeItem[] | null;
  cte_associados: CteAssociado[] | null;
};

type NfePendingRow = Pick<NfeRecebimento, 'warehouse_id' | 'status'>;

const STATUS_CONFIG: Record<NfeStatus, { label: string; className: string }> = {
  pendente: { label: 'Pendente', className: 'bg-status-warning-bg text-status-warning-foreground' },
  em_conferencia: { label: 'Em Conferência', className: 'bg-status-info-bg text-status-info-foreground' },
  divergencia: { label: 'Divergência', className: 'bg-status-error-bg text-status-error-foreground' },
  conferido: { label: 'Conferido', className: 'bg-status-success-bg text-status-success-foreground' },
  efetivado: { label: 'Efetivado', className: 'bg-muted text-muted-foreground' },
  falha_efetivacao: { label: 'Falha na efetivação', className: 'bg-status-error-bg text-status-error-foreground' },
  efetivacao_parcial: { label: 'Efetivação parcial', className: 'bg-status-warning-bg text-status-warning-foreground' },
  descartado: { label: 'Descartado', className: 'bg-muted text-muted-foreground' },
};

function formatCurrency(value: number | null) {
  if (value == null) return '—';
  return new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' }).format(value);
}

function formatDate(dateStr: string | null) {
  if (!dateStr) return '—';
  return new Date(dateStr).toLocaleDateString('pt-BR');
}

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
}: { statusFilter?: string[]; warehouseId?: string; mostrarAcoes?: boolean } = {}) {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const controlado = warehouseId !== undefined;
  const [escolhaLocal, setEscolhaLocal] = useState<string | null>(null);
  const [importOpen, setImportOpen] = useState(false);
  const [chaveAcesso, setChaveAcesso] = useState('');
  const [importing, setImporting] = useState(false);
  const [efetivando, setEfetivando] = useState<string | null>(null);
  const [syncing, setSyncing] = useState(false);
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

  // Fetch NF-es with item counts
  const { data: nfes, isLoading } = useQuery({
    queryKey: ['nfe_recebimentos', selectedWarehouse, statusFilter],
    queryFn: async (): Promise<NfeWithRelations[]> => {
      if (!selectedWarehouse) return [];
      let query = supabase
        .from('nfe_recebimentos')
        .select(`
          *,
          nfe_recebimento_itens(id, status_item, quantidade_conferida, quantidade_esperada),
          cte_associados(id, valor_frete)
        `)
        .eq('warehouse_id', selectedWarehouse);
      if (statusFilter && statusFilter.length > 0) {
        query = query.in('status', statusFilter);
      } else {
        // Sem filtro, a lista mostra tudo MENOS o descartado: ele não é recebimento a conferir.
        // `status` é NOT NULL, então o `neq` não esconde linha por NULL.
        query = query.neq('status', 'descartado');
      }
      const { data, error } = await query.order('data_emissao', { ascending: true });
      if (error) throw error;
      return data ?? [];
    },
    enabled: !!selectedWarehouse,
  });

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

  const handleCardClick = (nfe: NfeWithRelations) => {
    if (nfe.status === 'pendente' || nfe.status === 'em_conferencia') {
      navigate(`/recebimento/${nfe.id}`);
    }
  };

  const handleEfetivar = async (nfeId: string) => {
    setEfetivando(nfeId);
    try {
      const { data: { session } } = await supabase.auth.getSession();
      const res = await supabase.functions.invoke('omie-nfe-recebimento', {
        body: { nfe_recebimento_id: nfeId },
        headers: { Authorization: `Bearer ${session?.access_token}` },
      });
      // Veredito pelo CORPO (`success`/`modo`). A edge responde 502/429 na falha desde o M-01,
      // e o helper lê o corpo do ≠2xx (`error.context`) — `res.error` sozinho perderia o `erro`.
      const veredito = await interpretarRespostaEfetivacao(res);
      if (veredito.tipo === 'falha') toast.error('Não efetivada: ' + veredito.mensagem);
      else if (veredito.tipo === 'parcial') toast.warning('Efetivação parcial: ' + veredito.mensagem);
      else if (veredito.modo === 'reconciliado') toast.success('NF-e reconciliada — já estava recebida no Omie.');
      else toast.success('NF-e efetivada no Omie!');
      queryClient.invalidateQueries({ queryKey: ['nfe_recebimentos'] });
      queryClient.invalidateQueries({ queryKey: ['nfe_pending_counts'] });
    } catch (err) {
      const message = mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro ao efetivar: ' + (message || 'Tente novamente'));
    } finally {
      setEfetivando(null);
    }
  };

  // Diagnóstico read-only: lê o estado real do recebimento no Omie (ConsultarRecebimento)
  // sem escrever nada. Pro founder me colar o JSON e eu mapear os campos da Fase A1.
  const handleDiagnosticar = async (nfeId: string, numero: string) => {
    setDiagnosticando(nfeId);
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
              const message = mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
              toast.error('Erro na sincronização: ' + (message || 'Tente novamente'));
            } finally {
              setSyncing(false);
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

      {/* NF-e list */}
      {isLoading ? (
        <PageSkeleton variant="list" />
      ) : !nfes || nfes.length === 0 ? (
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
      ) : (
        <div className="space-y-3">
          {nfes.map((nfe: NfeWithRelations) => {
            const itens: NfeItem[] = nfe.nfe_recebimento_itens ?? [];
            const totalItens = itens.length;
            const conferidos = itens.filter((i: NfeItem) => i.status_item === 'conferido').length;
            const situacaoItens = situacaoItensNf(nfe.status, itens);
            const ctes: CteAssociado[] = nfe.cte_associados ?? [];
            const totalFrete = ctes.reduce((s: number, c: CteAssociado) => s + (c.valor_frete ?? 0), 0);
            const status = nfe.status as NfeStatus;
            const config = STATUS_CONFIG[status] ?? STATUS_CONFIG.pendente;

            const isClickable = status === 'pendente' || status === 'em_conferencia';
            const isConferido = status === 'conferido';
            // Reconciliar: o Omie já recebeu (humano) e o app ficou pendente → marca efetivado (read-only no Omie).
            const canReconciliar = (status === 'pendente' || status === 'divergencia') && nfe.omie_id_receb != null;
            const canReprocessar = status === 'falha_efetivacao' || status === 'efetivacao_parcial';
            const acionando = efetivando === nfe.id;

            return (
              <Card
                key={nfe.id}
                className={cn(
                  'transition-colors',
                  isClickable && 'cursor-pointer hover:border-primary/50'
                )}
                onClick={() => isClickable && handleCardClick(nfe)}
              >
                <CardContent className="p-4">
                  <div className="flex items-start justify-between gap-3">
                    <div className="flex-1 min-w-0 space-y-1">
                      {/* Row 1: NF-e number + status */}
                      <div className="flex items-center gap-2 flex-wrap">
                        <span className="font-semibold text-foreground">
                          NF-e {nfe.numero_nfe}
                        </span>
                        {nfe.serie_nfe && (
                          <span className="text-xs text-muted-foreground">Série {nfe.serie_nfe}</span>
                        )}
                        <Badge className={cn('text-xs', config.className)}>
                          {config.label}
                        </Badge>
                      </div>

                      {/* Row 2: Supplier */}
                      <p className="text-sm text-muted-foreground truncate">
                        {decodeHtmlEntities(nfe.razao_social_emitente) || 'Fornecedor não identificado'}
                      </p>

                      {/* Row 3: Details */}
                      <div className="flex items-center gap-4 text-xs text-muted-foreground flex-wrap">
                        <span>{formatDate(nfe.data_emissao)}</span>
                        <span className="font-medium text-foreground">{formatCurrency(nfe.valor_total)}</span>
                        {situacaoItens === 'com_itens' ? (
                          <>
                            <span>{totalItens} {totalItens === 1 ? 'item' : 'itens'}</span>
                            <span className={cn(
                              conferidos === totalItens ? 'text-status-success' : 'text-status-warning'
                            )}>
                              {conferidos} de {totalItens} conferidos
                            </span>
                          </>
                        ) : (
                          <RotuloItensDaNf situacao={situacaoItens} />
                        )}
                        {ctes.length > 0 && (
                          <span className="flex items-center gap-1">
                            <Truck className="h-3 w-3" />
                            {formatCurrency(totalFrete)}
                          </span>
                        )}
                      </div>
                    </div>

                    {/* Ações */}
                    <div className="flex items-center gap-1.5 shrink-0">
                      {/* Diagnóstico read-only (JSON cru do Omie) é ferramenta técnica: fica num menu,
                          não como ícone solto no card do operador (D9). */}
                      {nfe.omie_id_receb != null && (
                        <DropdownMenu>
                          <DropdownMenuTrigger asChild>
                            <Button
                              size="sm"
                              variant="ghost"
                              onClick={(e) => e.stopPropagation()}
                              disabled={diagnosticando === nfe.id}
                              aria-label="Mais ações"
                            >
                              {diagnosticando === nfe.id ? (
                                <Loader2 className="h-4 w-4 animate-spin" />
                              ) : (
                                <MoreHorizontal className="h-4 w-4" />
                              )}
                            </Button>
                          </DropdownMenuTrigger>
                          <DropdownMenuContent align="end" onClick={(e) => e.stopPropagation()}>
                            <DropdownMenuItem onSelect={() => handleDiagnosticar(nfe.id, nfe.numero_nfe)}>
                              <Stethoscope className="h-4 w-4 mr-2" />
                              Ver resposta do Omie (técnico)
                            </DropdownMenuItem>
                          </DropdownMenuContent>
                        </DropdownMenu>
                      )}
                      {isConferido && (
                        <Button
                          size="sm"
                          onClick={(e) => { e.stopPropagation(); handleEfetivar(nfe.id); }}
                          disabled={acionando}
                        >
                          {acionando ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Efetivar'}
                        </Button>
                      )}
                      {canReconciliar && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={(e) => { e.stopPropagation(); handleEfetivar(nfe.id); }}
                          disabled={acionando}
                          // O botão consulta o Omie: se a NF-e já foi recebida lá, fecha aqui como efetivada;
                          // se não, devolve "confira no app antes" — o rótulo diz isso (D10).
                          title="Consulta o Omie: se esta NF-e já foi recebida lá, ela é fechada aqui. Se ainda não foi, a NF-e precisa ser conferida."
                        >
                          {acionando ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Já recebida no Omie?'}
                        </Button>
                      )}
                      {canReprocessar && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={(e) => { e.stopPropagation(); handleEfetivar(nfe.id); }}
                          disabled={acionando}
                        >
                          {acionando ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Reprocessar'}
                        </Button>
                      )}
                    </div>
                  </div>
                </CardContent>
              </Card>
            );
          })}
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
