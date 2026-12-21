import { describe, it, expect, vi } from "vitest";
import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "@/integrations/supabase/types";
import { montarLinhasMapeamento, salvarMapeamentoAumento } from "../salvar-mapeamento";

describe("montarLinhasMapeamento", () => {
  it("família inteira vira sku null; específicos viram uma linha por SKU", () => {
    expect(
      montarLinhasMapeamento([
        { familia: "SELADORES", apenasEspecificos: false, skusEspecificos: [] },
        { familia: "VERNIZES", apenasEspecificos: true, skusEspecificos: [10, 11] },
      ]),
    ).toEqual({
      linhas: [
        { familia_omie: "SELADORES", sku_codigo_omie_especifico: null },
        { familia_omie: "VERNIZES", sku_codigo_omie_especifico: 10 },
        { familia_omie: "VERNIZES", sku_codigo_omie_especifico: 11 },
      ],
    });
  });

  it('"apenas específicos" sem SKU é ERRO — não vira a família inteira', () => {
    const r = montarLinhasMapeamento([{ familia: "VERNIZES", apenasEspecificos: true, skusEspecificos: [] }]);
    expect(r).toEqual({ erro: expect.stringMatching(/Escolha ao menos um SKU em "VERNIZES"/) });
    expect("linhas" in r).toBe(false);
  });

  it("seleção vazia é legítima (remove o mapeamento)", () => {
    expect(montarLinhasMapeamento([])).toEqual({ linhas: [] });
  });
});

function clienteCom(resposta: { data: unknown; error: unknown }) {
  const rpc = vi.fn().mockResolvedValue(resposta);
  return { client: { rpc } as unknown as SupabaseClient<Database>, rpc };
}

describe("salvarMapeamentoAumento", () => {
  it("faz UMA chamada à RPC transacional com o item e as linhas", async () => {
    const { client, rpc } = clienteCom({ data: { gravados: 2 }, error: null });
    const linhas = [{ familia_omie: "F", sku_codigo_omie_especifico: null }];
    await expect(salvarMapeamentoAumento(client, 7, linhas)).resolves.toBe(2);
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(rpc).toHaveBeenCalledWith("salvar_mapeamento_aumento", { p_aumento_item_id: 7, p_linhas: linhas });
  });

  it("erro do PostgREST é relançado (o diálogo mostra e não diz 'salvo')", async () => {
    const erro = { message: "família não pode ser inteira e ter SKUs", code: "22023" };
    const { client } = clienteCom({ data: null, error: erro });
    await expect(salvarMapeamentoAumento(client, 7, [])).rejects.toBe(erro);
  });

  it("resposta sem `gravados` numérico lança com a marca do ramo", async () => {
    const { client } = clienteCom({ data: [{ gravados: 1 }], error: null });
    await expect(salvarMapeamentoAumento(client, 7, [])).rejects.toThrow(/formato inesperado/);
  });
});
