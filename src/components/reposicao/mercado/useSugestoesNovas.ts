// Sugestões de negociação NOVAS (status "nova"): o KPI do topo do Mercado, o banner de Oportunidades e
// o badge da sidebar mostram ESTE número. O KPI contava também as já vistas e as em andamento, então
// divergia dos outros dois sem o rótulo dizer por quê.
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { contagemOuErro } from "@/lib/leitura/contagem";
import { EMPRESA } from "@/components/reposicao/oportunidades/shared";

export function useSugestoesNovas() {
  return useQuery({
    queryKey: ["negociacao-paralela-sugestoes-count", EMPRESA],
    queryFn: async () =>
      contagemOuErro(
        await supabase
          .from("v_sugestao_negociacao_ativa")
          .select("*", { count: "exact", head: true })
          .eq("empresa", EMPRESA)
          .eq("status", "nova"),
        "sugestões de negociação",
      ),
    refetchInterval: 60_000,
    staleTime: 30_000,
  });
}
