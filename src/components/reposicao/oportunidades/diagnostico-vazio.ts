// Por que NÃO há oportunidade hoje? A tela vazia antiga dizia só "cadastre promoções ou aumentos",
// igual com ou sem campanha vigente. Medido em prod (2026-12-21, OBEN): 17 campanhas, NENHUMA ativa
// (a última terminou em 30/06/2026) e 0 aumentos anunciados — era isso que a tela não contava.
// Leitura que falha NÃO vira afirmação: sem diagnóstico, o texto volta ao genérico.
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { addDias, hojeSP } from "@/lib/time/sp-day";
import { fetchAllPages } from "@/lib/postgrest";
import { formatDate } from "./shared";
import type { AbaMercado } from "../mercado/abas";

export type DiagnosticoVazio = {
  /** Ativas, na validade e com o prazo de pedido aberto — o recorte do motor. */
  promocoesVigentes: number;
  /** Ativas e na validade, mas com data_corte_pedido já passada: o motor não as usa mais. */
  promocoesPrazoVencido: number;
  promocoesFuturas: number;
  /** data_fim (ISO) da campanha ativa/encerrada já iniciada mais recente; `null` = nenhuma começou. */
  ultimaPromocaoFim: string | null;
  /** A última foi encerrada à mão com data_fim ainda por vir: a data é o PRAZO, não quando terminou. */
  ultimaEncerradaAntes: boolean;
  /** Campanhas em qualquer estado — distingue "nenhuma cadastrada" de "nenhuma terminou ainda". */
  campanhasTotal: number;
  /** Rascunho/negociando com data_fim ≥ hoje. Vencida não conta: ativá-la não gera nada (o motor exige
   *  hoje ≤ data_fim), e prod tinha 2 rascunhos vencidos em 30/04/2026 anunciados como pendentes. */
  campanhasAtivaveis: number;
  /** Aumentos no MESMO recorte do motor (v_sku_aumento_vigente): estado ativo/vigente, item ativo e
   *  confirmado, vigência efetiva ≥ hoje−7. Contar só por estado afirmava "há aumento" com aumento morto. */
  aumentosVigentes: number;
  /** Aumentos em qualquer estado — distingue "nenhum anunciado" de "nenhum vale hoje". */
  aumentosCadastrados: number;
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

const CONFIRA = "Confira se os itens estão confirmados e vinculados a SKUs/famílias do Omie.";

/** Puro: monta o porquê a partir do diagnóstico. `null` (leitura falhou/pendente) → texto genérico. */
export function explicarVazio(d: DiagnosticoVazio | null): ExplicacaoVazio {
  if (!d) return GENERICA;
  const motivos: string[] = [];
  const acoes: ExplicacaoVazio["acoes"] = [];

  if (d.promocoesVigentes === 0) {
    let m = "Nenhuma promoção vigente";
    if (d.promocoesPrazoVencido > 0) {
      // Está na validade: dizer "nenhuma vigente" contradiria o indicador do topo.
      m = d.promocoesPrazoVencido === 1
        ? "A promoção vigente já passou do prazo de pedido"
        : `As ${d.promocoesPrazoVencido} promoções vigentes já passaram do prazo de pedido`;
    } else if (d.ultimaPromocaoFim) {
      m += d.ultimaEncerradaAntes
        ? ` (a última foi encerrada antes do prazo, ${formatDate(d.ultimaPromocaoFim)})`
        : ` (a última terminou em ${formatDate(d.ultimaPromocaoFim)})`;
    }
    if (!d.ultimaPromocaoFim && d.campanhasTotal === 0) m += " (nenhuma campanha cadastrada)";
    if (d.promocoesFuturas > 0) {
      m += d.promocoesFuturas === 1 ? "; 1 campanha começa em breve" : `; ${d.promocoesFuturas} campanhas começam em breve`;
    }
    if (d.campanhasAtivaveis > 0) {
      m += d.campanhasAtivaveis === 1
        ? "; 1 campanha ainda no prazo aguarda ativação"
        : `; ${d.campanhasAtivaveis} campanhas ainda no prazo aguardam ativação`;
    }
    motivos.push(m);
    acoes.push(
      d.campanhasAtivaveis > 0 || d.promocoesPrazoVencido > 0
        ? { rotulo: "Revisar campanhas", aba: "promocoes" }
        : { rotulo: "Cadastrar promoção", aba: "promocoes" },
    );
  }
  if (d.aumentosVigentes === 0) {
    if (d.aumentosCadastrados === 0) {
      motivos.push("nenhum aumento de fornecedor anunciado");
      acoes.push({ rotulo: "Registrar aumento", aba: "aumentos" });
    } else {
      motivos.push(
        d.aumentosCadastrados === 1
          ? "o 1 aumento cadastrado não está vigente e confirmado"
          : `nenhum dos ${d.aumentosCadastrados} aumentos cadastrados está vigente e confirmado`,
      );
      acoes.push({ rotulo: "Revisar aumentos", aba: "aumentos" });
    }
  }

  // Com outra promoção ainda aberta, a vencida também precisa aparecer: o indicador do topo conta as duas.
  const vencidas =
    d.promocoesPrazoVencido > 0 ? ` (e ${d.promocoesPrazoVencido} com o prazo de pedido vencido)` : "";

  if (motivos.length === 0) {
    // Há insumo, mas nada virou oportunidade: o elo que falta é o vínculo item → SKU.
    return {
      titulo: "Nenhum SKU afetado hoje",
      descricao:
        `Há ${d.promocoesVigentes} promoção(ões) vigente(s)${vencidas} e ${d.aumentosVigentes} aumento(s) vigente(s), mas nenhum ` +
        `SKU com estoque gerido foi afetado. ${CONFIRA}`,
      acoes: [
        { rotulo: "Ver promoções", aba: "promocoes" },
        { rotulo: "Ver aumentos", aba: "aumentos" },
      ],
    };
  }

  const frase = motivos.join(" e ");
  // Só um lado falta: o outro EXISTE e também não gerou nada — dizer "nem desconto nem aumento" seria falso.
  let fecho = " — sem isso o motor não tem desconto nem aumento para capturar.";
  if (d.promocoesVigentes > 0) {
    fecho = `. Há ${d.promocoesVigentes} promoção(ões) vigente(s)${vencidas}, mas nenhum SKU foi afetado. ${CONFIRA}`;
    acoes.push({ rotulo: "Ver promoções", aba: "promocoes" });
  } else if (d.aumentosVigentes > 0) {
    fecho = `. Há ${d.aumentosVigentes} aumento(s) vigente(s), mas nenhum SKU foi afetado. ${CONFIRA}`;
    acoes.push({ rotulo: "Ver aumentos", aba: "aumentos" });
  }
  return {
    titulo: "Nenhuma oportunidade ativa",
    descricao: `${frase.charAt(0).toUpperCase()}${frase.slice(1)}${fecho}`,
    acoes,
  };
}

/** Lê o diagnóstico só quando a tela vazia aparece (`enabled`). */
export function useDiagnosticoVazio(empresa: string, enabled: boolean) {
  return useQuery({
    queryKey: ["oportunidades-diagnostico-vazio", empresa],
    enabled,
    staleTime: 0, // quem ativa uma campanha e volta não pode ler o porquê antigo por 60s
    queryFn: async (): Promise<DiagnosticoVazio> => {
      const hoje = hojeSP();
      const corteVigencia = addDias(hoje, -7);
      const campanhas = () => supabase.from("promocao_campanha").select("id", { count: "exact", head: true }).eq("empresa", empresa);
      const [vig, venc, fut, ult, tot, ras, aumTot, itens] = await Promise.all([
        campanhas().eq("estado", "ativa").lte("data_inicio", hoje).gte("data_fim", hoje),
        // Corte NULL = sem corte próprio: o `lt` já o deixa fora, e a campanha segue valendo até data_fim.
        campanhas().eq("estado", "ativa").lte("data_inicio", hoje).gte("data_fim", hoje).lt("data_corte_pedido", hoje),
        campanhas().eq("estado", "ativa").gt("data_inicio", hoje),
        supabase
          .from("promocao_campanha")
          .select("data_fim")
          .eq("empresa", empresa)
          .in("estado", ["ativa", "encerrada"])
          .lte("data_inicio", hoje) // já começou; futura não é "a última"
          .order("data_fim", { ascending: false })
          .limit(1),
        campanhas(),
        campanhas().in("estado", ["rascunho", "negociando"]).gte("data_fim", hoje),
        supabase.from("fornecedor_aumento_anunciado").select("id", { count: "exact", head: true }).eq("empresa", empresa),
        // Itens no recorte do motor; a vigência efetiva (COALESCE item→aumento) é resolvida aqui.
        fetchAllPages(
          (de, ate) =>
            supabase
              .from("fornecedor_aumento_item")
              .select("id, aumento_id, data_vigencia_especifica, fornecedor_aumento_anunciado!inner(empresa, estado, data_vigencia)")
              .eq("ativo", true)
              .eq("confirmado", true)
              .eq("fornecedor_aumento_anunciado.empresa", empresa)
              .in("fornecedor_aumento_anunciado.estado", ["ativo", "vigente"])
              .order("id", { ascending: true })
              .range(de, ate),
          "fornecedor_aumento_item/diagnostico-vazio",
        ),
      ]);
      for (const r of [vig, venc, fut, ult, tot, ras, aumTot]) if (r.error) throw r.error;
      // count null num head:true sem erro é ausência de dado — não vira 0.
      if ([vig, venc, fut, tot, ras, aumTot].some((r) => r.count == null)) {
        throw new Error("contagem ausente no diagnóstico");
      }
      const aumentosVigentes = new Set<number | string>();
      for (const it of itens as Array<{
        aumento_id: number | string;
        data_vigencia_especifica: string | null;
        fornecedor_aumento_anunciado: { data_vigencia: string | null } | null;
      }>) {
        const vigencia = it.data_vigencia_especifica ?? it.fornecedor_aumento_anunciado?.data_vigencia ?? null;
        // Sem data efetiva o motor também descarta (NULL >= x é falso).
        if (vigencia && vigencia.slice(0, 10) >= corteVigencia) aumentosVigentes.add(it.aumento_id);
      }
      const ultimaFim = (ult.data?.[0] as { data_fim: string | null } | undefined)?.data_fim ?? null;
      return {
        promocoesVigentes: (vig.count as number) - (venc.count as number),
        promocoesPrazoVencido: venc.count as number,
        promocoesFuturas: fut.count as number,
        ultimaPromocaoFim: ultimaFim,
        ultimaEncerradaAntes: ultimaFim != null && ultimaFim.slice(0, 10) >= hoje,
        campanhasTotal: tot.count as number,
        campanhasAtivaveis: ras.count as number,
        aumentosVigentes: aumentosVigentes.size,
        aumentosCadastrados: aumTot.count as number,
      };
    },
  });
}
