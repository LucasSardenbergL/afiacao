import { useState, useEffect, useCallback } from 'react';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogDescription, DialogFooter } from '@/components/ui/dialog';
import { regimeVigente } from '@/lib/financeiro/dre-helpers';
import { COMPANIES, ALL_COMPANIES, type Company } from '@/contexts/CompanyContext';
import {
  getFechamentos, criarFechamento, atualizarFechamento, getFechamentoLog,
  type Fechamento, type FechamentoLog,
} from '@/services/financeiroV2Service';
import { triggerFinanceiroSync } from '@/services/financeiroService';
import { supabase } from '@/integrations/supabase/client';
import { useAuth } from '@/contexts/AuthContext';
import { toast } from 'sonner';
import { AuditTrailDrawer } from '@/components/financeiro/AuditTrailDrawer';
import { parsePostgresFinanceiroError } from '@/lib/financeiro/error-handler';
import { avisoMesesPulados, mensagemDeFechamento } from '@/lib/financeiro/mes-fechado';
import { useNavigate, Link } from 'react-router-dom';
import { useIcMatches } from '@/hooks/useIcMatches';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import {
  Loader2, Building2, Lock, Unlock, Clock,
  Eye, RotateCcw, Plus, History, ShieldCheck, AlertTriangle,
  type LucideIcon,
} from 'lucide-react';
import { anosDoSeletor } from '@/lib/financeiro/anos-seletor';

const mesesNome = ['Janeiro','Fevereiro','Março','Abril','Maio','Junho','Julho','Agosto','Setembro','Outubro','Novembro','Dezembro'];

type FechamentoAcaoDetalhes = {
  motivo?: string;
  notas?: string;
  snapshot_dre_id?: string;
  snapshot_dre_caixa_id?: string;
  snapshot_dre_competencia_id?: string;
};

const statusConfig: Record<string, { label: string; color: string; icon: LucideIcon }> = {
  aberto: { label: 'Aberto', color: 'bg-status-info-bg text-status-info', icon: Clock },
  em_revisao: { label: 'Em Revisão', color: 'bg-status-warning-bg text-status-warning', icon: Eye },
  fechado: { label: 'Fechado', color: 'bg-status-success-bg text-status-success', icon: Lock },
  reaberto: { label: 'Reaberto', color: 'bg-status-error-bg text-status-error', icon: Unlock },
};

const avisarHistorico = () => toast.warning('A ação foi feita, mas não entrou no histórico', { description: 'O registro em Log falhou. A trilha em Audit continua gravada.' });

const FinanceiroFechamento = () => {
  // Só master fecha o mês (founder, 2026-12-27). Quem barra é a RLS; aqui a tela não oferece o que o banco recusaria.
  const { isMaster } = useAuth();
  const navigate = useNavigate();
  const [company, setCompany] = useState<Company | 'all'>('all');
  const [ano, setAno] = useState(new Date().getFullYear());
  const [fechamentos, setFechamentos] = useState<Fechamento[]>([]);
  const [, setLoading] = useState(true);
  const [acting, setActing] = useState(false);
  const [selectedLog, setSelectedLog] = useState<{ id: string; logs: FechamentoLog[] } | null>(null);
  const [motivoReabertura] = useState('');
  const [auditTarget, setAuditTarget] = useState<{ table: string; id: string; title: string } | null>(null);
  const [mappingPendentes, setMappingPendentes] = useState<Array<{id: string; nome: string}>>([]);
  // DRE fase 2 (decisão do founder, 2026-10-14): fechar/aprovar mês com resultado PROVISÓRIO
  // (saída fora do DRE com composição principal × juros pendente) é permitido, mas AVISADO.
  // Chave `${company}-${mes}` → true se algum regime do mês está provisório. 'erro' = não deu para
  // ler (≠ "sem pendência": a tela diz que não conferiu, em vez de calar).
  const [provisorios, setProvisorios] = useState<Set<string> | 'erro'>(new Set());
  const icDivQuery = useIcMatches('divergencia_valor');
  const icSemQuery = useIcMatches('sem_contrapartida');
  const totalIc = (icDivQuery.data?.length ?? 0) + (icSemQuery.data?.length ?? 0);
  // Duas leituras somadas: se QUALQUER uma não aconteceu, o total é parcial e o silêncio
  // do `totalIc > 0` deixa de significar "não há pendência IC" — numa tela de FECHAMENTO
  // contábil essa ausência afirma segurança. `useIcMatches` LANÇA, então a falha chega aqui
  // como `data === undefined` e `?? 0` a converteria em zero (ausente ≠ zero).
  const estadoIc = [estadoDeLeitura(icDivQuery), estadoDeLeitura(icSemQuery)].find(naoConsegui);

  const load = useCallback(async () => {
    setLoading(true);
    try {
      const data = await getFechamentos(company, ano);
      setFechamentos(data);
      const { data: snaps, error: snapsErr } = await supabase
        .from('fin_dre_snapshots')
        .select('company, mes, resultado_provisorio')
        .eq('ano', ano)
        .limit(100); // 3 empresas × 12 meses × 2 regimes = 72
      setProvisorios(snapsErr || snaps == null
        ? 'erro'
        : new Set(snaps.filter((r) => r.resultado_provisorio === true).map((r) => `${r.company}-${r.mes}`)));
    } catch (e) {
      const message = e instanceof Error ? e.message : 'Erro desconhecido';
      toast.error('Erro', { description: message });
    } finally {
      setLoading(false);
    }
  }, [company, ano]);

  useEffect(() => { load(); }, [load]);

  const handleCriar = async (co: Company, mes: number) => {
    setActing(true);
    try {
      // First recalculate DRE for this month
      const aviso = avisoMesesPulados(await triggerFinanceiroSync('calcular_dre', [co], { ano, meses: [mes] }));
      const { historicoGravado } = await criarFechamento(co, ano, mes);
      toast.success(`Fechamento ${mesesNome[mes - 1]}/${ano} criado para ${COMPANIES[co].shortName}`);
      if (aviso) toast.warning('O DRE deste mês não foi recalculado', { description: aviso });
      if (!historicoGravado) avisarHistorico();
      await load();
    } catch (e) {
      const message = e instanceof Error ? e.message : 'Erro desconhecido';
      toast.error('Erro', { description: message });
    } finally {
      setActing(false);
    }
  };

  const ehProvisorio = (co: string, mes: number) => provisorios !== 'erro' && provisorios.has(`${co}-${mes}`);

  const handleAcao = async (id: string, acao: 'revisar' | 'fechar' | 'aprovar' | 'reabrir', detalhes?: FechamentoAcaoDetalhes) => {
    const fech = fechamentos.find((f) => f.id === id);
    if ((acao === 'fechar' || acao === 'aprovar') && fech) {
      const aviso = provisorios === 'erro'
        ? 'Não foi possível conferir se o resultado deste mês é provisório (leitura dos snapshots falhou).'
        : ehProvisorio(fech.company, fech.mes)
          ? 'O resultado deste mês é PROVISÓRIO: há saída fora do DRE (empréstimo/parcelamento/investimento) com composição principal × juros pendente — os juros não estão nas despesas financeiras.'
          : null;
      if (aviso && !confirm(`${aviso}\n\nDeseja ${acao} mesmo assim?`)) return;
    }
    setActing(true);
    try {
      const { historicoGravado } = await atualizarFechamento(id, acao, detalhes);
      toast.success(`Ação "${acao}" executada com sucesso`);
      if (!historicoGravado) avisarHistorico();
      await load();
    } catch (e) {
      const parsed = parsePostgresFinanceiroError(e);
      if (parsed.kind === 'mapping_incomplete') {
        setMappingPendentes(parsed.pendentes);
      } else {
        toast.error('Erro', { description: mensagemDeFechamento(e) });
      }
    } finally {
      setActing(false);
    }
  };

  const loadLog = async (id: string) => {
    const logs = await getFechamentoLog(id);
    setSelectedLog({ id, logs });
  };

  // Build month grid
  const mesesGrid = Array.from({ length: 12 }, (_, i) => i + 1);
  const targetCompanies: Company[] = company === 'all' ? ['oben', 'colacor', 'colacor_sc'] : [company];

  return (
    <div className="space-y-4 pb-24">
      {estadoIc && (
        <AvisoLeituraFalhou
          oque="as pendências intercompany"
          estado={estadoIc}
          testId="aviso-ic-fechamento"
        />
      )}
      {/* Com dado PARCIAL em mãos os dois convivem: apagar o que foi lido por causa da
          leitura que falhou trocaria um defeito por outro. */}
      {totalIc > 0 && (
        <div className="flex items-center gap-2 text-xs text-status-warning bg-status-warning-bg p-2 rounded-md">
          <AlertTriangle className="h-3 w-3 flex-shrink-0" />
          <span>{totalIc} pendências IC</span>
          <Link
            to="/financeiro/intercompany/fila"
            className="font-medium underline hover:no-underline"
          >
            resolver
          </Link>
        </div>
      )}
      {provisorios === 'erro' && (
        <div role="alert" className="flex items-center gap-2 text-xs text-status-warning bg-status-warning-bg p-2 rounded-md">
          <AlertTriangle className="h-3 w-3 flex-shrink-0" />
          <span>Não foi possível conferir quais meses têm resultado provisório (saída fora do DRE com composição pendente).</span>
        </div>
      )}
      <div className="flex items-center justify-between flex-wrap gap-3">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">Fechamento Mensal</h1>
          <p className="text-sm text-muted-foreground mt-1">
            Controle de fechamento com aprovação, versionamento e audit trail
          </p>
          {!isMaster && (
            <p className="text-xs text-muted-foreground mt-1">Só o master pode iniciar, fechar, aprovar ou reabrir um mês.</p>
          )}
        </div>
        <div className="flex items-center gap-2">
          <Select value={String(ano)} onValueChange={v => setAno(Number(v))}>
            <SelectTrigger className="w-[100px]">
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {anosDoSeletor(2024).map(y => (
                <SelectItem key={y} value={String(y)}>{y}</SelectItem>
              ))}
            </SelectContent>
          </Select>
          <Select value={company} onValueChange={v => setCompany(v as Company | 'all')}>
            <SelectTrigger className="w-[180px]">
              <Building2 className="w-4 h-4 mr-2" />
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="all">Todas</SelectItem>
              {ALL_COMPANIES.map(co => (
                <SelectItem key={co} value={co}>{COMPANIES[co].shortName}</SelectItem>
              ))}
            </SelectContent>
          </Select>
        </div>
      </div>

      {/* Month grid per company */}
      {targetCompanies.map(co => {
        const coFechamentos = fechamentos.filter(f => f.company === co);

        return (
          <Card key={co}>
            <CardHeader className="pb-3">
              <CardTitle className="text-base flex items-center gap-2">
                {COMPANIES[co].shortName}
                <Badge variant="outline" className="text-[10px]">
                  {regimeVigente(co, ano, 1) === 'simples' ? 'Simples Nacional' : 'Lucro Presumido'}
                </Badge>
              </CardTitle>
            </CardHeader>
            <CardContent>
              <div className="grid grid-cols-3 sm:grid-cols-4 lg:grid-cols-6 gap-2">
                {mesesGrid.map(mes => {
                  const fech = coFechamentos
                    .filter(f => f.mes === mes)
                    .sort((a, b) => b.versao - a.versao)[0];
                  // Fechado sem aprovação ainda muda: só o aprovado trava (fin_mes_travado_por), então o rótulo não pode dizer "Fechado".
                  const aguardaAprovacao = fech?.status === 'fechado' && !fech.aprovado_em;
                  const cfg = !fech ? null : aguardaAprovacao
                    ? { label: 'Aguardando aprovação', color: statusConfig.em_revisao.color, icon: Clock }
                    : statusConfig[fech.status];
                  const Icon = cfg?.icon || Clock;
                  const isFuture = ano > new Date().getFullYear() ||
                    (ano === new Date().getFullYear() && mes > new Date().getMonth() + 1);

                  return (
                    <div
                      key={mes}
                      className={`p-3 rounded-lg border text-center space-y-2 ${
                        isFuture ? 'opacity-40' : ''
                      } ${fech?.status === 'fechado' && !aguardaAprovacao ? 'border-status-success/40 bg-status-success-bg/30' : ''}`}
                    >
                      <p className="text-xs font-medium">{mesesNome[mes - 1].slice(0, 3)}</p>
                      {ehProvisorio(co, mes) && (
                        <p className="text-[10px] text-status-warning">resultado provisório</p>
                      )}

                      {fech ? (
                        <>
                          <Badge className={`text-[10px] ${cfg?.color}`}>
                            <Icon className="w-3 h-3 mr-1" />
                            {cfg?.label}
                          </Badge>
                          {fech.versao > 1 && (
                            <p className="text-[10px] text-muted-foreground">v{fech.versao}</p>
                          )}
                          <div className="flex flex-col gap-1">
                            {isMaster && (fech.status === 'aberto' || fech.status === 'reaberto') && (
                              <Button size="sm" variant="outline" className="text-[10px] h-6"
                                onClick={() => handleAcao(fech.id, 'revisar')} disabled={acting}>
                                <Eye className="w-3 h-3 mr-1" /> Revisar
                              </Button>
                            )}
                            {isMaster && fech.status === 'em_revisao' && (
                              <Button size="sm" variant="outline" className="text-[10px] h-6"
                                onClick={() => handleAcao(fech.id, 'fechar')} disabled={acting}>
                                <Lock className="w-3 h-3 mr-1" /> Fechar
                              </Button>
                            )}
                            {isMaster && aguardaAprovacao && (
                              <Button size="sm" variant="outline" className="text-[10px] h-6"
                                onClick={() => handleAcao(fech.id, 'aprovar')} disabled={acting}>
                                <ShieldCheck className="w-3 h-3 mr-1" /> Aprovar
                              </Button>
                            )}
                            {isMaster && fech.status === 'fechado' && (
                              <Button size="sm" variant="ghost" className="text-[10px] h-6 text-status-error"
                                onClick={() => {
                                  if (motivoReabertura || confirm('Confirma reabertura?')) {
                                    handleAcao(fech.id, 'reabrir', { motivo: motivoReabertura || 'Correção necessária' });
                                  }
                                }} disabled={acting}>
                                <RotateCcw className="w-3 h-3 mr-1" /> Reabrir
                              </Button>
                            )}
                            <Button size="sm" variant="ghost" className="text-[10px] h-6"
                              onClick={() => loadLog(fech.id)}>
                              <History className="w-3 h-3 mr-1" /> Log
                            </Button>
                            <Button size="sm" variant="ghost" className="text-[10px] h-6"
                              onClick={(e) => {
                                e.stopPropagation();
                                setAuditTarget({
                                  table: 'fin_fechamentos',
                                  id: fech.id,
                                  title: `Fechamento ${COMPANIES[co].shortName} ${ano}/${String(mes).padStart(2, '0')}`,
                                });
                              }}>
                              <History className="w-3 h-3 mr-1" /> Audit
                            </Button>
                          </div>
                        </>
                      ) : !isFuture && !isMaster ? (
                        <span className="text-[10px] text-muted-foreground">Não iniciado</span>
                      ) : !isFuture ? (
                        <Button size="sm" variant="outline" className="text-[10px] h-6"
                          onClick={() => handleCriar(co, mes)} disabled={acting}>
                          {acting ? <Loader2 className="w-3 h-3 animate-spin" /> : <Plus className="w-3 h-3 mr-1" />}
                          Iniciar
                        </Button>
                      ) : (
                        <span className="text-[10px] text-muted-foreground">Futuro</span>
                      )}
                    </div>
                  );
                })}
              </div>
            </CardContent>
          </Card>
        );
      })}

      {/* Log modal */}
      {selectedLog && (
        <Card>
          <CardHeader className="pb-3">
            <div className="flex items-center justify-between">
              <CardTitle className="text-base flex items-center gap-2">
                <History className="w-4 h-4" />
                Histórico de Ações
              </CardTitle>
              <Button variant="ghost" size="sm" onClick={() => setSelectedLog(null)}>Fechar</Button>
            </div>
          </CardHeader>
          <CardContent>
            {selectedLog.logs.length === 0 ? (
              <p className="text-sm text-muted-foreground">Nenhuma ação registrada.</p>
            ) : (
              <div className="space-y-2">
                {selectedLog.logs.map(log => (
                  <div key={log.id} className="flex items-start gap-3 py-2 border-b last:border-0">
                    <Badge variant="outline" className="text-xs shrink-0">{log.acao}</Badge>
                    <div className="flex-1">
                      <p className="text-sm">{log.usuario_nome || 'Sistema'}</p>
                      {log.detalhes && Object.keys(log.detalhes).length > 0 && (
                        <p className="text-xs text-muted-foreground mt-0.5">
                          {JSON.stringify(log.detalhes)}
                        </p>
                      )}
                    </div>
                    <span className="text-xs text-muted-foreground shrink-0">
                      {new Date(log.created_at).toLocaleString('pt-BR')}
                    </span>
                  </div>
                ))}
              </div>
            )}
          </CardContent>
        </Card>
      )}

      {auditTarget && (
        <AuditTrailDrawer
          open
          onOpenChange={(open) => !open && setAuditTarget(null)}
          tableName={auditTarget.table}
          rowId={auditTarget.id}
          title={auditTarget.title}
        />
      )}

      {/* Mapping incomplete dialog */}
      <Dialog open={mappingPendentes.length > 0} onOpenChange={(o) => !o && setMappingPendentes([])}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Não foi possível aprovar</DialogTitle>
            <DialogDescription>
              {mappingPendentes.length} categorias do período não têm mapeamento DRE. Resolva no Mapeamento antes de aprovar.
            </DialogDescription>
          </DialogHeader>
          <ul className="max-h-64 overflow-y-auto text-sm space-y-1">
            {mappingPendentes.map(p => (
              <li key={p.id} className="font-mono text-xs text-muted-foreground">{p.id} — {p.nome}</li>
            ))}
          </ul>
          <DialogFooter>
            <Button variant="ghost" onClick={() => setMappingPendentes([])}>Cancelar</Button>
            <Button onClick={() => navigate('/financeiro/mapping')}>Ir para Mapeamento</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
};

export default FinanceiroFechamento;
