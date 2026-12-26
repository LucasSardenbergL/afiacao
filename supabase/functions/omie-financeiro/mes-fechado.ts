// Mês fechado não é recalculado: depois de fechado, o resultado só muda se alguém reabrir o mês (founder, 2026-12-26).
//
// Quem GARANTE é o banco (gatilho em fin_dre_snapshots, migration 20261226200000), inclusive contra a aprovação que cai no
// meio de um recálculo. Aqui a edge pergunta ANTES (não gasta o cálculo) e trata a recusa como "pulado", não como falha: um
// mês fechado não derruba o lote das outras empresas e meses, e a resposta diz quais ficaram de fora e por quê.
// "Fechado" tem UMA definição, no banco: fin_mes_travado_por. Não a reimplemente aqui.

export const PREFIXO_TRAVA = "DRE_MES_FECHADO: ";

/** Recusa do gatilho do banco ao gravar o DRE de um mês fechado. */
export class DreMesFechado extends Error {}

/** Só a recusa DESTA trava; qualquer outro erro de gravação continua derrubando o recálculo. */
export function ehTravaMesFechado(erro: { code?: string; message?: string }): boolean {
  return erro.code === "P0001" && (erro.message ?? "").startsWith(PREFIXO_TRAVA);
}

export interface ClienteTrava {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { message: string } | null }>;
}

/** Mês (AAAA-MM) cujo fechamento trava o pedido; null = aberto. Falha de leitura LANÇA: não saber não é "aberto". */
export async function lerTrava(db: ClienteTrava, company: string, ano: number, mes: number): Promise<string | null> {
  const { data, error } = await db.rpc("fin_mes_travado_por", { p_company: company, p_ano: ano, p_mes: mes });
  if (error) throw new Error(`[Fin][${company}] Não consegui conferir se ${mes}/${ano} está fechado: ${error.message}`);
  if (data === null) return null;
  if (typeof data !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(data)) {
    throw new Error(`[Fin][${company}] fin_mes_travado_por fora do contrato em ${mes}/${ano}: ${JSON.stringify(data)}`);
  }
  return data.slice(0, 7);
}

export interface DrePulado {
  recalculado: false;
  motivo: "mes_fechado";
  /** AAAA-MM do fechamento que trava; pode ser um mês POSTERIOR ao pedido. */
  travado_por: string | null;
}
export interface MesPulado extends DrePulado {
  company: string;
  ano: number;
  mes: number;
  regime: string;
}

export async function recalcularMeses<C extends string, R extends string, S>(p: {
  empresas: readonly C[];
  ano: number;
  meses: readonly number[];
  regimes: readonly R[];
  travadoPor: (company: C, ano: number, mes: number) => Promise<string | null>;
  calcular: (company: C, ano: number, mes: number, regime: R) => Promise<S>;
}): Promise<{ porEmpresa: Record<string, Record<string, Record<string, S | DrePulado>>>; pulados: MesPulado[] }> {
  const porEmpresa: Record<string, Record<string, Record<string, S | DrePulado>>> = {};
  const pulados: MesPulado[] = [];
  for (const company of p.empresas) {
    const daEmpresa: Record<string, Record<string, S | DrePulado>> = porEmpresa[company] = {};
    for (const mes of p.meses) {
      const doMes: Record<string, S | DrePulado> = daEmpresa[`${mes}`] = {};
      const pular = (regime: R, travado_por: string | null) => {
        const pulado: DrePulado = { recalculado: false, motivo: "mes_fechado", travado_por };
        doMes[regime] = pulado;
        pulados.push({ company, ano: p.ano, mes, regime, ...pulado });
        console.log(`[Fin][${company}] DRE ${mes}/${p.ano} (${regime}) não recalculado: mês fechado (${travado_por ?? "?"})`);
      };
      const trava = await p.travadoPor(company, p.ano, mes);
      for (const regime of p.regimes) {
        if (trava !== null) {
          pular(regime, trava);
          continue;
        }
        try {
          doMes[regime] = await p.calcular(company, p.ano, mes, regime);
        } catch (e) {
          // Aprovaram o mês enquanto este cálculo rodava: o banco recusou a gravação e o valor aprovado ficou.
          if (!(e instanceof DreMesFechado)) throw e;
          pular(regime, /fechamento de (\d{4}-\d{2})\./.exec(e.message)?.[1] ?? null);
        }
      }
    }
  }
  return { porEmpresa, pulados };
}
