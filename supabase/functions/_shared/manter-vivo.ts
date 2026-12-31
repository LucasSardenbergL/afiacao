// Mantém o worker vivo enquanto o trabalho SÍNCRONO da edge roda — sem responder mais cedo.
//
// O gateway derruba a request aos 150s (504 IDLE_TIMEOUT). Sem request viva e sem promise no `waitUntil`, o
// runtime aposenta o worker (EarlyDrop) no meio do trabalho. Medido no `omie-sync-pedidos-compra` (2026-10-18)
// e na captura de preços Sayerlack (run dffbdb34, 2026-12-25). Teto real: wall-clock do worker, ~400s.
// Mesma lógica de `omie-sync-pedidos-compra/manter-vivo.ts` (cópia local daquela edge: movê-la obrigaria a
// republicar uma edge que não mudou). → docs/agent/sync.md

interface RuntimeComWaitUntil {
  waitUntil?: (p: Promise<unknown>) => void;
}

/**
 * Registra `trabalho` no `EdgeRuntime.waitUntil`. A rejeição é engolida SÓ na cópia entregue ao runtime — quem
 * trata o erro é o `await` do handler. Devolve false fora do edge-runtime (Deno puro/testes).
 */
export function segurarWorker(
  trabalho: Promise<unknown>,
  runtime: RuntimeComWaitUntil | undefined = (globalThis as { EdgeRuntime?: RuntimeComWaitUntil }).EdgeRuntime,
): boolean {
  if (typeof runtime?.waitUntil !== "function") return false;
  runtime.waitUntil(trabalho.then(() => undefined, () => undefined));
  return true;
}
