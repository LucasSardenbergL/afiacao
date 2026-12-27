// Mês fechado não é recalculado; reaberto e aberto são. O banco falso guarda fechamentos, mapa e snapshots, e recusa a
// gravação com a MESMA mensagem do gatilho (db/test-fin-mes-fechado-resultado.sh prova o gatilho de verdade).
import { DreMesFechado, type DrePulado, ehTravaMesFechado, lerTrava, recalcularMeses } from "./mes-fechado.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}
async function mensagemAoLancar(f: () => Promise<unknown>): Promise<string> {
  try {
    await f();
  } catch (e) {
    return (e as Error).message;
  }
  throw new Error("devia ter lançado");
}

const PULADO = (por: string): DrePulado => ({ recalculado: false, motivo: "mes_fechado", travado_por: por });

/** Mundo: categoria 1.01 → linha do DRE; `fechados` = "empresa-mês". */
function mundo(fechados: string[]) {
  const m = {
    fechados: new Set(fechados),
    linha: "cmv",
    snapshots: new Map<string, string>(),
    calculos: 0,
    aoCalcular: (_chave: string) => {},
  };
  const rodar = (meses: number[], empresas = ["oben"], regimes = ["caixa"]) =>
    recalcularMeses({
      empresas, ano: 2026, meses, regimes,
      travadoPor: (co, ano, mes) => Promise.resolve(m.fechados.has(`${co}-${mes}`) ? `${ano}-0${mes}` : null),
      calcular: (co, _ano, mes, reg) => {
        m.calculos++;
        const linha = m.linha;
        m.aoCalcular(`${co}-${mes}`);
        if (m.fechados.has(`${co}-${mes}`)) {
          return Promise.reject(new DreMesFechado(`DRE_MES_FECHADO: o resultado de 0${mes}/2026 da empresa ${co} está travado pelo fechamento de 2026-0${mes}. Reabra o mês para recalcular.`));
        }
        m.snapshots.set(`${co}-${mes}-${reg}`, linha);
        return Promise.resolve(linha);
      },
    });
  return { m, rodar };
}

Deno.test("mês fechado não recalcula: nem calcula, nem muda o snapshot, e a resposta diz", async () => {
  const { m, rodar } = mundo(["oben-3"]);
  m.snapshots.set("oben-3-caixa", "cmv");
  m.linha = "despesas_operacionais"; // mudaram a categoria depois de fechar
  const { porEmpresa, pulados } = await rodar([3]);
  assertEquals(m.calculos, 0);
  assertEquals(m.snapshots.get("oben-3-caixa"), "cmv");
  assertEquals(porEmpresa, { oben: { "3": { caixa: PULADO("2026-03") } } });
  assertEquals(pulados, [{ company: "oben", ano: 2026, mes: 3, regime: "caixa", ...PULADO("2026-03") }]);
});

Deno.test("mês aberto usa a categoria nova, no mesmo lote em que o fechado fica como está", async () => {
  const { m, rodar } = mundo(["oben-3"]);
  m.snapshots.set("oben-3-caixa", "cmv").set("oben-4-caixa", "cmv");
  m.linha = "despesas_operacionais";
  const { porEmpresa } = await rodar([3, 4]);
  assertEquals(porEmpresa.oben["4"].caixa, "despesas_operacionais");
  assertEquals([m.snapshots.get("oben-3-caixa"), m.snapshots.get("oben-4-caixa")], ["cmv", "despesas_operacionais"]);
});

Deno.test("mês reaberto volta a recalcular", async () => {
  const { m, rodar } = mundo(["oben-3"]);
  await rodar([3]);
  m.fechados.delete("oben-3");
  const { porEmpresa, pulados } = await rodar([3]);
  assertEquals(porEmpresa.oben["3"].caixa, "cmv");
  assertEquals(pulados, []);
});

Deno.test("fechado não derruba o lote: as outras empresas, meses e regimes são calculados", async () => {
  const { m, rodar } = mundo(["oben-1"]);
  const { pulados } = await rodar([1, 2], ["oben", "colacor"], ["caixa", "competencia"]);
  assertEquals(m.calculos, 6);
  assertEquals(pulados.map((p) => `${p.company}-${p.mes}-${p.regime}`), ["oben-1-caixa", "oben-1-competencia"]);
});

Deno.test("aprovado no meio do cálculo: a recusa do banco vira pulado e o lote segue", async () => {
  const { m, rodar } = mundo([]);
  m.aoCalcular = (chave) => {
    if (chave === "oben-1") m.fechados.add("oben-1");
  };
  const { porEmpresa } = await rodar([1, 2]);
  assertEquals(porEmpresa, { oben: { "1": { caixa: PULADO("2026-01") }, "2": { caixa: "cmv" } } });
});

Deno.test("outro erro do cálculo continua derrubando: não vira 'mês fechado'", async () => {
  const msg = await mensagemAoLancar(() =>
    recalcularMeses({
      empresas: ["oben"], ano: 2026, meses: [1], regimes: ["caixa"],
      travadoPor: () => Promise.resolve(null),
      calcular: () => Promise.reject(new Error("timeout")),
    })
  );
  assertEquals(msg, "timeout");
});

Deno.test("ehTravaMesFechado: só o código E o prefixo desta trava", () => {
  assertEquals(ehTravaMesFechado({ code: "P0001", message: "DRE_MES_FECHADO: x" }), true);
  assertEquals(ehTravaMesFechado({ code: "P0001", message: "PERIOD_LOCKED: x" }), false);
  assertEquals(ehTravaMesFechado({ code: "57014", message: "DRE_MES_FECHADO: x" }), false);
});

Deno.test("lerTrava: aberto, fechado, falha e resposta fora do contrato", async () => {
  const db = (data: unknown, error: { message: string } | null = null) => ({ rpc: () => Promise.resolve({ data, error }) });
  assertEquals(await lerTrava(db(null), "oben", 2026, 3), null);
  assertEquals(await lerTrava(db("2026-12-01"), "oben", 2026, 3), "2026-12");
  // Não saber NÃO é "aberto": recalcular às cegas é o que a regra proíbe.
  assertEquals((await mensagemAoLancar(() => lerTrava(db(null, { message: "57014" }), "oben", 2026, 3))).includes("Não consegui conferir"), true);
  assertEquals((await mensagemAoLancar(() => lerTrava(db(undefined), "oben", 2026, 3))).includes("fora do contrato"), true);
});

Deno.test("fiação: calcular_dre e calcular_dre_year só chegam ao calcularDRE pelo laço que confere o mês", async () => {
  const src = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  // A definição e a chamada única, dentro de recalcularMeses. Uma terceira seria um caminho sem a conferência.
  assertEquals(src.match(/\bcalcularDRE\(/g)?.length, 2);
  assertEquals(src.match(/await recalcular\(/g)?.length, 2);
  assertEquals(src.includes("if (error && ehTravaMesFechado(error)) throw new DreMesFechado(error.message);"), true);
});
