// modo-rotas_test.ts — o modo da loja decide que rota escreve (giro de corante, Fase 2 PR 6).
// Roda no CI via `bun run test:edges` (deno test --no-remote) — SEM import remoto.
import { linhaDoToken, respostaForaDoModo, type RotaDoAgente, rotaPermitida, umaLojaEscreveFormulas } from "./modo-rotas.ts";
import { camposDeEnfileiramento } from "./promocao-fila.ts";
import { modoPromove } from "./preparacoes.ts";

function assertEq(atual: unknown, esperado: unknown, msg: string) {
  if (JSON.stringify(atual) !== JSON.stringify(esperado)) {
    throw new Error(`${msg}: esperado ${JSON.stringify(esperado)}, veio ${JSON.stringify(atual)}`);
  }
}

const TODAS: RotaDoAgente[] = [
  "heartbeat",
  "test",
  "catalogs",
  "formulas",
  "keys-snapshot",
  "preparations",
  "preparations/plano",
];

Deno.test("modos antigos aceitam toda rota — comportamento inalterado", () => {
  for (const modo of ["csv_only", "shadow_mode", "automatic_primary"]) {
    for (const rota of TODAS) assertEq(rotaPermitida(modo, rota), true, `${modo} ${rota}`);
  }
});

Deno.test("preparations_only: só heartbeat, test e preparações; catálogo/fórmulas/snapshot recusados", () => {
  const aceitas = TODAS.filter((r) => rotaPermitida("preparations_only", r));
  assertEq(aceitas, ["heartbeat", "test", "preparations", "preparations/plano"], "aceitas");
  for (const rota of ["catalogs", "formulas", "keys-snapshot"] as RotaDoAgente[]) {
    assertEq(rotaPermitida("preparations_only", rota), false, rota);
  }
});

Deno.test("modo desconhecido é fail-closed em TODA rota", () => {
  for (const modo of ["", "PREPARATIONS_ONLY", "manual", "automatic_secondary"]) {
    for (const rota of TODAS) assertEq(rotaPermitida(modo, rota), false, `${JSON.stringify(modo)} ${rota}`);
  }
});

Deno.test("422 anuncia o modo e o motivo fixo", () => {
  assertEq(respostaForaDoModo("preparations_only"), {
    status: 422,
    corpo: { ok: false, error: "rota_fora_do_modo", integration_mode: "preparations_only" },
  }, "corpo");
});

Deno.test("fila por tipo: preparations_only enfileira só preparations; automatic_primary enfileira tudo", () => {
  const pend = { promocao_status: "pendente" };
  for (const tipo of ["catalogs", "formulas", "preparations"]) {
    assertEq(camposDeEnfileiramento("automatic_primary", tipo), pend, `automatic_primary ${tipo}`);
  }
  assertEq(camposDeEnfileiramento("preparations_only", "preparations"), pend, "preparations_only preparations");
  for (const tipo of ["catalogs", "formulas", "keys_snapshot", ""]) {
    assertEq(camposDeEnfileiramento("preparations_only", tipo), undefined, `preparations_only ${tipo}`);
  }
  assertEq(modoPromove("preparations_only"), true, "preparations_only promove preparações");
  assertEq(modoPromove("shadow_mode"), false, "shadow_mode não promove");
});

Deno.test("linhaDoToken: mesma loja em duas contas → só a do token; nenhuma ou duas → null", () => {
  const oben = { account: "oben", sync_token: "tok-a" };
  const colacor = { account: "colacor", sync_token: "tok-b" };
  assertEq(linhaDoToken([oben, colacor], "tok-b")?.account, "colacor", "acha a da conta certa");
  assertEq(linhaDoToken([oben, colacor], "tok-a")?.account, "oben", "e a outra");
  assertEq(linhaDoToken([oben, colacor], "tok-c"), null, "token que não casa");
  assertEq(linhaDoToken([oben, { account: "x", sync_token: "tok-a" }], "tok-a"), null, "ambíguo → null");
  assertEq(linhaDoToken([{ account: "y", sync_token: null }], ""), null, "token vazio nunca casa");
  assertEq(linhaDoToken([{ account: "y", sync_token: "tok-a" }], "tok-ab"), null, "prefixo não casa");
  assertEq(linhaDoToken([], "tok-a"), null, "sem linhas");
});

Deno.test("reenvio idêntico: a M02 (preparations_only) não conta como outra loja de fórmulas", () => {
  const m01 = { integration_mode: "automatic_primary" };
  const m02 = { integration_mode: "preparations_only" };
  assertEq(umaLojaEscreveFormulas([m01]), true, "só a M01");
  assertEq(umaLojaEscreveFormulas([m01, m02]), true, "M01 + M02: o atalho segue");
  assertEq(umaLojaEscreveFormulas([m01, { integration_mode: "shadow_mode" }]), false, "duas que escrevem: sem atalho");
  assertEq(umaLojaEscreveFormulas([m02]), false, "nenhuma que escreve");
  assertEq(umaLojaEscreveFormulas([]), false, "sem loja");
});
