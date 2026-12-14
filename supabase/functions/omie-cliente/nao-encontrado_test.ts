// Sem rede (`--no-remote` do test:edges): assert inline.
function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (a !== b) throw new Error(msg ?? `esperado ${String(b)}, veio ${String(a)}`);
}
import { omieNaoEncontrou } from "./nao-encontrado.ts";

Deno.test("EOF do ListarClientes filtrado (texto medido nos logs de 2026-12-14) = não encontrado", () => {
  assertEquals(omieNaoEncontrou("ERROR: Não existem registros para a página [1]!"), true);
});

Deno.test("EOF sem o prefixo ERROR e em outra página = não encontrado", () => {
  assertEquals(omieNaoEncontrou("Não existem registros para a página [3]!"), true);
});

Deno.test("marcadores legados continuam valendo", () => {
  assertEquals(omieNaoEncontrou("Nenhum registro encontrado"), true);
  assertEquals(omieNaoEncontrou("Cliente não encontrado"), true);
  assertEquals(omieNaoEncontrou("Cadastro não localizado"), true);
});

Deno.test("erro de verdade NÃO vira não encontrado (credencial, consumo, transitório)", () => {
  assertEquals(omieNaoEncontrou("ERROR: A chave de acesso não é válida"), false);
  assertEquals(omieNaoEncontrou("Consumo redundante detectado"), false);
  assertEquals(omieNaoEncontrou("SOAP-ERROR: Broken response from Application Server"), false);
});

Deno.test("ausente não é não encontrado", () => {
  assertEquals(omieNaoEncontrou(null), false);
  assertEquals(omieNaoEncontrou(undefined), false);
  assertEquals(omieNaoEncontrou(""), false);
});
