// Roda o CÓDIGO REAL de pedidos-pulados.ts: pedido pulado tem de aparecer no log, e resposta sem número não vira zero.
import { contarItemSemCodigo, contarPuladosDaRpc, contarSemCodigo, puladosZerados, TETO_AMOSTRA_PULADOS } from "./pedidos-pulados.ts";

// Asserção local em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}
const cheio = { omie_pedido_id: 1, itens: [{ omie_codigo_produto: 9 }] };
const vazio = (id: number) => ({ omie_pedido_id: id, itens: [] });

Deno.test("começa em zero medido, com amostras vazias", () => {
  const p = puladosZerados();
  assertEquals([p.pedidosSemCodigo, p.pedidosItemSemCodigo, p.pedidosSemItem, p.pedidosDivergentes], [0, 0, 0, 0]);
  assertEquals([p.amostraSemCodigo, p.amostraItemSemCodigo, p.amostraSemItem, p.amostraDivergentes], [[], [], [], []]);
});

Deno.test("sem código: conta sempre e guarda o que houver para achar o pedido", () => {
  const p = puladosZerados();
  contarSemCodigo(p, 77, "123"); // falta o cliente
  contarSemCodigo(p, undefined, "456"); // falta o código do pedido
  contarSemCodigo(p, undefined, undefined); // nada identifica: conta mesmo assim
  assertEquals([p.pedidosSemCodigo, p.amostraSemCodigo], [3, [77, "456"]]);
});

Deno.test("sem item: soma entre páginas e amostra só o pedido vazio", () => {
  const p = puladosZerados();
  contarPuladosDaRpc(p, { skipped_no_items: 0, divergence: [] }, [cheio, vazio(5)]); // a RPC não pulou: não há o que amostrar
  contarPuladosDaRpc(p, { skipped_no_items: 1, divergence: [] }, [cheio, vazio(6)]);
  contarPuladosDaRpc(p, { skipped_no_items: 2, divergence: [] }, [vazio(7), vazio(8)]);
  assertEquals([p.pedidosSemItem, p.amostraSemItem], [3, [6, 7, 8]]);
});

Deno.test("sem item: resposta sem número é null, e uma página boa depois não o apaga", () => {
  for (const ruim of [null, undefined, {}, { skipped_no_items: null }, { skipped_no_items: "0" }, { skipped_no_items: -1 }, { skipped_no_items: NaN }]) {
    const p = puladosZerados();
    contarPuladosDaRpc(p, ruim, [vazio(5)]);
    contarPuladosDaRpc(p, { skipped_no_items: 0, divergence: [] }, [cheio]);
    assertEquals([p.pedidosSemItem, p.amostraSemItem], [null, []]);
  }
});

Deno.test("divergente: soma entre páginas, e resposta sem a lista é null para sempre", () => {
  const p = puladosZerados();
  contarPuladosDaRpc(p, { skipped_no_items: 0, divergence: [{ codigo_pedido: 888, motivo: "x" }] }, []);
  contarPuladosDaRpc(p, { skipped_no_items: 0, divergence: [{ codigo_pedido: 889 }, {}] }, []); // sem id conta mesmo assim
  assertEquals([p.pedidosDivergentes, p.amostraDivergentes, p.pedidosSemItem], [3, [888, 889], 0]);
  contarPuladosDaRpc(p, { skipped_no_items: 0 }, []);
  contarPuladosDaRpc(p, { skipped_no_items: 0, divergence: [] }, []);
  assertEquals([p.pedidosDivergentes, p.pedidosSemItem], [null, 0]);
});

Deno.test("item sem código: só o pedido que entrou incompleto", () => {
  const p = puladosZerados();
  contarItemSemCodigo(p, 1, 3, 3); // completo
  contarItemSemCodigo(p, 2, 2, 0); // nenhum item: quem conta é a RPC
  contarItemSemCodigo(p, 3, 0, 0);
  contarItemSemCodigo(p, 4, 3, 2);
  assertEquals([p.pedidosItemSemCodigo, p.amostraItemSemCodigo], [1, [4]]);
});

Deno.test("as amostras param no teto, a contagem não", () => {
  const p = puladosZerados();
  const n = TETO_AMOSTRA_PULADOS + 5;
  for (let i = 1; i <= n; i++) contarSemCodigo(p, i, null);
  contarPuladosDaRpc(p, { skipped_no_items: n, divergence: [] }, Array.from({ length: n }, (_, i) => vazio(i + 1)));
  assertEquals([p.pedidosSemCodigo, p.amostraSemCodigo.length, p.pedidosSemItem, p.amostraSemItem.length], [n, TETO_AMOSTRA_PULADOS, n, TETO_AMOSTRA_PULADOS]);
});

// O encanamento: função certa e não ligada deixaria o log como antes.
Deno.test("index.ts liga os contadores no syncPedidos e os devolve no resultado", async () => {
  const fonte = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  for (const trecho of [
    "if (!codigoCliente || !codigoPedido) { contarSemCodigo(pulados, codigoPedido, numeroPedido); continue; }",
    // incondicional e antes do `if`: sob `if (rpcRes)` a resposta nula deixaria o zero inicial
    "      }\n      contarPuladosDaRpc(pulados, rpcRes, pedidosRpc);\n      if (rpcRes) {",
    "      contarItemSemCodigo(pulados, codigoPedido, detalhes.length, itensRpc.length);",
    "amostraQuantidadeIlegivel, ...pulados, ...vendedorAcc",
  ]) assertEquals([trecho, fonte.split(trecho).length - 1], [trecho, 1]);
});
