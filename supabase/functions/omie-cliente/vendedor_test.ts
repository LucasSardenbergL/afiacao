// Sem rede (`--no-remote` do test:edges): assert inline.
function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (a !== b) throw new Error(msg ?? `esperado ${String(b)}, veio ${String(a)}`);
}
import { consistenciaVendedores } from "./vendedor.ts";

Deno.test("consistenciaVendedores: conta sem vendedor (autocadastro) não diverge", () => {
  assertEquals(consistenciaVendedores([
    { codigo_vendedor: 8689670842, nome_vendedor: "REGINA" },
    { codigo_vendedor: null, nome_vendedor: null },
    { codigo_vendedor: null, nome_vendedor: null },
  ]), true);
});

Deno.test("consistenciaVendedores: mesmo nome com caixa/espaço diferente é consistente", () => {
  assertEquals(consistenciaVendedores([
    { codigo_vendedor: 1, nome_vendedor: "Regina " },
    { codigo_vendedor: 2, nome_vendedor: "REGINA" },
  ]), true);
});

Deno.test("consistenciaVendedores: dois nomes distintos com vendedor divergem", () => {
  assertEquals(consistenciaVendedores([
    { codigo_vendedor: 1, nome_vendedor: "REGINA" },
    { codigo_vendedor: 2, nome_vendedor: "LUCAS" },
    { codigo_vendedor: null, nome_vendedor: null },
  ]), false);
});

Deno.test("consistenciaVendedores: código presente com nome ilegível continua divergindo (fail-closed)", () => {
  assertEquals(consistenciaVendedores([
    { codigo_vendedor: 1, nome_vendedor: "REGINA" },
    { codigo_vendedor: 2, nome_vendedor: null },
  ]), false);
});

Deno.test("consistenciaVendedores: nenhum vendedor em lugar nenhum é consistente (como antes)", () => {
  assertEquals(consistenciaVendedores([{ codigo_vendedor: null, nome_vendedor: null }]), true);
  assertEquals(consistenciaVendedores([]), true);
});
