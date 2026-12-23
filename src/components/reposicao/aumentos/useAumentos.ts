// Hook de dados/estado dos aumentos anunciados.
// Extraído verbatim de src/pages/AdminReposicaoAumentos.tsx (god-component split):
// 2 queries (fornecedores + aumentos com agregação de itens), memos de agrupamento
// por mês e handlers do upload/extração via IA (vision).
import { useState, useRef, useMemo, useCallback } from "react";
import { useNavigate } from "react-router-dom";
import { keepPreviousData, useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { MOTIVO_SO_MASTER, usePodeEscreverCompras } from "@/components/reposicao/escrita-compras";
import { toast } from "sonner";
import { agruparPorMes, chavesUltimosNMeses } from "@/lib/agruparPorMes";
import { fetchAllPages, ilikeContainsPattern } from "@/lib/postgrest";
import { EMPRESA, FORNECEDOR_DEFAULT, ALL, ESTADOS } from "./config";
import type { AumentoComAgg } from "./types";
import { useUrlState } from "@/hooks/useUrlState";
import { invalidarMercado } from "../mercado/invalidar";
import { comSelecionado, leituraDaLista, useBuscaComPausa, valorConhecido } from "../mercado/lista-filtrada";

export function useAumentos() {
  const navigate = useNavigate();
  const queryClient = useQueryClient();

  // Filtros na URL com prefixo `au_`: as 4 abas do Mercado dividem a mesma URL.
  const [filtros, setFiltros, resetFiltros] = useUrlState({ au_fornecedor: "", au_estado: "", au_busca: "" });
  const filtroFornecedor = filtros.au_fornecedor || ALL;
  const filtroEstado = valorConhecido(filtros.au_estado, ESTADOS, ALL);
  const busca = filtros.au_busca;
  const campoBusca = useBuscaComPausa(busca, (v) => setFiltros({ au_busca: v }));
  const setFiltroFornecedor = (v: string) => setFiltros({ au_fornecedor: v === ALL ? "" : v });
  const setFiltroEstado = (v: string) => setFiltros({ au_estado: v === ALL ? "" : v });
  const filtrado = filtroFornecedor !== ALL || filtroEstado !== ALL || busca.trim() !== "";
  const limparFiltros = () => {
    campoBusca.limpar();
    resetFiltros();
  };

  // Upload modal
  // Extrair aumento por imagem grava tabela de preço de compra: só o master (a edge recusa o resto).
  const podeEnviar = usePodeEscreverCompras();
  const [uploadOpen, setUploadOpen] = useState(false);
  const [arquivo, setArquivo] = useState<File | null>(null);
  const [extraindo, setExtraindo] = useState(false);
  const fileInputRef = useRef<HTMLInputElement>(null);

  // ============ QUERIES ============
  const { data: fornecedores = [] } = useQuery({
    queryKey: ["aumentos-fornecedores"],
    queryFn: async () => {
      const rows = await fetchAllPages(
        (de, ate) =>
          supabase
            .from("fornecedor_aumento_anunciado")
            .select("id, fornecedor_nome")
            .eq("empresa", EMPRESA)
            .order("id", { ascending: true })
            .range(de, ate),
        "fornecedor_aumento_anunciado/fornecedores",
      );
      const uniq = Array.from(
        new Set(rows.map((r) => r.fornecedor_nome).filter((n): n is string => Boolean(n))),
      );
      return uniq.sort();
    },
  });

  const aumentosQuery = useQuery({
    queryKey: ["aumentos", filtroFornecedor, filtroEstado, busca],
    queryFn: async () => {
      const buscaPat = ilikeContainsPattern(busca.trim());
      const rows = await fetchAllPages((de, ate) => {
        let q = supabase
          .from("fornecedor_aumento_anunciado")
          .select(
            "id, nome, fornecedor_nome, data_vigencia, data_anuncio, estado, extracao_confianca, criado_em",
          )
          .eq("empresa", EMPRESA);
        if (filtroFornecedor !== ALL) q = q.eq("fornecedor_nome", filtroFornecedor);
        // default: todos exceto expirado
        q = filtroEstado !== ALL ? q.eq("estado", filtroEstado) : q.neq("estado", "expirado");
        if (buscaPat) q = q.ilike("nome", buscaPat);
        return q.order("criado_em", { ascending: false }).order("id", { ascending: false }).range(de, ate);
      }, "fornecedor_aumento_anunciado/lista");

      // Aggregate items: count + avg(perc) onde ativo=true e confirmado=true
      const ids = rows.map((r) => r.id);
      const counts: Record<number, number> = {};
      const sums: Record<number, { sum: number; n: number }> = {};
      if (ids.length > 0) {
        // Lança: com o erro descartado, todo aumento saía "0 categorias · sem %" como se fosse fato.
        const itens = await fetchAllPages(
          (de, ate) =>
            supabase
              .from("fornecedor_aumento_item")
              .select("id, aumento_id, aumento_perc, ativo, confirmado")
              .in("aumento_id", ids)
              .eq("ativo", true)
              .order("id", { ascending: true })
              .range(de, ate),
          "fornecedor_aumento_item/lista",
        );
        itens.forEach((it) => {
          counts[it.aumento_id] = (counts[it.aumento_id] || 0) + 1;
          if (it.confirmado && typeof it.aumento_perc === "number") {
            const s = sums[it.aumento_id] || { sum: 0, n: 0 };
            s.sum += Number(it.aumento_perc);
            s.n += 1;
            sums[it.aumento_id] = s;
          }
        });
      }

      return rows.map<AumentoComAgg>((r) => ({
        ...r,
        num_categorias: counts[r.id] || 0,
        perc_medio: sums[r.id] ? sums[r.id].sum / sums[r.id].n : null,
      }));
    },
    placeholderData: keepPreviousData,
  });

  const { isLoading } = aumentosQuery;
  // Falha sem resposta para este filtro ≠ "nenhum aumento": quem renderiza mostra <AvisoLeituraFalhou>.
  const { semLeitura: aumentosSemLeitura, velha: aumentosVelhos, buscando } = leituraDaLista(aumentosQuery);
  const aumentos = useMemo(
    () => (aumentosSemLeitura ? [] : (aumentosQuery.data ?? [])),
    [aumentosQuery.data, aumentosSemLeitura],
  );

  const ativosAguardando = useMemo(
    () => aumentos.filter((a) => a.estado === "ativo").length,
    [aumentos],
  );

  // Agrupa aumentos por mês (data_vigencia)
  const grupos = useMemo(
    () => agruparPorMes(aumentos, (a) => a.data_vigencia),
    [aumentos],
  );

  const [collapsedMeses, setCollapsedMeses] = useState<Record<string, boolean>>({});
  const ultimos3 = useMemo(() => chavesUltimosNMeses(3), []);
  const isCollapsed = useCallback(
    (chave: string) =>
      chave in collapsedMeses ? collapsedMeses[chave] : !ultimos3.has(chave),
    [collapsedMeses, ultimos3],
  );
  const toggleMes = useCallback((chave: string) => {
    setCollapsedMeses((prev) => ({ ...prev, [chave]: !(prev[chave] ?? false) }));
  }, []);

  // ============ HANDLERS ============
  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0] ?? null;
    setArquivo(file);
  };

  const resetUpload = () => {
    setArquivo(null);
    if (fileInputRef.current) fileInputRef.current.value = "";
  };

  const handleExtrair = async () => {
    if (!arquivo) return;
    if (!podeEnviar) {
      toast.error(`${MOTIVO_SO_MASTER}.`);
      return;
    }
    setExtraindo(true);
    try {
      const base64 = await new Promise<string>((resolve, reject) => {
        const reader = new FileReader();
        reader.onload = () => {
          const result = reader.result as string;
          const idx = result.indexOf(",");
          resolve(idx >= 0 ? result.slice(idx + 1) : result);
        };
        reader.onerror = () => reject(reader.error);
        reader.readAsDataURL(arquivo);
      });

      const arquivo_tipo =
        arquivo.type === "application/pdf" ? "pdf" : arquivo.type;

      toast.info("Extraindo dados do documento…");

      const { data, error } = await supabase.functions.invoke(
        "promocao-extrair-via-vision",
        {
          body: {
            tipo_documento: "aumento",
            empresa: EMPRESA,
            fornecedor_nome: FORNECEDOR_DEFAULT,
            arquivo_tipo,
            arquivo_base64: base64,
          },
        },
      );

      if (error) throw error;
      if (data?.error) throw new Error(data.error);

      const cat = data?.extracao?.categorias_extraidas ?? 0;
      const conf = data?.extracao?.confianca;
      const confTxt =
        typeof conf === "number" ? ` · confiança ${Math.round(conf * 100)}%` : "";
      toast.success(
        `${cat} ${cat === 1 ? "categoria extraída" : "categorias extraídas"}${confTxt}`,
      );

      void invalidarMercado(queryClient);
      setUploadOpen(false);
      resetUpload();

      if (data?.aumento_id) {
        navigate(`/admin/reposicao/aumentos/${data.aumento_id}`);
      }
    } catch (e: unknown) {
      const msg = e instanceof Error ? e.message : "Erro ao extrair aumento";
      toast.error(msg);
    } finally {
      setExtraindo(false);
    }
  };

  return {
    fornecedores: comSelecionado(fornecedores, filtroFornecedor, ALL),
    aumentos,
    isLoading,
    aumentosSemLeitura,
    aumentosVelhos,
    buscando,
    filtrado,
    limparFiltros,
    ativosAguardando,
    grupos,
    isCollapsed,
    toggleMes,
    filtroFornecedor,
    setFiltroFornecedor,
    filtroEstado,
    setFiltroEstado,
    campoBusca,
    podeEnviar,
    uploadOpen,
    setUploadOpen,
    arquivo,
    extraindo,
    fileInputRef,
    handleFileChange,
    resetUpload,
    handleExtrair,
  };
}
