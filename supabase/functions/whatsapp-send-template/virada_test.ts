import { diaDaAutorizacao, viradaAntesDoPost } from "./virada.ts";
// Sem import remoto: o test:edges roda com --no-remote (ci-testes-edge-deno.md).
function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`assertEquals: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
}

// 23:59:59.900 SP = 02:59:59.900Z; 00:00:00.100 SP do dia seguinte = 03:00:00.100Z.
const antes = new Date("2026-12-21T02:59:59.900Z");
const depois = new Date("2026-12-21T03:00:00.100Z");

Deno.test("proposta: dia virou entre a autorização e o POST ⇒ não posta", () => {
  const dia = diaDaAutorizacao("proposta", antes);
  assertEquals(dia, "2026-12-20");
  assertEquals(viradaAntesDoPost(dia, depois), true);
});

Deno.test("proposta: mesmo dia ⇒ posta", () => {
  const dia = diaDaAutorizacao("proposta", depois);
  assertEquals(viradaAntesDoPost(dia, new Date("2026-12-21T05:00:00Z")), false);
});

Deno.test("dia em SP, não em UTC: 22h SP já é outro dia em UTC e não conta como virada", () => {
  const dia = diaDaAutorizacao("proposta", new Date("2026-12-21T00:30:00Z")); // 21:30 SP do dia 20
  assertEquals(viradaAntesDoPost(dia, new Date("2026-12-21T01:30:00Z")), false);
});

Deno.test("origens sem dia (status_pedido, manual, rota) nunca são barradas pela virada", () => {
  for (const origem of ["status_pedido", "manual", "rota"]) {
    const dia = diaDaAutorizacao(origem, antes);
    assertEquals(dia, null);
    assertEquals(viradaAntesDoPost(dia, depois), false);
  }
});
