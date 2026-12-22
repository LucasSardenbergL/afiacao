/**
 * Contrato com `resolver_confirmacao_nfe` (db/2026-12-23-recebimento-1-5-c2b-ii-confirmacao.sql): o BANCO decide
 * se a NF que o Omie mostra recebida bate com a intenção autorizada. Compartilhado pelo cron e pelo clique humano.
 */
import { asRecord, type EstadoConsulta, type ItemOmie } from "./regras.ts";

/** Chaves EXATAS de `p_leitura`: a RPC recusa (RCB30) qualquer outra forma. */
export interface LeituraJuiz {
  nIdReceb: number | null;
  cChaveNfe: string | null;
  chaveConflitante: boolean;
  cRecebido: string | null;
  cCancelada: string | null;
  cEtapa: string | null;
  itensOmie: ItemOmie[];
}
export interface ResultadoJuiz {
  desfecho: "confirmada" | "divergente" | "inconclusiva";
  diferencas: string[];
  inconclusivos: string[];
  efetivacaoErro: string | null;
}

export function leituraParaJuiz(est: EstadoConsulta): LeituraJuiz {
  return {
    nIdReceb: est.nIdReceb, cChaveNfe: est.cChaveNfe, chaveConflitante: est.chaveConflitante,
    cRecebido: est.cRecebido, cCancelada: est.cCancelada, cEtapa: est.cEtapa, itensOmie: est.itensOmie,
  };
}

const textos = (v: unknown): v is string[] => Array.isArray(v) && v.every((x) => typeof x === "string");

/** `null` = posse perdida ou despacho velho: nada mudou. Fora do contrato LANÇA — nunca vira "confirmada". */
export function lerResultadoJuiz(data: unknown): ResultadoJuiz | null {
  if (data === null) return null;
  const r = asRecord(data);
  const erro = r.efetivacao_erro;
  if ((r.desfecho !== "confirmada" && r.desfecho !== "divergente" && r.desfecho !== "inconclusiva") ||
      !textos(r.diferencas) || !textos(r.inconclusivos) || (erro !== null && typeof erro !== "string")) {
    throw new Error("resolver_confirmacao_nfe: resposta fora do contrato");
  }
  return { desfecho: r.desfecho, diferencas: r.diferencas, inconclusivos: r.inconclusivos, efetivacaoErro: erro };
}
