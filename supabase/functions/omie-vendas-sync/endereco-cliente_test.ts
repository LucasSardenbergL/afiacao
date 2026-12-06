// Roda o CÓDIGO REAL de endereco-cliente.ts: ConsultarCliente só para cliente com pedido NOVO.
import { clientesParaConsultarEndereco, hashesDaPagina } from "./endereco-cliente.ts";

// Asserções locais em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

const ped = (codigo_cliente: number | null, codigo_pedido: number | null) => ({ cabecalho: { codigo_cliente, codigo_pedido } });
const todos = () => true;

Deno.test("hashesDaPagina: hash determinístico, sem repetição, ignora pedido sem código", () => {
  assertEquals(
    hashesDaPagina("oben", [ped(1, 10), ped(2, 10), ped(3, null), ped(4, 11)]),
    ["omie_oben_10", "omie_oben_11"],
  );
});

Deno.test("página só com pedidos já gravados → nenhum ConsultarCliente", () => {
  const existentes = new Set(["omie_oben_10", "omie_oben_11"]);
  assertEquals(clientesParaConsultarEndereco("oben", [ped(1, 10), ped(2, 11)], existentes, todos), []);
});

Deno.test("cliente com um pedido novo e um gravado → consulta uma vez", () => {
  const existentes = new Set(["omie_oben_10"]);
  assertEquals(clientesParaConsultarEndereco("oben", [ped(1, 10), ped(1, 12), ped(2, 10)], existentes, todos), [1]);
});

Deno.test("hash é por conta: pedido gravado na colacor não conta como gravado na oben", () => {
  const existentes = new Set(["omie_colacor_10"]);
  assertEquals(clientesParaConsultarEndereco("oben", [ped(1, 10)], existentes, todos), [1]);
});

Deno.test("leitura falhou (null) → consulta todos, como antes", () => {
  assertEquals(clientesParaConsultarEndereco("oben", [ped(1, 10), ped(2, 11), ped(1, 12)], null, todos), [1, 2]);
});

Deno.test("respeita `precisa` (endereço em cache / cliente não resolvido)", () => {
  assertEquals(clientesParaConsultarEndereco("oben", [ped(1, 10), ped(2, 11)], new Set(), (c) => c === 2), [2]);
});

Deno.test("pedido sem cliente ou sem código é ignorado", () => {
  assertEquals(clientesParaConsultarEndereco("oben", [ped(null, 10), ped(3, null)], null, todos), []);
});
