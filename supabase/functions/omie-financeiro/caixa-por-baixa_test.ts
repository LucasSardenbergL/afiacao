// DRE caixa por baixa (v1.25). Casos que mordem:
//   C1 parcial com baixa datada e casada → entra no mês DA BAIXA (não no venc, não hoje);
//   C2 parcial sem baixa datada / pago não atestado / soma que não casa → NÃO entra (contado);
//   C3 liquidação posterior → o mês final recebe só o RESTANTE; a soma dos meses = documento;
//   C4 outros status/1 baixa → comportamento de antes (`titulo`, motivo null);
//   C3f quitação em mês posterior (resto fora do caixa) não dobra a parcial;
//   C5 degradação (fantasma, sem líquido, anteriores ≥ documento) nunca devolve o documento cheio;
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
function porMes(p: PlanoCaixa): Record<string, number | string> | string {
  if (p.modo === "titulo") return "titulo";
  if (p.modo === "fora") return `fora:${p.motivo}`;
  const o: Record<string, number | string> = Object.fromEntries([...p.porMes.entries()].sort());
  if (p.ressalva) o.ressalva = p.ressalva;
  return o;
}
/** Soma, por mês, do que cada estado do título pôs no caixa — o mês congela no 1º estado em que foi calculado. */
function somaTotal(p: PlanoCaixa): number {
  return p.modo === "por_baixa" ? [...p.porMes.values()].reduce((a, b) => a + b, 0) : NaN;
}

const PARCIAL = { status: "PAGTO PARCIAL", documentoCentavos: 100_00, liquidoVigenteCentavos: null };

Deno.test("C1 parcial com baixas datadas que casam com o pago atestado: cada baixa no mês dela", () => {
  const p = planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [
    { data: "2026-10-31", centavos: 15_00 },
    { data: "2026-11-03", centavos: 25_00 },
  ]);
  assertEquals(porMes(p), { "2026-10": 15_00, "2026-11": 25_00 }, "C1");
});

Deno.test("C1b soma acima do pago: tolera 2 centavos, 3 é fantasma e fica FORA", () => {
  assertEquals(porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [{ data: "2026-11-03", centavos: 40_02 }])), { "2026-11": 40_02 }, "C1b-2c");
  assertEquals(
    porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [{ data: "2026-11-03", centavos: 40_03 }])),
    "fora:baixa_excede_pago",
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
});

Deno.test("C2c parcial com soma MENOR que o pago: entram só as baixas datadas, com ressalva", () => {
  assertEquals(
    porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, [{ data: "2026-11-03", centavos: 30_00 }])),
    { "2026-11": 30_00, ressalva: "parcial_baixa_faltando" },
    "C2c",
  );
});

const LIQ = { status: "RECEBIDO", documentoCentavos: 100_00, pagoAtestadoCentavos: 0, liquidadoVigente: true };

Deno.test("C3 liquidação posterior: mês final só pelo RESTANTE e a soma = documento", () => {
  const baixas = [
    { data: "2026-10-31", centavos: 15_00 },
    { data: "2026-11-03", centavos: 25_00 },
    { data: "2026-12-01", centavos: 62_00 }, // juros: a baixa final passa do restante
  ];
  const p = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 102_00 }, baixas);
  assertEquals(porMes(p), { "2026-10": 15_00, "2026-11": 25_00, "2026-12": 60_00 }, "C3");
  assertEquals(somaTotal(p), 100_00, "C3-total");
  // A parte de out/nov tem o MESMO valor enquanto parcial ⇒ out/nov congelados não divergem.
  const antes = planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 40_00 }, baixas.slice(0, 2));
  assertEquals(porMes(antes), { "2026-10": 15_00, "2026-11": 25_00 }, "C3-parcial");
});

Deno.test("C3b duas baixas no MESMO mês, conciliado: o mês recebe o documento", () => {
  const p = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-11-03", centavos: 40_00 },
    { data: "2026-11-20", centavos: 60_00 },
  ]);
  assertEquals(porMes(p), { "2026-11": 100_00 }, "C3b");
});

Deno.test("C3c transição com a baixa final ainda não lida: nenhum mês congela inflado", () => {
  // Out: parcial 40. Status já RECEBIDO em nov, mas a CC da baixa final (dez) ainda não chegou.
  const out = { data: "2026-10-10", centavos: 40_00 };
  const nov = { data: "2026-11-10", centavos: 20_00 };
  const semFinal = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [out, nov]);
  // nov NÃO recebe documento − anteriores (60): só a baixa observada dele (20), com ressalva.
  assertEquals(porMes(semFinal), { "2026-10": 40_00, "2026-11": 20_00, ressalva: "liquidacao_nao_conciliada" }, "C3c-sem-final");
  const comFinal = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [out, nov, { data: "2026-12-02", centavos: 40_00 }]);
  assertEquals(porMes(comFinal), { "2026-10": 40_00, "2026-11": 20_00, "2026-12": 40_00 }, "C3c-com-final");
  // nov congelado com 20 + dez 40 + out 40 = documento: sem dupla contagem.
  assertEquals(semFinal.modo === "por_baixa" && semFinal.porMes.get("2026-11"), comFinal.modo === "por_baixa" && comFinal.porMes.get("2026-11"), "C3c-nov-estavel");
});

Deno.test("C3d ótica do título tão defasada quanto a CC: soma = líquido mas não liquidado ⇒ sem restante", () => {
  // Parciais 40 (out) + 20 (nov); status já RECEBIDO; nem CC nem ótica da baixa de dez chegaram.
  const b = [{ data: "2026-10-10", centavos: 40_00 }, { data: "2026-11-10", centavos: 20_00 }];
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 60_00, liquidadoVigente: false }, b)),
    { "2026-10": 40_00, "2026-11": 20_00, ressalva: "liquidacao_nao_conciliada" }, "C3d");
});

Deno.test("C3e 1 baixa NÃO conciliada (parcial cuja final não chegou) ⇒ por baixa, nunca documento cheio", () => {
  const b = [{ data: "2026-11-20", centavos: 40_00 }];
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 40_00, liquidadoVigente: false }, b)),
    { "2026-11": 40_00, ressalva: "liquidacao_nao_conciliada" }, "C3e-otica-defasada");
  // Ótica LIQUIDADA com soma < líquido: o que falta é baixa sem identidade (caso real: CP oben PAGO com
  // 1 baixa identificada de 31,7%) — caminho de antes, documento inteiro, nunca só o observado.
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, b)), "titulo", "C3e-otica-liquidada");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 98_00 }, [{ data: "2026-09-29", centavos: 31_70 }])), "titulo", "C3e-baixa-sem-identidade");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: null, liquidadoVigente: null }, b)),
    { "2026-11": 40_00, ressalva: "liquidacao_nao_conciliada" }, "C3e-sem-otica");
});

Deno.test("C3f 1 baixa + ótica liquidada com quitação em mês POSTERIOR: baixa no mês dela, resto no da quitação", () => {
  // Parcial bancária de 43 em nov/2025 (já entrou e congelou); resto quitado em mar/2026 por COMP/sem nCodBaixa.
  const b = [{ data: "2025-11-20", centavos: 43_00 }];
  const p = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00, dataBaixaDerivada: "2026-03-10" }, b);
  assertEquals(porMes(p), { "2025-11": 43_00, "2026-03": 57_00, ressalva: "resto_quitado_fora_do_caixa" }, "C3f");
  assertEquals(somaTotal(p), 100_00, "C3f-total");
  // Enquanto parcial, nov recebeu os MESMOS 43 ⇒ o mês congelado não diverge.
  assertEquals(porMes(planejarCaixaTitulo({ ...PARCIAL, pagoAtestadoCentavos: 43_00 }, b)), { "2025-11": 43_00 }, "C3f-parcial");
  // Data derivada no MESMO mês, ou antes (CC +1 dia útil na virada): caminho de antes.
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00, dataBaixaDerivada: "2025-11-25" }, b)), "titulo", "C3f-mesmo-mes");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00, dataBaixaDerivada: "2025-10-31" }, b)), "titulo", "C3f-antes");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00, dataBaixaDerivada: null }, b)), "titulo", "C3f-sem-derivada");
  // Baixa maior que o documento (juros): o resto não fica negativo.
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 106_00, dataBaixaDerivada: "2026-03-10" }, [{ data: "2025-11-20", centavos: 106_00 }])),
    { "2025-11": 100_00, "2026-03": 0, ressalva: "resto_quitado_fora_do_caixa" }, "C3f-juros");
});

Deno.test("C4 outros status ou 1 baixa: comportamento de antes", () => {
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 100_00 }, [{ data: "2026-11-03", centavos: 100_00 }])), "titulo", "C4-1baixa-conciliada");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: null }, [])), "titulo", "C4-sem-baixa");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, status: "PARCIAL", liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-10-03", centavos: 40_00 }, { data: "2026-11-03", centavos: 60_00 },
  ])), "titulo", "C4-PARCIAL-nativo");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, status: "PAGO", liquidoVigenteCentavos: 100_00 }, [
    { data: "2026-10-03", centavos: 40_00 }, { data: "2026-11-03", centavos: 60_00 },
  ])), { "2026-10": 40_00, "2026-11": 60_00 }, "C4-PAGO-cp");
});

Deno.test("C5 degradação do liquidado NUNCA devolve o documento cheio depois de baixa anterior", () => {
  // Fantasma: 2 baixas de 92,20 com líquido 92,20 (caso real oben CP). Total limitado ao documento.
  const dupla = [{ data: "2026-09-30", centavos: 92_20 }, { data: "2026-10-23", centavos: 92_20 }];
  const f = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 92_20 }, dupla);
  assertEquals(porMes(f), { "2026-09": 92_20, "2026-10": 7_80, ressalva: "liquidacao_nao_conciliada" }, "C5-fantasma");
  assertEquals(somaTotal(f) <= 100_00, true, "C5-teto");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: null }, dupla)), { "2026-09": 92_20, "2026-10": 7_80, ressalva: "liquidacao_nao_conciliada" }, "C5-sem-liquido");
  // Anteriores já cobrem o documento (juros): o mês final recebe 0, não 100.
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 105_00 }, [
    { data: "2026-09-30", centavos: 60_00 }, { data: "2026-10-23", centavos: 40_00 }, { data: "2026-12-01", centavos: 5_00 },
  ])), { "2026-09": 60_00, "2026-10": 40_00, "2026-12": 0, ressalva: "anteriores_cobrem_documento" }, "C5-anteriores");
  // Anteriores PASSAM do documento (juros): teto acumulado = documento, mês final 0, nunca negativo.
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 110_00 }, [
    { data: "2026-09-30", centavos: 60_00 }, { data: "2026-10-23", centavos: 45_00 }, { data: "2026-12-01", centavos: 5_00 },
  ])), { "2026-09": 60_00, "2026-10": 40_00, "2026-12": 0, ressalva: "anteriores_cobrem_documento" }, "C5-anteriores-acima");
  assertEquals(porMes(planejarCaixaTitulo({ ...LIQ, documentoCentavos: null, liquidoVigenteCentavos: 100_00 }, dupla)),
    { "2026-09": 92_20, "2026-10": 92_20, ressalva: "documento_ausente" }, "C5-doc");
  // Dois fantasmas anteriores: o acumulado não passa do documento.
  const dois = planejarCaixaTitulo({ ...LIQ, liquidoVigenteCentavos: 92_20, liquidadoVigente: false }, [
    { data: "2026-08-30", centavos: 92_20 }, { data: "2026-09-30", centavos: 92_20 }, { data: "2026-10-23", centavos: 92_20 },
  ]);
  assertEquals(somaTotal(dois), 100_00, "C5-teto-acumulado");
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
const P = { lado: "CR" as const, company: "oben", inicioMes: "2026-11-01", fimMes: "2026-12-01", select: SEL, baixaDerivada: new Map<number, string>(), statuses: ["RECEBIDO", "PARCIAL", "LIQUIDADO"] };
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
      // RUÍDO do título 1 — cada linha só fica fora por UM filtro da leitura; com qualquer um removido a
      // soma passa do pago atestado (40) e o título 1 vira "fora" (ou a leitura lança).
      cc(1, 91, "2026-11-11", 20, { tipo: "S" }),
      cc(1, 92, "2026-11-11", 20, { categoria_descricao: "CONTA_CORRENTE_PAG" }),
      cc(1, 93, "2026-11-11", 20, { company: "colacor" }),
      cc(1, 94, "2026-11-11", 0), // linha de inclusão (valor 0)
      cc(1, null as unknown as number, "2026-11-11", 20), // sem nCodBaixa
      cc(2, 21, "2026-10-05", 30), cc(2, 22, "2026-12-01", 70), // título 2: nenhuma baixa em nov
      cc(3, 31, "2026-11-15", 50),
      cc(3, 32, "2026-11-16", 50, { ausente_omie_desde: "2026-11-20T00:00:00Z" }), // cancelada
      { company: "oben", categoria_descricao: "CONTA_A_RECEBER", tipo: "E", omie_codigo_lancamento: 2, resumo_val_liquido: 100, resumo_liquidado: true, resumo_lido_em: "2026-12-01T10:00:00Z" },
      // versão MAIS VELHA da ótica (não liquidada): a última relida é a que vale.
      { company: "oben", categoria_descricao: "CONTA_A_RECEBER", tipo: "E", omie_codigo_lancamento: 2, resumo_val_liquido: 30, resumo_liquidado: false, resumo_lido_em: "2026-10-06T10:00:00Z" },
      { company: "oben", categoria_descricao: "CONTA_A_RECEBER", tipo: "E", omie_codigo_lancamento: 3, resumo_val_liquido: 50, resumo_liquidado: true, resumo_lido_em: "2026-11-16T10:00:00Z" },
    ],
  });
  // Título 2 veio pela leitura de antes (baixa derivada em dez? não — aqui pelo venc em nov).
  const r = await carregarCaixaPorBaixa(db, { ...P, titulosDoMes: [{ omie_codigo_lancamento: 2, status_titulo: "RECEBIDO", valor_documento: 100, valor_recebido: 0 }] });
  assertEquals(r.titulosExtras.map((t) => t.omie_codigo_lancamento).sort(), [1, 3], "extras");
  assertEquals(porMes(r.planos.get(1)!), { "2026-11": 40_00 }, "parcial");
  assertEquals(porMes(r.planos.get(2)!), { "2026-10": 30_00, "2026-12": 70_00 }, "liquidado: nada em nov");
  assertEquals(porMes(r.planos.get(3)!), "titulo", "ausente não conta como 2ª baixa: 1 baixa conciliada → antes");
  assertEquals(r.planos.has(9), false, "outra empresa fora");
});

Deno.test("C6c leitura: a data derivada do MAPA chega ao planejador, pela chave do próprio título (v1.28)", async () => {
  // Título 5: 1 baixa bancária em nov (30 de 80) + ótica liquidada; quitação derivada em dez (resto fora do caixa).
  // Título 6: mesmo desenho, mas a derivada é do mesmo mês ⇒ caminho de antes. Se a leitura não repassar o
  // mapa (null) ou trocar a chave, o título 5 vira "titulo" e o documento cheio volta a cair em dez (a dobra da v1.27).
  const { db } = bancoMemoria({
    fin_contas_receber: [],
    fin_movimentacoes: [
      cc(5, 51, "2026-11-12", 30), cc(6, 61, "2026-11-13", 80),
      { company: "oben", categoria_descricao: "CONTA_A_RECEBER", tipo: "E", omie_codigo_lancamento: 5, resumo_val_liquido: 80, resumo_liquidado: true, resumo_lido_em: "2026-12-02T10:00:00Z" },
      { company: "oben", categoria_descricao: "CONTA_A_RECEBER", tipo: "E", omie_codigo_lancamento: 6, resumo_val_liquido: 80, resumo_liquidado: true, resumo_lido_em: "2026-12-02T10:00:00Z" },
    ],
  });
  const baixaDerivada = new Map<number, string>([[5, "2026-12-03"], [6, "2026-11-20"]]);
  const r = await carregarCaixaPorBaixa(db, {
    ...P, baixaDerivada,
    titulosDoMes: [
      { omie_codigo_lancamento: 5, status_titulo: "RECEBIDO", valor_documento: 80, valor_recebido: 0 },
      { omie_codigo_lancamento: 6, status_titulo: "RECEBIDO", valor_documento: 80, valor_recebido: 0 },
    ],
  });
  assertEquals(porMes(r.planos.get(5)!), { "2026-11": 30_00, "2026-12": 50_00, ressalva: "resto_quitado_fora_do_caixa" }, "C6c-derivada-repassada");
  assertEquals(porMes(r.planos.get(6)!), "titulo", "C6c-chave-do-proprio-titulo");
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
  assertEquals(decidirCaixaDoTitulo(plano, "RECEBIDO", "2026-10"), { acao: "por_baixa", centavos: 40_00, ressalva: null }, "out");
  assertEquals(decidirCaixaDoTitulo(plano, "RECEBIDO", "2026-11"), { acao: "pular", motivoFora: null }, "nov: nada");
  assertEquals(decidirCaixaDoTitulo(plano, "RECEBIDO", "2026-12"), { acao: "por_baixa", centavos: 60_00, ressalva: null }, "dez: restante");
  assertEquals(decidirCaixaDoTitulo(undefined, "PAGTO PARCIAL", "2026-11"), { acao: "pular", motivoFora: null }, "parcial sem plano");
  assertEquals(decidirCaixaDoTitulo({ modo: "fora", motivo: "sem_baixa_datada" }, "PAGTO PARCIAL", "2026-11"), { acao: "pular", motivoFora: "sem_baixa_datada" }, "parcial fora");
  assertEquals(decidirCaixaDoTitulo(undefined, "RECEBIDO", "2026-11"), { acao: "titulo" }, "sem plano: antes");
  assertEquals(decidirCaixaDoTitulo({ modo: "titulo" }, "RECEBIDO", "2026-11"), { acao: "titulo" }, "1 baixa: antes");
});
