// Registro da sync em `acoes_execucoes` (Recebimento Fase 0 · PR 0.5) — testado em registro-sync_test.ts.
//
// O cron horário é `automatica`, o botão "Sincronizar Omie" (staff) é `manual` — UM escritor do slug,
// esta edge. A caption <UltimaExecucao> de src/pages/Recebimento.tsx lê o mesmo slug.
// Rodada com errors[] (success:false) fecha como `erro`, não "✓": `SyncParcial` sai pelo ramo de erro
// do `comRegistro` (compartilhado, intocado) e a resposta segue a de sempre (200 + success:false).
import { comRegistro, type DbRegistro } from "../_shared/registro-execucao.ts";
import { redigirSegredo } from "../_shared/omie-falha.ts";

/** Slug do registro da sync — o MESMO que `<UltimaExecucao acao>` lê em src/pages/Recebimento.tsx. */
export const ACAO_SYNC = "recebimento.sincronizar_omie";

export interface ResultadoSyncMinimo {
  success: boolean;
  imported: number;
  skipped: number;
  errors?: string[];
}

class SyncParcial<T extends ResultadoSyncMinimo> extends Error {
  constructor(readonly resultado: T) {
    const erros = resultado.errors ?? [];
    super(`sincronização parcial: ${erros.length} erro(s) — ${redigirSegredo(erros.join(" | ").slice(0, 240))}`);
    this.name = "SyncParcial";
  }
}

/**
 * Roda a sync dentro do registro. Devolve o resultado (sucesso OU parcial) — a parcial fica `erro` no
 * registro. Exceção de verdade (não a parcial) é re-lançada, com o registro fechado em `erro`.
 */
export async function syncRegistrada<T extends ResultadoSyncMinimo>(
  db: DbRegistro,
  auth: { via: "cron" | "service_role" | "staff"; userId?: string },
  sincronizar: () => Promise<T>,
): Promise<T> {
  try {
    return await comRegistro(
      db,
      ACAO_SYNC,
      auth.via === "staff" ? { via: "staff", userId: auth.userId } : { via: "cron" },
      async () => {
        const r = await sincronizar();
        if (!r.success) throw new SyncParcial(r);
        return r;
      },
      (r) => ({ imported: r.imported, skipped: r.skipped }),
    );
  } catch (e) {
    if (e instanceof SyncParcial) return e.resultado as T;
    throw e;
  }
}
