// v1.19 (item 6 das pendências da DRE): CMV GERENCIAL = Σ qtd faturada × CMC do mês.
//
// A apuração mora no banco (`fin_cmv_gerencial_mes`, db/2026-11-28-fin-cmv-gerencial.sql — prova
// db/test-fin-cmv-gerencial.sh); este módulo só CONFERE o contrato da resposta e deriva o lucro
// bruto gerencial. O CMV por compras (coluna `cmv`) NÃO muda: segue como referência.
//
// Money-path (ausente ≠ zero):
//  - resposta fora do contrato `cmv-gerencial-v1` LANÇA `ContratoCmvGerencialInvalido`; o caller
//    (calcularDRE) a converte, junto com erro da RPC, em `indisponivelPorFalha` — valor NULL com motivo
//    `falha_leitura`. É uma REFERÊNCIA ao lado do CMV por compras: não derruba a DRE inteira (revisão
//    adversarial do item 6), mas nunca vira número;
//  - `valor` NULL (sem snapshot de CMC, sem itens, cobertura < 95%) ⇒ margem NULL, nunca 1 − 0.
//  - margem = `margem_itens` do banco (1 − CMV ÷ venda dos MESMOS itens), nunca sobre a receita da DRE.
import { FalhaLeituraCritica } from "../_shared/leitura-critica.ts";

export const CONTRATO_CMV_GERENCIAL = "cmv-gerencial-v1";
export const FONTE_CMV_GERENCIAL = "fin_cmv_gerencial_mes";

type MotivoCmvGerencial =
  | "nao_se_aplica"
  | "empresa_desconhecida"
  | "sem_snapshot_cmc"
  | "sem_itens_faturados"
  | "sem_venda_valorada"
  | "cobertura_insuficiente"
  | "falha_leitura";

const MOTIVOS: ReadonlySet<string> = new Set([
  "nao_se_aplica", "empresa_desconhecida", "sem_snapshot_cmc", "sem_itens_faturados", "sem_venda_valorada",
  "cobertura_insuficiente",
]);

export interface CmvGerencial {
  versao: typeof CONTRATO_CMV_GERENCIAL;
  aplica: boolean;
  valor: number | null;
  motivo: MotivoCmvGerencial | null;
  cobertura: number | null;
  /** 1 − CMV ÷ venda dos itens incluídos (0..1); NULL quando `valor` é NULL. */
  margem_itens: number | null;
  /** Demais campos da apuração (baldes, data do CMC, teto…), como o banco devolveu. */
  [campo: string]: unknown;
}

/** Erro de contrato: a resposta veio, mas não é a forma que sei ler. Domínio fechado na mensagem. */
export class ContratoCmvGerencialInvalido extends FalhaLeituraCritica {
  constructor(detalhe: string) {
    super(FONTE_CMV_GERENCIAL, null);
    this.name = "ContratoCmvGerencialInvalido";
    this.message = `Resposta de ${FONTE_CMV_GERENCIAL} fora do contrato ${CONTRATO_CMV_GERENCIAL} (${detalhe}) — DRE não é gravada.`;
  }
}

function numeroOuNull(v: unknown, campo: string): number | null {
  if (v === null || v === undefined) return null;
  if (typeof v !== "number" || !Number.isFinite(v)) throw new ContratoCmvGerencialInvalido(`${campo} não numérico`);
  return v;
}

/**
 * Confere a resposta da RPC e deriva o lucro bruto gerencial. `null`/não-objeto, versão diferente,
 * `valor` negativo, motivo desconhecido ou `valor` e `motivo` juntos ⇒ LANÇA.
 */
export function interpretarCmvGerencial(bruto: unknown): CmvGerencial {
  if (bruto === null || typeof bruto !== "object" || Array.isArray(bruto)) {
    throw new ContratoCmvGerencialInvalido("não é objeto");
  }
  const r = bruto as Record<string, unknown>;
  if (r.versao !== CONTRATO_CMV_GERENCIAL) throw new ContratoCmvGerencialInvalido("versão");
  if (typeof r.aplica !== "boolean") throw new ContratoCmvGerencialInvalido("aplica");
  const valor = numeroOuNull(r.valor, "valor");
  if (valor !== null && valor < 0) throw new ContratoCmvGerencialInvalido("valor negativo");
  const motivo = r.motivo ?? null;
  if (motivo !== null && (typeof motivo !== "string" || !MOTIVOS.has(motivo))) {
    throw new ContratoCmvGerencialInvalido("motivo desconhecido");
  }
  if ((valor === null) === (motivo === null)) {
    // Ou há valor (sem motivo), ou não há valor e há um motivo — nunca os dois, nunca nenhum.
    throw new ContratoCmvGerencialInvalido("valor e motivo incoerentes");
  }
  if (!r.aplica && valor !== null) throw new ContratoCmvGerencialInvalido("valor sem aplicar");
  const cobertura = numeroOuNull(r.cobertura, "cobertura");
  const margem = numeroOuNull(r.margem_itens, "margem_itens");
  if (valor === null && margem !== null) throw new ContratoCmvGerencialInvalido("margem sem valor");
  return {
    ...r,
    versao: CONTRATO_CMV_GERENCIAL,
    aplica: r.aplica,
    valor,
    motivo: motivo as MotivoCmvGerencial | null,
    cobertura,
    margem_itens: margem,
  };
}

/** Leitura da RPC falhou ou veio fora do contrato: referência INDISPONÍVEL, não zero. */
export function indisponivelPorFalha(codigo: string): CmvGerencial {
  return {
    versao: CONTRATO_CMV_GERENCIAL, aplica: true, valor: null, motivo: "falha_leitura",
    cobertura: null, margem_itens: null, erro: codigo,
  };
}

/** Motivo de confiança da DRE quando o CMV gerencial não sai (só para quem ele se aplica). */
export function motivoCmvGerencial(c: CmvGerencial): string | null {
  if (!c.aplica || c.valor !== null) return null;
  if (c.motivo === "sem_snapshot_cmc") return "CMV gerencial indisponível: sem snapshot de CMC do mês (cmc_snapshot dia 15).";
  if (c.motivo === "sem_itens_faturados") return "CMV gerencial indisponível: nenhum item faturado no mês.";
  if (c.motivo === "sem_venda_valorada") return "CMV gerencial indisponível: itens do mês sem preço de venda.";
  if (c.motivo === "falha_leitura") return `CMV gerencial indisponível: leitura falhou (${String(c.erro ?? "?")}) — recalcule.`;
  if (c.motivo === "cobertura_insuficiente") {
    const pct = c.cobertura == null ? "?" : (c.cobertura * 100).toFixed(1);
    return `CMV gerencial indisponível: só ${pct}% da venda com CMC (mínimo 95%).`;
  }
  return null;
}
