// Roda o CÓDIGO REAL de pedidos-pulados.ts: pedido pulado tem de aparecer no log, e resposta sem número não vira zero.
import { contarSemCodigo, contarSemItem, puladosZerados, TETO_AMOSTRA_PULADOS } from "./pedidos-pulados.ts";

// Asserção local em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}
const cheio = { omie_pedido_id: 1, itens: [{ omie_codigo_produto: 9 }] };
const vazio = (id: number) => ({ omie_pedido_id: id, itens: [] });

Deno.test("começa em zero medido, com amostras vazias", () => {
  assertEquals(puladosZerados(), { pedidosSemCodigo: 0, amostraSemCodigo: [], pedidosSemItem: 0, amostraSemItem: [] });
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
  contarSemItem(p, { skipped_no_items: 0 }, [cheio, vazio(5)]); // a RPC não pulou: não há o que amostrar
  contarSemItem(p, { skipped_no_items: 1 }, [cheio, vazio(6)]);
  contarSemItem(p, { skipped_no_items: 2 }, [vazio(7), vazio(8)]);
  assertEquals([p.pedidosSemItem, p.amostraSemItem], [3, [6, 7, 8]]);
});

Deno.test("sem item: resposta sem número é null, e uma página boa depois não o apaga", () => {
  for (const ruim of [null, undefined, {}, { skipped_no_items: null }, { skipped_no_items: "0" }, { skipped_no_items: -1 }, { skipped_no_items: NaN }]) {
    const p = puladosZerados();
    contarSemItem(p, ruim, [vazio(5)]);
    contarSemItem(p, { skipped_no_items: 0 }, [cheio]);
    assertEquals([p.pedidosSemItem, p.amostraSemItem], [null, []]);
  }
});

Deno.test("as amostras param no teto, a contagem não", () => {
  const p = puladosZerados();
  const n = TETO_AMOSTRA_PULADOS + 5;
  for (let i = 1; i <= n; i++) contarSemCodigo(p, i, null);
  contarSemItem(p, { skipped_no_items: n }, Array.from({ length: n }, (_, i) => vazio(i + 1)));
  assertEquals([p.pedidosSemCodigo, p.amostraSemCodigo.length, p.pedidosSemItem, p.amostraSemItem.length], [n, TETO_AMOSTRA_PULADOS, n, TETO_AMOSTRA_PULADOS]);
});

// O encanamento: função certa e não ligada deixaria o log como antes.
Deno.test("index.ts liga os contadores no syncPedidos e os devolve no resultado", async () => {
  const fonte = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  for (const trecho of [
    "if (!codigoCliente || !codigoPedido) { contarSemCodigo(pulados, codigoPedido, numeroPedido); continue; }",
    "contarSemItem(pulados, rpcRes, pedidosRpc);",
    "amostraQuantidadeIlegivel, ...pulados, ...vendedorAcc",
  ]) assertEquals([trecho, fonte.split(trecho).length - 1], [trecho, 1]);
});
