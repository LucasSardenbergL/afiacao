// Testa o CÓDIGO REAL de prazo-ia.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/analyze-unified-order/
//
// Foco (PR 3.3): (1) as DUAS chamadas do só-imagem cabem juntas no orçamento (abaixo do kill de
// ~150s); (2) sem tempo viável a chamada não é feita; (3) cancelamento do vendedor e prazo vencido
// são distinguidos pelos SINAIS, e erro comum não vira interrupção.
import {
  classificarInterrupcao,
  MINIMO_CHAMADA_MS,
  ORCAMENTO_REQUISICAO_MS,
  prazoDaChamadaMs,
  sinalDaChamada,
  TETO_ANALISE_MS,
  TETO_TRANSCRICAO_MS,
} from "./prazo-ia.ts";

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
