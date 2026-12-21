// Salvar do mapeamento (item de aumento → família/SKU Omie) em UMA transação, via RPC
// `salvar_mapeamento_aumento` (migration 20261221142219). Antes eram DELETE e INSERT em duas
// chamadas: falha no INSERT deixava o item sem mapeamento nenhum.
import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "@/integrations/supabase/types";

export type FamiliaSelecionada = {
  familia: string;
  apenasEspecificos: boolean;
  skusEspecificos: number[];
};

export type LinhaMapeamento = { familia_omie: string; sku_codigo_omie_especifico: number | null };

/**
 * Converte a seleção do diálogo nas linhas da RPC. Devolve `{ erro }` (sem linhas) quando uma família
 * marcou "apenas específicos" sem nenhum SKU — antes isso caía no ramo "família inteira" e gravava
 * o OPOSTO do que o usuário marcou.
 */
export function montarLinhasMapeamento(
  selecionadas: FamiliaSelecionada[],
): { linhas: LinhaMapeamento[] } | { erro: string } {
  const vazia = selecionadas.find((s) => s.apenasEspecificos && s.skusEspecificos.length === 0);
  if (vazia) {
    return { erro: `Escolha ao menos um SKU em "${vazia.familia}" ou desmarque "apenas específicos"` };
  }
  const linhas: LinhaMapeamento[] = [];
  for (const s of selecionadas) {
    if (s.apenasEspecificos) {
      for (const sku of s.skusEspecificos) linhas.push({ familia_omie: s.familia, sku_codigo_omie_especifico: sku });
    } else {
      linhas.push({ familia_omie: s.familia, sku_codigo_omie_especifico: null });
    }
  }
  return { linhas };
}

/** Chama a RPC. Lança no erro do PostgREST e quando a resposta não traz `gravados` numérico. */
export async function salvarMapeamentoAumento(
  client: SupabaseClient<Database>,
  aumentoItemId: number,
  linhas: LinhaMapeamento[],
): Promise<number> {
  const { data, error } = await client.rpc("salvar_mapeamento_aumento", {
    p_aumento_item_id: aumentoItemId,
    p_linhas: linhas,
  });
  if (error) throw error;
  const gravados =
    data !== null && typeof data === "object" && !Array.isArray(data) ? (data as { gravados?: unknown }).gravados : undefined;
  if (typeof gravados !== "number") {
    throw new Error("salvar_mapeamento_aumento respondeu num formato inesperado — confira o mapeamento");
  }
  return gravados;
}
