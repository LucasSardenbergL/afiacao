// PesquisarPedCompra (OBEN): o que é fim e o que é "não consegui ler". Codex retroativo do #4847.
import { avaliarPaginaPedidos, type RespostaPedidos } from "./pagina-pedidos.ts";

// A regex REAL do index.ts (que sobe o servidor ao ser importado) e a prova de que o laço usa este veredito.
const FONTE = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
const literal = FONTE.match(/const FIM_SEM_REGISTROS =\s*\/(.+)\/i;/);
if (!literal) throw new Error("FIM_SEM_REGISTROS não achada no index.ts");
const FIM = new RegExp(literal[1], "i");
const SEM = "ERROR: Não existem registros para a página [2]!";

function ver(resp: RespostaPedidos<number> | null, pagina: number, piso: number): string {
  try {
    const v = avaliarPaginaPedidos(resp, pagina, piso, FIM);
    return v.fim ? `fim piso=${v.piso}` : `segue piso=${v.piso} n=${v.pedidos.length}`;
  } catch (e) {
    return `LANCOU ${(e as Error).message}`;
  }
}

const CASOS: Array<[string, RespostaPedidos<number> | null, number, number, string]> = [
  ["página com pedidos", { pedidos_pesquisa: [1, 2], nTotalPaginas: 3 }, 1, 0, "segue piso=3 n=2"],
  ["o piso nunca encolhe", { pedidos_pesquisa: [1] }, 2, 3, "segue piso=3 n=1"],
  ["além do total declarado ainda segue (sub-reporte)", { pedidos_pesquisa: [1], nTotalPaginas: 1 }, 2, 1, "segue piso=1 n=1"],
  ["fault canônica depois do fim", { faultstring: SEM, faultcode: "5113" }, 2, 1, "fim piso=1"],
  ["lista vazia depois do fim", { pedidos_pesquisa: [] }, 2, 1, "fim piso=1"],
  ["nenhum pedido na página 1", { faultstring: SEM }, 1, 0, "fim piso=0"],
  ["fault sem texto", { faultcode: "9999" }, 2, 1, "LANCOU PesquisarPedCompra fault sem texto: 9999"],
  ["200 com {}", {}, 2, 1, "RESPOSTA_SEM_LISTA"],
  ["corpo null", null, 2, 1, "RESPOSTA_SEM_LISTA"],
  ["lista vazia antes do fim", { pedidos_pesquisa: [] }, 2, 3, "PAGINA_ANTES_DO_FIM"],
  ["fault canônica antes do fim", { faultstring: SEM }, 2, 3, "PAGINA_ANTES_DO_FIM"],
  ["fault de erro", { faultstring: "ERROR: chave inválida" }, 1, 0, "LANCOU PesquisarPedCompra fault: ERROR: chave"],
];
for (const [nome, resp, pagina, piso, esperado] of CASOS) {
  Deno.test(`PesquisarPedCompra: ${nome}`, () => {
    const v = ver(resp, pagina, piso);
    if (!v.includes(esperado)) throw new Error(`esperava "${esperado}", veio "${v}"`);
  });
}

Deno.test("o laço do index.ts decide o fim por este veredito e carrega o piso entre páginas", () => {
  for (const t of ["avaliarPaginaPedidos<OmiePedConsulta>(resp, pagina, pisoPaginas, FIM_SEM_REGISTROS)", "pisoPaginas = veredito.piso;"]) {
    if (!FONTE.includes(t)) throw new Error(`FIACAO_AUSENTE: ${t}`);
  }
  if (/^(?!\s*\/\/).*pedidos_pesquisa\s*\?\?/m.test(FONTE)) throw new Error("FALLBACK_DE_VOLTA: pedidos_pesquisa ?? []");
});
