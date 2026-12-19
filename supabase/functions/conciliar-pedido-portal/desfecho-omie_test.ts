// `assertEquals` local em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
import { vereditoDisparoOmie } from "./desfecho-omie.ts";

function assertEquals(atual: unknown, esperado: unknown) {
  const a = JSON.stringify(atual), e = JSON.stringify(esperado);
  if (a !== e) throw new Error(`esperado ${e}, veio ${a}`);
}

const corpo = (o: Record<string, unknown>) => JSON.stringify({ ok: true, ...o });

Deno.test("disparado com prova positiva → ok true", () => {
  assertEquals(vereditoDisparoOmie(200, corpo({ disparados: 1, falhas: 0 })), { ok: true, desfecho: "disparado" });
});

Deno.test("200 com falha de envio → ok false (antes virava 'Omie disparado')", () => {
  assertEquals(vereditoDisparoOmie(200, corpo({ disparados: 0, falhas: 1 })), { ok: false, desfecho: "falha" });
});

Deno.test("PO criado sem registro local vence até um disparado no mesmo corpo", () => {
  assertEquals(
    vereditoDisparoOmie(200, corpo({ disparados: 1, disparados_sem_registro: 1 })),
    { ok: false, desfecho: "sem_registro" },
  );
});

Deno.test("claim recusado → ok false", () => {
  assertEquals(vereditoDisparoOmie(200, corpo({ disparados: 0, nao_disparados: 1 })), { ok: false, desfecho: "nao_disparado" });
});

Deno.test("200 sem nada disparado (ou bundle velho sem os campos) → null, nunca sucesso", () => {
  assertEquals(vereditoDisparoOmie(200, corpo({ disparados: 0, falhas: 0 })), { ok: null, desfecho: "nada_disparado" });
});

Deno.test("corpo truncado/ilegível → null", () => {
  assertEquals(vereditoDisparoOmie(200, '{"ok":true,"disparados":'), { ok: null, desfecho: "corpo_ilegivel" });
  assertEquals(vereditoDisparoOmie(200, "null"), { ok: null, desfecho: "corpo_ilegivel" });
});

Deno.test("HTTP não-2xx → ok false", () => {
  assertEquals(vereditoDisparoOmie(500, corpo({ disparados: 1 })), { ok: false, desfecho: "http_erro" });
});
