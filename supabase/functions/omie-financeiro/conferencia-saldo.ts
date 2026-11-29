// Conferência de saldo (item 7 das pendências da DRE — docs/historico/dre-mapa-proprio-nao-resultado.md).
//
// A ação `conferir_saldo_omie` lê, por conta corrente Omie, o `nSaldoAnterior` do ListarExtrato pedido com
// dPeriodoInicial = dPeriodoFinal = D (cExibirApenasSaldo=S): o saldo REALIZADO ao fim de D−1 (o previsto tem
// campo próprio, `nSaldoAnteriorPrevisto` — sonda db/2026-11-28-sonda-listar-extrato-campos.sql). Grava em
// `fin_saldo_omie_leitura` (escritor único: esta edge). A comparação com o espelho e com o banco é do banco:
// `fin_conferencia_saldo_mes` (db/2026-11-28-fin-conferencia-saldo.sql).
//
// Para um mês M a RPC precisa de duas leituras: D = 1º de M (saldo do início) e D = 1º de M+1 (saldo do fim).
// Só mês FECHADO (1º de M+1 ≤ hoje em SP): antes disso o último dia ainda pode mexer.
//
// Money-path: ausente ≠ zero. Resposta sem `nSaldoAnterior` numérico ⇒ NÃO grava (fica sem leitura, e a tela
// diz "sem leitura"); nunca grava 0 no lugar.

const DIA_ISO = /^(\d{4})-(\d{2})-(\d{2})$/;

export interface MesAlvo {
  ano: number;
  mes: number;
}

export interface PlanoLeitura {
  /** Dias `YYYY-MM-DD` a ler (1º de cada mês pedido e 1º do mês seguinte), ordenados e sem repetição. */
  datas: string[];
  /** Meses que serão conferidos (fechados). */
  fechados: MesAlvo[];
  /** Meses pedidos que ainda não fecharam — não são lidos. */
  abertos: MesAlvo[];
}

function primeiroDia(ano: number, mes: number): string {
  return `${String(ano).padStart(4, "0")}-${String(mes).padStart(2, "0")}-01`;
}

function proximoMes({ ano, mes }: MesAlvo): MesAlvo {
  return mes === 12 ? { ano: ano + 1, mes: 1 } : { ano, mes: mes + 1 };
}

function anteriorMes({ ano, mes }: MesAlvo): MesAlvo {
  return mes === 1 ? { ano: ano - 1, mes: 12 } : { ano, mes: mes - 1 };
}

/** Os `n` meses FECHADOS mais recentes antes do mês de `hoje` (o mais antigo primeiro). */
export function mesesFechadosRecentes(hoje: string, n: number): MesAlvo[] {
  const m = DIA_ISO.exec(hoje);
  if (!m) throw new RangeError(`mesesFechadosRecentes: data inválida (${hoje})`);
  if (!Number.isInteger(n) || n < 1 || n > 24) throw new RangeError(`mesesFechadosRecentes: n inválido (${n})`);
  let cur: MesAlvo = anteriorMes({ ano: Number(m[1]), mes: Number(m[2]) });
  const out: MesAlvo[] = [];
  for (let i = 0; i < n; i++) {
    out.unshift(cur);
    cur = anteriorMes(cur);
  }
  return out;
}

/**
 * Monta o plano de leitura dos meses pedidos. Mês inválido LANÇA (corpo malformado não vira "nada a ler").
 * Mês aberto vai para `abertos` e não gera leitura.
 */
export function planoDeLeitura(meses: MesAlvo[], hoje: string): PlanoLeitura {
  if (!DIA_ISO.test(hoje)) throw new RangeError(`planoDeLeitura: hoje inválido (${hoje})`);
  if (meses.length === 0 || meses.length > 24) throw new RangeError(`planoDeLeitura: de 1 a 24 meses (${meses.length})`);
  const datas = new Set<string>();
  const fechados: MesAlvo[] = [];
  const abertos: MesAlvo[] = [];
  for (const alvo of meses) {
    if (!Number.isInteger(alvo.ano) || !Number.isInteger(alvo.mes) || alvo.mes < 1 || alvo.mes > 12 ||
        alvo.ano < 2000 || alvo.ano > 2100) {
      throw new RangeError(`planoDeLeitura: mês inválido (${JSON.stringify(alvo)})`);
    }
    const seg = proximoMes(alvo);
    const fim = primeiroDia(seg.ano, seg.mes);
    if (fim > hoje) {
      abertos.push(alvo);
      continue;
    }
    fechados.push(alvo);
    datas.add(primeiroDia(alvo.ano, alvo.mes));
    datas.add(fim);
  }
  return { datas: [...datas].sort(), fechados, abertos };
}

export interface SaldosExtrato {
  saldo_anterior: number;
  saldo_anterior_previsto: number | null;
  saldo_atual: number | null;
  saldo_conciliado: number | null;
}

function numeroOuNull(v: unknown): number | null {
  return typeof v === "number" && Number.isFinite(v) ? v : null;
}

/** Lê os saldos da resposta do ListarExtrato. Sem `nSaldoAnterior` numérico ⇒ null (não grava). */
export function lerSaldosExtrato(resp: unknown): SaldosExtrato | null {
  if (!resp || typeof resp !== "object" || Array.isArray(resp)) return null;
  const r = resp as Record<string, unknown>;
  const anterior = numeroOuNull(r.nSaldoAnterior);
  if (anterior === null) return null;
  return {
    saldo_anterior: anterior,
    saldo_anterior_previsto: numeroOuNull(r.nSaldoAnteriorPrevisto),
    saldo_atual: numeroOuNull(r.nSaldoAtual),
    saldo_conciliado: numeroOuNull(r.nSaldoConciliado),
  };
}

/** Corpo da ação: `ano` + `meses` (como o calcular_dre) ou, sem eles, os 3 meses fechados mais recentes. */
export function mesesDoCorpo(ano: unknown, meses: unknown, hoje: string): MesAlvo[] {
  if (ano === undefined && meses === undefined) return mesesFechadosRecentes(hoje, 3);
  if (typeof ano !== "number" || !Array.isArray(meses) || meses.some((m) => typeof m !== "number")) {
    throw new RangeError("conferir_saldo_omie: informe `ano` (número) e `meses` (lista de números), ou nenhum dos dois");
  }
  return (meses as number[]).map((mes) => ({ ano, mes }));
}
