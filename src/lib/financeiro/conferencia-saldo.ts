// Conferência de saldo do mês fechado (item 7 das pendências da DRE). Fonte: RPC `fin_conferencia_saldo_mes`
// (db/2026-11-28-fin-conferencia-saldo.sql), contrato `conferencia-saldo-v1`.
//
//   N1 — Omie × espelho: variação do saldo no Omie (ListarExtrato) contra o movimento realizado que o nosso
//        espelho tem da conta no mês.
//   N2 — banco × Omie: saldo do banco no último dia (extrato CONFERIDO ou saldo de referência) contra o Omie.
//
// Money-path: ausente ≠ zero. Sem leitura do Omie ou sem extrato conferido, o selo diz isso e o valor é "—";
// nunca R$ 0. A tolerância vem do banco (decisão do founder: R$ 0,01) — a tela só a exibe.

type EstadoN1 = 'confere' | 'diverge' | 'sem_leitura' | 'mes_aberto';
type EstadoN2 = 'confere' | 'diverge' | 'sem_extrato' | 'sem_vinculo' | 'sem_leitura' | 'mes_aberto';

export interface ContaConferencia {
  omieNcodcc: number;
  descricao: string;
  ativo: boolean;
  saldoInicio: number | null;
  saldoFim: number | null;
  lidoEm: string | null;
  variacaoOmie: number | null;
  variacaoEspelho: number;
  linhasEspelho: number;
  n1Diferenca: number | null;
  n1: EstadoN1;
  saldoBancoFim: number | null;
  saldoOmieFimBanco: number | null;
  n2Diferenca: number | null;
  n2: EstadoN2;
}

export interface ConferenciaSaldo {
  tolerancia: number;
  contas: ContaConferencia[];
}

export class ContratoConferenciaInvalido extends Error {
  constructor(detalhe: string) {
    super(`Conferência de saldo: resposta fora do contrato (${detalhe})`);
    this.name = 'ContratoConferenciaInvalido';
  }
}

const CONTRATO = 'conferencia-saldo-v1';
const N1 = new Set<string>(['confere', 'diverge', 'sem_leitura', 'mes_aberto']);
const N2 = new Set<string>(['confere', 'diverge', 'sem_extrato', 'sem_vinculo', 'sem_leitura', 'mes_aberto']);

/** jsonb numeric chega como number; null/ausente é ausência, nunca 0. */
function numOuNull(v: unknown, campo: string): number | null {
  if (v === null || v === undefined) return null;
  if (typeof v !== 'number' || !Number.isFinite(v)) throw new ContratoConferenciaInvalido(`${campo} não numérico`);
  return v;
}

function num(v: unknown, campo: string): number {
  const n = numOuNull(v, campo);
  if (n === null) throw new ContratoConferenciaInvalido(`${campo} ausente`);
  return n;
}

/** Lê a resposta da RPC. Fora do contrato LANÇA — a tela mostra erro, não um selo inventado. */
export function lerConferenciaSaldo(resp: unknown): ConferenciaSaldo {
  if (!resp || typeof resp !== 'object' || Array.isArray(resp)) throw new ContratoConferenciaInvalido('não é objeto');
  const r = resp as Record<string, unknown>;
  if (r.versao !== CONTRATO) throw new ContratoConferenciaInvalido('versão');
  if (!Array.isArray(r.contas)) throw new ContratoConferenciaInvalido('contas');
  const tolerancia = num(r.tolerancia, 'tolerancia');
  const contas = r.contas.map((c: Record<string, unknown>): ContaConferencia => {
    const n1 = String(c.n1_estado);
    const n2 = String(c.n2_estado);
    if (!N1.has(n1)) throw new ContratoConferenciaInvalido(`n1_estado ${n1}`);
    if (!N2.has(n2)) throw new ContratoConferenciaInvalido(`n2_estado ${n2}`);
    const conta: ContaConferencia = {
      omieNcodcc: num(c.omie_ncodcc, 'omie_ncodcc'),
      descricao: typeof c.descricao === 'string' && c.descricao ? c.descricao : `Conta ${String(c.omie_ncodcc)}`,
      ativo: c.ativo !== false,
      saldoInicio: numOuNull(c.saldo_inicio, 'saldo_inicio'),
      saldoFim: numOuNull(c.saldo_fim, 'saldo_fim'),
      lidoEm: typeof c.lido_em === 'string' ? c.lido_em : null,
      variacaoOmie: numOuNull(c.variacao_omie, 'variacao_omie'),
      variacaoEspelho: num(c.variacao_espelho, 'variacao_espelho'),
      linhasEspelho: num(c.linhas_espelho, 'linhas_espelho'),
      n1Diferenca: numOuNull(c.n1_diferenca, 'n1_diferenca'),
      n1: n1 as EstadoN1,
      saldoBancoFim: numOuNull(c.saldo_banco_fim, 'saldo_banco_fim'),
      saldoOmieFimBanco: numOuNull(c.saldo_omie_fim_banco, 'saldo_omie_fim_banco'),
      n2Diferenca: numOuNull(c.n2_diferenca, 'n2_diferenca'),
      n2: n2 as EstadoN2,
    };
    // Coerência: selo de comparação sem os números que ele compara é fabricação.
    if ((conta.n1 === 'confere' || conta.n1 === 'diverge') && conta.n1Diferenca === null) {
      throw new ContratoConferenciaInvalido('n1 comparado sem diferença');
    }
    if ((conta.n2 === 'confere' || conta.n2 === 'diverge') && (conta.n2Diferenca === null || conta.saldoBancoFim === null)) {
      throw new ContratoConferenciaInvalido('n2 comparado sem saldo do banco');
    }
    return conta;
  });
  return { tolerancia, contas };
}

type TomSelo = 'sucesso' | 'erro' | 'neutro';

export interface Selo {
  rotulo: string;
  tom: TomSelo;
  /** Explicação para o `title`/legenda: o porquê do estado. */
  texto: string;
}

export function seloN1(c: ContaConferencia): Selo {
  switch (c.n1) {
    case 'confere':
      return { rotulo: 'Omie confere', tom: 'sucesso', texto: 'A variação do saldo no Omie bate com as movimentações do mês.' };
    case 'diverge':
      return {
        rotulo: 'Omie diverge',
        tom: 'erro',
        texto: c.linhasEspelho === 0
          ? 'O saldo mudou no Omie, mas não há movimentação desta conta no mês.'
          : 'A variação do saldo no Omie não bate com as movimentações do mês.',
      };
    case 'sem_leitura':
      return { rotulo: 'Sem leitura do Omie', tom: 'neutro', texto: 'O saldo do Omie no início ou no fim do mês ainda não foi lido.' };
    case 'mes_aberto':
      return { rotulo: 'Mês aberto', tom: 'neutro', texto: 'O mês ainda não fechou.' };
  }
}

export function seloN2(c: ContaConferencia): Selo {
  switch (c.n2) {
    case 'confere':
      return { rotulo: 'Banco confere', tom: 'sucesso', texto: 'O saldo do banco no fim do mês bate com o Omie.' };
    case 'diverge':
      return {
        rotulo: 'Banco diverge',
        tom: 'erro',
        texto: 'O saldo do banco no fim do mês não bate com a soma das contas Omie ligadas a ele.',
      };
    case 'sem_extrato':
      return {
        rotulo: 'Sem extrato',
        tom: 'neutro',
        texto: 'Nenhum extrato conferido termina no último dia do mês, e não há saldo de referência do dia.',
      };
    case 'sem_vinculo':
      return { rotulo: 'Sem conta bancária', tom: 'neutro', texto: 'Esta conta Omie não está ligada a uma conta bancária.' };
    case 'sem_leitura':
      return { rotulo: 'Sem leitura do Omie', tom: 'neutro', texto: 'Falta o saldo do Omie no fim do mês para comparar.' };
    case 'mes_aberto':
      return { rotulo: 'Mês aberto', tom: 'neutro', texto: 'O mês ainda não fechou.' };
  }
}

export interface ResumoConferencia {
  total: number;
  n1Confere: number;
  n1Diverge: number;
  n1SemLeitura: number;
  n2Confere: number;
  n2Diverge: number;
  n2SemExtrato: number;
  n2SemVinculo: number;
  n2SemLeitura: number;
}

export function resumirConferencia(contas: ContaConferencia[]): ResumoConferencia {
  return {
    total: contas.length,
    n1Confere: contas.filter((c) => c.n1 === 'confere').length,
    n1Diverge: contas.filter((c) => c.n1 === 'diverge').length,
    n1SemLeitura: contas.filter((c) => c.n1 === 'sem_leitura').length,
    n2Confere: contas.filter((c) => c.n2 === 'confere').length,
    n2Diverge: contas.filter((c) => c.n2 === 'diverge').length,
    n2SemExtrato: contas.filter((c) => c.n2 === 'sem_extrato').length,
    n2SemVinculo: contas.filter((c) => c.n2 === 'sem_vinculo').length,
    n2SemLeitura: contas.filter((c) => c.n2 === 'sem_leitura').length,
  };
}

/** Mês fechado mais recente (o anterior ao mês de `hojeISO`), como `YYYY-MM`. */
export function mesFechadoAnterior(hojeISO: string): string {
  const [a, m] = hojeISO.split('-').map(Number);
  return m === 1 ? `${a - 1}-12` : `${a}-${String(m - 1).padStart(2, '0')}`;
}
