// modo-rotas.ts — que rota do agente cada modo de integração aceita (giro de corante, Fase 2 PR 6).
//
// A 2ª máquina tintométrica (M02) entra em `preparations_only`: manda só as PREPARAÇÕES (doses).
// Catálogo, fórmulas e snapshot de chaves são da máquina PRIMÁRIA da conta. Aceitá-los da M02
// seria escrita errada e calada: o oficial é por CONTA (a staging é por loja), então o catálogo da
// M02 sobrescreveria o da M01, e o snapshot de chaves dela DESATIVARIA as fórmulas que só a M01 tem.
// Por isso a recusa é 422 ANTES de qualquer efeito (sem run, sem staging, sem fila) — o conector
// 0.3.3 nem tenta (pergunta o modo em /test no início do ciclo); o 422 cobre um conector velho.
//
// Os modos antigos seguem aceitando tudo (comportamento inalterado). Modo DESCONHECIDO é
// fail-closed: o enum do banco não deixa nascer um, mas se nascer, não escreve nada.
//
// Testável com `deno test --no-remote` (modo-rotas_test.ts) — não reimplementar inline no index.

export type RotaDoAgente =
  | "heartbeat"
  | "test"
  | "catalogs"
  | "formulas"
  | "keys-snapshot"
  | "preparations"
  | "preparations/plano";

const MODOS_COMPLETOS: ReadonlySet<string> = new Set(["csv_only", "shadow_mode", "automatic_primary"]);

const ROTAS_SO_PREPARACOES: ReadonlySet<RotaDoAgente> = new Set<RotaDoAgente>([
  "heartbeat",
  "test",
  "preparations",
  "preparations/plano",
]);

/** O modo aceita a rota? `heartbeat` e `test` valem para todo modo conhecido (o conector precisa
 *  deles para descobrir o modo e dar sinal de vida). */
export function rotaPermitida(integrationMode: string, rota: RotaDoAgente): boolean {
  if (MODOS_COMPLETOS.has(integrationMode)) return true;
  if (integrationMode === "preparations_only") return ROTAS_SO_PREPARACOES.has(rota);
  return false;
}

/** Corpo do 422 de rota fora do modo — anuncia o modo para o conector (e o operador) saber o porquê. */
export function respostaForaDoModo(integrationMode: string): { status: 422; corpo: Record<string, unknown> } {
  return { status: 422, corpo: { ok: false, error: "rota_fora_do_modo", integration_mode: integrationMode } };
}

/** De N linhas de settings com o MESMO store_code (o UNIQUE é (account, store_code): duas contas
 *  podem repetir a loja), a ÚNICA cujo token casa. Compara em tempo constante TODAS as linhas (não
 *  para no primeiro acerto) e exige exatamente uma: zero → não autentica; duas → ambíguo, não
 *  autentica (o índice único parcial em sync_token, migration 20261205200000, impede isso no banco).
 *  O token nunca vai à URL do PostgREST: a busca é por store_code e o casamento é aqui. */
export function linhaDoToken<T extends { sync_token: unknown }>(linhas: readonly T[], token: string): T | null {
  let achada: T | null = null;
  let acertos = 0;
  for (const l of linhas) {
    const t = typeof l.sync_token === "string" ? l.sync_token : "";
    if (t !== "" && iguaisTempoConstante(t, token)) {
      acertos++;
      achada = l;
    }
  }
  return acertos === 1 ? achada : null;
}

/** O atalho de reenvio idêntico (formula-identica.ts) só vale com UMA loja da conta escrevendo
 *  fórmulas: com duas, outra poderia ter sobrescrito a chave no oficial. A loja `preparations_only`
 *  não escreve fórmula (422 acima), então não conta. */
export function umaLojaEscreveFormulas(lojas: readonly { integration_mode: unknown }[]): boolean {
  return lojas.filter((l) => l.integration_mode !== "preparations_only").length === 1;
}

function iguaisTempoConstante(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
