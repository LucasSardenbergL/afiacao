// Roda o CÓDIGO REAL de condicao-pedido.ts (condição de pagamento de cada pedido importado do Omie).
import {
  contadoresCondicaoZerados,
  extrairCondicaoDoPedido,
  MARCA_CONDICAO_FALHOU,
  montarLoteCondicao,
  registrarCondicoesDaPagina,
} from "./condicao-pedido.ts";

// Asserções locais em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

const ped = (codigo: unknown, parcela?: unknown, qtde?: unknown) => ({
  cabecalho: {
    codigo_pedido: codigo,
    ...(parcela !== undefined ? { codigo_parcela: parcela } : {}),
    ...(qtde !== undefined ? { qtde_parcelas: qtde } : {}),
  },
});

Deno.test("extrai código e quantidade do cabeçalho real do Omie (A28/1, 000/0, S41/3)", () => {
  assertEquals(extrairCondicaoDoPedido(ped(123, "A28", 1)), { codigo_pedido: 123, codigo_parcela: "A28", qtde_parcelas: 1 });
  assertEquals(extrairCondicaoDoPedido(ped(124, "000", 0)), { codigo_pedido: 124, codigo_parcela: "000", qtde_parcelas: 0 });
  assertEquals(extrairCondicaoDoPedido(ped("125", " S41 ", "3")), { codigo_pedido: 125, codigo_parcela: "S41", qtde_parcelas: 3 });
});

Deno.test("código ausente/null = lido, Omie sem condição (null) — não 'não lido'", () => {
  assertEquals(extrairCondicaoDoPedido(ped(123)), { codigo_pedido: 123, codigo_parcela: null, qtde_parcelas: null });
  assertEquals(extrairCondicaoDoPedido(ped(123, null, 2)), { codigo_pedido: 123, codigo_parcela: null, qtde_parcelas: null });
});

Deno.test("código ILEGÍVEL (número, vazio, > 20) fica fora do lote — nunca 'sem condição', nunca derruba o lote", () => {
  assertEquals(extrairCondicaoDoPedido(ped(123, 28, 1)), "ilegivel");
  assertEquals(extrairCondicaoDoPedido(ped(123, "  ", 1)), "ilegivel");
  assertEquals(extrairCondicaoDoPedido(ped(123, "X".repeat(21), 1)), "ilegivel");
});

Deno.test("quantidade ilegível com código legível → quantidade null, código fica", () => {
  assertEquals(extrairCondicaoDoPedido(ped(123, "A28", -1)), { codigo_pedido: 123, codigo_parcela: "A28", qtde_parcelas: null });
  assertEquals(extrairCondicaoDoPedido(ped(123, "A28", 1.5)), { codigo_pedido: 123, codigo_parcela: "A28", qtde_parcelas: null });
  assertEquals(extrairCondicaoDoPedido(ped(123, "A28", 100)), { codigo_pedido: 123, codigo_parcela: "A28", qtde_parcelas: null });
  assertEquals(extrairCondicaoDoPedido(ped(123, "A28", "abc")), { codigo_pedido: 123, codigo_parcela: "A28", qtde_parcelas: null });
});

Deno.test("cabeçalho ausente ou sem codigo_pedido válido = NÃO lido (fora do lote)", () => {
  assertEquals(extrairCondicaoDoPedido({}), null);
  assertEquals(extrairCondicaoDoPedido({ cabecalho: null }), null);
  assertEquals(extrairCondicaoDoPedido(ped(0, "A28", 1)), null);
  assertEquals(extrairCondicaoDoPedido(ped("abc", "A28", 1)), null);
});

Deno.test("lote: repetido igual entra 1x; repetido DIFERENTE sai (ambíguo); contadores separados", () => {
  const r = montarLoteCondicao([
    ped(1, "A28", 1), ped(1, "A28", 1),
    ped(2, "A28", 1), ped(2, "000", 0),
    ped(3, 28, 1),
    {},
    ped(4),
  ]);
  assertEquals(r.lote, [
    { codigo_pedido: 1, codigo_parcela: "A28", qtde_parcelas: 1 },
    { codigo_pedido: 4, codigo_parcela: null, qtde_parcelas: null },
  ]);
  assertEquals([r.naoLidos, r.ilegiveis, r.ambiguos], [1, 1, 1]);
});

Deno.test("registra pela RPC com o nome literal e acumula casados/atualizados", async () => {
  const chamadas: unknown[] = [];
  const rpc = {
    rpc: (fn: string, args: unknown) => {
      chamadas.push({ fn, args });
      return Promise.resolve({ data: { recebidos: 2, casados: 2, atualizados: 1, fora_do_banco: 0 }, error: null });
    },
  };
  const acc = contadoresCondicaoZerados();
  await registrarCondicoesDaPagina(rpc, "oben", [ped(1, "A28", 1), ped(2), ped(3, "", 1)], acc);
  assertEquals(chamadas, [{
    fn: "sales_orders_registrar_condicao_omie",
    args: { p_account: "oben", p_pedidos: [
      { codigo_pedido: 1, codigo_parcela: "A28", qtde_parcelas: 1 },
      { codigo_pedido: 2, codigo_parcela: null, qtde_parcelas: null },
    ] },
  }]);
  assertEquals([acc.condicao_lidos, acc.condicao_atualizados, acc.condicao_ilegiveis, acc.condicao_falhas], [2, 1, 1, 0]);
});

Deno.test("falha do escritor NÃO lança: conta em condicao_falhas e loga a marca", async () => {
  const rpc = { rpc: () => Promise.resolve({ data: null, error: { message: "boom" } }) };
  const acc = contadoresCondicaoZerados();
  const logs: string[] = [];
  await registrarCondicoesDaPagina(rpc, "colacor", [ped(1, "A28", 1), ped(2, "000", 0)], acc, (m) => logs.push(m));
  assertEquals(acc.condicao_falhas, 2);
  if (!logs[0]?.includes(MARCA_CONDICAO_FALHOU) || !logs[0].includes("boom")) throw new Error(`log sem a marca: ${logs[0]}`);
});

Deno.test("lote vazio não chama a RPC", async () => {
  let chamou = false;
  const rpc = { rpc: () => { chamou = true; return Promise.resolve({ data: {}, error: null }); } };
  const acc = contadoresCondicaoZerados();
  await registrarCondicoesDaPagina(rpc, "oben", [{}, ped(1, 7, 1)], acc);
  assertEquals([chamou, acc.condicao_nao_lidos, acc.condicao_ilegiveis], [false, 1, 1]);
});
