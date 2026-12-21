import { casarClienteUnico } from "./casar-cliente.ts";
// Sem import remoto: o test:edges roda com --no-remote (ci-testes-edge-deno.md).
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}

Deno.test("casa o único cliente com o telefone (variantes com/sem 9 e 55)", () => {
  const perfis = [{ user_id: "a", phone: "(37) 3222-0000" }, { user_id: "b", phone: "+55 37 99999-0001" }];
  assertEquals(casarClienteUnico("37999990001", perfis), "b");
});

Deno.test("dois cadastros com o mesmo telefone ⇒ ambíguo, sem vínculo", () => {
  const perfis = [{ user_id: "a", phone: "(37) 99999-0001" }, { user_id: "b", phone: "37999990001" }];
  assertEquals(casarClienteUnico("37999990001", perfis), null);
});

Deno.test("o mesmo cliente repetido não é ambíguo", () => {
  const perfis = [{ user_id: "a", phone: "(37) 99999-0001" }, { user_id: "a", phone: "37999990001" }];
  assertEquals(casarClienteUnico("37999990001", perfis), "a");
});

Deno.test("nenhum casamento, telefone nulo ou chave ilegível ⇒ null", () => {
  assertEquals(casarClienteUnico("37999990001", [{ user_id: "a", phone: null }, { user_id: "b", phone: "11988887777" }]), null);
  assertEquals(casarClienteUnico("", [{ user_id: "a", phone: "37999990001" }]), null);
});

Deno.test("o casamento depois da posição 1000 é achado (a leitura é paginada; o casamento olha a lista toda)", () => {
  const perfis = Array.from({ length: 1500 }, (_, i) => ({ user_id: `u${i}`, phone: `3733${String(i).padStart(6, "0")}` }));
  perfis.push({ user_id: "alvo", phone: "37999990001" });
  assertEquals(casarClienteUnico("37999990001", perfis), "alvo");
});
