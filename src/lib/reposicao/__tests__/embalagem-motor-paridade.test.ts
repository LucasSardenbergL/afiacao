import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

/**
 * Guard de paridade — corpo de gerar_pedidos_sugeridos_ciclo (money-path).
 *
 * A função vive em DOIS lugares que TÊM de casar:
 *   - db/embalagem-motor-rpc.sql                       ← fixture VIVA (motor galão + gate estoque-não-confirmado),
 *                                                         exercitada por db/test-embalagem-motor.sh e db/test-gate-*.sh
 *   - a ÚLTIMA migration que recria a função (maior ts) ← o que vai a prod ("última a recriar vence", database.md §2)
 *
 * O #1090 (galão) entrou em prod via db/embalagem-motor-rpc.sql FORA de supabase/migrations/; depois foi
 * formalizado como migration. O gate (2026-06-27) recria a função numa migration POSTERIOR. Sem este guard a
 * fixture e a migration que vence em prod driftam em SILÊNCIO. Editar um sem o outro quebra o CI aqui.
 * A função tem de ser idêntica. Depois dela, a migration traz a MESMA cauda da fixture ou NADA que execute além de blocos
 * de postcondição: ALTER/GRANT solto reprova (blind spot do /codex), e a cauda da fixture não precisa ser copiada (ela traz
 * funções vizinhas em versão antiga, que voltariam por cima das vivas).
 */
const ROOT = process.cwd();
const FIXTURE = join(ROOT, "db", "embalagem-motor-rpc.sql");
const MIG_DIR = join(ROOT, "supabase", "migrations");
const ABRE = "CREATE OR REPLACE FUNCTION public.gerar_pedidos_sugeridos_ciclo";

const FECHA = "\n$function$;";
function separar(sql: string): { funcao: string; cauda: string } {
  const fim = sql.indexOf(FECHA);
  expect(fim, "função sem fechamento $function$;").toBeGreaterThan(0);
  return { funcao: sql.slice(0, fim + FECHA.length), cauda: sql.slice(fim + FECHA.length).trim() };
}
/** O que sobra da cauda sem os blocos `DO $pos…$` e sem comentário. */
const executavel = (cauda: string) =>
  cauda.replace(/DO (\$pos\w*\$)[\s\S]*?\1;/g, "").replace(/--[^\n]*/g, "").trim();

/** Do CREATE OR REPLACE até o FIM do arquivo (pega SQL extra após $function$;), com exatamente 1 CREATE. */
function sqlDaFuncao(sql: string, origem: string): string {
  const ini = sql.indexOf(ABRE);
  expect(ini, `"${ABRE}" ausente em ${origem}`).toBeGreaterThanOrEqual(0);
  expect(sql.indexOf(ABRE, ini + ABRE.length), `mais de um CREATE da função em ${origem} (extração ambígua)`).toBe(-1);
  return sql.slice(ini).trimEnd();
}

/**
 * A migration de MAIOR timestamp que recria a função — a que VENCE em prod. Os nomes começam com o timestamp
 * (ordenáveis lexicograficamente), então o último do sort é o mais recente. Exige >= 1 (find() silencioso mascararia).
 */
function ultimaMigrationDaFuncao(): string {
  const matches = readdirSync(MIG_DIR)
    .filter((f) => f.endsWith(".sql") && readFileSync(join(MIG_DIR, f), "utf8").includes(ABRE))
    .sort();
  expect(matches.length, `nenhuma migration recria ${ABRE} (esperava >= 1)`).toBeGreaterThan(0);
  return matches[matches.length - 1];
}

describe("paridade do motor (fixture db/ ↔ última migration que recria a função)", () => {
  it("a fixture viva bate com a última migration que recria a função", () => {
    const fix = separar(sqlDaFuncao(readFileSync(FIXTURE, "utf8"), "db/embalagem-motor-rpc.sql"));
    const migName = ultimaMigrationDaFuncao();
    const mig = separar(sqlDaFuncao(readFileSync(join(MIG_DIR, migName), "utf8"), migName));
    expect(mig.funcao, `db/embalagem-motor-rpc.sql diverge da migration ${migName} (corpo da função money-path)`).toBe(fix.funcao);
    if (mig.cauda !== fix.cauda) {
      expect(executavel(mig.cauda), `${migName} executa algo depois da função que a fixture não tem`).toBe("");
    }
  });

  it("a cauda que só confere passa; a que executa algo reprova", () => {
    expect(executavel("DO $pos_a$ BEGIN RAISE EXCEPTION 'x'; END $pos_a$;\n-- fim")).toBe("");
    expect(executavel("DO $pos_a$ BEGIN END $pos_a$;\nGRANT EXECUTE ON FUNCTION f() TO anon;")).toContain("GRANT");
    expect(executavel("DO $x$ BEGIN END $x$;")).not.toBe("");
  });

  // A cauda da fixture ainda traz a janela só da Sayerlack (20261227200000). Quem a copiar para a próxima migration do motor
  // recriaria a regra velha por cima da 20261228000000 e os outros fornecedores voltariam a ter sugestão no fim de semana.
  it("a última migration que recria a janela de compras vale para todo fornecedor", () => {
    const abre = "CREATE OR REPLACE FUNCTION public.reposicao_portal_fechado_para";
    const nome = readdirSync(MIG_DIR).filter((f) => f.endsWith(".sql")).sort()
      .filter((f) => readFileSync(join(MIG_DIR, f), "utf8").includes(abre)).pop();
    expect(nome).toBeDefined();
    const sql = readFileSync(join(MIG_DIR, nome as string), "utf8");
    const corpo = sql.slice(sql.lastIndexOf(abre)).split("$function$")[1];
    expect(corpo, `${nome} sem corpo legível`).toContain("p_fornecedor_nome IS NOT NULL");
    expect(corpo, `${nome} não pausa os outros no sábado inteiro`).toContain("WHEN 6 THEN p_fornecedor_nome NOT ILIKE '%SAYERLACK%' OR");
  });

  // Idem: a cauda da fixture traz a reposicao_skus_em_envio de antes da 20261229170000. Copiada para a próxima migration do
  // motor, o disparo sem resposta do Omie voltaria a ser recomprado.
  it("a última migration que recria reposicao_skus_em_envio segura o disparo sem desfecho", () => {
    const abre = "CREATE OR REPLACE FUNCTION public.reposicao_skus_em_envio";
    const nome = readdirSync(MIG_DIR).filter((f) => f.endsWith(".sql")).sort()
      .filter((f) => readFileSync(join(MIG_DIR, f), "utf8").includes(abre)).pop();
    expect(nome).toBeDefined();
    const sql = readFileSync(join(MIG_DIR, nome as string), "utf8");
    const corpo = sql.slice(sql.lastIndexOf(abre)).split("$function$")[1];
    expect(corpo, `${nome} não segura o disparo sem desfecho`).toContain("p.disparo_claim_em IS NOT NULL");
    expect(corpo, `${nome} não segura o re-disparado fora da janela`).toContain("> p.omie_registrado_em");
  });
});
