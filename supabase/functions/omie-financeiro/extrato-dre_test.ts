// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import {
  acumularResumoExtrato,
  janelaDobra,
  janelaDobraDias,
  type LancamentoExtrato,
  motivoExtratoPendente,
  novoResumoExtrato,
  somarDias,
  TETO_LANCAMENTO_EXTRATO,
  temDobra,
  triarLancamento,
  valoresParaDobra,
} from "./extrato-dre.ts";
import {
  type BancoTitulos,
  buscarExtratoSemTitulo,
  buscarTitulosParaDobra,
  LOTE_VALORES_DOBRA,
  type QueryTitulos,
} from "./titulos-dre.ts";
import { FalhaLeituraCritica } from "../_shared/leitura-critica.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

const L = (p: Partial<LancamentoExtrato> = {}): LancamentoExtrato => ({
  natureza: "EXTP", valor: 50, data_movimento: "2026-10-15", categoria_codigo: "2.05.04", ...p,
});
const mapeado = (linha: string) => ({ linha, mapeado: true, viaFallback: false, mapeamentoInvalido: null });

// ── triagem ──
Deno.test("tarifa mapeada abaixo do teto entra", () => {
  assertEquals(triarLancamento(L({ valor: 999.99 }), { dobra: false, classificacao: mapeado("despesas_financeiras") }), "incluir");
});

Deno.test("tarifa no teto (≥ R$ 1.000) fica FORA — PIX de R$ 18k em 2.05.04 não é tarifa", () => {
  assertEquals(triarLancamento(L({ valor: TETO_LANCAMENTO_EXTRATO }), { dobra: false, classificacao: mapeado("despesas_financeiras") }), "teto");
  assertEquals(triarLancamento(L({ valor: 18042.23 }), { dobra: false, classificacao: mapeado("despesas_financeiras") }), "teto");
});

Deno.test("rendimento 1.02.02 de R$ 337 mil (oben 31/03/2025) cai no teto, não na receita financeira", () => {
  const l = L({ natureza: "EXTR", categoria_codigo: "1.02.02", valor: 337689.76, data_movimento: "2025-03-31" });
  assertEquals(triarLancamento(l, { dobra: false, classificacao: mapeado("receitas_financeiras") }), "teto");
});

Deno.test("teto só vale em linha financeira: 1.02.02 colacor = reapresentação de cheque (nao_resultado) passa", () => {
  const l = L({ natureza: "EXTR", categoria_codigo: "1.02.02", valor: 5000 });
  assertEquals(triarLancamento(l, { dobra: false, classificacao: mapeado("nao_resultado") }), "incluir");
});

Deno.test("teto não vale fora dos códigos de tarifa/rendimento (juros 2.05.98 de R$ 16k entram)", () => {
  assertEquals(triarLancamento(L({ categoria_codigo: "2.05.98", valor: 16551.81 }), { dobra: false, classificacao: mapeado("despesas_financeiras") }), "incluir");
});

Deno.test("sem mapa exato fica FORA (nunca heurística): 1.01.99 colacor R$ 139 mil", () => {
  const l = L({ natureza: "EXTR", categoria_codigo: "1.01.99", valor: 139519.33 });
  assertEquals(triarLancamento(l, { dobra: false, classificacao: null }), "sem_mapa");
});

Deno.test("entrada sem título em linha de venda fica FORA da receita (Pix da Oben na conta da SC)", () => {
  const l = L({ natureza: "EXTR", categoria_codigo: "1.01.02", valor: 10582.1 });
  const c = { dobra: false, classificacao: mapeado("receita_bruta") };
  assertEquals(triarLancamento(l, c), "receita_sem_titulo");
  assertEquals(triarLancamento({ ...l, valor: 5 }, c), "receita_sem_titulo", "sem piso de valor");
  assertEquals(triarLancamento(l, { ...c, dobra: true }), "dobra", "a dobra na própria empresa segue primeiro");
  assertEquals(triarLancamento(l, { dobra: false, classificacao: mapeado("nao_resultado") }), "incluir");
  assertEquals(triarLancamento(l, { dobra: false, classificacao: mapeado("receitas_financeiras") }), "incluir");
});

Deno.test("receita sem título: valor visível no resumo e no motivo, fora do incluído", () => {
  const r = novoResumoExtrato();
  for (const valor of [100, 250.5]) {
    acumularResumoExtrato(r, "receita_sem_titulo", L({ natureza: "EXTR", categoria_codigo: "1.01.02", valor }));
  }
  assertEquals([r.receita_sem_titulo.qtd, r.receita_sem_titulo.valor, r.receita_sem_titulo.maiores[0].valor], [2, 350.5, 250.5]);
  assertEquals([r.incluido.qtd, r.teto.qtd], [0, 0]);
  const m = motivoExtratoPendente(r) ?? "";
  if (!m.includes("2 em categoria de venda sem título, R$ 350.50")) throw new Error(m);
});

Deno.test("mapa inválido, fallback ou não-mapeado contam como sem mapa", () => {
  assertEquals(triarLancamento(L(), { dobra: false, classificacao: { linha: "irpj", mapeado: false, viaFallback: true, mapeamentoInvalido: { motivo: "x" } } }), "sem_mapa");
  assertEquals(triarLancamento(L(), { dobra: false, classificacao: { linha: "despesas_financeiras", mapeado: true, viaFallback: true, mapeamentoInvalido: null } }), "sem_mapa");
  assertEquals(triarLancamento(L(), { dobra: false, classificacao: { linha: "despesas_financeiras", mapeado: true, viaFallback: false, mapeamentoInvalido: { motivo: "x" } } }), "sem_mapa");
});

Deno.test("dobra vence o mapa: o fato já está no título", () => {
  assertEquals(triarLancamento(L(), { dobra: true, classificacao: mapeado("despesas_financeiras") }), "dobra");
});

Deno.test("valor inválido (0, negativo, NaN, Infinity) é fail-closed", () => {
  for (const valor of [0, -10, NaN, Infinity]) {
    assertEquals(triarLancamento(L({ valor }), { dobra: false, classificacao: mapeado("despesas_financeiras") }), "invalido", `valor ${valor}`);
  }
});

// ── dobra por identidade ──
Deno.test("dobra: mesmo valor (<1c) e vencimento OU emissão a ±5 dias", () => {
  const l = L({ valor: 1268.4, data_movimento: "2026-10-15" });
  assertEquals(temDobra(l, [{ valor_documento: 1268.40, data_vencimento: "2026-10-20", data_emissao: null }]), true, "venc +5");
  assertEquals(temDobra(l, [{ valor_documento: 1268.405, data_vencimento: null, data_emissao: "2026-10-10" }]), true, "emissão −5, meio centavo");
  assertEquals(temDobra(l, [{ valor_documento: 1268.40, data_vencimento: "2026-10-21", data_emissao: "2026-10-09" }]), false, "6 dias");
  assertEquals(temDobra(l, [{ valor_documento: 1268.41, data_vencimento: "2026-10-15", data_emissao: null }]), false, "1 centavo");
  assertEquals(temDobra(l, [{ valor_documento: null, data_vencimento: "2026-10-15", data_emissao: null }]), false, "título sem valor");
  assertEquals(temDobra(l, []), false, "sem título");
});

Deno.test("dobra atravessa a virada de mês e de ano", () => {
  assertEquals(temDobra(L({ data_movimento: "2026-01-02" }), [{ valor_documento: 50, data_vencimento: "2025-12-29", data_emissao: null }]), true);
  assertEquals(janelaDobra("2026-12-01", "2027-01-01"), { de: "2026-10-02", ate: "2027-03-02" });
  assertEquals(somarDias("2024-02-27", 3), "2024-03-01");
});

Deno.test("dobra: ±60 dias nas linhas de título (receita/deduções/CMV), ±5 nas financeiras e sem mapa", () => {
  assertEquals(janelaDobraDias("receita_bruta"), 60);
  assertEquals(janelaDobraDias("cmv"), 60);
  assertEquals(janelaDobraDias("deducoes"), 60);
  assertEquals(janelaDobraDias("despesas_financeiras"), 5);
  assertEquals(janelaDobraDias(null), 5);
  const l = L({ natureza: "EXTR", valor: 532.1, data_movimento: "2026-10-15", categoria_codigo: "1.01.03" });
  const titulo = [{ valor_documento: 532.1, data_vencimento: "2026-11-30", data_emissao: null }]; // +46 dias
  assertEquals(temDobra(l, titulo, janelaDobraDias("receita_bruta")), true, "receita: casa a 46 dias");
  assertEquals(temDobra(l, titulo, janelaDobraDias("despesas_financeiras")), false, "financeira: não casa");
  assertEquals(temDobra(l, [{ valor_documento: 532.1, data_vencimento: "2026-12-15", data_emissao: null }], 60), false, "61 dias");
});

Deno.test("valoresParaDobra: 2 casas, sem repetição, sem inválido", () => {
  assertEquals(valoresParaDobra([L({ valor: 10 }), L({ valor: 10.005 }), L({ valor: 3.5 }), L({ valor: NaN }), L({ valor: -1 })]), ["10.00", "10.01", "3.50"]);
});

// ── resumo e motivo ──
Deno.test("resumo separa os baldes e o motivo ignora a dobra", () => {
  const r = novoResumoExtrato();
  acumularResumoExtrato(r, "incluir", L({ valor: 10 }), "despesas_financeiras");
  acumularResumoExtrato(r, "incluir", L({ valor: 5.5 }), "despesas_financeiras");
  acumularResumoExtrato(r, "dobra", L({ valor: 100 }));
  assertEquals(r.incluido, { qtd: 2, valor: 15.5, por_linha: { despesas_financeiras: 15.5 } });
  assertEquals(motivoExtratoPendente(r), null, "só dobra não é pendência");
  acumularResumoExtrato(r, "sem_mapa", L({ valor: 139519.33, categoria_codigo: "1.01.99" }));
  acumularResumoExtrato(r, "teto", L({ valor: 18042.23, data_movimento: "2026-11-06" }));
  assertEquals(r.sem_mapa.codigos, ["1.01.99"]);
  assertEquals(r.teto.maiores, [{ data: "2026-11-06", natureza: "EXTP", codigo: "2.05.04", valor: 18042.23 }]);
  const m = motivoExtratoPendente(r) ?? "";
  if (!m.includes("2 lançamento(s)") || !m.includes("R$ 157561.56") || !m.includes("1.01.99")) throw new Error(`motivo: ${m}`);
});

Deno.test("teto lista no máximo os 10 maiores", () => {
  const r = novoResumoExtrato();
  for (let i = 1; i <= 12; i++) acumularResumoExtrato(r, "teto", L({ valor: 1000 * i }));
  assertEquals(r.teto.qtd, 12);
  assertEquals(r.teto.maiores.length, 10);
  assertEquals(r.teto.maiores[0].valor, 12000);
});

// ── leituras (filtros e falha) ──
function bancoGravador(opts: { erro?: boolean; linhas?: Record<string, unknown>[] } = {}) {
  const chamadas: string[][] = [];
  const db: BancoTitulos = {
    from<T>(tabela: string): QueryTitulos<T> {
      const passos: string[] = [`from:${tabela}`];
      let ehCursor = false;
      const q: QueryTitulos<T> = {
        select: (c) => (passos.push(`select:${c}`), q),
        eq: (c, v) => (passos.push(`eq:${c}=${v}`), q),
        neq: (c, v) => (passos.push(`neq:${c}=${v}`), q),
        in: (c, v) => (passos.push(`in:${c}=${v.join("|")}`), q),
        gte: (c, v) => (passos.push(`gte:${c}=${v}`), q),
        lt: (c, v) => (passos.push(`lt:${c}=${v}`), q),
        gt: (c, v) => (passos.push(`gt:${c}=${v}`), c === "id" && (ehCursor = true), q),
        or: (f) => (passos.push(`or:${f}`), q),
        order: (c) => (passos.push(`order:${c}`), q),
        limit: (n) => (passos.push(`limit:${n}`), q),
        then(onOk, onErr) {
          chamadas.push(passos);
          if (opts.erro) return Promise.resolve({ data: null, error: { code: "57014", message: "timeout" } }).then(onOk, onErr);
          const data = ehCursor ? [] : (opts.linhas ?? []);
          return Promise.resolve({ data: data as T[], error: null }).then(onOk, onErr);
        },
      };
      return q;
    },
  };
  return { db, chamadas };
}

Deno.test("extrato: filtra natureza EXTP/EXTR, ótica de conta corrente, valor > 0 e o mês", async () => {
  const { db, chamadas } = bancoGravador({ linhas: [{ id: "a", natureza: "EXTP", valor: 1 }] });
  const r = await buscarExtratoSemTitulo(db, { company: "oben", inicioMes: "2026-10-01", fimMes: "2026-11-01" });
  assertEquals(r.length, 1);
  const p = chamadas[0];
  for (const esperado of [
    "from:fin_movimentacoes", "eq:company=oben", "in:natureza=EXTP|EXTR",
    "in:categoria_descricao=CONTA_CORRENTE_REC|CONTA_CORRENTE_PAG", "gt:valor=0",
    "gte:data_movimento=2026-10-01", "lt:data_movimento=2026-11-01", "order:id",
  ]) if (!p.includes(esperado)) throw new Error(`falta ${esperado} em ${JSON.stringify(p)}`);
});

Deno.test("extrato: erro do PostgREST LANÇA (não vira mês sem extrato)", async () => {
  const { db } = bancoGravador({ erro: true });
  let marca = "nenhuma";
  try {
    await buscarExtratoSemTitulo(db, { company: "oben", inicioMes: "2026-10-01", fimMes: "2026-11-01" });
  } catch (e) {
    marca = e instanceof FalhaLeituraCritica ? "FalhaLeituraCritica" : `outra:${(e as Error).name}`;
  }
  assertEquals(marca, "FalhaLeituraCritica");
});

Deno.test("dobra: lê o MESMO lado, sem cancelado, por vencimento E por emissão, em lotes", async () => {
  const { db, chamadas } = bancoGravador();
  const valores = Array.from({ length: LOTE_VALORES_DOBRA + 1 }, (_, i) => `${i + 1}.00`);
  await buscarTitulosParaDobra(db, { tabela: "fin_contas_pagar", company: "oben", valores, de: "2026-09-26", ate: "2026-11-06" });
  // 2 lotes × 2 colunas de data, 1 página cada (a 2ª página do keyset não acontece: a 1ª veio vazia).
  assertEquals(chamadas.length, 4);
  const colunas = chamadas.map((p) => p.find((s) => s.startsWith("gte:"))).sort();
  assertEquals(colunas, ["gte:data_emissao=2026-09-26", "gte:data_emissao=2026-09-26", "gte:data_vencimento=2026-09-26", "gte:data_vencimento=2026-09-26"]);
  for (const p of chamadas) {
    if (!p.includes("from:fin_contas_pagar") || !p.includes("neq:status_titulo=CANCELADO")) throw new Error(JSON.stringify(p));
  }
});

Deno.test("dobra: sem valores não lê nada", async () => {
  const { db, chamadas } = bancoGravador();
  assertEquals(await buscarTitulosParaDobra(db, { tabela: "fin_contas_receber", company: "oben", valores: [], de: "a", ate: "b" }), []);
  assertEquals(chamadas.length, 0);
});
