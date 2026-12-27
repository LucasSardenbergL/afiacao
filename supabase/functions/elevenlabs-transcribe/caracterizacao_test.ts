// caracterizacao_test.ts — FOTOGRAFIA da `elevenlabs-transcribe` (F1.5 do agente de pedido por WhatsApp): o
// que a edge SERVE e o que ela PEDE à ElevenLabs, por igualdade exata.
//
// Gravada contra o código ANTES de a chamada paga virar `_shared/transcricao-audio.ts`, e tem de continuar
// verde DEPOIS sem edição. Por isso não importa módulo da edge nem o compartilhado: o `index.ts` entra por
// URL, pelo harness. Atende o ditado por voz do app (3 telas); diferença aqui é o que o vendedor vai ver.
//
// O que NÃO prova: a ElevenLabs de verdade, o gateway do Supabase e o bundle servido. O campo `audio`
// enviado como TEXTO (nenhuma tela faz isso) também fica fora: ver o corpo do PR da F1.5.
// Todo áudio e toda transcrição daqui são inventados.
import { ENV_TESTE, igual, instalarHarness, USUARIOS_TESTE } from "../_shared/harness-handler_test.ts";

const CHAVE = "chave-eleven-de-teste";
const ENV: Record<string, string> = {
  ...ENV_TESTE,
  SUPABASE_ANON_KEY: "anon-de-teste",
  ELEVENLABS_API_KEY: CHAVE,
};
const h = instalarHarness(ENV);
await import(new URL("./index.ts", import.meta.url).href);

const URL_ELEVEN = "https://api.elevenlabs.io/v1/speech-to-text";
const CORS = {
  "access-control-allow-headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
  "access-control-allow-origin": "*",
};
const CABECALHOS = { ...CORS, "content-type": "application/json" };

const b64 = (o: unknown) => btoa(JSON.stringify(o)).replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
const jwt = (claims: Record<string, unknown>) =>
  `${b64({ alg: "HS256", typ: "JWT" })}.${b64({ exp: 4102444800, ...claims })}.YXNzaW5hdHVyYQ`;
const JWT_OK = jwt({ sub: "u-ditado" });
const JWT_SEM_SUB = jwt({ papel: "nenhum" });
// O `getClaims` de token HS256 valida em `/auth/v1/user`, que o harness simula por esta tabela.
for (const t of [JWT_OK, JWT_SEM_SUB]) USUARIOS_TESTE[t] = { id: "u-ditado", roles: [] };

const COTA_OK = { permitido: true, usado_hora: 1, limite_hora: 30, usado_dia: 1, limite_dia: 100 };
const BYTES = new Uint8Array([0, 255, 13, 10, 45, 45, 1, 128]);
const audio = (nome = "ditado.webm", type = "audio/webm;codecs=opus", bytes: Uint8Array = BYTES) =>
  new File([bytes as BlobPart], nome, { type });

interface Saida {
  status: number;
  cabecalhos: Record<string, string>;
  corpo: string;
  /** Caminhos de TODO request, em ordem — inclusive auth e cota. */
  caminhos: string[];
  /** O que foi mandado à ElevenLabs, campo a campo e na ordem. */
  eleven: { metodo: string; url: string; chave: string | null; campos: unknown[] }[];
  logs: string[];
}

async function rodar(op: {
  arquivo?: File | null;
  token?: string | null;
  cota?: unknown;
  eleven?: () => Response | Promise<Response>;
  env?: Record<string, string | undefined>;
  corpoCru?: { corpo: BodyInit; tipo: string };
}): Promise<Saida> {
  h.limpar();
  const eleven: Saida["eleven"] = [];
  h.responderForaDoGate(async (r) => {
    if (r.url.startsWith("https://api.elevenlabs.io/")) {
      const campos: unknown[] = [];
      for (const [k, v] of (await r.formData()).entries()) {
        campos.push(
          typeof v === "string"
            ? [k, v]
            : [k, { nome: v.name, tipo: v.type, bytes: [...new Uint8Array(await v.arrayBuffer())].slice(0, 64), tamanho: v.size }],
        );
      }
      eleven.push({ metodo: r.method, url: r.url, chave: r.headers.get("xi-api-key"), campos });
      return await (op.eleven ?? (() => Response.json({ text: "duas lixas", words: [] })))();
    }
    return Response.json(op.cota ?? COTA_OK);
  });

  const form = new FormData();
  if (op.arquivo !== null) form.append("audio", op.arquivo ?? audio());
  const headers: Record<string, string> = {};
  if (op.token !== null) headers.Authorization = `Bearer ${op.token ?? JWT_OK}`;
  if (op.corpoCru) headers["content-type"] = op.corpoCru.tipo;

  const logs: string[] = [];
  const original = { log: console.log, error: console.error, warn: console.warn };
  const anotar = (nivel: string) => (...a: unknown[]) => void logs.push([nivel, ...a.map(String)].join(" "));
  const antes = { ...ENV };
  for (const [k, v] of Object.entries(op.env ?? {})) {
    if (v === undefined) delete ENV[k];
    else ENV[k] = v;
  }
  Object.assign(console, { log: anotar("log"), error: anotar("error"), warn: anotar("warn") });
  try {
    const r = await h.handler()(
      new Request("https://ref-de-teste.supabase.co/functions/v1/elevenlabs-transcribe", {
        method: "POST",
        headers,
        body: op.corpoCru?.corpo ?? form,
      }),
    );
    return {
      status: r.status,
      cabecalhos: Object.fromEntries([...r.headers.entries()].sort()),
      corpo: await r.text(),
      caminhos: h.chamadas.map((c) => new URL(c.url).pathname),
      eleven,
      logs,
    };
  } finally {
    Object.assign(console, original);
    Object.assign(ENV, antes);
  }
}

const CAMINHO_FELIZ = ["/auth/v1/user", "/rest/v1/rpc/ia_consumir_cota", "/v1/speech-to-text"];
const LOG_RECEBIDO = "log Received audio file: ditado.webm size: 8 type: audio/webm;codecs=opus";

Deno.test("caracterização: sucesso devolve {text, words} e manda arquivo, modelo e idioma, nessa ordem", async () => {
  const words = [{ text: "duas", start: 0.1, end: 0.4, type: "word" }, { text: " ", type: "spacing" }];
  const s = await rodar({
    eleven: () => Response.json({ language_code: "por", text: "duas lixas", words, transcription_id: "t-1" }),
  });
  igual(s, {
    status: 200,
    cabecalhos: CABECALHOS,
    corpo: JSON.stringify({ text: "duas lixas", words }),
    caminhos: CAMINHO_FELIZ,
    eleven: [{
      metodo: "POST",
      url: URL_ELEVEN,
      chave: CHAVE,
      campos: [
        ["file", { nome: "ditado.webm", tipo: "audio/webm;codecs=opus", bytes: [...BYTES], tamanho: 8 }],
        ["model_id", "scribe_v2"],
        ["language_code", "por"],
      ],
    }],
    logs: [LOG_RECEBIDO],
  }, "sucesso");
});

Deno.test("caracterização: nome com acento passa como veio", async () => {
  const s = await rodar({ arquivo: audio("gravação 1.m4a", "audio/x-m4a") });
  igual(s.eleven[0].campos[0], [
    "file",
    { nome: "gravação 1.m4a", tipo: "audio/x-m4a", bytes: [...BYTES], tamanho: 8 },
  ], "arquivo repassado");
});

Deno.test("caracterização: parte do multipart SEM content-type → 400, tipo vazio nunca chega à ElevenLabs", async () => {
  const s = await rodar({
    corpoCru: {
      tipo: "multipart/form-data; boundary=xx",
      corpo: '--xx\r\nContent-Disposition: form-data; name="audio"; filename="a.webm"\r\n\r\nabc\r\n--xx--\r\n',
    },
  });
  igual([s.status, s.corpo, s.caminhos], [400, '{"error":"Formato de áudio não suportado"}', ["/auth/v1/user"]], "parte sem tipo");
});

// Corpo 200 esquisito da ElevenLabs: o que a tela recebe em cada um.
const CORPOS_200: [string, string, string][] = [
  ["text vazio", '{"text":"","words":[]}', '{"text":"","words":[]}'],
  ["só espaços passam SEM trim", '{"text":"  ","words":[]}', '{"text":"  ","words":[]}'],
  ["espaço nas pontas é preservado", '{"text":" oi ","words":[]}', '{"text":" oi ","words":[]}'],
  ["text vazio com words preserva words", '{"text":"","words":[{"text":"x"}]}', '{"text":"","words":[{"text":"x"}]}'],
  ["sem text nem words", "{}", '{"text":"","words":[]}'],
  ["words ausente", '{"text":"oi"}', '{"text":"oi","words":[]}'],
  ["words nulo", '{"text":"oi","words":null}', '{"text":"oi","words":[]}'],
];
for (const [nome, daEleven, esperado] of CORPOS_200) {
  Deno.test(`caracterização: 200 da ElevenLabs, ${nome}`, async () => {
    const s = await rodar({ eleven: () => new Response(daEleven) });
    igual([s.status, s.cabecalhos, s.corpo, s.logs], [200, CABECALHOS, esperado, [LOG_RECEBIDO]], nome);
  });
}

for (const status of [400, 401, 413, 422, 429, 500, 503]) {
  Deno.test(`caracterização: ElevenLabs ${status} → a edge repassa o MESMO status, sem o detalhe`, async () => {
    const s = await rodar({ eleven: () => new Response("motivo de teste", { status }) });
    igual([s.status, s.cabecalhos, s.corpo, s.logs], [
      status,
      CABECALHOS,
      '{"error":"Erro no serviço de transcrição"}',
      [LOG_RECEBIDO, `error ElevenLabs API error: ${status} motivo de teste`],
    ], `status ${status}`);
  });
}

const corpoQueQuebra = () =>
  new ReadableStream({
    start(c) {
      c.error(new TypeError("conexão caiu"));
    },
  });
const ERRO_500 = '{"error":"Erro ao processar transcrição"}';
const FALHAS: [string, () => Response | Promise<Response>, string][] = [
  ["rede fora", () => Promise.reject(new TypeError("sem rede")), "TypeError: sem rede"],
  ["corpo do erro interrompido", () => new Response(corpoQueQuebra(), { status: 503 }), "TypeError: conexão caiu"],
  ["corpo do sucesso interrompido", () => new Response(corpoQueQuebra()), "TypeError: conexão caiu"],
];
for (const [nome, eleven, log] of FALHAS) {
  Deno.test(`caracterização: ${nome} → 500 genérico`, async () => {
    const s = await rodar({ eleven });
    igual([s.status, s.cabecalhos, s.corpo, s.logs], [
      500,
      CABECALHOS,
      ERRO_500,
      [LOG_RECEBIDO, `error Error in elevenlabs-transcribe: ${log}`],
    ], nome);
  });
}
for (const [nome, corpo, tipoErro] of [["não-JSON", "<html>", "SyntaxError"], ["null", "null", "TypeError"]]) {
  Deno.test(`caracterização: 200 com corpo ${nome} → 500 genérico`, async () => {
    const s = await rodar({ eleven: () => new Response(corpo) });
    igual([s.status, s.cabecalhos, s.corpo], [500, CABECALHOS, ERRO_500], nome);
    // O texto da exceção é do V8 e muda com a versão; o tipo e o prefixo são da edge.
    igual(s.logs.length, 2, "duas linhas de log");
    igual(s.logs[1].startsWith(`error Error in elevenlabs-transcribe: ${tipoErro}: `), true, `log: ${s.logs[1]}`);
  });
}

// ── Recusas ANTES da chamada paga: nenhuma pode tocar a ElevenLabs ────────────
const SO_AUTH = ["/auth/v1/user"];
const RECUSAS: [string, Parameters<typeof rodar>[0], number, string, string[]][] = [
  ["sem credencial", { token: null }, 401, "Não autorizado", []],
  ["token recusado", { token: jwt({ sub: "outro" }) }, 401, "Token inválido", SO_AUTH],
  ["token sem sub", { token: JWT_SEM_SUB }, 401, "Token inválido", SO_AUTH],
  ["chave não configurada", { env: { ELEVENLABS_API_KEY: undefined } }, 500, "Serviço de transcrição não configurado", SO_AUTH],
  ["sem arquivo", { arquivo: null }, 400, "Arquivo de áudio não fornecido", SO_AUTH],
  // `File` sem tipo sai do FormData do navegador como application/octet-stream, e a edge recusa.
  ["arquivo sem tipo", { arquivo: audio("a.webm", "") }, 400, "Formato de áudio não suportado", SO_AUTH],
  ["tipo não suportado", { arquivo: audio("a.txt", "text/plain") }, 400, "Formato de áudio não suportado", SO_AUTH],
  [
    "acima de 10 MB",
    { arquivo: audio("a.webm", "audio/webm", new Uint8Array(10 * 1024 * 1024 + 1)) },
    400,
    "Arquivo muito grande (máximo 10MB)",
    SO_AUTH,
  ],
  ["corpo que não é multipart", { corpoCru: { corpo: "x", tipo: "text/plain" } }, 500, "Erro ao processar transcrição", SO_AUTH],
];
for (const [nome, op, status, erro, caminhos] of RECUSAS) {
  Deno.test(`caracterização: ${nome} → ${status} sem cota e sem ElevenLabs`, async () => {
    const s = await rodar(op);
    igual([s.status, s.cabecalhos, s.corpo, s.caminhos], [status, CABECALHOS, JSON.stringify({ error: erro }), caminhos], nome);
  });
}

Deno.test("caracterização: exatamente 10 MB passa inteiro", async () => {
  const s = await rodar({ arquivo: audio("a.webm", "audio/webm", new Uint8Array(10 * 1024 * 1024)) });
  igual(s.status, 200, "status");
  igual((s.eleven[0].campos[0] as [string, { tamanho: number }])[1].tamanho, 10 * 1024 * 1024, "tamanho repassado");
});

for (const tipo of ["audio/mpeg", "audio/wav", "audio/ogg", "audio/webm", "audio/mp4", "audio/x-m4a"]) {
  Deno.test(`caracterização: ${tipo} é aceito e repassado`, async () => {
    const s = await rodar({ arquivo: audio("a", tipo) });
    igual([s.status, (s.eleven[0].campos[0] as [string, { tipo: string }])[1].tipo], [200, tipo], tipo);
  });
}

Deno.test("caracterização: cota estourada → 429 com Retry-After e sem ElevenLabs", async () => {
  const s = await rodar({ cota: { permitido: false, motivo: "hora", limite_hora: 30, libera_em_segundos: 120 } });
  igual([s.status, s.cabecalhos, s.caminhos], [429, { ...CABECALHOS, "retry-after": "120" }, CAMINHO_FELIZ.slice(0, 2)], "cota");
  igual(s.corpo.includes("30 transcrições de áudio"), true, `mensagem: ${s.corpo}`);
});

Deno.test("caracterização: OPTIONS responde CORS sem fetch", async () => {
  h.limpar();
  const r = await h.handler()(new Request("https://ref-de-teste.supabase.co/x", { method: "OPTIONS" }));
  igual([r.status, await r.text(), r.headers.get("access-control-allow-origin"), h.chamadas.length], [200, "ok", "*", 0], "OPTIONS");
});
