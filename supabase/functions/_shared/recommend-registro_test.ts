// Roda com: deno test --no-remote supabase/functions/_shared/recommend-registro_test.ts
import { EscritaCriticaError } from "./escrita-critica.ts";
import { lerCesta, registrarEvento, registrarImpressoes, textoObrigatorio } from "./recommend-registro.ts";

function assertEquals(a: unknown, b: unknown) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

/** Exige que lance E que a mensagem traga a marca do ramo: "lançou algo" não prova qual defesa mordeu. */
async function capturar(fn: () => unknown, marca: string): Promise<Error> {
  let pego: unknown;
  try {
    await fn();
  } catch (e) {
    pego = e;
  }
  if (!(pego instanceof Error)) throw new Error(`não lançou (esperava "${marca}")`);
  if (!pego.message.includes(marca)) throw new Error(`lançou outra coisa: ${pego.message}`);
  return pego;
}

function banco(error: { code: string; message: string } | null) {
  const gravados: { tabela: string; valor: unknown }[] = [];
  return {
    gravados,
    from: (tabela: string) => ({
      insert: (valor: unknown) => {
        gravados.push({ tabela, valor });
        return Promise.resolve({ error });
      },
    }),
  };
}
const FALHA = { code: "23503", message: "violates foreign key constraint" };
const ACEITE = { farmerId: "f", customerId: "c", productId: "p", eventType: "accept" as const, quantityAccepted: 3 };

Deno.test("evento gravado: responde logged e grava a linha certa", async () => {
  const db = banco(null);
  assertEquals(await registrarEvento(db, ACEITE), { logged: true });
  assertEquals(db.gravados, [{
    tabela: "recommendation_log",
    valor: {
      farmer_id: "f", customer_user_id: "c", product_id: "p", event_type: "accept",
      quantity_accepted: 3, sales_order_id: undefined, unit_cost: null, margin: null,
    },
  }]);
});

Deno.test("evento recusado pelo banco LANÇA, nunca responde logged", async () => {
  const e = await capturar(() => registrarEvento(banco(FALHA), ACEITE), "SQLSTATE 23503");
  assertEquals(e instanceof EscritaCriticaError, true);
});

Deno.test("impressão recusada devolve false e não derruba a recomendação", async () => {
  assertEquals(await registrarImpressoes(banco(FALHA), [{ product_id: "p" }]), false);
});

Deno.test("impressão: transporte que rejeita também não derruba a recomendação", async () => {
  const db = { from: () => ({ insert: () => Promise.reject(new Error("rede")) }) };
  assertEquals(await registrarImpressoes(db, [{ product_id: "p" }]), false);
});

Deno.test("impressão gravada devolve true; lista vazia não vai ao banco", async () => {
  const db = banco(null);
  assertEquals(await registrarImpressoes(db, [{ product_id: "p" }]), true);
  assertEquals(await registrarImpressoes(db, []), true);
  assertEquals(db.gravados.length, 1);
});

Deno.test("campos do corpo: texto obrigatório e cesta só de textos", async () => {
  assertEquals(textoObrigatorio("abc", "customer_id"), "abc");
  for (const ruim of [undefined, null, "", "  ", 7, {}]) {
    await capturar(() => textoObrigatorio(ruim, "customer_id"), "customer_id obrigatório");
  }
  assertEquals(lerCesta(undefined), []);
  assertEquals(lerCesta(["a", "b"]), ["a", "b"]);
  for (const ruim of ["a", {}, null, ["a", 1]]) {
    await capturar(() => lerCesta(ruim), "basket_product_ids inválido");
  }
});
