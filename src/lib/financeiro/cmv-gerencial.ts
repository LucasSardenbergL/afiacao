// CMV gerencial (edge omie-financeiro v1.19, item 6 das pendências da DRE): Σ qtd faturada × CMC do
// mês, em `fin_dre_snapshots.detalhamento.cmv_gerencial` (contrato cmv-gerencial-v1). A tela mostra
// ao lado do CMV por compras — que segue sendo a linha da DRE.
//
// Money-path: ausente ≠ zero. Snapshot anterior à v1.19, mês sem snapshot de CMC ou cobertura < 95%
// viram "—" com o motivo; nunca R$ 0. A margem é a do banco (`margem_itens` = 1 − CMV ÷ venda dos
// MESMOS itens) — nunca sobre a receita da DRE, que tem serviço e, no regime caixa, outra data.

export interface CmvGerencialSnapshot {
  versao?: string;
  aplica?: boolean;
  valor?: number | null;
  motivo?: string | null;
  cobertura?: number | null;
  margem_itens?: number | null;
  erro?: string;
  data_cmc?: string;
  incluido?: { itens: number; venda: number; cmv: number };
}

export type LeituraCmvGerencial =
  | { estado: 'valor'; valor: number; margem: number | null; cobertura: number | null; texto: string }
  | { estado: 'indisponivel' | 'nao_se_aplica' | 'nao_calculado'; valor: null; margem: null; cobertura: number | null; texto: string };

const CONTRATO = 'cmv-gerencial-v1';

function pct(c: number | null | undefined): string {
  return c == null ? '?' : `${(c * 100).toFixed(1).replace('.', ',')}%`;
}

export function lerCmvGerencial(c: CmvGerencialSnapshot | null | undefined): LeituraCmvGerencial {
  if (!c || c.versao !== CONTRATO) {
    return { estado: 'nao_calculado', valor: null, margem: null, cobertura: null, texto: 'DRE calculada antes do CMV gerencial — recalcule' };
  }
  if (c.aplica === false) {
    return { estado: 'nao_se_aplica', valor: null, margem: null, cobertura: null, texto: 'Não se aplica (empresa de serviços)' };
  }
  const cobertura = typeof c.cobertura === 'number' ? c.cobertura : null;
  if (typeof c.valor === 'number') {
    return {
      estado: 'valor',
      valor: c.valor,
      margem: typeof c.margem_itens === 'number' ? c.margem_itens : null,
      cobertura,
      texto: `Qtd faturada × CMC de ${c.data_cmc ?? 'dia 15'} — ${pct(cobertura)} da venda com CMC`,
    };
  }
  const texto =
    c.motivo === 'sem_snapshot_cmc' ? 'Sem snapshot de CMC do mês'
    : c.motivo === 'sem_itens_faturados' ? 'Nenhum item faturado no mês'
    : c.motivo === 'sem_venda_valorada' ? 'Itens do mês sem preço de venda'
    : c.motivo === 'falha_leitura' ? 'Leitura falhou no cálculo — recalcule a DRE'
    : c.motivo === 'cobertura_insuficiente' ? `Só ${pct(cobertura)} da venda com CMC (mínimo 95%)`
    : 'Indisponível';
  return { estado: 'indisponivel', valor: null, margem: null, cobertura, texto };
}
