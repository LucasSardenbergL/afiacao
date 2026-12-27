// Testa o CÓDIGO REAL de extracao-pedido-prazo-ia.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/_shared/extracao-pedido-prazo-ia_test.ts
//
// Foco (PR 3.3): (1) as DUAS chamadas do só-imagem cabem juntas no orçamento (abaixo do kill de
// ~150s); (2) sem tempo viável a chamada não é feita; (3) cancelamento do vendedor e prazo vencido
// são distinguidos pelos SINAIS, e erro comum não vira interrupção.
import {
  classificarInterrupcao,
  correrAteSinal,
  MINIMO_CHAMADA_MS,
  ORCAMENTO_REQUISICAO_MS,
  prazoDaChamadaMs,
  sinalDaChamada,
  TETO_ANALISE_MS,
  TETO_TRANSCRICAO_MS,
} from "./extracao-pedido-prazo-ia.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`${msg ?? "assertEquals"}: ${ja} !== ${jb}`);
}

Deno.test("o orçamento fica abaixo do kill (~150s) e a 2ª chamada recebe só o que SOBRA", () => {
  assertEquals(ORCAMENTO_REQUISICAO_MS < 150_000, true);
  const inicio = 1_000_000;
  // A transcrição gastou 50s: a análise não pode ter os 110s inteiros.
  const prazo = prazoDaChamadaMs(inicio, inicio + TETO_TRANSCRICAO_MS - 10_000, TETO_ANALISE_MS);
  assertEquals(prazo, ORCAMENTO_REQUISICAO_MS - (TETO_TRANSCRICAO_MS - 10_000));
  // Começo da requisição: vale o teto da chamada.
  assertEquals(prazoDaChamadaMs(inicio, inicio, TETO_TRANSCRICAO_MS), TETO_TRANSCRICAO_MS);
});

Deno.test("sem tempo viável a chamada NÃO é feita (0), em vez de nascer condenada", () => {
  const inicio = 0;
  assertEquals(prazoDaChamadaMs(inicio, ORCAMENTO_REQUISICAO_MS - MINIMO_CHAMADA_MS + 1, TETO_ANALISE_MS), 0);
  assertEquals(prazoDaChamadaMs(inicio, ORCAMENTO_REQUISICAO_MS + 1, TETO_ANALISE_MS), 0);
  // Controle: com exatamente o mínimo, ainda chama.
  assertEquals(prazoDaChamadaMs(inicio, ORCAMENTO_REQUISICAO_MS - MINIMO_CHAMADA_MS, TETO_ANALISE_MS), MINIMO_CHAMADA_MS);
});

Deno.test("cancelamento do vendedor é 'cancelada'; prazo vencido é 'prazo'; erro comum é null", async () => {
  const vendedor = new AbortController();
  const s1 = sinalDaChamada(vendedor.signal, 60_000);
  assertEquals(classificarInterrupcao(vendedor.signal, s1), null, "nada aconteceu ainda");
  vendedor.abort();
  assertEquals(s1.aborted, true, "o cancelamento propaga para a chamada ao LLM");
  assertEquals(classificarInterrupcao(vendedor.signal, s1), "cancelada");

  const outro = new AbortController();
  const s2 = sinalDaChamada(outro.signal, 10);
  await new Promise((r) => setTimeout(r, 40));
  assertEquals(classificarInterrupcao(outro.signal, s2), "prazo");

  const s3 = sinalDaChamada(undefined, 60_000);
  assertEquals(classificarInterrupcao(undefined, s3), null);
});

Deno.test("Codex P0: o prazo corta a ESPERA do SDK (Retry-After), não só o fetch", async () => {
  // A chamada que nunca volta é o `sleep` do Retry-After: o sinal não a corta, `correrAteSinal` corta.
  const controle = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const nuncaVolta = new Promise<string>((resolve) => { timer = setTimeout(() => resolve("tarde"), 5_000); });
  const inicio = Date.now();
  setTimeout(() => controle.abort(new DOMException("prazo", "TimeoutError")), 20);
  let motivo = "";
  try {
    await correrAteSinal(nuncaVolta, controle.signal);
  } catch (e) {
    motivo = (e as DOMException).name;
  } finally {
    clearTimeout(timer);
  }
  assertEquals(motivo, "TimeoutError", "rejeitou com o motivo do sinal");
  if (Date.now() - inicio > 1_000) throw new Error("esperou a chamada em vez de soltar no abort");
  // Controle: sem abort, devolve o valor da chamada.
  assertEquals(await correrAteSinal(Promise.resolve("ok"), new AbortController().signal), "ok", "controle");
});
