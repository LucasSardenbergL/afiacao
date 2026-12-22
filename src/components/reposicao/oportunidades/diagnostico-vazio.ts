// Por que NÃO há oportunidade hoje? A tela vazia antiga dizia só "cadastre promoções ou aumentos",
// igual com ou sem campanha vigente. Medido em prod (2026-12-21, OBEN): 17 campanhas, NENHUMA ativa
// (a última terminou em 30/06/2026) e 0 aumentos anunciados — era isso que a tela não contava.
// Leitura que falha NÃO vira afirmação: sem diagnóstico, o texto volta ao genérico.
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { hojeSP } from "@/lib/time/sp-day";
import { formatDate } from "./shared";
import type { AbaMercado } from "../mercado/abas";

export type DiagnosticoVazio = {
  promocoesVigentes: number;
  promocoesFuturas: number;
  /** data_fim (ISO) da campanha ativa/encerrada mais recente; `null` = nenhuma campanha. */
  ultimaPromocaoFim: string | null;
  aumentosAtivos: number;
};

export type ExplicacaoVazio = {
  titulo: string;
  descricao: string;
  acoes: Array<{ rotulo: string; aba: AbaMercado }>;
};

const GENERICA: ExplicacaoVazio = {
  titulo: "Nenhuma oportunidade ativa",
  descricao:
    "Não há promoções ou aumentos ativos que afetem seus SKUs no momento. Cadastre promoções ou aumentos para começar.",
  acoes: [
    { rotulo: "Ver promoções", aba: "promocoes" },
    { rotulo: "Ver aumentos", aba: "aumentos" },
  ],
};

/** Puro: monta o porquê a partir do diagnóstico. `null` (leitura falhou/pendente) → texto genérico. */
export function explicarVazio(d: DiagnosticoVazio | null): ExplicacaoVazio {
  if (!d) return GENERICA;
  const motivos: string[] = [];
  const acoes: ExplicacaoVazio["acoes"] = [];

  if (d.promocoesVigentes === 0) {
    let m = "Nenhuma promoção vigente";
    m += d.ultimaPromocaoFim
      ? ` (a última terminou em ${formatDate(d.ultimaPromocaoFim)})`
      : " (nenhuma campanha cadastrada)";
    if (d.promocoesFuturas > 0) {
      m += d.promocoesFuturas === 1 ? "; 1 campanha começa em breve" : `; ${d.promocoesFuturas} campanhas começam em breve`;
    }
    motivos.push(m);
    acoes.push({ rotulo: "Cadastrar promoção", aba: "promocoes" });
  }
  if (d.aumentosAtivos === 0) {
    motivos.push("nenhum aumento de fornecedor anunciado");
    acoes.push({ rotulo: "Registrar aumento", aba: "aumentos" });
  }

  if (motivos.length === 0) {
    // Há insumo, mas nada virou oportunidade: o elo que falta é o vínculo item → SKU.
    return {
      titulo: "Nenhum SKU afetado hoje",
      descricao:
        `Há ${d.promocoesVigentes} promoção(ões) vigente(s) e ${d.aumentosAtivos} aumento(s) ativo(s), mas nenhum ` +
        "SKU com estoque gerido foi afetado. Confira o vínculo dos itens com SKUs/famílias do Omie.",
      acoes: [
        { rotulo: "Ver promoções", aba: "promocoes" },
        { rotulo: "Ver aumentos", aba: "aumentos" },
      ],
    };
  }

  const frase = motivos.join(" e ");
  return {
    titulo: "Nenhuma oportunidade ativa",
    descricao: `${frase.charAt(0).toUpperCase()}${frase.slice(1)} — sem isso o motor não tem desconto nem aumento para capturar.`,
    acoes,
  };
}

/** Lê o diagnóstico só quando a tela vazia aparece (`enabled`). */
export function useDiagnosticoVazio(empresa: string, enabled: boolean) {
  return useQuery({
    queryKey: ["oportunidades-diagnostico-vazio", empresa],
    enabled,
    queryFn: async (): Promise<DiagnosticoVazio> => {
      const hoje = hojeSP();
      const [vig, fut, ult, aum] = await Promise.all([
        supabase
          .from("promocao_campanha")
          .select("id", { count: "exact", head: true })
          .eq("empresa", empresa)
          .eq("estado", "ativa")
          .lte("data_inicio", hoje)
          .gte("data_fim", hoje),
        supabase
          .from("promocao_campanha")
          .select("id", { count: "exact", head: true })
          .eq("empresa", empresa)
          .eq("estado", "ativa")
          .gt("data_inicio", hoje),
        supabase
          .from("promocao_campanha")
          .select("data_fim")
          .eq("empresa", empresa)
          .in("estado", ["ativa", "encerrada"])
          .order("data_fim", { ascending: false })
          .limit(1),
        supabase
          .from("fornecedor_aumento_anunciado")
          .select("id", { count: "exact", head: true })
          .eq("empresa", empresa)
          .in("estado", ["ativo", "vigente"]),
      ]);
      for (const r of [vig, fut, ult, aum]) if (r.error) throw r.error;
      // count null num head:true sem erro é ausência de dado — não vira 0.
      if (vig.count == null || fut.count == null || aum.count == null) {
        throw new Error("contagem ausente no diagnóstico");
      }
      return {
        promocoesVigentes: vig.count,
        promocoesFuturas: fut.count,
        ultimaPromocaoFim: (ult.data?.[0] as { data_fim: string | null } | undefined)?.data_fim ?? null,
        aumentosAtivos: aum.count,
      };
    },
  });
}
