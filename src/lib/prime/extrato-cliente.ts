// Extrato do Prime na visão do CLIENTE (/prime). Puro: recebe as linhas já validadas pela borda
// (`paraPrimeExtrato`) e decide o que a tela mostra. Money-path: "sem registro" nunca vira R$ 0 nem
// "0 dentes" — a view devolve NULL nos agregados quando o mês não tem lançamento, e isso segue NULL.
import type { PrimeExtratoMensal } from '@/types/prime';

export interface ResumoExtratoCliente {
  /** Mês que o topo da tela descreve: o mais recente; em empate de mês, a assinatura ativa. */
  atual: PrimeExtratoMensal;
  /** Todos os meses, do mais recente ao mais antigo (mesma ordem de desempate). */
  historico: PrimeExtratoMensal[];
}

function compararMeses(a: PrimeExtratoMensal, b: PrimeExtratoMensal): number {
  if (a.competencia !== b.competencia) return a.competencia < b.competencia ? 1 : -1;
  // Mesmo mês em duas assinaturas (cancelou e recontratou no mês): a ativa é a que vale hoje.
  const ativaA = a.status === 'ativa' ? 0 : 1;
  const ativaB = b.status === 'ativa' ? 0 : 1;
  if (ativaA !== ativaB) return ativaA - ativaB;
  return a.assinatura_id < b.assinatura_id ? -1 : a.assinatura_id > b.assinatura_id ? 1 : 0;
}

/** `null` = o cliente não tem (nem teve) assinatura — a tela mostra o convite, não um extrato zerado. */
export function resumirExtratoCliente(linhas: PrimeExtratoMensal[]): ResumoExtratoCliente | null {
  if (linhas.length === 0) return null;
  const historico = [...linhas].sort(compararMeses);
  return { atual: historico[0], historico };
}

/**
 * Quantas vezes a mensalidade CONTRATADA o cliente recebeu em valor de tabela no mês.
 * `null` quando não há lançamento monetizável (ausente ≠ zero) ou a mensalidade não é positiva
 * (divisão sem sentido) — a tela não afirma razão nenhuma nesses casos.
 */
export function multiploDaMensalidade(linha: PrimeExtratoMensal): number | null {
  if (linha.monetizado_total === null) return null;
  if (!(linha.mensalidade_contratada > 0)) return null;
  return linha.monetizado_total / linha.mensalidade_contratada;
}

/** "2,4×" — uma casa decimal, vírgula pt-BR. */
export function formatMultiplo(m: number): string {
  return `${m.toLocaleString('pt-BR', { minimumFractionDigits: 1, maximumFractionDigits: 1 })}×`;
}

/**
 * O extrato parou de andar? A view só gera meses até o de `suspensa_em`/`data_fim`, então para
 * suspensa/cancelada o "mês atual" do topo é o último antes do congelamento — a tela precisa dizer.
 */
export function extratoCongelado(linha: PrimeExtratoMensal): boolean {
  return linha.status !== 'ativa';
}
