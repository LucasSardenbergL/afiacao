/**
 * Dados do placar da "Visão do CEO" na home do master. Lê o MESMO cache do Cockpit financeiro
 * (mesmas queryKey/queryFn — `consulta*Cockpit`), então o número da home é o número da tela de
 * destino do clique. Só 3 das 7 leituras do cockpit: resumo (caixa, títulos), DRE (margem) e
 * snapshots de projeção (NCG). Derivados puros em `@/lib/financeiro/ceo-placar`.
 *
 * Cobrança: a MESMA RPC `cobranca_fila` da tela /cobranca, por empresa do escopo, na MESMA chave
 * (`@/lib/cobranca-fila-rpc`, plataforma — sem importar o módulo de cobrança, gate de fronteiras);
 * o formato daqui sai por `select`. Erro LANÇA: fila não lida ≠ "ninguém deve".
 */
import { useMemo } from 'react';
import { useQueries, useQuery } from '@tanstack/react-query';
import { consultaCobrancaFila, type LinhaCobrancaFila } from '@/lib/cobranca-fila-rpc';
import { useCompany, type Company } from '@/contexts/CompanyContext';
import { useFinanceiroRegime } from '@/hooks/useFinanceiroRegime';
import {
  EMPRESAS_COCKPIT,
  ResumoComTitulosFalhos,
  consultaDreCockpit,
  consultaResumoCockpit,
  consultaSnapshotsCockpit,
} from '@/components/financeiro/cockpit/useFinanceiroCockpit';
import { consolidarCockpit } from '@/lib/financeiro/cockpit-consolida-helpers';
import { hojeSP } from '@/lib/time/sp-day';
import {
  caixaDoEscopo,
  caixaProjetadoDoEscopo,
  cobrancaDoEscopo,
  composicaoMargem,
  composicaoNcgDoEscopo,
  devedorDaFila,
  empresasDoEscopo,
  linhasPorEmpresa,
  margemUltimoMesFechado,
  ncgDoEscopo,
  vencidosDoEscopo,
  type DevedorCobranca,
  type ResumoCnpj,
} from '@/lib/financeiro/ceo-placar';

// Mesma chave e mesma leitura da fila de /cobranca (`@/lib/cobranca-fila-rpc`, na plataforma — sem
// importar o módulo de cobrança): na home do master o Combinado do dia lê a mesma RPC, e em chaves
// separadas eram 5 chamadas concorrentes de ~1,5 s cada onde 3 bastam. Aqui só o formato (select).
const selecionarDevedores = (linhas: LinhaCobrancaFila[]): DevedorCobranca[] =>
  linhas.map((r) => devedorDaFila(r as Record<string, unknown>)).filter((d): d is DevedorCobranca => d !== null);

const consultaCobrancaCeo = (company: Company) => ({ ...consultaCobrancaFila(company), select: selecionarDevedores });

export function useCeoPlacar() {
  const { selection } = useCompany();
  const { regime } = useFinanceiroRegime();
  // Mesmo relógio do tile de vendas (`useTeamKpis`): dia em São Paulo, não o fuso do browser.
  const hoje = hojeSP();
  const [ano, mesCorrente] = hoje.split('-').map(Number);

  const resumoQ = useQuery(consultaResumoCockpit());
  const dreQ = useQuery(consultaDreCockpit(ano, regime));
  const snapsQ = useQuery(consultaSnapshotsCockpit());

  // Títulos de algum CNPJ falharam: o erro carrega o resumo parcial (o saldo CC lido certo vale).
  const resumo: Record<string, ResumoCnpj> | null =
    resumoQ.data ?? (resumoQ.error instanceof ResumoComTitulosFalhos ? resumoQ.error.resumo : null);
  const dre = dreQ.data ?? null;
  const ncgFonte = useMemo(
    () => (snapsQ.data ? consolidarCockpit({ esperadas: EMPRESAS_COCKPIT, snapshots: snapsQ.data }) : null),
    [snapsQ.data],
  );

  const empresas = empresasDoEscopo(selection);
  const cobrancaQs = useQueries({ queries: empresas.map((co) => consultaCobrancaCeo(co)) });
  const filas: Partial<Record<Company, DevedorCobranca[]>> = {};
  cobrancaQs.forEach((q, i) => {
    if (q.data) filas[empresas[i]] = q.data;
  });

  return {
    regime,
    carregando: {
      resumo: resumoQ.isPending,
      dre: dreQ.isPending,
      ncg: snapsQ.isPending,
      cobranca: cobrancaQs.some((q) => q.isPending),
    },
    // Falha de leitura ≠ dado ausente: a tela diz "leitura falhou", não "sem mês fechado".
    // Resumo com títulos falhos ainda tem o saldo CC — só é erro total sem resumo nenhum.
    erro: {
      resumo: resumo === null && resumoQ.isError,
      dre: dreQ.isError,
      ncg: snapsQ.isError,
      cobranca: cobrancaQs.some((q) => q.isError),
    },
    caixa: caixaDoEscopo(resumo, empresas),
    vencidos: vencidosDoEscopo(resumo, empresas),
    margem: margemUltimoMesFechado(dre, empresas, mesCorrente),
    composicaoMargem: composicaoMargem(dre, empresas, mesCorrente),
    ncg: ncgDoEscopo(ncgFonte, empresas),
    composicaoNcg: composicaoNcgDoEscopo(snapsQ.data ?? null, empresas),
    caixaProjetado: caixaProjetadoDoEscopo(snapsQ.data ?? null, empresas, hoje),
    cobranca: cobrancaDoEscopo(filas, empresas),
    porEmpresa: selection === 'all' ? linhasPorEmpresa(resumo, dre, ncgFonte, empresas, mesCorrente) : [],
  };
}
