import { useState, useEffect, useCallback, useRef } from 'react';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { Input } from '@/components/ui/input';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { COMPANIES, ALL_COMPANIES, type Company } from '@/contexts/CompanyContext';
import { getEliminacoes, upsertEliminacao, deleteEliminacao, type EliminacaoRegra } from '@/services/financeiroV2Service';
import { supabase } from '@/integrations/supabase/client';
import { toast } from 'sonner';
import { Plus, Trash2, ArrowRight, BarChart3, AlertTriangle } from 'lucide-react';
import { useIcMatches } from '@/hooks/useIcMatches';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { Link } from 'react-router-dom';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { provisorioConsolidado } from '@/lib/financeiro/dre-helpers';
import { eliminacaoPendente, eliminacaoSemCobranca, empresasSemSnapshot, exibicaoConsolidado, paraLinhasConsolidado, type LinhaConsolidado } from '@/lib/financeiro/consolidado-intercompany';
import { anosDoSeletor } from '@/lib/financeiro/anos-seletor';

const fmt = (v: number) => v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' });

const FinanceiroIntercompany = () => {
  const [regras, setRegras] = useState<EliminacaoRegra[]>([]);
  const [loading, setLoading] = useState(true);
  const [consolidado, setConsolidado] = useState<LinhaConsolidado[]>([]);
  // Cobertura do consolidado: empresas SEM snapshot no mês (a RPC soma com COALESCE e não distingue
  // "sem dado" de zero). null = não deu para ler os snapshots.
  const [semSnapshot, setSemSnapshot] = useState<Company[] | null>(null);
  // Troca rápida de mês/ano: só a resposta da leitura MAIS RECENTE pode escrever no estado.
  const leituraAtual = useRef(0);
  // DRE fase 2: a RPC soma resultado sem carregar a pendência — o estado vem dos snapshots do mês.
  // 'erro' = não deu para ler; null = snapshots pré-fase 2 (nada declarado) — nenhum dos dois é "sem pendência".
  const [provisorioMes, setProvisorioMes] = useState<boolean | null | 'erro'>(null);
  const [ano, setAno] = useState(new Date().getFullYear());
  const [mes, setMes] = useState(new Date().getMonth() + 1);
  // Período da TELA agora. Uma mutação de regra que termina depois de o usuário trocar o mês chama o
  // `load` capturado do período antigo; sem esta conferência ele invalidaria a leitura do mês atual
  // e escreveria o mês velho sob o cabeçalho novo (achado Codex adversarial).
  const periodoTela = useRef({ ano, mes });
  periodoTela.current = { ano, mes };
  const icDivQuery = useIcMatches('divergencia_valor');
  const icSemQuery = useIcMatches('sem_contrapartida');
  const totalIc = (icDivQuery.data?.length ?? 0) + (icSemQuery.data?.length ?? 0);
  // Mesmo alerta do Fechamento, mesma regra: soma parcial não autoriza o silêncio.
  const estadoIc = [estadoDeLeitura(icDivQuery), estadoDeLeitura(icSemQuery)].find(naoConsegui);

  // New rule form
  const [newRegra, setNewRegra] = useState({
    empresa_origem: 'oben' as string,
    empresa_destino: 'colacor' as string,
    tipo: 'receita_despesa' as string,
    match_por: 'cnpj' as string,
    cnpj_origem: '',
    cnpj_destino: '',
    descricao: '',
  });

  const load = useCallback(async () => {
    if (periodoTela.current.ano !== ano || periodoTela.current.mes !== mes) return;
    const leitura = ++leituraAtual.current;
    const vigente = () => leitura === leituraAtual.current;
    setLoading(true);
    setConsolidado([]);
    setSemSnapshot(null);
    try {
      const data = await getEliminacoes();
      if (!vigente()) return;
      setRegras(data);
      const [{ data: cons, error: consErr }, { data: snaps, error: snapsErr }] = await Promise.all([
        supabase.rpc('fin_consolidado_intercompany', { p_ano: ano, p_mes: mes }),
        supabase
          .from('fin_dre_snapshots')
          .select('company, resultado_provisorio')
          .eq('ano', ano).eq('mes', mes).eq('regime', 'competencia')
          .limit(3),
      ]);
      if (!vigente()) return;
      if (consErr) {
        // Sem consolidado a seção some — nunca vira tabela de zeros.
        toast.error('Não foi possível carregar o DRE consolidado', { description: consErr.message });
      } else {
        setConsolidado(paraLinhasConsolidado(cons ?? []));
      }
      setProvisorioMes(snapsErr || snaps == null ? 'erro' : provisorioConsolidado(snaps.map((r) => r.resultado_provisorio)));
      setSemSnapshot(snapsErr || snaps == null ? null : empresasSemSnapshot(ALL_COMPANIES, snaps.map((r) => r.company)));
    } catch (e) {
      if (!vigente()) return;
      const message = mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro', { description: message });
    } finally {
      if (vigente()) setLoading(false);
    }
  }, [ano, mes]);

  useEffect(() => { load(); }, [load]);
  const exibicao = exibicaoConsolidado(consolidado.length, semSnapshot, ALL_COMPANIES.length);
  // Venda intragrupo sem cobrança do mês (eliminada só do CMV; o resultado sobe esse valor). null = pendente.
  const semCobranca = eliminacaoSemCobranca(consolidado);

  const handleAdd = async () => {
    if (!newRegra.descricao) { toast.success('Preencha a descrição'); return; }
    try {
      await upsertEliminacao({
        ...newRegra,
        cnpj_origem: newRegra.cnpj_origem || null,
        cnpj_destino: newRegra.cnpj_destino || null,
        ativo: true,
      });
      toast.success('Regra criada');
      setNewRegra(prev => ({ ...prev, descricao: '', cnpj_origem: '', cnpj_destino: '' }));
      load();
    } catch (e) {
      const message = mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro', { description: message });
    }
  };

  const handleDelete = async (id: string) => {
    await deleteEliminacao(id);
    toast.success('Regra removida');
    load();
  };

  const dreLabels: Record<string, string> = {
    receita_bruta: 'Receita Bruta', receita_liquida: 'Receita Líquida',
    cmv: 'CMV', lucro_bruto: 'Lucro Bruto',
    resultado_operacional: 'Resultado Operacional', impostos: 'Impostos',
    resultado_liquido: 'Resultado Líquido', deducoes: 'Deduções',
    despesas_operacionais: 'Desp. Operacionais', despesas_administrativas: 'Desp. Administrativas',
    despesas_comerciais: 'Desp. Comerciais', despesas_financeiras: 'Desp. Financeiras',
    receitas_financeiras: 'Rec. Financeiras',
  };

  return (
    <div className="space-y-4 pb-24">
      {estadoIc && (
        <AvisoLeituraFalhou
          oque="as pendências intercompany"
          estado={estadoIc}
          testId="aviso-ic-intercompany"
        />
      )}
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
      <div className="flex items-center justify-between flex-wrap gap-3">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">Consolidação Intercompany</h1>
          <p className="text-sm text-muted-foreground mt-1">Regras de eliminação e DRE consolidado líquido</p>
        </div>
        <div className="flex items-center gap-2">
          <Select value={String(mes)} onValueChange={v => setMes(Number(v))}>
            <SelectTrigger className="w-[100px]"><SelectValue /></SelectTrigger>
            <SelectContent>
              {['Jan','Fev','Mar','Abr','Mai','Jun','Jul','Ago','Set','Out','Nov','Dez'].map((m, i) => (
                <SelectItem key={i + 1} value={String(i + 1)}>{m}</SelectItem>
              ))}
            </SelectContent>
          </Select>
          <Select value={String(ano)} onValueChange={v => setAno(Number(v))}>
            <SelectTrigger className="w-[100px]"><SelectValue /></SelectTrigger>
            <SelectContent>
              {anosDoSeletor(2025).map(y => <SelectItem key={y} value={String(y)}>{y}</SelectItem>)}
            </SelectContent>
          </Select>
        </div>
      </div>

      {/* Consolidado with eliminations */}
      {/* Cobertura desconhecida ou nenhuma empresa com DRE no mês ⇒ os zeros da RPC podem ser COALESCE,
          não resultado: os valores não aparecem. */}
      {!loading && exibicao === 'indisponivel' && (
        <p className="text-sm text-muted-foreground">
          DRE consolidado indisponível: não foi possível conferir quais empresas têm DRE no mês.
        </p>
      )}
      {(exibicao === 'parcial' || exibicao === 'completo') && (
        <Card>
          <CardHeader className="pb-3">
            <CardTitle className="text-base flex items-center gap-2">
              <BarChart3 className="w-4 h-4" />
              DRE Consolidado — {['Jan','Fev','Mar','Abr','Mai','Jun','Jul','Ago','Set','Out','Nov','Dez'][mes - 1]}/{ano}
              {provisorioMes === true && (
                <span className="text-xs font-normal text-status-warning">resultado provisório (fora do DRE com composição pendente)</span>
              )}
              {provisorioMes === 'erro' && (
                <span className="text-xs font-normal text-muted-foreground">status de composição indisponível (leitura falhou)</span>
              )}
              {eliminacaoPendente(consolidado) && (
                <span className="text-xs font-normal text-status-warning">
                  eliminação pendente — há conciliação intercompany confirmada que não fecha (sem contrapartida, valor ou mês divergente, fora de receita/CMV, ou venda sem cobrança que não se prova)
                </span>
              )}
              {semCobranca !== null && semCobranca > 0 && (
                <span className="text-xs font-normal text-muted-foreground">
                  inclui {fmt(semCobranca)} de venda intragrupo sem cobrança: eliminada só do CMV do destino, o resultado do grupo sobe esse valor
                </span>
              )}
              {exibicao === 'parcial' && semSnapshot && (
                <span className="text-xs font-normal text-status-warning">
                  soma parcial — sem DRE do mês: {semSnapshot.map((c) => COMPANIES[c].shortName).join(', ')}
                </span>
              )}
            </CardTitle>
          </CardHeader>
          <CardContent className="p-0">
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead className="min-w-[180px]">Linha</TableHead>
                  <TableHead className="text-right">Bruto (soma)</TableHead>
                  <TableHead className="text-right">Eliminações</TableHead>
                  <TableHead className="text-right">Líquido</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {consolidado.map((row) => (
                  <TableRow key={row.conta} className={
                    ['lucro_bruto', 'resultado_operacional', 'resultado_liquido'].includes(row.conta) ? 'bg-muted/30 font-bold' : ''
                  }>
                    <TableCell className="text-sm">{dreLabels[row.conta] || row.conta}</TableCell>
                    <TableCell className="text-right text-sm">{row.bruto === null ? '—' : fmt(row.bruto)}</TableCell>
                    <TableCell
                      className={`text-right text-sm ${row.eliminacoes ? `${row.eliminacoes < 0 ? 'text-status-error' : 'text-status-success'} font-medium` : ''}`}
                      title={row.eliminacoes === null ? 'Eliminação pendente: conciliação intercompany confirmada que não fecha' : undefined}
                    >
                      {row.eliminacoes ? fmt(row.eliminacoes) : '—'}
                    </TableCell>
                    <TableCell className={`text-right text-sm font-medium ${
                      row.conta === 'resultado_liquido' && row.consolidado !== null
                        ? (row.consolidado >= 0 ? 'text-status-success' : 'text-status-error')
                        : ''
                    }`}>{row.consolidado === null ? '—' : fmt(row.consolidado)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </CardContent>
        </Card>
      )}

      {/* Regras */}
      <Card>
        <CardHeader className="pb-3">
          <CardTitle className="text-base">Regras de Eliminação ({regras.length})</CardTitle>
        </CardHeader>
        <CardContent>
          {regras.length === 0 && !loading && (
            <p className="text-sm text-muted-foreground mb-4">Nenhuma regra configurada. Adicione regras para eliminar operações entre empresas.</p>
          )}
          <div className="space-y-2 mb-4">
            {regras.map(r => (
              <div key={r.id} className="flex items-center justify-between p-3 rounded-lg bg-muted/40">
                <div className="flex items-center gap-2 text-sm">
                  <Badge variant="outline">{COMPANIES[r.empresa_origem as Company]?.shortName}</Badge>
                  <ArrowRight className="w-3 h-3" />
                  <Badge variant="outline">{COMPANIES[r.empresa_destino as Company]?.shortName}</Badge>
                  <span className="text-muted-foreground">·</span>
                  <span>{r.descricao}</span>
                  <Badge variant="secondary" className="text-[9px]">{r.match_por}</Badge>
                </div>
                <Button variant="ghost" size="sm" className="text-status-error" onClick={() => handleDelete(r.id)}>
                  <Trash2 className="w-3.5 h-3.5" />
                </Button>
              </div>
            ))}
          </div>

          {/* Add form */}
          <div className="border-t pt-4 space-y-3">
            <p className="text-sm font-medium">Nova regra</p>
            <div className="flex flex-wrap items-end gap-3">
              <div>
                <label className="text-xs text-muted-foreground">Origem</label>
                <Select value={newRegra.empresa_origem} onValueChange={v => setNewRegra(p => ({ ...p, empresa_origem: v }))}>
                  <SelectTrigger className="w-[130px] mt-1"><SelectValue /></SelectTrigger>
                  <SelectContent>
                    {ALL_COMPANIES.map(co => <SelectItem key={co} value={co}>{COMPANIES[co].shortName}</SelectItem>)}
                  </SelectContent>
                </Select>
              </div>
              <div>
                <label className="text-xs text-muted-foreground">Destino</label>
                <Select value={newRegra.empresa_destino} onValueChange={v => setNewRegra(p => ({ ...p, empresa_destino: v }))}>
                  <SelectTrigger className="w-[130px] mt-1"><SelectValue /></SelectTrigger>
                  <SelectContent>
                    {ALL_COMPANIES.filter(co => co !== newRegra.empresa_origem).map(co => (
                      <SelectItem key={co} value={co}>{COMPANIES[co].shortName}</SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
              <div>
                <label className="text-xs text-muted-foreground">Match por</label>
                <Select value={newRegra.match_por} onValueChange={v => setNewRegra(p => ({ ...p, match_por: v }))}>
                  <SelectTrigger className="w-[120px] mt-1"><SelectValue /></SelectTrigger>
                  <SelectContent>
                    <SelectItem value="cnpj">CNPJ</SelectItem>
                    <SelectItem value="categoria">Categoria</SelectItem>
                    <SelectItem value="documento">Documento</SelectItem>
                    <SelectItem value="manual">Manual</SelectItem>
                  </SelectContent>
                </Select>
              </div>
              <div className="flex-1 min-w-[200px]">
                <label className="text-xs text-muted-foreground">Descrição</label>
                <Input value={newRegra.descricao} onChange={e => setNewRegra(p => ({ ...p, descricao: e.target.value }))}
                  placeholder="Ex: Venda de produtos Colacor para Oben" className="mt-1" />
              </div>
              <Button onClick={handleAdd}><Plus className="w-4 h-4 mr-1" /> Adicionar</Button>
            </div>
          </div>
        </CardContent>
      </Card>
    </div>
  );
};

export default FinanceiroIntercompany;
