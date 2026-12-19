import { recusaProvada } from "./recusa.ts";
// Sem import remoto: o test:edges roda com --no-remote (ci-testes-edge-deno.md).
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}

Deno.test("recusa provada: código conhecido da Cloud API (error.code ou errors[].code)", () => {
  assertEquals(recusaProvada(400, { error: { code: 132001, message: "template inexistente" } }), true);
  assertEquals(recusaProvada(400, { error: { code: "131047" } }), true);
  assertEquals(recusaProvada(429, { errors: [{ code: 130429, title: "rate limit" }] }), true);
  assertEquals(recusaProvada(400, { errors: [{ code: 100 }, { code: 132012 }] }), true);
});

Deno.test("código DESCONHECIDO nunca libera retry pago (Codex r5 P1)", () => {
  assertEquals(recusaProvada(409, { error: { code: "DESCONHECIDO" } }), false);
  assertEquals(recusaProvada(429, { errors: [{ code: -7 }] }), false);
  assertEquals(recusaProvada(400, { error: { code: 999999 } }), false);
  assertEquals(recusaProvada(400, { error: { code: 132001.5 } }), false);
  assertEquals(recusaProvada(400, { errors: [{ code: 100 }, { code: -7 }] }), false); // um desconhecido basta
  assertEquals(recusaProvada(400, { error: { code: 100 }, errors: [{ code: -7 }] }), false); // formatos em conflito
});

Deno.test("sem erro estruturado, 5xx, 408 ou com id de mensagem: incerto", () => {
  assertEquals(recusaProvada(400, { meta: {} }), false);
  assertEquals(recusaProvada(400, { error: null }), false);
  assertEquals(recusaProvada(400, { errors: [] }), false);
  assertEquals(recusaProvada(400, null), false);
  assertEquals(recusaProvada(400, [{ code: 100 }]), false);
  assertEquals(recusaProvada(408, { error: { code: 100 } }), false);
  assertEquals(recusaProvada(500, { error: { code: 100 } }), false);
  assertEquals(recusaProvada(200, { error: { code: 100 } }), false);
  assertEquals(recusaProvada(400, { error: { code: 100 }, messages: [{ id: "wamid.X" }] }), false);
});
