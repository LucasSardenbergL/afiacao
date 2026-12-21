import { clienteDoTelefone } from "./vinculo.ts";
// Sem import remoto: o test:edges roda com --no-remote (ci-testes-edge-deno.md).
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}

const U = "c1000000-0000-0000-0000-000000000001";
const fixo = (data: unknown, error: unknown = null) => {
  const chamadas: Array<[string, Record<string, unknown>]> = [];
  const rpc = (fn: string, args: Record<string, unknown>) => {
    chamadas.push([fn, args]);
    return Promise.resolve({ data, error });
  };
  return { rpc, chamadas };
};

Deno.test("titular único ⇒ o cliente, pela RPC com a chave", async () => {
  const { rpc, chamadas } = fixo(U);
  assertEquals(await clienteDoTelefone(rpc, "37999990001"), { cliente: U });
  assertEquals(chamadas, [["whatsapp_cliente_do_telefone", { p_chave: "37999990001" }]]);
});

Deno.test("RPC devolve NULL (ambíguo/sem titular) ⇒ sem vínculo", async () => {
  assertEquals(await clienteDoTelefone(fixo(null).rpc, "37999990001"), { cliente: null });
});

Deno.test("chave estrangeira nem consulta o banco", async () => {
  const { rpc, chamadas } = fixo(U);
  assertEquals(await clienteDoTelefone(rpc, "+33987654321"), { cliente: null });
  assertEquals(chamadas.length, 0);
});

Deno.test("erro da RPC ⇒ erro (nunca 'sem cliente')", async () => {
  const r = await clienteDoTelefone(fixo(null, { message: "timeout" }).rpc, "37999990001");
  assertEquals("erro" in r && r.erro, "vínculo: falha ao ler whatsapp_cliente_do_telefone");
});

Deno.test("exceção da RPC ⇒ erro", async () => {
  const rpc = () => Promise.reject(new Error("rede"));
  const r = await clienteDoTelefone(rpc, "37999990001");
  assertEquals("erro" in r && r.erro, "vínculo: rede");
});

Deno.test("resposta fora do contrato ⇒ erro, não cliente inventado", async () => {
  for (const d of ["nao-e-uuid", 42, [U], { u: U }]) {
    const r = await clienteDoTelefone(fixo(d).rpc, "37999990001");
    assertEquals("erro" in r && r.erro, "vínculo: resposta fora do contrato");
  }
});
