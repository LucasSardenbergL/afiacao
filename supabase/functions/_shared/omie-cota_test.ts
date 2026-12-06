// Roda com: deno test --no-remote supabase/functions/_shared/omie-cota_test.ts
import {
  classificarFaultCota,
  clienteCotaDoAmbiente,
  type ClienteCota,
  comVezOmie,
  CotaOmieIndisponivel,
  esperaAte,
  esperaOcupado,
  lerVez,
  obterVez,
} from "./omie-cota.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

/** Banco falso: responde `omie_cota_tentar` a partir de uma fila de respostas e grava as chamadas. */
function bancoFalso(respostasTentar: unknown[], erro: string | null = null) {
  const chamadas: Array<{ fn: string; args: Record<string, unknown> }> = [];
  const db: ClienteCota = {
    rpc(fn, args) {
      chamadas.push({ fn, args });
      if (erro) return Promise.resolve({ data: null, error: { message: erro } });
      if (fn === "omie_cota_tentar") return Promise.resolve({ data: respostasTentar.shift() ?? null, error: null });
      return Promise.resolve({ data: true, error: null });
    },
  };
  return { db, chamadas };
}

const LIVRE = [{ ok: true, motivo: "livre", ate: "2026-10-10T12:00:00Z" }];

Deno.test("classificarFaultCota: REDUNDANT com prazo usa o prazo do Omie + margem", () => {
  assertEquals(
    classificarFaultCota("Consumo redundante detectado. Aguarde 47 segundos (REDUNDANT)"),
    { tipo: "redundante", segundos: 49 },
  );
});

Deno.test("classificarFaultCota: REDUNDANT sem prazo legível assume 60 s (nunca chamar cedo)", () => {
  assertEquals(classificarFaultCota("SOAP-ERROR: REDUNDANT"), { tipo: "redundante", segundos: 62 });
});

Deno.test("classificarFaultCota: bloqueio por consumo indevido lê minutos ou cai em 30 min", () => {
  assertEquals(
    classificarFaultCota("API bloqueada por consumo indevido. Tente novamente em 12 minutos."),
    { tipo: "bloqueio", segundos: 12 * 60 + 2 },
  );
  assertEquals(classificarFaultCota("API bloqueada por consumo indevido."), { tipo: "bloqueio", segundos: 1802 });
});

Deno.test("classificarFaultCota: concorrência e erros alheios", () => {
  assertEquals(
    classificarFaultCota("Já existe uma requisição desse método sendo executada"),
    { tipo: "concorrente" },
  );
  assertEquals(classificarFaultCota("Não existem registros para a página [2]!"), null);
  assertEquals(classificarFaultCota("SOAP-ERROR: Broken response"), null);
});

Deno.test("lerVez: as três respostas da RPC e a forma inesperada", () => {
  assertEquals(lerVez(LIVRE), { tipo: "livre" });
  assertEquals(lerVez([{ ok: false, motivo: "bloqueado", ate: "X" }]), { tipo: "bloqueado", ate: "X" });
  assertEquals(lerVez([{ ok: false, motivo: "ocupado", ate: null }]), { tipo: "ocupado", ate: null });
  assertEquals(lerVez([]).tipo, "sem_trava");
  assertEquals(lerVez([{ ok: true, motivo: "bloqueado" }]).tipo, "sem_trava");
});

Deno.test("esperaAte: prazo curto espera o prazo inteiro; prazo longo desiste", () => {
  const agora = Date.parse("2026-10-10T12:00:00Z");
  assertEquals(esperaAte("2026-10-10T12:00:05Z", agora, 20_000), 5_250);
  assertEquals(esperaAte("2026-10-10T12:00:30Z", agora, 20_000), null);
  assertEquals(esperaAte(null, agora, 20_000), 2_000);
});

Deno.test("obterVez: 'bloqueado' longo lança SEM esperar", async () => {
  const { db } = bancoFalso([[{ ok: false, motivo: "bloqueado", ate: "2026-10-10T12:30:00Z" }]]);
  const esperas: number[] = [];
  let lancou: unknown = null;
  try {
    await obterVez(db, "oben", "ListarPedidos", {
      agora: () => Date.parse("2026-10-10T12:00:00Z"),
      esperar: (ms) => (esperas.push(ms), Promise.resolve()),
    });
  } catch (e) {
    lancou = e;
  }
  if (!(lancou instanceof CotaOmieIndisponivel) || lancou.motivo !== "bloqueado") {
    throw new Error(`esperava CotaOmieIndisponivel/bloqueado, veio ${String(lancou)}`);
  }
  assertEquals(esperas, []);
});

Deno.test("obterVez: 'ocupado' curto espera e consegue na 2ª", async () => {
  const { db, chamadas } = bancoFalso([[{ ok: false, motivo: "ocupado", ate: "2026-10-10T12:00:03Z" }], LIVRE]);
  const esperas: number[] = [];
  const token = await obterVez(db, "colacor", "ListarPedidos", {
    agora: () => Date.parse("2026-10-10T12:00:00Z"),
    esperar: (ms) => (esperas.push(ms), Promise.resolve()),
  });
  assertEquals(typeof token, "string");
  // consulta no intervalo (2 s), não no vencimento do lease (3,25 s)
  assertEquals(esperas, [2_000]);
  // o MESMO token nas duas tentativas — é ele que permite renovar o próprio lease
  assertEquals(chamadas[0].args.p_token, chamadas[1].args.p_token);
});

Deno.test("esperaOcupado: intervalo, vencimento do lease e resto do teto — o menor; teto esgotado = null", () => {
  const agora = Date.parse("2026-10-10T12:00:00Z");
  assertEquals(esperaOcupado("2026-10-10T12:02:30Z", agora, 20_000), 2_000);
  assertEquals(esperaOcupado("2026-10-10T12:00:01Z", agora, 20_000), 1_250);
  assertEquals(esperaOcupado("2026-10-10T12:02:30Z", agora, 700), 700);
  assertEquals(esperaOcupado(null, agora, 20_000), 2_000);
  assertEquals(esperaOcupado("2026-10-10T12:02:30Z", agora, 0), null);
});

// Alerta 801 (05/12/2026): o lease da outra edge vencia em 150 s, a vez voltou em segundos, e o
// sync desistia na 1ª resposta. Agora consulta de novo e consegue.
Deno.test("obterVez: 'ocupado' com lease LONGO (150 s) espera em intervalos e consegue quando a vez volta", async () => {
  const OCUPADO_150 = [{ ok: false, motivo: "ocupado", ate: "2026-10-10T12:02:30Z" }];
  const { db } = bancoFalso([OCUPADO_150, OCUPADO_150, LIVRE]);
  const esperas: number[] = [];
  let t = Date.parse("2026-10-10T12:00:00Z");
  const token = await obterVez(db, "oben", "ListarPedidos", {
    agora: () => t,
    esperar: (ms) => (esperas.push(ms), t += ms, Promise.resolve()),
  });
  assertEquals(typeof token, "string");
  assertEquals(esperas, [2_000, 2_000]);
});

Deno.test("obterVez: 'ocupado' que não volta desiste quando o teto acaba (nunca além dele)", async () => {
  const OCUPADO_150 = [{ ok: false, motivo: "ocupado", ate: "2026-10-10T12:02:30Z" }];
  const { db } = bancoFalso(Array.from({ length: 50 }, () => OCUPADO_150));
  const esperas: number[] = [];
  let lancou: unknown = null;
  try {
    // relógio PARADO: o teto tem de valer pela soma das esperas
    await obterVez(db, "oben", "ListarPedidos", {
      tetoEsperaMs: 5_000,
      agora: () => Date.parse("2026-10-10T12:00:00Z"),
      esperar: (ms) => (esperas.push(ms), Promise.resolve()),
    });
  } catch (e) {
    lancou = e;
  }
  if (!(lancou instanceof CotaOmieIndisponivel) || lancou.motivo !== "ocupado") {
    throw new Error(`esperava CotaOmieIndisponivel/ocupado, veio ${String(lancou)}`);
  }
  assertEquals(esperas, [2_000, 2_000, 1_000]);
});

Deno.test("obterVez: teto 0 com 'ocupado' lança SEM esperar (o chamador não tem tempo)", async () => {
  const { db } = bancoFalso([[{ ok: false, motivo: "ocupado", ate: "2026-10-10T12:00:01Z" }], LIVRE]);
  const esperas: number[] = [];
  let lancou: unknown = null;
  try {
    await obterVez(db, "oben", "ListarPedidos", {
      tetoEsperaMs: 0,
      agora: () => Date.parse("2026-10-10T12:00:00Z"),
      esperar: (ms) => (esperas.push(ms), Promise.resolve()),
    });
  } catch (e) {
    lancou = e;
  }
  if (!(lancou instanceof CotaOmieIndisponivel) || lancou.motivo !== "ocupado") {
    throw new Error(`esperava CotaOmieIndisponivel/ocupado, veio ${String(lancou)}`);
  }
  assertEquals(esperas, []);
});

Deno.test("obterVez: trava com erro → lança sem_trava (fail-closed)", async () => {
  const { db } = bancoFalso([], "connection refused");
  let lancou: unknown = null;
  try {
    await obterVez(db, "oben", "ListarPedidos");
  } catch (e) {
    lancou = e;
  }
  if (!(lancou instanceof CotaOmieIndisponivel) || lancou.motivo !== "sem_trava") {
    throw new Error(`esperava CotaOmieIndisponivel/sem_trava, veio ${String(lancou)}`);
  }
});

Deno.test("obterVez: RPC pendurada → prazo vence e lança sem_trava (não pendura a edge)", async () => {
  const db: ClienteCota = { rpc: () => new Promise(() => {}) };
  let lancou: unknown = null;
  try {
    await obterVez(db, "oben", "ListarPedidos", { prazoRpcMs: 20 });
  } catch (e) {
    lancou = e;
  }
  if (!(lancou instanceof CotaOmieIndisponivel) || lancou.motivo !== "sem_trava" || !lancou.message.includes("sem resposta")) {
    throw new Error(`esperava sem_trava por prazo, veio ${String(lancou)}`);
  }
});

Deno.test("comVezOmie: método não coordenado não toca o banco", async () => {
  const { db, chamadas } = bancoFalso([]);
  assertEquals(await comVezOmie(db, "oben", "ConsultarPedido", () => Promise.resolve(7), () => null), 7);
  assertEquals(chamadas.length, 0);
});

Deno.test("comVezOmie: REDUNDANT na resposta registra o prazo e devolve a vez", async () => {
  const { db, chamadas } = bancoFalso([LIVRE]);
  const r = await comVezOmie(
    db,
    "oben",
    "ListarPedidos",
    () => Promise.resolve({ faultstring: "Consumo redundante detectado. Aguarde 20 segundos (REDUNDANT)" }),
    (x) => x.faultstring,
  );
  assertEquals(r.faultstring.includes("REDUNDANT"), true);
  assertEquals(chamadas.map((c) => c.fn), ["omie_cota_tentar", "omie_cota_registrar_fault", "omie_cota_liberar"]);
  assertEquals(chamadas[1].args.p_bloqueio_segundos, 22);
});

Deno.test("comVezOmie: fault no erro lançado registra, devolve a vez e RE-LANÇA o mesmo erro", async () => {
  const { db, chamadas } = bancoFalso([LIVRE]);
  const original = new Error("Omie (oben): API bloqueada por consumo indevido.");
  let lancou: unknown = null;
  try {
    await comVezOmie(db, "oben", "ListarPedidos", () => Promise.reject(original), () => null);
  } catch (e) {
    lancou = e;
  }
  if (lancou !== original) throw new Error(`esperava o MESMO erro re-lançado, veio ${String(lancou)}`);
  assertEquals(chamadas.map((c) => c.fn), ["omie_cota_tentar", "omie_cota_registrar_fault", "omie_cota_liberar"]);
  assertEquals(chamadas[1].args.p_bloqueio_segundos, 1802);
});

Deno.test("comVezOmie: concorrência não registra prazo (o Omie não deu um)", async () => {
  const { db, chamadas } = bancoFalso([LIVRE]);
  await comVezOmie(
    db,
    "oben",
    "ListarPedidos",
    () => Promise.resolve("Já existe uma requisição desse método sendo executada"),
    (x) => x,
  );
  assertEquals(chamadas.map((c) => c.fn), ["omie_cota_tentar", "omie_cota_liberar"]);
});

Deno.test("comVezOmie: trava fora → NÃO chama o Omie (fail-closed)", async () => {
  const { db } = bancoFalso([], "timeout");
  let chamou = false;
  let lancou: unknown = null;
  try {
    await comVezOmie(db, "oben", "ListarPedidos", () => (chamou = true, Promise.resolve(null)), () => null);
  } catch (e) {
    lancou = e;
  }
  assertEquals(chamou, false);
  if (!(lancou instanceof CotaOmieIndisponivel)) throw new Error(`esperava CotaOmieIndisponivel, veio ${String(lancou)}`);
});

Deno.test("comVezOmie: timeout do fetch NÃO devolve a vez (o Omie pode seguir processando)", async () => {
  const { db, chamadas } = bancoFalso([LIVRE]);
  const timeout = new DOMException("Signal timed out.", "TimeoutError");
  let lancou: unknown = null;
  try {
    await comVezOmie(db, "oben", "ListarPedidos", () => Promise.reject(timeout), () => null);
  } catch (e) {
    lancou = e;
  }
  if (lancou !== timeout) throw new Error(`esperava o MESMO timeout re-lançado, veio ${String(lancou)}`);
  assertEquals(chamadas.map((c) => c.fn), ["omie_cota_tentar"]);
});

Deno.test("comVezOmie: liberar pendurado não pendura a entrega da resposta", async () => {
  const db: ClienteCota = {
    rpc: (fn) => fn === "omie_cota_tentar" ? Promise.resolve({ data: LIVRE, error: null }) : new Promise(() => {}),
  };
  assertEquals(await comVezOmie(db, "oben", "ListarPedidos", () => Promise.resolve(42), () => null, { prazoRpcMs: 20 }), 42);
});

Deno.test("comVezOmie: 'aguarde' que não registrou no banco RETÉM a vez (não libera)", async () => {
  const chamadas: string[] = [];
  const db: ClienteCota = {
    rpc: (fn) => {
      chamadas.push(fn);
      if (fn === "omie_cota_tentar") return Promise.resolve({ data: LIVRE, error: null });
      if (fn === "omie_cota_registrar_fault") return new Promise(() => {}); // banco pendurado
      return Promise.resolve({ data: true, error: null });
    },
  };
  await comVezOmie(
    db,
    "oben",
    "ListarPedidos",
    () => Promise.resolve("Consumo redundante detectado. Aguarde 47 segundos (REDUNDANT)"),
    (x) => x,
    { prazoRpcMs: 20 },
  );
  assertEquals(chamadas, ["omie_cota_tentar", "omie_cota_registrar_fault"]);
});

Deno.test("clienteCotaDoAmbiente: sem env → null; com env cria UMA vez", () => {
  let criados = 0;
  const criar = () => (criados++, { rpc: () => Promise.resolve({ data: null, error: null }) });
  assertEquals(clienteCotaDoAmbiente(criar, () => undefined)(), null);
  const obter = clienteCotaDoAmbiente(criar, (k) => (k === "SUPABASE_URL" ? "http://x" : "chave"));
  obter();
  obter();
  assertEquals(criados, 1);
});
