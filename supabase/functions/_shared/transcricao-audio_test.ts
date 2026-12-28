// transcricao-audio_test.ts — o módulo que chama a ElevenLabs, com `fetch` falso. Áudio e texto inventados.
// O comportamento da edge do ditado está em `elevenlabs-transcribe/caracterizacao_test.ts`.
import { igual } from "./harness-handler_test.ts";
import { transcreverAudio } from "./transcricao-audio.ts";

const CHAVE = "sk_chave-secreta-de-teste";
const AUDIO = { bytes: new Uint8Array([1, 2, 3]), mime: "audio/ogg" };

function deps(responder: (r: Request) => Response | Promise<Response>, chave = CHAVE) {
  const pedidos: Request[] = [];
  const buscar = (async (url: string, init?: RequestInit) => {
    const r = new Request(url, init);
    pedidos.push(r);
    return await responder(r);
  }) as typeof fetch;
  return { pedidos, deps: { buscar, chave, sinal: new AbortController().signal } };
}
const responde = (corpo: unknown, status = 200) => () =>
  new Response(typeof corpo === "string" ? corpo : JSON.stringify(corpo), { status });

Deno.test("transcreverAudio: sucesso devolve texto cru, words e o id da transcrição", async () => {
  const words = [{ text: "lixa" }];
  const d = deps(responde({ text: " lixa ", words, transcription_id: "t-1" }));
  igual(await transcreverAudio(AUDIO, d.deps), { ok: true, texto: " lixa ", words, transcricaoId: "t-1" }, "sucesso");
});

Deno.test("transcreverAudio: sem words nem id, os campos opcionais não aparecem", async () => {
  for (const extra of [{}, { transcription_id: null, words: null }, { transcription_id: "" }]) {
    const d = deps(responde({ text: "lixa", ...extra }));
    igual(await transcreverAudio(AUDIO, d.deps), { ok: true, texto: "lixa" }, JSON.stringify(extra));
  }
});

Deno.test("transcreverAudio: sem nome informado, o arquivo vai como `audio` (LGPD §3.1: só bytes e tipo)", async () => {
  const d = deps(responde({ text: "lixa" }));
  await transcreverAudio(AUDIO, d.deps);
  const f = (await d.pedidos[0].formData()).get("file") as File;
  igual([f.name, f.type, [...new Uint8Array(await f.arrayBuffer())]], ["audio", "audio/ogg", [1, 2, 3]], "arquivo");
});

for (const [nome, corpo] of [["vazio", { text: "" }], ["só espaços", { text: " \n\t " }], ["ausente", {}]] as const) {
  Deno.test(`transcreverAudio: text ${nome} → vazio, e o id sobrevive para poder ser apagado`, async () => {
    const d = deps(responde({ ...corpo, transcription_id: "t-2" }));
    const r = await transcreverAudio(AUDIO, d.deps);
    igual(r, {
      ok: false,
      falha: "vazio",
      texto: "text" in corpo ? corpo.text : "",
      transcricaoId: "t-2",
    }, nome);
  });
}

for (const [status, falha] of [[400, "recusado"], [401, "recusado"], [422, "recusado"], [429, "recusado"], [499, "recusado"], [500, "transporte"], [503, "transporte"]] as const) {
  Deno.test(`transcreverAudio: ${status} → ${falha}, com o status`, async () => {
    const d = deps(responde("motivo", status));
    igual(await transcreverAudio(AUDIO, d.deps), { ok: false, falha, detalhe: "motivo", status }, String(status));
  });
}

Deno.test("transcreverAudio: rede fora e 200 ilegível → transporte SEM status, e não lança", async () => {
  const rede = await transcreverAudio(AUDIO, deps(() => Promise.reject(new TypeError("sem rede"))).deps);
  igual(rede, { ok: false, falha: "transporte", detalhe: "TypeError: sem rede" }, "rede");
  for (const corpo of ["<html>", "null"]) {
    const r = await transcreverAudio(AUDIO, deps(responde(corpo)).deps);
    igual([r.ok, !r.ok && r.falha, "status" in r], [false, "transporte", false], corpo);
  }
});

Deno.test("transcreverAudio: sinal abortado interrompe a chamada → transporte", async () => {
  const c = new AbortController();
  const buscar = ((_u: string, init?: RequestInit) =>
    new Promise((_ok, falhar) => {
      init?.signal?.addEventListener("abort", () => falhar(init.signal!.reason));
    })) as typeof fetch;
  const p = transcreverAudio(AUDIO, { buscar, chave: CHAVE, sinal: c.signal });
  c.abort();
  const r = await p;
  igual([r.ok, !r.ok && r.falha], [false, "transporte"], "abortado");
});

Deno.test("transcreverAudio: a chave nunca aparece no resultado de erro", async () => {
  const casos: [string, Parameters<typeof deps>[0], string][] = [
    ["4xx que ecoa a chave", responde(`invalid key ${CHAVE} (${CHAVE})`, 401), CHAVE],
    ["5xx que ecoa a chave", responde(`upstream ${CHAVE}`, 502), CHAVE],
    ["exceção que cita a chave", () => Promise.reject(new Error(`header ${CHAVE}`)), CHAVE],
    // O cabeçalho sai sem as pontas: a ElevenLabs ecoa a chave APARADA, que não é igual à configurada.
    ["chave com espaço e quebra nas pontas", responde("invalid key sk_aparada", 401), " sk_aparada\n"],
    // Chave colada errada: aqui quem reclama do cabeçalho é o próprio runtime, antes da rede.
    ["chave com quebra de linha no meio", responde({ text: "x" }), "sk_parte1\nsk_parte2"],
    ["chave com caractere fora do ASCII", responde({ text: "x" }), "sk_parte1€sk_parte2"],
  ];
  for (const [nome, responder, chave] of casos) {
    const r = await transcreverAudio(AUDIO, deps(responder, chave).deps);
    igual(r.ok, false, `${nome}: tinha de falhar`);
    const saida = JSON.stringify(r);
    for (const pedaco of chave.split(/[\s€]/).filter(Boolean)) igual(saida.includes(pedaco), false, `${nome}: vazou em ${saida}`);
  }
});

Deno.test("transcreverAudio: id que não é texto é ignorado, e text que não é texto é resposta ilegível", async () => {
  igual(await transcreverAudio(AUDIO, deps(responde({ text: "", transcription_id: 42 })).deps), {
    ok: false,
    falha: "vazio",
    texto: "",
  }, "id numérico");
  const r = await transcreverAudio(AUDIO, deps(responde({ text: 42 })).deps);
  igual([r.ok, !r.ok && r.falha, "status" in r], [false, "transporte", false], "text numérico");
});

Deno.test("transcreverAudio: motivo de aborto que não vira texto também não lança", async () => {
  const r = await transcreverAudio(AUDIO, deps(() => Promise.reject(Object.create(null))).deps);
  igual([r.ok, !r.ok && r.falha], [false, "transporte"], "motivo exótico");
});
