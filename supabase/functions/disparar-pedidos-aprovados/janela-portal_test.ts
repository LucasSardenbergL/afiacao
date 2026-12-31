// `eq` local em vez de std/assert remoto: `test:edges` roda com `--no-remote`.
import { abririaEnvioNovoAoPortal, ehRecusaDefinitivaPortal, outrosFornecedoresFechados, portalSayerlackFechado } from "./janela-portal.ts";

function eq(atual: unknown, esperado: unknown, msg: string) {
  if (atual !== esperado) throw new Error(`${msg}: esperado ${esperado}, veio ${atual}`);
}

// Instantes em UTC; SP = UTC−3 (sem horário de verão desde 2019). 10/10/2026 é sábado.
const casos: Array<[string, boolean, string]> = [
  ["2026-10-10T14:59:00Z", false, "sábado 11:59 SP — aberto"],
  ["2026-10-10T15:00:00Z", true, "sábado 12:00 SP — fecha"],
  ["2026-10-11T02:30:00Z", true, "sábado 23:30 SP (domingo em UTC) — fechado"],
  ["2026-10-11T15:00:00Z", true, "domingo meio-dia — fechado"],
  ["2026-10-12T08:59:00Z", true, "segunda 05:59 SP — fechado"],
  ["2026-10-12T09:00:00Z", false, "segunda 06:00 SP — abre"],
  ["2026-10-12T02:00:00Z", true, "domingo 23:00 SP (segunda em UTC) — fechado"],
  ["2026-10-09T23:00:00Z", false, "sexta 20:00 SP — aberto"],
  ["2026-10-14T13:00:00Z", false, "quarta 10:00 SP — aberto"],
];

for (const [iso, esperado, rotulo] of casos) {
  Deno.test(`janela do portal: ${rotulo}`, () => {
    eq(portalSayerlackFechado(new Date(iso)), esperado, rotulo);
  });
}

Deno.test("outros fornecedores: fechados o sábado e o domingo inteiros, até segunda 06:00 SP", () => {
  const outros: Array<[string, boolean, string]> = [
    ["2026-10-10T02:59:59Z", false, "sexta 23:59:59"],
    ["2026-10-10T03:00:00Z", true, "sábado 00:00"],
    ["2026-10-10T14:59:00Z", true, "sábado 11:59, com o portal da Sayerlack aberto"],
    ["2026-10-11T15:00:00Z", true, "domingo"],
    ["2026-10-12T08:59:59Z", true, "segunda 05:59:59"],
    ["2026-10-12T09:00:00Z", false, "segunda 06:00"],
  ];
  for (const [iso, esperado, rotulo] of outros) eq(outrosFornecedoresFechados(new Date(iso)), esperado, rotulo);
});

Deno.test("abre envio novo: nao_aplicavel, pendente, erro_retentavel, null", () => {
  for (const st of ["nao_aplicavel", "pendente_envio_portal", "erro_retentavel", null]) {
    eq(abririaEnvioNovoAoPortal(st, null), true, String(st));
  }
});

Deno.test("NÃO abre envio novo: protocolo em mãos, conciliação, em voo", () => {
  eq(abririaEnvioNovoAoPortal("sucesso_portal", "123"), false, "sucesso com protocolo");
  eq(abririaEnvioNovoAoPortal("enviado_portal", "123"), false, "enviado com protocolo");
  for (const st of ["erro_retentavel", "falha_envio_portal", "pendente_envio_portal", null]) {
    eq(abririaEnvioNovoAoPortal(st, "123"), false, `${st} com protocolo: a fábrica já tem`);
  }
  eq(abririaEnvioNovoAoPortal("aceito_portal_sem_protocolo", null), false, "aceito sem protocolo");
  eq(abririaEnvioNovoAoPortal("indeterminado_requer_conciliacao", null), false, "indeterminado");
  eq(abririaEnvioNovoAoPortal("enviando_portal", null), false, "em voo");
});

Deno.test("sucesso SEM protocolo abre envio (espelha iniciarEnvioPortalSayerlack)", () => {
  eq(abririaEnvioNovoAoPortal("sucesso_portal", null), true, "sucesso sem protocolo");
});

// #3169: recusa definitiva não abre envio novo — nem no fim de semana ela vira "portal fechado",
// nem o gate de mínimo a converte em falha_envio (o que a tiraria do encerramento automático).
Deno.test("recusa definitiva: classificada e NÃO abre envio novo", () => {
  eq(ehRecusaDefinitivaPortal("erro_nao_retentavel"), true, "erro_nao_retentavel");
  for (const st of ["erro_retentavel", "falha_envio_portal", "nao_aplicavel", "pendente_envio_portal", null, undefined]) {
    eq(ehRecusaDefinitivaPortal(st), false, String(st));
  }
  eq(abririaEnvioNovoAoPortal("erro_nao_retentavel", null), false, "erro_nao_retentavel não abre envio");
});
