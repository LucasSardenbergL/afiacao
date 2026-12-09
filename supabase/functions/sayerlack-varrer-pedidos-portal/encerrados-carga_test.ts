// asserts locais em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assertEquals(atual: unknown, esperado: unknown) {
  const a = JSON.stringify(atual), e = JSON.stringify(esperado);
  if (a !== e) throw new Error(`esperado ${e}, veio ${a}`);
}
/** Exige REJEIÇÃO com a marca do ramo na mensagem — não "lançou algo". */
async function assertRejects(fn: () => Promise<unknown>, marca: string) {
  let msg: string | null = null;
  try { await fn(); } catch (e) { msg = e instanceof Error ? e.message : String(e); }
  if (msg === null) throw new Error(`esperava rejeição com "${marca}", não rejeitou`);
  if (!msg.includes(marca)) throw new Error(`rejeitou sem a marca "${marca}": ${msg}`);
}
import { carregarEncerrados, type ConsultaLeitura, type DbLeitura, provaDaPublicacao } from "./encerrados-carga.ts";

// Dublê do supabase-js: cada `from()` grava a cadeia de chamadas; `range`/`maybeSingle` respondem pelo `responder`.
type Chamada = [string, unknown[]];
interface Consulta { tabela: string; chamadas: Chamada[] }
function dubleDb(responder: (c: Consulta) => { data: unknown; error: { message: string } | null }) {
  const consultas: Consulta[] = [];
  const db: DbLeitura = {
    from(tabela: string) {
      const c: Consulta = { tabela, chamadas: [] };
      consultas.push(c);
      const q: ConsultaLeitura = {
        select: (...a) => (c.chamadas.push(["select", a]), q),
        eq: (...a) => (c.chamadas.push(["eq", a]), q),
        in: (...a) => (c.chamadas.push(["in", a]), q),
        not: (...a) => (c.chamadas.push(["not", a]), q),
        lt: (...a) => (c.chamadas.push(["lt", a]), q),
        order: (...a) => (c.chamadas.push(["order", a]), q),
        range: (...a) => {
          c.chamadas.push(["range", a]);
          // só a 1ª página tem linhas: o fetchAll para na página curta
          const r = (a[0] as number) === 0 ? responder(c) : { data: [], error: null };
          return Promise.resolve(r as { data: unknown[] | null; error: null });
        },
        maybeSingle: () => Promise.resolve(responder(c)),
      };
      return q;
    },
  };
  return { db, consultas };
}

const AGORA = Date.parse("2026-12-08T12:00:00Z");
const PUB = { seq: 261, status: "publicado", habilitado: true, publicado_em: "2026-12-08T02:18:49Z" };
const PO = {
  omie_codigo_pedido: 12215604475, fornecedor_codigo_omie: 2400000123, t1_data_pedido: "2026-11-20T14:06:00-03:00",
  encerrado_omie_em: "2026-12-08T02:18:49Z", t2_data_faturamento: null, t4_data_recebimento: null, nfe_numero: null,
};
const ehOrfas = (c: Consulta) => c.chamadas.some(([m]) => m === "lt");

function cenario(orfas: unknown[], pub: unknown = PUB) {
  return dubleDb((c) => {
    if (c.tabela === "reposicao_encerrados_omie_publicacao") return { data: pub, error: null };
    if (c.tabela === "purchase_orders_tracking") return { data: ehOrfas(c) ? orfas : [PO], error: null };
    return { data: null, error: { message: `tabela inesperada ${c.tabela}` } };
  });
}

Deno.test("carga de encerrados: consulta as órfãs por omie_codigo_pedido < 0 e pelo fornecedor dos POs", async () => {
  const { db, consultas } = cenario([]);
  const r = await carregarEncerrados(db, ["12215604475"], AGORA);
  assertEquals([...r.encerrados], ["12215604475"]);
  assertEquals(r.prova, { seq: 261, publicado_em: "2026-12-08T02:18:49Z" });
  const espelho = consultas.find((c) => c.tabela === "purchase_orders_tracking" && !ehOrfas(c))!;
  assertEquals(espelho.chamadas.filter(([m]) => m === "in"), [["in", ["omie_codigo_pedido", ["12215604475"]]]]);
  assertEquals(espelho.chamadas.filter(([m]) => m === "not"), [["not", ["encerrado_omie_em", "is", null]]]);
  const orfas = consultas.find((c) => c.tabela === "purchase_orders_tracking" && ehOrfas(c))!;
  assertEquals(orfas.chamadas.filter(([m]) => m === "lt"), [["lt", ["omie_codigo_pedido", 0]]]);
  assertEquals(orfas.chamadas.filter(([m]) => m === "in"), [["in", ["fornecedor_codigo_omie", ["2400000123"]]]]);
  assertEquals(orfas.chamadas.filter(([m]) => m === "eq"), [["eq", ["empresa", "OBEN"]]]);
});

Deno.test("carga de encerrados: a órfã lida do banco chega à decisão (NF do mesmo dia barra)", async () => {
  const orfa = { omie_codigo_pedido: -77, fornecedor_codigo_omie: 2400000123, t2_data_faturamento: "2026-11-20T00:00:00-03:00", t4_data_recebimento: null };
  const { db } = cenario([orfa]);
  assertEquals((await carregarEncerrados(db, ["12215604475"], AGORA)).encerrados.size, 0);
});

Deno.test("carga de encerrados: sem PO não consulta o espelho; erro de leitura LANÇA", async () => {
  const vazio = cenario([]);
  const r = await carregarEncerrados(vazio.db, [], AGORA);
  assertEquals(r.encerrados.size, 0);
  assertEquals(vazio.consultas.map((c) => c.tabela), ["reposicao_encerrados_omie_publicacao"]);
  const falhaPub = dubleDb(() => ({ data: null, error: { message: "boom-pub" } }));
  await assertRejects(() => carregarEncerrados(falhaPub.db, ["1"], AGORA), "Leitura da publicação de encerrados: boom-pub");
  const falhaOrfas = dubleDb((c) =>
    c.tabela === "reposicao_encerrados_omie_publicacao" ? { data: PUB, error: null }
    : ehOrfas(c) ? { data: null, error: { message: "boom-orfas" } } : { data: [PO], error: null });
  await assertRejects(() => carregarEncerrados(falhaOrfas.db, ["12215604475"], AGORA), "varrer-portal:nf-orfas");
});

Deno.test("prova da publicação (v1.17, Fable P2 #1): seq ausente/vazio/0/não inteiro não vira número", () => {
  assertEquals(provaDaPublicacao(PUB), { seq: 261, publicado_em: "2026-12-08T02:18:49Z" });
  assertEquals(provaDaPublicacao({ ...PUB, seq: "261" as unknown as number }), { seq: 261, publicado_em: "2026-12-08T02:18:49Z" });
  assertEquals(provaDaPublicacao(null), null);
  assertEquals(provaDaPublicacao({ ...PUB, seq: null as unknown as number }), null);
  assertEquals(provaDaPublicacao({ ...PUB, seq: undefined }), null);
  assertEquals(provaDaPublicacao({ ...PUB, seq: "  " as unknown as number }), null);
  assertEquals(provaDaPublicacao({ ...PUB, seq: 0 }), null);
  assertEquals(provaDaPublicacao({ ...PUB, seq: 2.5 }), null);
  assertEquals(provaDaPublicacao({ ...PUB, publicado_em: null }), null);
  assertEquals(provaDaPublicacao({ ...PUB, publicado_em: " " }), null);
});
