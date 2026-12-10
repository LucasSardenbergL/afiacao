// Extrato do Prime na visão do CLIENTE (/prime). Puro: recebe linhas e contratos já validados pela
// borda e decide o que a tela mostra. Money-path: "sem registro" nunca vira R$ 0 nem "0 dentes" — a
// view devolve NULL nos agregados quando o mês não tem lançamento, e isso segue NULL.
import type { PrimeContratoCliente } from '@/lib/prime/borda';
import type { PrimeAssinaturaStatus, PrimeExtratoMensal } from '@/types/prime';

export interface ResumoExtratoCliente {
  /** O contrato que o topo descreve: o vigente (ativa > suspensa > cancelada), depois o mais recente. */
  contrato: PrimeContratoCliente;
  /** Último mês do extrato DESSE contrato; `null` = ainda não há mês (ex.: início no mês que vem). */
  atual: PrimeExtratoMensal | null;
  /** Todos os meses de todos os contratos, do mais recente ao mais antigo. */
  historico: PrimeExtratoMensal[];
  /** >1 contrato no histórico: cada linha precisa dizer de qual contrato é. */
  variosContratos: boolean;
  /** Início de cada contrato, por id — para rotular as linhas quando há mais de um. */
  inicioDoContrato: Record<string, string>;
}

const PESO_STATUS: Record<PrimeAssinaturaStatus, number> = { ativa: 0, suspensa: 1, cancelada: 2 };

function compararContratos(a: PrimeContratoCliente, b: PrimeContratoCliente): number {
  if (PESO_STATUS[a.status] !== PESO_STATUS[b.status]) return PESO_STATUS[a.status] - PESO_STATUS[b.status];
  if (a.data_inicio !== b.data_inicio) return a.data_inicio < b.data_inicio ? 1 : -1;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

/**
 * `null` = o cliente não tem (nem teve) assinatura — a tela mostra o convite, não um extrato zerado.
 * Linha cujo contrato não veio na leitura LANÇA: as duas leituras discordam, e a tela não escolhe
 * em qual acreditar (vira "não consegui ler", nunca um extrato montado pela metade).
 */
export function resumirExtratoCliente(
  linhas: PrimeExtratoMensal[],
  contratos: PrimeContratoCliente[],
): ResumoExtratoCliente | null {
  if (contratos.length === 0) {
    if (linhas.length > 0) throw new Error('extrato Prime: há meses no extrato sem contrato correspondente');
    return null;
  }
  const ordenados = [...contratos].sort(compararContratos);
  const rank = new Map(ordenados.map((c, i) => [c.id, i]));
  for (const l of linhas) {
    if (!rank.has(l.assinatura_id)) {
      throw new Error('extrato Prime: há meses no extrato sem contrato correspondente');
    }
  }
  const historico = [...linhas].sort((a, b) => {
    if (a.competencia !== b.competencia) return a.competencia < b.competencia ? 1 : -1;
    return (rank.get(a.assinatura_id) ?? 0) - (rank.get(b.assinatura_id) ?? 0);
  });
  const contrato = ordenados[0];
  const atual = historico.find((l) => l.assinatura_id === contrato.id) ?? null;
  const comLinha = new Set(historico.map((l) => l.assinatura_id));
  return {
    contrato,
    atual,
    historico,
    variosContratos: comLinha.size > 1,
    inicioDoContrato: Object.fromEntries(ordenados.map((c) => [c.id, c.data_inicio])),
  };
}

/**
 * Quantas vezes a mensalidade CONTRATADA o valor dos benefícios registrados representa no mês.
 * `null` (a tela não afirma razão nenhuma) quando:
 *  - não há lançamento com valor (ausente ≠ zero);
 *  - a mensalidade não é positiva (divisão sem sentido);
 *  - houve dentes além da franquia: o excedente é faturado à parte, mas a view soma o valor de tabela
 *    de TODA a afiação registrada — sem separar o que foi coberto, o múltiplo seria inflado.
 */
export function multiploDaMensalidade(linha: PrimeExtratoMensal): number | null {
  if (linha.monetizado_total === null) return null;
  if (!(linha.mensalidade_contratada > 0)) return null;
  if (linha.dentes_excedentes > 0) return null;
  return linha.monetizado_total / linha.mensalidade_contratada;
}

/** "2,4×"; positivo abaixo de 0,1 é "menos de 0,1×" — "0,0×" fica reservado ao zero medido. */
export function formatMultiplo(m: number): string {
  if (m > 0 && m < 0.1) return 'menos de 0,1×';
  return `${m.toLocaleString('pt-BR', { minimumFractionDigits: 1, maximumFractionDigits: 1 })}×`;
}

/**
 * O extrato parou de andar? A view só gera meses até o de `suspensa_em`/`data_fim`, então para
 * suspensa/cancelada o mês do topo é o último antes da parada — a tela precisa dizer.
 */
export function extratoCongelado(status: PrimeAssinaturaStatus): boolean {
  return status !== 'ativa';
}
