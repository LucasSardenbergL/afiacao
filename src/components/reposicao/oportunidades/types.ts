import type { Json, Tables } from "@/integrations/supabase/types";
import { exigirColunas, type ComColunas } from "@/lib/reposicao/linha-view";
import type { DecisaoCompra } from "@/lib/reposicao/compras-otimizador-helpers";

export type Cenario = "promo_flat" | "promo_volume" | "promo_e_aumento" | "aumento_apenas";

type AumentoRef = {
  aumento_id: number;
  aumento_nome?: string;
  data_vigencia?: string;
  categoria?: string;
  aumento_perc?: number;
};

const CENARIOS: readonly Cenario[] = ["promo_flat", "promo_volume", "promo_e_aumento", "aumento_apenas"];
function ehCenario(s: string | null | undefined): s is Cenario {
  return (CENARIOS as readonly string[]).includes(s ?? "");
}
// Linha de v_otimizador_compras_insumos (view: tudo `| null`). A borda (AdminReposicaoOportunidades)
// exige empresa/sku, estreita `cenario` pelo guard e lê `aumentos_json` por forma — sem `as unknown as`.
export type Oportunidade = Omit<
  ComColunas<Tables<"v_otimizador_compras_insumos">, "empresa" | "sku_codigo_omie">,
  "cenario" | "aumentos_json"
> & { cenario: Cenario; aumentos_json: AumentoRef[] | null };

/**
 * `aumentos_json` é jsonb e a view o monta ANINHADO: `jsonb_agg(aumentos_detalhes)`, onde cada
 * `aumentos_detalhes` já é um `jsonb_agg(jsonb_build_object('aumento_id','categoria','perc','vigencia'))`
 * (v_oportunidade_economica_hoje, CTE aumento_por_sku) → `[[{…}], [{…}, {…}]]`. O leitor antigo exigia
 * lista PLANA com `aumento_perc`/`data_vigencia` e lançava no 1º aumento real — derrubando a aba inteira.
 * Aqui: achata UM nível, aceita as chaves da view (`perc`/`vigencia`) e as antigas; o que não tiver
 * `aumento_id` numérico continua lançando (forma desconhecida ≠ "sem aumento").
 */
export function aumentosDe(j: Json | null, contexto: string): AumentoRef[] | null {
  if (j === null) return null;
  if (!Array.isArray(j)) throw new Error(`${contexto}: aumentos_json não é lista`);
  const planos = j.flatMap((e) => (Array.isArray(e) ? e : [e]));
  return planos.map((e, i) => {
    if (e === null || typeof e !== "object" || Array.isArray(e) || typeof e.aumento_id !== "number") {
      throw new Error(`${contexto}: aumentos_json[${i}] sem aumento_id numérico`);
    }
    const perc = typeof e.perc === "number" ? e.perc : e.aumento_perc;
    const vigencia = typeof e.vigencia === "string" ? e.vigencia : e.data_vigencia;
    return {
      aumento_id: e.aumento_id,
      aumento_nome: typeof e.aumento_nome === "string" ? e.aumento_nome : undefined,
      data_vigencia: typeof vigencia === "string" ? vigencia : undefined,
      categoria: typeof e.categoria === "string" ? e.categoria : undefined,
      aumento_perc: typeof perc === "number" ? perc : undefined,
    };
  });
}

export function comoOportunidade(r: Tables<"v_otimizador_compras_insumos">): Oportunidade {
  exigirColunas(r, ["empresa", "sku_codigo_omie"], "v_otimizador_compras_insumos");
  if (!ehCenario(r.cenario)) throw new Error(`v_otimizador_compras_insumos: cenario "${r.cenario}" desconhecido (SKU ${r.sku_codigo_omie})`);
  return { ...r, cenario: r.cenario, aumentos_json: aumentosDe(r.aumentos_json, `SKU ${r.sku_codigo_omie}`) };
}

export type OportunidadeComDecisao = Oportunidade & { decisao: DecisaoCompra };

export type OrdemKey = "net" | "economia" | "data_limite" | "desconto" | "sku";
