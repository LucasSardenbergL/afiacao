// Testa o CÓDIGO REAL de clientes-omie.ts e concorrencia.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/analyze-unified-order/
//
// Foco (PR 3.3): (1) Omie pendurado é CORTADO pelo relógio e o desfecho é "não sei" (`null`),
// nunca "nenhum cliente" (ausente ≠ zero, lição do #4095); (2) o EOF do Omie é resposta legítima
// vazia, não falha; (3) as buscas correm em PARALELO; (4) o teto de concorrência é respeitado e a
// ordem do resultado é a da entrada.
import { buscarClienteOmie, buscarClientesOmie, consolidarBuscaOmie } from "./clientes-omie.ts";
import { mapearComTeto } from "../_shared/extracao-pedido-concorrencia.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`${msg ?? "assertEquals"}: ${ja} !== ${jb}`);
}

const credenciais = { appKey: "k", appSecret: "s" };

const pendurado = ((_u: string, init?: RequestInit) =>
  new Promise((_, rej) => init?.signal?.addEventListener("abort", () => rej(init.signal!.reason)))) as typeof fetch;

const responde = (status: number, corpo: unknown, atrasoMs = 0) =>
  ((_u: string, _i?: RequestInit) =>
    new Promise<Response>((res) =>
      setTimeout(() => res(new Response(JSON.stringify(corpo), { status })), atrasoMs)
    )) as typeof fetch;

Deno.test("Omie pendurado: o relógio corta e o desfecho é FALHOU (não lista vazia)", async () => {
  const d = await buscarClienteOmie("marcenaria", { credenciais, fetchImpl: pendurado, timeoutMs: 30 });
  assertEquals(d.tipo, "falhou");
  // A marca do RAMO: foi o relógio que cortou (não um "sem tempo viável" antes de sair).
  const motivo = d.tipo === "falhou" ? d.motivo : "";
  assertEquals(motivo.includes("timeout"), true, motivo);
});

Deno.test("timeout do Omie degrada para consultado=null — nunca 'consultei e não há cliente'", async () => {
  const r = await buscarClientesOmie(["marcenaria", "silva"], { credenciais, fetchImpl: pendurado, timeoutMs: 30 });
  assertEquals(r.consultado, null);
  assertEquals(r.falhas, 2);
  assertEquals(r.clientes, []);
  // Controle: a MESMA busca com Omie respondendo vazio é `true` — o null acima é do timeout, não da lista vazia.
  const ok = await buscarClientesOmie(["marcenaria"], {
    credenciais, fetchImpl: responde(200, { clientes_cadastro: [] }), timeoutMs: 1_000,
  });
  assertEquals(ok.consultado, true);
});

Deno.test("uma consulta falha e outra responde: clientes da que respondeu + consultado=null", async () => {
  const r = consolidarBuscaOmie([
    { tipo: "ok", clientes: [{ codigo_cliente_omie: 1, nome_fantasia: "A" }] },
    { tipo: "falhou", motivo: "timeout" },
  ]);
  assertEquals(r.clientes.length, 1);
  assertEquals(r.consultado, null);
});

Deno.test("EOF do Omie ('Não existem registros') é resposta vazia LEGÍTIMA, não falha", async () => {
  const eof = responde(500, { faultstring: "ERROR: Não existem registros para a página [1]!", faultcode: "SOAP-ENV:Client-5113" });
  const d = await buscarClienteOmie("zzz", { credenciais, fetchImpl: eof, timeoutMs: 1_000 });
  assertEquals(d, { tipo: "ok", clientes: [] });
});

Deno.test("fault de negócio e 5xx são FALHOU", async () => {
  const fault = await buscarClienteOmie("x", {
    credenciais, fetchImpl: responde(500, { faultstring: "SOAP-ERROR: Broken pipe", faultcode: "SOAP-ENV:Server" }), timeoutMs: 1_000,
  });
  assertEquals(fault.tipo, "falhou");
});

Deno.test("sem credencial: consultado=false (não consultou), e nenhuma chamada sai", async () => {
  const r = await buscarClientesOmie(["marcenaria"], null);
  assertEquals(r, { clientes: [], consultado: false, falhas: 0 });
});

Deno.test("as 3 buscas correm em PARALELO: as 3 ficam em voo ao mesmo tempo", async () => {
  // Pico de chamadas simultâneas, não relógio: tempo de parede pisca sob carga; o pico não.
  let emVoo = 0, pico = 0;
  const contaVoo = ((_u: string, _i?: RequestInit) => {
    emVoo++;
    pico = Math.max(pico, emVoo);
    return new Promise<Response>((res) =>
      setTimeout(() => {
        emVoo--;
        res(new Response(JSON.stringify({ clientes_cadastro: [] }), { status: 200 }));
      }, 30)
    );
  }) as typeof fetch;
  const r = await buscarClientesOmie(["aaa", "bbb", "ccc"], { credenciais, fetchImpl: contaVoo, timeoutMs: 2_000 });
  assertEquals(r.consultado, true);
  assertEquals(pico, 3, "em série o pico seria 1");
});

Deno.test("só os 3 primeiros termos vão ao Omie (API externa com cota)", async () => {
  let chamadas = 0;
  const conta = ((_u: string, _i?: RequestInit) => {
    chamadas++;
    return Promise.resolve(new Response(JSON.stringify({ clientes_cadastro: [] }), { status: 200 }));
  }) as typeof fetch;
  await buscarClientesOmie(["a1a", "b2b", "c3c", "d4d", "e5e"], { credenciais, fetchImpl: conta, timeoutMs: 1_000 });
  assertEquals(chamadas, 3);
});

Deno.test("mapearComTeto: nunca passa do teto e devolve na ORDEM da entrada", async () => {
  let emVoo = 0, pico = 0;
  const r = await mapearComTeto([50, 10, 30, 20, 40, 5, 15], 3, async (ms, i) => {
    emVoo++;
    pico = Math.max(pico, emVoo);
    await new Promise((res) => setTimeout(res, ms));
    emVoo--;
    return i;
  });
  assertEquals(r, [0, 1, 2, 3, 4, 5, 6]);
  assertEquals(pico, 3);
});

Deno.test("mapearComTeto: teto inválido lança (marca do ramo), lista vazia devolve vazio", async () => {
  let msg = "";
  try {
    await mapearComTeto([1], 0, async (x) => x);
  } catch (e) {
    msg = e instanceof Error ? e.message : "";
  }
  assertEquals(msg.startsWith("teto de concorrência inválido"), true, msg);
  assertEquals(await mapearComTeto([], 4, async (x) => x), []);
});
