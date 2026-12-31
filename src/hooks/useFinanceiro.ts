import { useState, useCallback, useMemo, useRef } from 'react';
import { ALL_COMPANIES, type Company } from '@/contexts/CompanyContext';
import { toast } from 'sonner';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { avisoMesesPulados } from '@/lib/financeiro/mes-fechado';
import { provisorioConsolidado, foraDreConsolidado } from '@/lib/financeiro/dre-helpers';
import { consolidarTitulos, TITULOS_INDISPONIVEIS } from '@/lib/financeiro/resumo-titulos';
import {
  triggerFinanceiroSync,
  getResumoFinanceiro,
  getContasPagar,
  getContasReceber,
  getAgingReceber,
  getAgingPagar,
  getDRE,
  getFluxoCaixa,
  getTopInadimplentes,
  getLastSyncTime,
  type FinResumo,
  type FinContaPagar,
  type FinContaReceber,
  type FinDRE,
  type AgingData,
  type FluxoCaixaDiario,
} from '@/services/financeiroService';

export type FinanceiroView = 'all' | Company;

/** Dataset cuja LEITURA pode falhar de forma independente — uma aba por dataset. */
export type DatasetFinanceiro =
  | 'resumo'
  | 'contasPagar'
  | 'contasReceber'
  | 'aging'
  | 'dre'
  | 'fluxoCaixa'
  | 'inadimplentes';

/** Ordem FIXA das empresas no DRE consolidado (o array concatenado segue esta ordem). */
const EMPRESAS_DRE_CONSOLIDADO: readonly Company[] = ['oben', 'colacor', 'colacor_sc'];

export function useFinanceiro(defaultCompany: FinanceiroView = 'all') {
  const [view, setView] = useState<FinanceiroView>(defaultCompany);
  const [loading, setLoading] = useState(false);
  const [syncing, setSyncing] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // Data states
  const [resumo, setResumo] = useState<Record<string, FinResumo>>({});
  const [contasPagar, setContasPagar] = useState<FinContaPagar[]>([]);
  const [contasReceber, setContasReceber] = useState<FinContaReceber[]>([]);
  // Total EXATO do filtro (count do PostgREST) — quando > rows.length, a lista está
  // truncada pelo `limit` e a tela avisa em vez de apresentar o corte como o todo.
  const [contasPagarTotal, setContasPagarTotal] = useState<number | null>(null);
  const [contasReceberTotal, setContasReceberTotal] = useState<number | null>(null);
  const [agingReceber, setAgingReceber] = useState<AgingData | null>(null);
  const [agingPagar, setAgingPagar] = useState<AgingData | null>(null);
  // Geração por dataset: só a ÚLTIMA carga de cada um publica (mesma razão do aging em
  // `loadAging`) — resposta velha não apaga dado bom, não mascara a falha atual nem sobrescreve.
  const geracoes = useRef<Record<DatasetFinanceiro, number>>({
    resumo: 0, contasPagar: 0, contasReceber: 0, aging: 0, dre: 0, fluxoCaixa: 0, inadimplentes: 0,
  });
  const [dre, setDre] = useState<FinDRE[]>([]);
  const [fluxoCaixa, setFluxoCaixa] = useState<FluxoCaixaDiario[]>([]);
  const [inadimplentes, setInadimplentes] = useState<
    { nome: string; cnpj: string; total_vencido: number; qtd_titulos: number }[]
  >([]);
  const [lastSync, setLastSync] = useState<string | null>(null);
  // Motivo quando a leitura do "último sync" falhou — `lastSync` null sozinho seria ambíguo
  // com "nunca sincronizou".
  const [lastSyncIndisponivel, setLastSyncIndisponivel] = useState<string | null>(null);

  // Falha de LEITURA por dataset (não de ação). Cada aba lê a sua — o `error` global
  // acusava a aba errada e não sumia com a recarga bem-sucedida (spec D2).
  const [errosCarga, setErrosCarga] = useState<Partial<Record<DatasetFinanceiro, string>>>({});
  const marcarFalha = useCallback((ds: DatasetFinanceiro, e: unknown) => {
    const msg = mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
    setErrosCarga((prev) => ({ ...prev, [ds]: msg }));
  }, []);
  const limparFalha = useCallback((ds: DatasetFinanceiro) => {
    setErrosCarga((prev) => {
      if (!(ds in prev)) return prev;
      const next = { ...prev };
      delete next[ds];
      return next;
    });
  }, []);

  /**
   * Versão dos dados: toda ação que ESCREVE no banco a incrementa ao terminar, e a tela usa
   * isso como dependência para recarregar a aba ativa. Sem ela, um sync relia só o `resumo`
   * e o resto da tela continuava numa época anterior à do banco.
   */
  const [versaoDados, setVersaoDados] = useState(0);

  // Computed resumo consolidado — sempre sobre o GRUPO INTEIRO (ALL_COMPANIES), não sobre o que
  // o mapa tem: o `resumo` acumula cargas de outras views, então ao trocar 'oben' → 'all' (antes
  // da carga do grupo chegar) ou depois de uma falha que apagou um CNPJ, somar `Object.values`
  // apresentava o caixa/CR/CP de UMA empresa como total do grupo.
  const resumosPresentes = ALL_COMPANIES.flatMap((co) => (resumo[co] ? [resumo[co]] : []));
  const resumosAusentes = ALL_COMPANIES.filter((co) => !resumo[co]);
  const resumoConsolidado: FinResumo | null =
    resumosPresentes.length > 0
      ? {
          contas_correntes: resumosPresentes.flatMap(r => r.contas_correntes),
          // Consolidado "todas": indisponível se faltar o saldo de QUALQUER CNPJ do grupo.
          // Somar só quem respondeu daria um total menor apresentado como total do grupo —
          // e caixa é por-CNPJ, não-fungível: a parcela que falta não se estima pelas outras.
          saldo_total_cc: resumosAusentes.length > 0 || resumosPresentes.some((r) => r.saldo_total_cc === null)
            ? null
            : resumosPresentes.reduce((s, r) => s + (r.saldo_total_cc ?? 0), 0),
          // Mesma régua para os títulos, mas independente do saldo: um CNPJ sem títulos zera
          // (null) os totais de CR/CP do grupo, não o caixa.
          ...consolidarTitulos([
            ...resumosPresentes,
            ...resumosAusentes.map((co) => TITULOS_INDISPONIVEIS(`resumo de ${co} não carregado`)),
          ]),
        }
      : null;

  const activeResumo: FinResumo | null =
    view === 'all' ? resumoConsolidado : resumo[view] || null;

  // Load local data from Supabase
  const loadResumo = useCallback(async () => {
    const companies: Company[] = view === 'all' 
      ? ['oben', 'colacor', 'colacor_sc'] 
      : [view as Company];
    const g = ++geracoes.current.resumo;
    try {
      setLoading(true);
      // allSettled: o "último sync" é METADADO do cabeçalho. Com Promise.all, a falha dele
      // derrubava a carga inteira e apagava o saldo bancário que tinha sido lido certo.
      const [rResumo, rSync] = await Promise.allSettled([
        getResumoFinanceiro(companies),
        getLastSyncTime(),
      ]);
      if (g !== geracoes.current.resumo) return;
      if (rSync.status === 'fulfilled') {
        setLastSync(rSync.value);
        setLastSyncIndisponivel(null);
      } else {
        setLastSync(null);
        setLastSyncIndisponivel(
          mensagemDeErro(rSync.reason) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.',
        );
      }
      if (rResumo.status === 'rejected') throw rResumo.reason;
      setResumo(prev => ({ ...prev, ...rResumo.value }));
      limparFalha('resumo');
    } catch (e) {
      if (g !== geracoes.current.resumo) return;
      // Limpa só as empresas pedidas: o resumo anterior dessas pode ser de outra época/filtro;
      // as demais não foram tocadas por esta carga.
      setResumo(prev => {
        const next = { ...prev };
        for (const co of companies) delete next[co];
        return next;
      });
      marcarFalha('resumo', e);
    } finally {
      if (g === geracoes.current.resumo) setLoading(false);
    }
  }, [view, limparFalha, marcarFalha]);

  const loadContasPagar = useCallback(async (filtros?: {
    status?: string;
    dataInicio?: string;
    dataFim?: string;
    limit?: number;
  }) => {
    const g = ++geracoes.current.contasPagar;
    try {
      setLoading(true);
      const { rows, total } = await getContasPagar(view === 'all' ? 'all' : view as Company, filtros);
      if (g !== geracoes.current.contasPagar) return;
      setContasPagar(rows);
      setContasPagarTotal(total);
      limparFalha('contasPagar');
    } catch (e) {
      if (g !== geracoes.current.contasPagar) return;
      // Limpa: o dado anterior pode ser de outra empresa/filtro (mesma razão do fluxo de caixa).
      setContasPagar([]);
      setContasPagarTotal(null);
      marcarFalha('contasPagar', e);
    } finally {
      if (g === geracoes.current.contasPagar) setLoading(false);
    }
  }, [view, limparFalha, marcarFalha]);

  const loadContasReceber = useCallback(async (filtros?: {
    status?: string;
    dataInicio?: string;
    dataFim?: string;
    limit?: number;
  }) => {
    const g = ++geracoes.current.contasReceber;
    try {
      setLoading(true);
      const { rows, total } = await getContasReceber(view === 'all' ? 'all' : view as Company, filtros);
      if (g !== geracoes.current.contasReceber) return;
      setContasReceber(rows);
      setContasReceberTotal(total);
      limparFalha('contasReceber');
    } catch (e) {
      if (g !== geracoes.current.contasReceber) return;
      // Limpa: o dado anterior pode ser de outra empresa/filtro (mesma razão do fluxo de caixa).
      setContasReceber([]);
      setContasReceberTotal(null);
      marcarFalha('contasReceber', e);
    } finally {
      if (g === geracoes.current.contasReceber) setLoading(false);
    }
  }, [view, limparFalha, marcarFalha]);

  const loadAging = useCallback(async () => {
    // Geração: só a ÚLTIMA carga publica. Sem isto, trocar Oben→Colacor com a carga de Oben
    // ainda em voo deixava a resposta velha chegar DEPOIS e repor o aging de Oben sob
    // view='colacor' (achado Codex). Limpar no catch não basta — a corrida é entre requests.
    const g = ++geracoes.current.aging;
    setAgingReceber(null);
    setAgingPagar(null);
    try {
      const company = view === 'all' ? 'all' : view as Company;
      const [ar, ap] = await Promise.all([
        getAgingReceber(company),
        getAgingPagar(company),
      ]);
      if (g !== geracoes.current.aging) return;
      setAgingReceber(ar);
      setAgingPagar(ap);
      limparFalha('aging');
    } catch (e) {
      // getAging* LANÇA em falha (antes fabricava EMPTY_AGING = "R$0 vencido"): o aging fica
      // null (indisponível), nunca zero.
      if (g !== geracoes.current.aging) return;
      marcarFalha('aging', e);
    }
  }, [view, limparFalha, marcarFalha]);

  const loadDRE = useCallback(async (ano: number, meses?: number[], regime: 'caixa' | 'competencia' = 'competencia') => {
    const g = ++geracoes.current.dre;
    try {
      setLoading(true);
      if (view === 'all') {
        // Consolidado: as 3 leituras são independentes (empresa/ano/regime) → em paralelo, espera = max.
        // Promise.all preserva a ORDEM do array (oben, colacor, colacor_sc) e rejeita se QUALQUER uma
        // rejeitar → nunca um DRE parcial apresentado como o consolidado (cai no catch: [] + falha).
        const porEmpresa = await Promise.all(
          EMPRESAS_DRE_CONSOLIDADO.map((co) => getDRE(co, ano, meses, regime)),
        );
        if (g !== geracoes.current.dre) return;
        setDre(porEmpresa.flat());
      } else {
        const data = await getDRE(view as Company, ano, meses, regime);
        if (g !== geracoes.current.dre) return;
        setDre(data);
      }
      limparFalha('dre');
    } catch (e) {
      if (g !== geracoes.current.dre) return;
      // Limpa: o DRE anterior pode ser de outra empresa/ano/regime.
      setDre([]);
      marcarFalha('dre', e);
    } finally {
      if (g === geracoes.current.dre) setLoading(false);
    }
  }, [view, limparFalha, marcarFalha]);

  // Última carga de fluxo INICIADA — quem baixa o `loading`. É separada da geração de
  // publicação porque `invalidarFluxoCaixa` avança só a geração: a carga em voo deixa de
  // publicar, mas o request dela continua em voo e ela ainda é quem encerra o spinner.
  const ultimaCargaFluxo = useRef(0);
  const loadFluxoCaixa = useCallback(async (dataInicio: string, dataFim: string) => {
    const g = ++geracoes.current.fluxoCaixa;
    ultimaCargaFluxo.current = g;
    try {
      setLoading(true);
      const company = view === 'all' ? 'all' : view as Company;
      const data = await getFluxoCaixa(company, dataInicio, dataFim);
      if (g !== geracoes.current.fluxoCaixa) return;
      setFluxoCaixa(data);
      limparFalha('fluxoCaixa');
    } catch (e) {
      if (g !== geracoes.current.fluxoCaixa) return;
      // Manter o previsto anterior é a MESMA mistura do `invalidarFluxoCaixa`: trocar de
      // empresa e falhar na leitura mostrava o fluxo da empresa ANTERIOR sob a âncora da
      // atual. Leitura que falha não é leitura vazia, mas também não é a leitura de antes.
      setFluxoCaixa([]);
      marcarFalha('fluxoCaixa', e);
    } finally {
      if (g === ultimaCargaFluxo.current) setLoading(false);
    }
  }, [view, limparFalha, marcarFalha]);

  const loadInadimplentes = useCallback(async () => {
    const g = ++geracoes.current.inadimplentes;
    try {
      const company = view === 'all' ? 'all' : view as Company;
      const data = await getTopInadimplentes(company, 15);
      if (g !== geracoes.current.inadimplentes) return;
      setInadimplentes(data);
      limparFalha('inadimplentes');
    } catch (e) {
      if (g !== geracoes.current.inadimplentes) return;
      // Limpa: a lista anterior pode ser de outra empresa.
      setInadimplentes([]);
      marcarFalha('inadimplentes', e);
    }
  }, [view, limparFalha, marcarFalha]);

  /**
   * A aba "Fluxo Caixa" combina duas pontas de ÉPOCAS diferentes no MESMO número: a ÂNCORA
   * (`resumo.saldo_total_cc`, o saldo bancário de hoje) e o PREVISTO (`fluxoCaixa`, o que
   * ainda não entrou) — ver `fluxo-caixa-semanas.ts`. Toda ação que muda os dados no banco
   * descarta o previsto ANTES de mexer; quem o repõe é a tela, pela `versaoDados`.
   *
   * Por que invalidar na FRENTE e não apenas recarregar no fim: recarregar as duas pontas em
   * sequência são dois `setState` em `await`s distintos, e o render do meio exibe a mistura;
   * e se a segunda leitura falhar, o estado final É o defeito — âncora nova somando previsto
   * velho, a dupla contagem do #2459 criada pelo próprio botão (um título recebido durante o
   * sync já entrou no saldo e continuaria contando como entrada futura). Com a invalidação na
   * frente o pior caso é a aba vazia, nunca um número fabricado — precisão > recall,
   * `docs/agent/money-path.md`.
   *
   * Avança a geração: uma `loadFluxoCaixa` em voo leu o previsto ANTES do sync e, sem isto,
   * publicaria esse previsto velho depois — a mesma dupla contagem, pela porta da corrida.
   */
  const invalidarFluxoCaixa = useCallback(() => {
    geracoes.current.fluxoCaixa++;
    setFluxoCaixa([]);
  }, []);

  // Sync from Omie
  const syncAll = useCallback(async () => {
    try {
      setSyncing(true);
      setError(null);
      const companies: Company[] = view === 'all' 
        ? ['oben', 'colacor', 'colacor_sc']
        : [view as Company];
      invalidarFluxoCaixa();
      await triggerFinanceiroSync('sync_all', companies);
      // Reload local data after sync
      await loadResumo();
    } catch (e) {
      setError(mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.');
    } finally {
      setSyncing(false);
      // Também no erro: o sync é por empresa e pode ter escrito antes de falhar, então a tela
      // precisa reconciliar de qualquer jeito — senão a aba fica vazia até alguém clicar.
      setVersaoDados(v => v + 1);
    }
  }, [view, loadResumo, invalidarFluxoCaixa]);

  const calcularDRE = useCallback(async (ano: number, mes: number, regime: 'caixa' | 'competencia' = 'competencia') => {
    try {
      setSyncing(true);
      const companies: Company[] = view === 'all'
        ? ['oben', 'colacor', 'colacor_sc']
        : [view as Company];
      const aviso = avisoMesesPulados(await triggerFinanceiroSync('calcular_dre', companies, { ano, meses: [mes] }));
      if (aviso) toast.warning('DRE de mês fechado não muda', { description: aviso });
      await loadDRE(ano, [mes], regime);
    } catch (e) {
      setError(mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.');
    } finally {
      setSyncing(false);
      setVersaoDados(v => v + 1);
    }
  }, [view, loadDRE]);

  const calcularDREAnual = useCallback(async (ano: number, regime: 'caixa' | 'competencia' = 'competencia') => {
    try {
      setSyncing(true);
      const companies: Company[] = view === 'all'
        ? ['oben', 'colacor', 'colacor_sc']
        : [view as Company];
      const aviso = avisoMesesPulados(await triggerFinanceiroSync('calcular_dre_year', companies, { ano }));
      if (aviso) toast.warning('DRE de mês fechado não muda', { description: aviso });
      await loadDRE(ano, undefined, regime);
    } catch (e) {
      setError(mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.');
    } finally {
      setSyncing(false);
      setVersaoDados(v => v + 1);
    }
  }, [view, loadDRE]);

  const syncSpecific = useCallback(async (action: string, options?: Record<string, unknown>) => {
    try {
      setSyncing(true);
      setError(null);
      const companies: Company[] = view === 'all'
        ? ['oben', 'colacor', 'colacor_sc']
        : [view as Company];

      // Heavy sync actions: call one company at a time to avoid 150s timeout
      // Mesma classe do `syncAll`: `sync_contas_correntes` move a âncora e
      // `sync_contas_receber`/`sync_movimentacoes` movem o previsto — e aqui nada era relido.
      invalidarFluxoCaixa();
      const heavyActions = ['sync_contas_pagar', 'sync_contas_receber', 'sync_movimentacoes', 'sync_all', 'calcular_dre', 'calcular_dre_year'];
      if (heavyActions.includes(action)) {
        const allResults: Record<string, unknown> = {};
        for (const co of companies) {
          try {
            const result = (await triggerFinanceiroSync(action, [co], options)) as Record<string, unknown> | null | undefined;
            // Edge function returns { success, action, oben: {...} } — extract company key
            if (result?.[co]) {
              allResults[co] = result[co];
            }
          } catch (e) {
            allResults[co] = { error: mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.' };
          }
        }
        return { results: allResults };
      }

      const result = (await triggerFinanceiroSync(action, companies, options)) as Record<string, unknown> | null | undefined;
      // Normalize: wrap company-keyed response into { results: {...} }
      const allResults: Record<string, unknown> = {};
      for (const co of companies) {
        if (result?.[co]) {
          allResults[co] = result[co];
        }
      }
      if (Object.keys(allResults).length > 0) {
        return { results: allResults };
      }
      return result;
    } catch (e) {
      setError(mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.');
    } finally {
      setSyncing(false);
      setVersaoDados(v => v + 1);
    }
  }, [view, invalidarFluxoCaixa]);

  // Computed: DRE consolidado por mês (soma empresas quando view === 'all')
  const dreConsolidado = useMemo<FinDRE[]>(() => {
    if (view !== 'all' || dre.length === 0) return dre;
    const byMonth = new Map<number, FinDRE>();
    const numFields = [
      'receita_bruta', 'deducoes', 'receita_liquida', 'cmv', 'lucro_bruto',
      'despesas_operacionais', 'despesas_administrativas', 'despesas_comerciais',
      'despesas_financeiras', 'receitas_financeiras', 'resultado_operacional',
      'outras_receitas', 'outras_despesas', 'resultado_antes_impostos',
      'impostos', 'resultado_liquido'
    ] as const satisfies readonly (keyof FinDRE)[];
    const rowsPorMes = new Map<number, FinDRE[]>();
    for (const row of dre) {
      if (!byMonth.has(row.mes)) {
        byMonth.set(row.mes, { ...row, company: 'consolidado' });
        rowsPorMes.set(row.mes, [row]);
      } else {
        const c = byMonth.get(row.mes)!;
        rowsPorMes.get(row.mes)!.push(row);
        for (const f of numFields) {
          (c[f] as number) = ((c[f] as number) || 0) + ((row[f] as number) || 0);
        }
      }
    }
    // DRE fase 2: provisório tri-state, fora_dre soma dos conhecidos (parcial sinalizado) e a
    // confiança do consolidado é a PIOR das empresas (antes ficava a da 1ª linha).
    const NIVEL = { baixa: 1, media: 2, alta: 3 } as const;
    for (const [mes, c] of byMonth) {
      const rows = rowsPorMes.get(mes)!;
      // Empresa sem snapshot no mês entra como DESCONHECIDA (null), nunca como "sem pendência"/R$ 0.
      const ausentes = ALL_COMPANIES.filter((co) => !rows.some((r) => r.company === co));
      const nulos = ausentes.map(() => null);
      c.resultado_provisorio = provisorioConsolidado([...rows.map((r) => r.resultado_provisorio), ...nulos]);
      const fd = foraDreConsolidado([...rows.map((r) => r.fora_dre), ...nulos]);
      c.fora_dre = fd.valor;
      c.fora_dre_parcial = fd.parcial;
      const confs = rows.map((r) => r.detalhamento?.confianca).filter((x): x is NonNullable<typeof x> => x != null);
      if (c.detalhamento) {
        // mapas inválidos de TODAS as empresas (antes ficava só o da 1ª linha), com a origem
        const invalidos = rows.flatMap((r) => (r.detalhamento?.mapeamentos_invalidos ?? []).map((i) => ({ ...i, empresa: r.company })));
        // v1.13: nao_resultado é por empresa; o spread herdaria o da 1ª linha como se fosse do grupo.
        const det = { ...c.detalhamento, mapeamentos_invalidos: invalidos, nao_resultado: undefined };
        if (confs.length > 0) {
          const pior = confs.reduce((a, b) => (NIVEL[b.nivel] < NIVEL[a.nivel] ? b : a));
          const motivos = confs.flatMap((x) => x.motivos);
          det.confianca = ausentes.length > 0
            ? { ...pior, nivel: 'baixa', motivos: [...motivos, `Sem DRE de ${ausentes.join(', ')} neste mês — consolidado parcial.`] }
            : { ...pior, motivos };
        }
        c.detalhamento = det;
      }
    }
    return Array.from(byMonth.values()).sort((a, b) => a.mes - b.mes);
  }, [dre, view]);

  // Computed: DRE por empresa (para comparativo)
  const drePorEmpresa = useMemo(() => {
    const result: Record<string, FinDRE[]> = {};
    for (const row of dre) {
      if (!result[row.company]) result[row.company] = [];
      result[row.company].push(row);
    }
    return result;
  }, [dre]);

  return {
    // State
    view,
    setView,
    loading,
    syncing,
    error,
    /** Falha de LEITURA por dataset; `error` fica só para ações (sync/calcular). */
    errosCarga,
    lastSync,
    lastSyncIndisponivel,
    
    // Data
    resumo,
    activeResumo,
    resumoConsolidado,
    contasPagar,
    contasReceber,
    contasPagarTotal,
    contasReceberTotal,
    agingReceber,
    agingPagar,
    dre,
    dreConsolidado,
    drePorEmpresa,
    fluxoCaixa,
    inadimplentes,
    /** Muda a cada ação que escreve no banco — dependência de recarga da tela. */
    versaoDados,

    // Actions
    loadResumo,
    loadContasPagar,
    loadContasReceber,
    loadAging,
    loadDRE,
    loadFluxoCaixa,
    loadInadimplentes,
    syncAll,
    syncSpecific,
    calcularDRE,
    calcularDREAnual,
  };
}
