// index_test.ts — o HANDLER da `claude-spin-analyze` executado, com o SDK da Anthropic falso
// (`_shared/harness-ia_test.ts`). Roda com:
// deno test --no-remote --allow-read=supabase/functions supabase/functions/claude-spin-analyze/
//
// LGPD (scanner Lovable, "private data end up in logs"): quando o modelo não devolve `tool_use`, a edge
// logava a resposta INTEIRA — texto do modelo sobre a transcrição de uma ligação com cliente. O canário
// está na transcrição do body e no texto que a IA falsa devolve; o console é capturado e o canário não
// pode aparecer em nenhuma linha. No log ficam a forma (stop_reason, tipos de bloco) e o uso.
//
// O que este teste NÃO prova: o SDK de verdade, o modelo, nem o bundle servido.
import { ENV_TESTE, igual, instalarHarness } from "../_shared/harness-handler_test.ts";
import { ENV_IA, importarEdgeComAnthropicFalsa, instalarAnthropicFalsa } from "../_shared/harness-ia_test.ts";

const h = instalarHarness({ ...ENV_TESTE, ...ENV_IA });
const ia = instalarAnthropicFalsa();
await importarEdgeComAnthropicFalsa(new URL("./index.ts", import.meta.url));

const CANARIO = "ZUQUEVALDO";

ia.responder(() => ({
  stop_reason: "end_turn",
  content: [{ type: "text", text: `Não consegui estruturar: o cliente ${CANARIO} reclamou do prazo.` }],
  usage: { input_tokens: 11, output_tokens: 7 },
}));

Deno.test("LGPD log: sem tool_use, o log leva a forma da resposta — não o texto do modelo nem a transcrição", async () => {
  const metodos = ["log", "info", "warn", "error"] as const;
  const originais = metodos.map((m) => console[m]);
  const linhas: string[] = [];
  for (const m of metodos) {
    console[m] = (...args: unknown[]) => {
      linhas.push(args.map((a) => a instanceof Error ? `${a.stack ?? a.message}` : typeof a === "string" ? a : JSON.stringify(a)).join(" "));
    };
  }
  let status = 0;
  let corpo = "";
  try {
    ia.limpar();
    const res = await h.handler()(
      new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/claude-spin-analyze`, {
        method: "POST",
        headers: { Authorization: "Bearer jwt-employee", "content-type": "application/json" },
        body: JSON.stringify({ turns: [{ speaker: "customer", text: `Aqui é o ${CANARIO}, o pedido atrasou`, isFinal: true }] }),
      }),
    );
    status = res.status;
    corpo = await res.text();
  } finally {
    metodos.forEach((m, i) => { console[m] = originais[i]; });
  }
  const log = linhas.join("\n");

  igual(status, 502, "sem tool_use a edge responde 502");
  igual(ia.chamadas.length, 1, "a IA falsa não foi chamada — o teste não exercitou o caminho");
  // O corpo do 502 NÃO mudou (só o log mudou): ele continua devolvendo `raw` a quem chamou.
  if (!corpo.includes(CANARIO)) throw new Error("o corpo do 502 mudou — esta entrega é só de log");

  const vazou = log.split("\n").filter((l) => l.includes(CANARIO));
  if (vazou.length > 0) throw new Error(`dado pessoal no log (${vazou.length} linha(s)):\n${vazou.join("\n")}`);
  // Controle: o ramo que loga foi percorrido, e o diagnóstico (forma + uso) continua lá — sem isto,
  // "não achei o canário" passaria com o log vazio.
  for (const e of ["No tool_use in response", '"stop_reason":"end_turn"', '"blocos":["text"]', '"input_tokens":11']) {
    if (!log.includes(e)) throw new Error(`controle: o log não traz ${e}\n${log}`);
  }
});

for (const [probe, status, marca] of [[true, 200, "v1.1-pii-fora-do-log"], ["sim", 400, "v1.1-pii-fora-do-log"]] as const) {
  Deno.test(`sonda: probe=${JSON.stringify(probe)} responde ${status} com a versão e não chama a IA`, async () => {
    ia.limpar();
    const res = await h.handler()(
      new Request(`${ENV_TESTE.SUPABASE_URL}/functions/v1/claude-spin-analyze`, {
        method: "POST",
        headers: { Authorization: "Bearer jwt-employee", "content-type": "application/json" },
        body: JSON.stringify({ probe }),
      }),
    );
    igual(res.status, status, "status da sonda");
    igual((await res.json()).versao, marca, "versão servida");
    igual(ia.chamadas.length, 0, "a sonda gastou uma chamada de IA");
  });
}
