// Testa o CÓDIGO REAL de registro-sync.ts (com o comRegistro real) no runtime real (Deno).
// Roda com: deno test supabase/functions/omie-nfe-recebimento-sync/registro-sync_test.ts
import type { DbRegistro } from "../_shared/registro-execucao.ts";
import { ACAO_SYNC, syncRegistrada } from "./registro-sync.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

function fakeDb() {
  const inserts: Array<Record<string, unknown>> = [];
  const updates: Array<Record<string, unknown>> = [];
  const db: DbRegistro = {
    from: () => ({
      insert: (linha: Record<string, unknown>) => ({
        select: () => ({
          single: () => {
            inserts.push(linha);
            return Promise.resolve({ data: { id: "reg-1" }, error: null });
          },
        }),
      }),
      update: (patch: Record<string, unknown>) => ({
        eq: () => {
          updates.push(patch);
          return Promise.resolve({ error: null });
        },
      }),
      select: () => ({ eq: () => ({ maybeSingle: () => Promise.resolve({ data: { name: "Ana Silva" }, error: null }) }) }),
    }),
  };
  return { db, inserts, updates };
}

Deno.test("cron com sucesso: automática, slug da tela, fecha sucesso com os totais", async () => {
  const { db, inserts, updates } = fakeDb();
  const r = await syncRegistrada(db, { via: "cron" }, () => Promise.resolve({ success: true, imported: 2, skipped: 5 }));
  assertEquals(r, { success: true, imported: 2, skipped: 5 });
  assertEquals(inserts[0].acao, ACAO_SYNC);
  assertEquals(ACAO_SYNC, "recebimento.sincronizar_omie");
  assertEquals(inserts[0].origem, "automatica");
  assertEquals(updates[0].status, "sucesso");
  assertEquals(updates[0].detalhes, { imported: 2, skipped: 5 });
});

Deno.test("botão (staff) com rodada PARCIAL: manual, fecha erro, resposta é a mesma (não lança)", async () => {
  const { db, inserts, updates } = fakeDb();
  const parcial = { success: false, imported: 0, skipped: 1, errors: ["OB: página 2 perdida"] };
  const r = await syncRegistrada(db, { via: "staff", userId: "u1" }, () => Promise.resolve(parcial));
  assertEquals(r, parcial);
  assertEquals(inserts[0].origem, "manual");
  assertEquals(inserts[0].executado_por, "u1");
  assertEquals(updates[0].status, "erro");
  const erro = String((updates[0].detalhes as { erro: string }).erro);
  if (!erro.includes("1 erro(s)") || !erro.includes("página 2 perdida")) throw new Error(`detalhe sem o motivo: ${erro}`);
});

Deno.test("exceção de verdade: fecha erro e RE-LANÇA (não vira resultado)", async () => {
  const { db, updates } = fakeDb();
  let msg = "";
  try {
    await syncRegistrada(db, { via: "cron" }, () => Promise.reject(new Error("credencial quebrada")));
  } catch (e) {
    msg = e instanceof Error ? e.message : String(e);
  }
  assertEquals(msg, "credencial quebrada");
  assertEquals(updates[0].status, "erro");
});
