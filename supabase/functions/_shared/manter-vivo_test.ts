// Testa o CÓDIGO REAL de manter-vivo.ts no runtime real (Deno).
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/_shared/manter-vivo_test.ts
import { segurarWorker } from "./manter-vivo.ts";

function assert(cond: unknown, msg: string): void {
  if (!cond) throw new Error(msg);
}

Deno.test("registra o trabalho no waitUntil do runtime ANTES de ele terminar", async () => {
  const registrados: Promise<unknown>[] = [];
  let soltar!: () => void;
  const trabalho = new Promise<void>((r) => (soltar = r));
  const ok = segurarWorker(trabalho, { waitUntil: (p) => void registrados.push(p) });
  assert(ok === true, "devia devolver true com runtime presente");
  assert(registrados.length === 1, `esperado 1 registro síncrono, veio ${registrados.length}`);
  soltar();
  await registrados[0];
});

Deno.test("trabalho que REJEITA não vira rejeição no waitUntil (quem reporta é o await do handler)", async () => {
  let registrado: Promise<unknown> | null = null;
  const trabalho = Promise.reject(new Error("boom"));
  trabalho.catch(() => {}); // o handler aguarda e trata; aqui só evita unhandled no próprio teste
  segurarWorker(trabalho, { waitUntil: (p) => void (registrado = p) });
  assert(registrado !== null, "devia registrar");
  await registrado; // resolve, não lança
});

Deno.test("runtime sem waitUntil não registra e devolve false (o handler avisa no log)", () => {
  assert(segurarWorker(Promise.resolve(), {}) === false, "runtime sem waitUntil devia devolver false");
});
