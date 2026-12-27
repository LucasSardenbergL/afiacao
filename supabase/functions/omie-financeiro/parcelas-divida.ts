// Parcela de EMPRÉSTIMO: separa principal × juros pelo cadastro de Endividamento.
//
// O Omie lança a parcela inteira em "Pagamento de Empréstimos" (linha `fora_dre`) e não abre os juros, por
// isso o resultado fica provisório. Quando a MESMA parcela está em fin_divida_parcelas, os juros viram
// despesa financeira e o principal vira `nao_resultado` (patrimonial definitivo), sem pendência.
//
// Precisão > recall: só separa com casamento 1:1 inequívoco. Qualquer dúvida mantém o título INTEIRO em
// `fora_dre` (provisório), com o motivo contado em detalhamento.parcelas_divida. Nunca estima.

import { type BancoTitulos, paginarComTeto } from "./titulos-dre.ts";

/**
 * Códigos em que o principal é amortização de dívida. Lista EXATA de propósito: parcelamento de imposto
 * (2.06.*) também mora em `fora_dre`, mas ali o principal é tributo e o destino dele é decisão contábil.
 */
export const CODIGOS_PARCELA_EMPRESTIMO: ReadonlySet<string> = new Set(["2.05.03"]);

/** Vencimento do contrato × do Omie (feriado/fim de semana). Folga bem abaixo do passo mensal. */
export const TOLERANCIA_VENCIMENTO_DIAS = 7;

export const CONTRATO_PARCELAS_DIVIDA = "parcelas-divida-v1";

export type MotivoPendente =
  | "sem_parcela_cadastrada"
  | "casamento_ambiguo"
  | "parcela_estimada"
  | "soma_nao_fecha"
  | "valor_do_mes_difere";

export type ParcelaCadastrada = {
  vencimento: string;
  amortizacaoCent: number;
  jurosCent: number;
  totalCent: number;
  estimada: boolean;
};

export type TituloEmprestimo = { codigo: number; vencimento: string; valorCent: number };

export type Abertura =
  | { tipo: "separar"; principalCent: number; jurosCent: number; totalCent: number }
  | { tipo: "pendente"; motivo: MotivoPendente };

/** R$ → centavos inteiros. Ausente ou ilegível é `null`, nunca 0. */
export function centavos(v: unknown): number | null {
  if (v === null || v === undefined || v === "") return null;
  const n = Number(v);
  return Number.isFinite(n) ? Math.round(n * 100) : null;
}

function dia(iso: string): number {
  return Date.parse(`${iso.slice(0, 10)}T00:00:00Z`) / 86_400_000;
}

/**
 * Casa títulos e parcelas de UMA empresa. Recebe TODOS os títulos de empréstimo da empresa, não só os do
 * mês: um segundo título igual que vence no mês vizinho também torna o par ambíguo.
 */
export function abrirParcelas(
  titulos: readonly TituloEmprestimo[],
  parcelas: readonly ParcelaCadastrada[],
): Map<number, Abertura> {
  const casa = (t: TituloEmprestimo, p: ParcelaCadastrada) =>
    t.valorCent === p.totalCent && Math.abs(dia(t.vencimento) - dia(p.vencimento)) <= TOLERANCIA_VENCIMENTO_DIAS;

  const saida = new Map<number, Abertura>();
  for (const t of titulos) {
    const candidatas = parcelas.filter((p) => casa(t, p));
    if (candidatas.length === 0) {
      saida.set(t.codigo, { tipo: "pendente", motivo: "sem_parcela_cadastrada" });
      continue;
    }
    const [p] = candidatas;
    if (candidatas.length > 1 || titulos.filter((o) => casa(o, p)).length > 1) {
      saida.set(t.codigo, { tipo: "pendente", motivo: "casamento_ambiguo" });
    } else if (p.estimada) {
      saida.set(t.codigo, { tipo: "pendente", motivo: "parcela_estimada" });
    } else if (p.amortizacaoCent + p.jurosCent !== p.totalCent) {
      // Sobra = tarifa/seguro/multa não informada, ou juros em branco: não dá para dizer o que é.
      saida.set(t.codigo, { tipo: "pendente", motivo: "soma_nao_fecha" });
    } else {
      saida.set(t.codigo, {
        tipo: "separar",
        principalCent: p.amortizacaoCent,
        jurosCent: p.jurosCent,
        totalCent: p.totalCent,
      });
    }
  }
  return saida;
}

export type ResumoParcelasDivida = {
  contrato: typeof CONTRATO_PARCELAS_DIVIDA;
  separadas: number;
  principal: number;
  juros: number;
  pendentes: Partial<Record<MotivoPendente, number>>;
};

export function novoResumoParcelasDivida(): ResumoParcelasDivida {
  return { contrato: CONTRATO_PARCELAS_DIVIDA, separadas: 0, principal: 0, juros: 0, pendentes: {} };
}

/**
 * Decide o que fazer com o valor que o título leva para ESTE mês e soma no resumo. `null` = mantém em
 * `fora_dre`. Pagamento parcial, com desconto ou com mora não é rateado: o rateio seria um número inventado.
 */
export function separarValorDoMes(
  abertura: Abertura | undefined,
  valor: number,
  resumo: ResumoParcelasDivida,
): { principal: number; juros: number } | null {
  const pendente = (motivo: MotivoPendente) => {
    resumo.pendentes[motivo] = (resumo.pendentes[motivo] ?? 0) + 1;
    return null;
  };
  if (!abertura) return pendente("sem_parcela_cadastrada");
  if (abertura.tipo === "pendente") return pendente(abertura.motivo);
  if (centavos(valor) !== abertura.totalCent) return pendente("valor_do_mes_difere");
  const principal = abertura.principalCent / 100;
  const juros = abertura.jurosCent / 100;
  resumo.separadas += 1;
  resumo.principal = Math.round((resumo.principal + principal) * 100) / 100;
  resumo.juros = Math.round((resumo.juros + juros) * 100) / 100;
  return { principal, juros };
}

/**
 * Lê cadastro e títulos e devolve a abertura por `omie_codigo_lancamento`. Sem dívida ATIVA cadastrada não
 * lê mais nada: tudo segue em `fora_dre`, como antes. Falha de leitura LANÇA (não vira "sem cadastro").
 */
export async function carregarAberturas(db: BancoTitulos, company: string): Promise<Map<number, Abertura>> {
  const dividas = await paginarComTeto(
    db, "fin_dividas", "company",
    (q) => q.eq("company", company).eq("ativo", true),
    `fin_dividas ${company}`,
  );
  if (dividas.length === 0) return new Map();

  const linhas = await paginarComTeto(
    db, "fin_divida_parcelas", "data_vencimento, valor_amortizacao, valor_juros, valor_total, estimado",
    (q) => q.in("divida_id", dividas.map((d) => d.id)),
    `fin_divida_parcelas ${company}`,
  );
  const parcelas = linhas.map((l): ParcelaCadastrada => {
    const amortizacaoCent = centavos(l.valor_amortizacao);
    const jurosCent = centavos(l.valor_juros);
    const totalCent = centavos(l.valor_total);
    if (amortizacaoCent === null || jurosCent === null || totalCent === null || typeof l.data_vencimento !== "string") {
      throw new Error(`fin_divida_parcelas ${company}: parcela ilegível — DRE não é gravado com juros incertos.`);
    }
    return { vencimento: l.data_vencimento, amortizacaoCent, jurosCent, totalCent, estimada: l.estimado !== false };
  });
  if (parcelas.length === 0) return new Map();

  const brutos = await paginarComTeto(
    db, "fin_contas_pagar", "omie_codigo_lancamento, data_vencimento, valor_documento",
    (q) =>
      q.eq("company", company).neq("status_titulo", "CANCELADO")
        .in("categoria_codigo", [...CODIGOS_PARCELA_EMPRESTIMO]),
    `fin_contas_pagar empréstimos ${company}`,
  );
  const titulos: TituloEmprestimo[] = [];
  for (const b of brutos) {
    const valorCent = centavos(b.valor_documento);
    // Título sem código, valor ou vencimento não casa com nada; segue em `fora_dre`.
    if (b.omie_codigo_lancamento == null || valorCent === null || typeof b.data_vencimento !== "string") continue;
    titulos.push({ codigo: Number(b.omie_codigo_lancamento), vencimento: b.data_vencimento, valorCent });
  }
  return abrirParcelas(titulos, parcelas);
}
