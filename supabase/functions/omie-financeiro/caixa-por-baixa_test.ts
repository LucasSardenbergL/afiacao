// DRE caixa por baixa (v1.25). Casos que mordem:
//   C1 parcial com baixa datada e casada → entra no mês DA BAIXA (não no venc, não hoje);
//   C2 parcial sem baixa datada / pago não atestado / soma que não casa → NÃO entra (contado);
//   C3 liquidação posterior → o mês final recebe só o RESTANTE; a soma dos meses = documento;
//   C4 outros status/1 baixa → comportamento de antes (`titulo`, motivo null);
//   C5 baixa fantasma (soma > líquido vigente) → comportamento de antes, contado;
//   C6 a leitura monta o universo (baixa do mês de título fora do recorte, parcial de qualquer mês),
//      ignora baixa ausente do Omie e falha alto em leitura repetida/malformada.
import {
  carregarCaixaPorBaixa,
  decidirCaixaDoTitulo,
  LeituraCaixaPorBaixaMalformada,
  planejarCaixaTitulo,
  type PlanoCaixa,
} from "./caixa-por-baixa.ts";
import type { BancoTitulos, QueryTitulos } from "./titulos-dre.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}
function porMes(p: PlanoCaixa): Record<string, number> | string {
  if (p.modo !== "por_baixa") return `${p.modo}:${p.motivo}`;
  return Object.fromEntries([...p.porMes.entries()].sort());
}

const PARCIAL = { status: "PAGTO PARCIAL", documentoCentavos: 100_00, liquidoVigenteCentavos: null };

Deno.test("C1 parcial com baixas datadas que casam com o pago atestado: cada baixa no mês dela", () => {
  const p = planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [
    { data: "2026-10-31", centavos: 15_00 },
    { data: "2026-11-03", centavos: 25_00 },
  ]);
  assertEquals(porMes(p), { "2026-10": 15_00, "2026-11": 25_00 }, "C1");
});

Deno.test("C1b casamento tolera 2 centavos e não 3", () => {
  const b = [{ data: "2026-11-03", centavos: 40_02 }];
  assertEquals(porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, b)), { "2026-11": 40_02 }, "C1b-2c");
  assertEquals(
    porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [{ data: "2026-11-03", centavos: 40_03 }])),
    "fora:baixa_nao_casa",
    "C1b-3c",
  );
});

Deno.test("C2 parcial sem data confiável NÃO entra (motivo contado, nunca venc/emissão/hoje)", () => {
  assertEquals(porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [])), "fora:sem_baixa_datada", "C2a");
  assertEquals(
    porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: null }, [{ data: "2026-11-03", centavos: 40_00 }])),
    "fora:pago_nao_atestado",
    "C2b",
  );
  assertEquals(
    porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [{ data: "2026-11-03", centavos: 30_00 }])),
    "fora:baixa_nao_casa",
    "C2c",
  );
});

const LIQ = { status: "RECEBIDO", documentoCentavos: 100_00, pagoAtestadoCentavos: 0 };

Deno.test("C3 liquidação posterior: mês final só pelo RESTANTE e a soma = documento", () => {
  const baixas = [
    { data: "2026-10-31", centavos: 15_00 },
    { data: "2026-11-03", centavos: 25_00 },
    { data: "2026-12-01", centavos: 62_00 }, // juros: a baixa final passa do restante
  ];
  // Enquanto parcial (out/nov), entrou 15 em out e 25 em nov (C1). Liquidado:
  const p = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 102_00 }, baixas);
  assertEquals(porMes(p), { "2026-10": 15_00, "2026-11": 25_00, "2026-12": 60_00 }, "C3");
  // A mesma parte de out/nov tem o MESMO valor nos dois estados ⇒ out/nov congelados não divergem.
  const antes = planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, baixas.slice(0, 2));
  assertEquals(porMes(antes), { "2026-10": 15_00, "2026-11": 25_00 }, "C3-parcial");
});

Deno.test("C3b duas baixas no MESMO mês: mês recebe o documento (sem mudança de valor)", () => {
  const p = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-11-03", centavos: 40_00 },
    { data: "2026-11-20", centavos: 60_00 },
  ]);
  assertEquals(porMes(p), { "2026-11": 100_00 }, "C3b");
});

Deno.test("C4 outros status ou 1 baixa: comportamento de antes", () => {
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [{ data: "2026-11-03", centavos: 100_00 }])), "titulo:null", "C4-1baixa");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, status: "PARCIAL", liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-10-03", centavos: 40_00 }, { data: "2026-11-03", centavos: 60_00 },
  ])), "titulo:null", "C4-PARCIAL-nativo");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, status: "PAGO", liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-10-03", centavos: 40_00 }, { data: "2026-11-03", centavos: 60_00 },
  ])), { "2026-10": 40_00, "2026-11": 60_00 }, "C4-PAGO-cp");
});

Deno.test("C5 degradações do liquidado voltam ao comportamento de antes, com motivo", () => {
  const dupla = [{ data: "2026-09-30", centavos: 92_20 }, { data: "2026-10-23", centavos: 92_20 }];
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 92_20 }, dupla)), "titulo:baixas_excedem_liquido", "C5-fantasma");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: null }, dupla)), "titulo:liquido_ausente", "C5-sem-liquido");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 300_00 }, [
    { data: "2026-09-30", centavos: 100_00 }, { data: "2026-10-23", centavos: 5_00 },
  ])), "titulo:anteriores_cobrem_documento", "C5-anteriores");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, documentoCentavos: null, liquidoVigenteCentavos: 100_00 }, dupla)), "titulo:documento_ausente", "C5-doc");
});

// ─── Leitura ───
type Linha = Record<string, unknown>;
function bancoMemoria(tabelas: Record<string, Linha[]>) {
  let seq = 0;
  for (const linhas of Object.values(tabelas)) for (const l of linhas) l.id ??= `id-${String(seq++).padStart(6, "0")}`;
  const consultas: string[] = [];
  const db: BancoTitulos = {
    from<T>(tabela: string): QueryTitulos<T> {
      const filtros: Array<(l: Linha) => boolean> = [];
      let limite = Infinity;
      const desc: string[] = [tabela];
      const q: QueryTitulos<T> = {
        select: () => q,
        eq: (c, v) => (desc.push(`${c}=${v}`), filtros.push((l) => l[c] === v), q),
        neq: (c, v) => (filtros.push((l) => l[c] !== v), q),
        in: (c, vs) => (desc.push(`${c} in ${vs.length}`), filtros.push((l) => vs.includes(l[c])), q),
        gte: (c, v) => (filtros.push((l) => l[c] != null && (l[c] as never) >= (v as never)), q),
        lt: (c, v) => (filtros.push((l) => l[c] != null && (l[c] as never) < (v as never)), q),
        gt: (c, v) => (filtros.push((l) => l[c] != null && (l[c] as never) > (v as never)), q),
        or: () => { throw new Error("or não usado aqui"); },
        order: () => q,
        limit: (n) => ((limite = n), q),
        then: (ok, err) => {
          consultas.push(desc.join(" "));
          const data = (tabelas[tabela] ?? []).filter((l) => filtros.every((f) => f(l)))
            .sort((a, b) => String(a.id).localeCompare(String(b.id))).slice(0, limite);
          return Promise.resolve({ data: data as unknown as T[], error: null }).then(ok, err);
        },
      };
      return q;
    },
  };
  return { db, consultas };
}

const SEL = "valor_documento, valor_recebido, status_titulo, omie_codigo_lancamento";
const P = { lado: "CR" as const, company: "oben", inicioMes: "2026-11-01", fimMes: "2026-12-01", select: SEL, statuses: ["RECEBIDO", "PARCIAL", "LIQUIDADO"] };
const cc = (cod: number, nb: number, data: string, valor: number, extra: Linha = {}) => ({
  company: "oben", categoria_descricao: "CONTA_CORRENTE_REC", tipo: "E", omie_codigo_lancamento: cod,
  omie_ncodbaixa: nb, data_movimento: data, valor, ausente_omie_desde: null, ...extra,
});

Deno.test("C6 leitura: universo = títulos do mês ∪ baixas do mês ∪ parciais; ausente ignorada", async () => {
  const { db } = bancoMemoria({
    fin_contas_receber: [
      { company: "oben", omie_codigo_lancamento: 1, status_titulo: "PAGTO PARCIAL", valor_documento: 100, valor_recebido: 40 },
      { company: "oben", omie_codigo_lancamento: 2, status_titulo: "RECEBIDO", valor_documento: 100, valor_recebido: 0 },
      { company: "oben", omie_codigo_lancamento: 3, status_titulo: "RECEBIDO", valor_documento: 50, valor_recebido: 0 },
      { company: "colacor", omie_codigo_lancamento: 9, status_titulo: "PAGTO PARCIAL", valor_documento: 100, valor_recebido: 40 },
    ],
    fin_movimentacoes: [
      cc(1, 11, "2026-11-10", 40),
      cc(2, 21, "2026-10-05", 30), cc(2, 22, "2026-12-01", 70), // título 2: nenhuma baixa em nov
      cc(3, 31, "2026-11-15", 50),
      cc(3, 32, "2026-11-16", 50, { ausente_omie_desde: "2026-11-20T00:00:00Z" }), // cancelada
      { company: "oben", categoria_descricao: "CONTA_A_RECEBER", tipo: "E", omie_codigo_lancamento: 2, resumo_val_liquido: 100, resumo_lido_em: "2026-12-01T10:00:00Z" },
    ],
  });
  // Título 2 veio pela leitura de antes (baixa derivada em dez? não — aqui pelo venc em nov).
  const r = await carregarCaixaPorBaixa(db, { ...P, titulosDoMes: [{ omie_codigo_lancamento: 2, status_titulo: "RECEBIDO", valor_documento: 100, valor_recebido: 0 }] });
  assertEquals(r.titulosExtras.map((t) => t.omie_codigo_lancamento).sort(), [1, 3], "extras");
  assertEquals(porMes(r.planos.get(1)!), { "2026-11": 40_00 }, "parcial");
  assertEquals(porMes(r.planos.get(2)!), { "2026-10": 30_00, "2026-12": 70_00 }, "liquidado: nada em nov");
  assertEquals(porMes(r.planos.get(3)!), "titulo:null", "ausente não conta como 2ª baixa");
  assertEquals(r.planos.has(9), false, "outra empresa fora");
});

Deno.test("C6b leitura: nCodBaixa repetido ou baixa sem data LANÇA (não grava DRE)", async () => {
  for (const [nome, linhas] of [
    ["repetido", [cc(1, 11, "2026-11-10", 20), cc(1, 11, "2026-11-11", 20)]],
    ["sem-data", [cc(1, 11, "2026-11-10", 20), cc(1, 12, null as unknown as string, 20)]],
  ] as const) {
    const { db } = bancoMemoria({
      fin_contas_receber: [{ company: "oben", omie_codigo_lancamento: 1, status_titulo: "PAGTO PARCIAL", valor_documento: 100, valor_recebido: 40 }],
      fin_movimentacoes: linhas.map((l) => ({ ...l })),
    });
    let pego: unknown = null;
    try { await carregarCaixaPorBaixa(db, { ...P, titulosDoMes: [] }); } catch (e) { pego = e; }
    if (!(pego instanceof LeituraCaixaPorBaixaMalformada)) throw new Error(`${nome}: esperava LeituraCaixaPorBaixaMalformada, veio ${pego}`);
    const msg = (pego as Error).message;
    if (nome === "repetido" && !msg.includes("nCodBaixa repetido")) throw new Error(`repetido: ramo errado: ${msg}`);
    if (nome === "sem-data" && !msg.includes("baixa sem data/valor")) throw new Error(`sem-data: ramo errado: ${msg}`);
  }
});

Deno.test("C7 decisão por título no mês: parcial nunca pelo título; liquidado por baixa só no mês dele", () => {
  const plano = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-10-03", centavos: 40_00 }, { data: "2026-12-01", centavos: 60_00 },
  ]);
  assertEquals(decidirCaixaDoTitulo(plano, "RECEBIDO", "2026-10"), { acao: "por_baixa", centavos: 40_00 }, "out");
  assertEquals(decidirCaixaDoTitulo(plano, "RECEBIDO", "2026-11"), { acao: "pular", motivoFora: null }, "nov: nada");
  assertEquals(decidirCaixaDoTitulo(plano, "RECEBIDO", "2026-12"), { acao: "por_baixa", centavos: 60_00 }, "dez: restante");
  assertEquals(decidirCaixaDoTitulo(undefined, "PAGTO PARCIAL", "2026-11"), { acao: "pular", motivoFora: null }, "parcial sem plano");
  assertEquals(decidirCaixaDoTitulo({ modo: "fora", motivo: "sem_baixa_datada" }, "PAGTO PARCIAL", "2026-11"), { acao: "pular", motivoFora: "sem_baixa_datada" }, "parcial fora");
  assertEquals(decidirCaixaDoTitulo(undefined, "RECEBIDO", "2026-11"), { acao: "titulo", motivo: null }, "sem plano: antes");
  assertEquals(decidirCaixaDoTitulo({ modo: "titulo", motivo: "baixas_excedem_liquido" }, "RECEBIDO", "2026-11"), { acao: "titulo", motivo: "baixas_excedem_liquido" }, "degradado: antes");
});
