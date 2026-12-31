// Testa o CÓDIGO REAL de _shared/ia-cota-sistema.ts no Deno (deno test --no-remote).
import type { ClienteRpc, ResultadoCota } from "./ia-cota.ts";
import { consumirCotaSistema } from "./ia-cota-sistema.ts";

function assertEquals(a: unknown, b: unknown, msg = "assertEquals") {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

const chamar = (rpc: ClienteRpc["rpc"]): Promise<ResultadoCota> =>
  consumirCotaSistema({ rpc }, "agente-pedido-whatsapp", "agente-pedido-extracao", "leituras de pedido");

function assertNega503(r: ResultadoCota) {
  assertEquals([r.permitido, r.permitido ? null : r.http], [false, 503], "tem de NEGAR com 503");
}

Deno.test("consumirCotaSistema_falha_de_rpc_nega", async () => {
  // `data` permitido junto do erro: o erro vence, senão a cota liberaria com a RPC falhando.
  assertNega503(await chamar(() => Promise.resolve({ data: [{ permitido: true }], error: { message: "caiu" } })));
});

Deno.test("consumirCotaSistema: exceção nega, não propaga", async () => {
  assertNega503(await chamar(() => {
    throw new Error("boom");
  }));
  assertNega503(await chamar(() => Promise.reject(new Error("boom"))));
});

Deno.test("consumirCotaSistema: resposta vazia nega", async () => {
  assertNega503(await chamar(() => Promise.resolve({ data: [], error: null })));
});

Deno.test("consumirCotaSistema: chama a RPC de sistema com chamador e função", async () => {
  const chamadas: unknown[] = [];
  const r = await chamar((nome, args) => {
    chamadas.push([nome, args]);
    return Promise.resolve({ data: [{ permitido: true, usado_hora: 1 }], error: null });
  });
  assertEquals(r.permitido, true);
  assertEquals(chamadas, [["ia_consumir_cota_sistema", {
    p_chamador: "agente-pedido-whatsapp",
    p_funcao: "agente-pedido-extracao",
  }]]);
});

Deno.test("consumirCotaSistema: limite da hora vira 429 com a espera", async () => {
  const r = await chamar(() =>
    Promise.resolve({
      data: [{ permitido: false, motivo: "hora", limite_hora: 60, libera_em_segundos: 90 }],
      error: null,
    })
  );
  assertEquals(r.permitido ? null : [r.http, r.retryAposSegundos], [429, 90]);
});
