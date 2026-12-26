// Lógica do ajuste manual de parâmetros de reposição (query paginada, edição, promoção).
// Extraída de src/pages/AdminReposicaoRevisao.tsx (god-component split). A aprovação manual
// (que não travava nada — o motor e o auto-apply ignoram aprovado_em) foi aposentada (#639+).
import { useState } from "react";
import { useQuery, useMutation, useQueryClient, keepPreviousData } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/contexts/AuthContext";
import { useDebouncedValue } from "@/hooks/useDebouncedValue";
import { useUrlState } from "@/hooks/useUrlState";
import { useReposicaoEmpresa } from "@/contexts/ReposicaoEmpresaContext";
import { toast } from "sonner";
import { track } from "@/lib/analytics";
import { mensagemDeErro } from "@/lib/erro-mensagem";
import {
  desatualizado,
  estadoDeLeitura,
  naoConsegui,
  type EstadoSemLeitura,
} from "@/lib/leitura/estado-de-leitura";
import {
  type SkuParam,
  type RowWithPrice,
  type StatusFilterValue,
  reativarPayload,
  descontinuarPayload,
  statusFiltroDaUrl,
} from "@/lib/reposicao/sku-param";
import { eqInt, ilike, ilikeContainsPattern, orFilter } from "@/lib/postgrest";
import { buscarForaDoMotor, fecharReativacoesPendentes } from "@/components/reposicao/foraDoMotor/api";
import { PAGE_SIZE, type SkuSugeridoView } from "./types";
import { exigirEscritaCompras, usePodeEscreverCompras } from "@/components/reposicao/escrita-compras";

export function useRevisaoParametros() {
  const queryClient = useQueryClient();
  const { user } = useAuth();

  const { empresa } = useReposicaoEmpresa();
  const [classes, setClasses] = useState<string[]>([]);
  // Filtro na URL (?filtro=): o aviso do cockpit (ForaDoMotorBadge) abre esta tela direto em "Fora do motor".
  const [url, setUrl] = useUrlState({ filtro: "todos" });
  const statusFilter: StatusFilterValue = statusFiltroDaUrl(url.filtro);
  const [search, setSearch] = useState("");
  // A queryKey usa o termo DEBOUNCED: com o termo cru, cada tecla criava uma
  // key nova e disparava count exact + ILIKE + a query de preços na view cara
  // (digitar "CATALISADOR" = ~11 pares de request). O input continua
  // controlado por `search` (digitação fluida).
  const debouncedSearch = useDebouncedValue(search, 300);
  const [page, setPage] = useState(0);
  const [openSku, setOpenSku] = useState<RowWithPrice | null>(null);

  const revisaoQuery = useQuery({
    queryKey: ["sku_parametros_revisao", empresa, classes, statusFilter, debouncedSearch, page],
    // Mantém a página anterior visível enquanto a busca nova carrega — sem
    // isso a tabela pisca pra vazio a cada pausa de digitação (troca de key).
    placeholderData: keepPreviousData,
    queryFn: async () => {
      // Caso especial: SKUs aguardando habilitação de fornecedor vêm da view
      if (statusFilter === "aguardando_fornecedor") {
        let q = supabase
          .from("v_sku_parametros_sugeridos")
          .select("*", { count: "exact" })
          .eq("empresa", empresa)
          .eq("status_sugestao", "AGUARDANDO_HABILITACAO_FORNECEDOR");

        if (classes.length > 0) q = q.in("classe_consolidada", classes);
        if (debouncedSearch.trim()) {
          const s = debouncedSearch.trim();
          if (/^\d+$/.test(s)) {
            // Só dígitos pode ser o código Omie OU um trecho da descrição ("6468" em "F ACAB FL20.6468.00QT").
            q = q.or(orFilter(eqInt("sku_codigo_omie", s), ilike("sku_descricao", s)));
          } else {
            const pat = ilikeContainsPattern(s);
            if (pat) q = q.ilike("sku_descricao", pat);
          }
        }

        q = q.order("valor_total_90d", { ascending: false, nullsFirst: false });
        q = q.range(page * PAGE_SIZE, (page + 1) * PAGE_SIZE - 1);

        const { data: vdata, error, count } = await q;
        if (error) throw error;

        const priced: RowWithPrice[] = ((vdata ?? []) as SkuSugeridoView[]).map((v) => ({
          id: `view-${v.sku_codigo_omie}`,
          empresa: v.empresa ?? empresa,
          sku_codigo_omie: Number(v.sku_codigo_omie),
          sku_descricao: v.sku_descricao,
          fornecedor_nome: v.fornecedor_nome,
          classe_consolidada: v.classe_consolidada,
          classe_abc: v.classe_abc_proposta,
          classe_xyz: v.classe_xyz_proposta,
          demanda_media_diaria: v.demanda_media_diaria,
          demanda_desvio_padrao: v.demanda_sigma_diario,
          demanda_coef_variacao: v.coef_variacao_ordem,
          demanda_dias_com_movimento: v.dias_com_movimento,
          demanda_total_90d: null,
          valor_vendido_90d: v.valor_total_90d,
          lt_medio_dias_uteis: v.lead_time_medio,
          lt_desvio_padrao_dias: v.lead_time_desvio,
          lt_p95_dias: v.lt_p95_dias,
          lt_n_observacoes: null,
          fonte_leadtime: v.fonte_leadtime,
          estoque_minimo: v.estoque_minimo_sugerido,
          ponto_pedido: v.ponto_pedido_sugerido,
          estoque_maximo: v.estoque_maximo_sugerido,
          estoque_seguranca: null,
          minimo_forcado_manual: null, // view (candidato/sugestão) não tem param de compra ainda
          meta_manual_ponto_pedido: null,
          meta_manual_estoque_maximo: null,
          meta_manual_em: null,
          z_score: v.z_aplicado,
          cobertura_alvo_dias: v.cobertura_alvo_dias,
          aplicar_no_omie: false,
          aprovado_em: null,
          aprovado_por: null,
          justificativa_aprovacao: null,
          ultima_atualizacao_calculo: v.calculado_em,
          preco_compra_real: v.preco_compra_real,
          preco_venda_medio: v.preco_venda_medio,
          fonte_preco: v.fonte_preco,
          status_sugestao: v.status_sugestao,
          fornecedor_habilitado: v.fornecedor_habilitado,
          read_only: true,
        }));

        return { rows: priced, total: count ?? 0, precosIndisponiveis: false };
      }

      // Cold-start: candidatos a PRIMEIRA COMPRA (venda recorrente, nunca comprados). Lê de uma VIEW
      // DERIVADA dedicada (v_sku_candidatos_primeira_compra) — não toca a view-mãe money-path. A view
      // só contém candidatos, então não precisa filtrar por status.
      if (statusFilter === "primeira_compra") {
        let q = supabase
          .from("v_sku_candidatos_primeira_compra")
          .select("*", { count: "exact" })
          .eq("empresa", empresa);

        if (classes.length > 0) q = q.in("classe_consolidada", classes);
        if (debouncedSearch.trim()) {
          const s = debouncedSearch.trim();
          if (/^\d+$/.test(s)) {
            // Só dígitos pode ser o código Omie OU um trecho da descrição ("6468" em "F ACAB FL20.6468.00QT").
            q = q.or(orFilter(eqInt("sku_codigo_omie", s), ilike("sku_descricao", s)));
          } else {
            const pat = ilikeContainsPattern(s);
            if (pat) q = q.ilike("sku_descricao", pat);
          }
        }

        q = q.order("valor_total_180d", { ascending: false, nullsFirst: false });
        q = q.range(page * PAGE_SIZE, (page + 1) * PAGE_SIZE - 1);

        const { data: vdata, error, count } = await q;
        if (error) throw error;

        const priced: RowWithPrice[] = ((vdata ?? []) as SkuSugeridoView[]).map((v) => ({
          id: `pc-${v.sku_codigo_omie}`,
          empresa: v.empresa ?? empresa,
          sku_codigo_omie: Number(v.sku_codigo_omie),
          sku_descricao: v.sku_descricao,
          fornecedor_nome: v.fornecedor_nome,
          classe_consolidada: v.classe_consolidada,
          classe_abc: v.classe_abc_proposta,
          classe_xyz: v.classe_xyz_proposta,
          demanda_media_diaria: v.demanda_media_diaria,
          demanda_desvio_padrao: v.demanda_sigma_diario,
          demanda_coef_variacao: v.coef_variacao_ordem,
          demanda_dias_com_movimento: v.dias_com_movimento,
          demanda_total_90d: null,
          valor_vendido_90d: v.valor_total_90d,
          lt_medio_dias_uteis: v.lead_time_medio,
          lt_desvio_padrao_dias: v.lead_time_desvio,
          lt_p95_dias: v.lt_p95_dias,
          lt_n_observacoes: null,
          fonte_leadtime: v.fonte_leadtime,
          estoque_minimo: null,
          ponto_pedido: v.primeira_compra_ponto_pedido ?? null,
          estoque_maximo: v.primeira_compra_estoque_maximo ?? null,
          estoque_seguranca: null,
          minimo_forcado_manual: null, // view (candidato/sugestão) não tem param de compra ainda
          meta_manual_ponto_pedido: null,
          meta_manual_estoque_maximo: null,
          meta_manual_em: null,
          z_score: v.z_aplicado,
          cobertura_alvo_dias: v.primeira_compra_cap_dias ?? null,
          aplicar_no_omie: false,
          aprovado_em: null,
          aprovado_por: null,
          justificativa_aprovacao: null,
          ultima_atualizacao_calculo: v.calculado_em,
          preco_compra_real: v.preco_compra_real,
          preco_venda_medio: v.preco_venda_medio,
          fonte_preco: v.fonte_preco,
          status_sugestao: v.status_sugestao,
          fornecedor_habilitado: v.fornecedor_habilitado,
          read_only: true,
          primeira_compra_qtde: v.primeira_compra_qtde ?? null,
          recorrencia_meses_180d: v.recorrencia_meses_180d ?? null,
          recorrencia_nfs_180d: v.recorrencia_nfs_180d ?? null,
          recorrencia_clientes_180d: v.recorrencia_clientes_180d ?? null,
          dias_desde_ultima_venda: v.dias_desde_ultima_venda ?? null,
          ja_habilitado: v.ja_habilitado ?? null,
        }));

        return { rows: priced, total: count ?? 0, precosIndisponiveis: false };
      }

      // Fall-through: branches "Todos" (default), "Descontinuados" e "Fora do motor" — mesma tabela
      // (sku_parametros), mesmo enriquecimento de preço e mapeamento abaixo; só o predicado muda.
      // "Fora do motor": o UNIVERSO vem da v_reposicao_sku_fora_do_motor — espelho do WHERE do motor com o
      // flag invertido, que sabe o que esta tela não sabe filtrar (ativo no Omie, família, fracionado…).
      const foraDoMotor = statusFilter === "fora_do_motor" ? await buscarForaDoMotor(empresa) : null;
      if (foraDoMotor && foraDoMotor.size === 0) return { rows: [], total: 0, precosIndisponiveis: false };

      let q = supabase
        .from("sku_parametros")
        .select("*", { count: "exact" })
        .eq("empresa", empresa);

      if (foraDoMotor) {
        q = q.in("sku_codigo_omie", [...foraDoMotor.keys()]);
      } else if (statusFilter === "descontinuados") {
        // SKUs desligados de propósito pelo humano (botão "descontinuar SKU" nos Pedidos).
        // Sem filtro de ativo/estoque_minimo: mostra tudo que o humano descontinuou, com preço
        // (o gatilho de reativar é "o preço voltou a ser competitivo").
        q = q.eq("tipo_reposicao", "descontinuado");
      } else {
        // "Todos": esconde Produto Acabado ('04', fabricado) E descontinuados, preservando os NULL
        // (ainda não classificados). Antes, descontinuado VAZAVA aqui (só tipo='produto_acabado' saía).
        // String estática (sem interpolação) → não dispara a regra no-restricted-syntax do .or().
        q = q
          .eq("ativo", true)
          .not("estoque_minimo", "is", null)
          .or("tipo_reposicao.is.null,and(tipo_reposicao.neq.produto_acabado,tipo_reposicao.neq.descontinuado)");
      }

      if (classes.length > 0) q = q.in("classe_consolidada", classes);
      if (debouncedSearch.trim()) {
        const s = debouncedSearch.trim();
        if (/^\d+$/.test(s)) {
          // Só dígitos pode ser o código Omie OU um trecho da descrição ("6468" em "F ACAB FL20.6468.00QT").
          q = q.or(orFilter(eqInt("sku_codigo_omie", s), ilike("sku_descricao", s)));
        } else {
          const pat = ilikeContainsPattern(s);
          if (pat) q = q.ilike("sku_descricao", pat);
        }
      }

      q = q.order("valor_vendido_90d", { ascending: false, nullsFirst: false });
      q = q.range(page * PAGE_SIZE, (page + 1) * PAGE_SIZE - 1);

      const { data, error, count } = await q;
      if (error) throw error;

      const baseRows = (data ?? []);

      // Buscar preços/fonte da view para todos os SKUs da página em uma chamada
      let priced: RowWithPrice[] = baseRows.map((r) => ({
        ...r,
        preco_compra_real: null,
        preco_venda_medio: null,
        fonte_preco: null,
      }));

      // Plano v8, C14: o `error` desta view era descartado e os preços/status degradavam para
      // nulo calados — "sem preço" e "não consegui ler o preço" ficavam iguais. As linhas base
      // continuam (são de outra leitura, que deu certo); a falha sobe para a tela avisar.
      let precosIndisponiveis = false;
      if (baseRows.length > 0) {
        const codes = baseRows.map((r) => r.sku_codigo_omie);
        const { data: vrows, error: precosErro } = await supabase
          .from("v_sku_parametros_sugeridos")
          .select("sku_codigo_omie, preco_compra_real, preco_venda_medio, preco_item_eoq, fonte_preco, fornecedor_habilitado, status_sugestao")
          .eq("empresa", empresa)
          .in("sku_codigo_omie", codes);

        type SkuPriceRow = Pick<
          SkuSugeridoView,
          "sku_codigo_omie" | "preco_compra_real" | "preco_venda_medio" | "preco_item_eoq" | "fonte_preco" | "fornecedor_habilitado" | "status_sugestao"
        >;
        if (precosErro) precosIndisponiveis = true;
        const map = new Map<number, SkuPriceRow>();
        ((vrows ?? []) as SkuPriceRow[]).forEach((row) => map.set(Number(row.sku_codigo_omie), row));
        priced = baseRows.map((r) => {
          const v = map.get(Number(r.sku_codigo_omie));
          return {
            ...r,
            preco_compra_real: v?.preco_compra_real ?? null,
            preco_venda_medio: v?.preco_venda_medio ?? null,
            preco_item_eoq: v?.preco_item_eoq ?? null,
            fonte_preco: v?.fonte_preco ?? null,
            status_sugestao: v?.status_sugestao ?? null,
            fornecedor_habilitado: v?.fornecedor_habilitado ?? null,
            read_only: false,
          };
        });
      }

      if (foraDoMotor) {
        priced = priced.map((r) => ({
          ...r,
          reativado_omie_pendente: foraDoMotor.get(Number(r.sku_codigo_omie)) ?? null,
        }));
      }

      return { rows: priced, total: count ?? 0, precosIndisponiveis };
    },
  });

  const invalidarRevisao = () => {
    queryClient.invalidateQueries({ queryKey: ["sku_parametros_revisao"] });
    queryClient.invalidateQueries({ queryKey: ["reposicao-fora-do-motor"] });
  };

  // Religar/Descontinuar RESPONDE o evento 'sku_reativado_omie' pendente ("deseja habilitar de novo?").
  // O flag é a escrita que importa; fechar o evento é arrumação — se falhar, avisa (o alerta sobra na aba
  // Alertas) em vez de desfazer a decisão que já valeu.
  const fecharEventos = async (sku: number, justificativa: string): Promise<string | null> => {
    try {
      await fecharReativacoesPendentes(empresa, sku, user?.email, justificativa);
      return null;
    } catch (e) {
      return `O alerta "reativado no Omie" deste SKU segue pendente em Alertas: ${mensagemDeErro(e) ?? "erro sem mensagem"}`;
    }
  };

  const data = revisaoQuery.data;
  const isLoading = revisaoQuery.isLoading;
  // Falha da leitura principal NÃO é "Nenhum SKU encontrado" (plano v8, C14). Com a página anterior
  // em mãos (keepPreviousData), ela fica e ganha o aviso; sem nada, a tabela troca o vazio pelo aviso.
  const leituraSemLeitura: EstadoSemLeitura | null = (() => {
    const temDado = data !== undefined;
    const velho = desatualizado(revisaoQuery, temDado);
    if (velho) return velho;
    if (temDado) return null;
    const estado = estadoDeLeitura(revisaoQuery);
    return naoConsegui(estado) ? estado : null;
  })();
  const precosIndisponiveis = data?.precosIndisponiveis ?? false;
  const rows = data?.rows ?? [];
  const total = data?.total ?? 0;
  const totalPages = Math.max(1, Math.ceil(total / PAGE_SIZE));

  const podeEscrever = usePodeEscreverCompras();
  const updateMutation = useMutation({
    // classe_consolidada é coluna GERADA (types.ts regenerado em 2026-12-01: Update = undefined) — não vai no UPDATE
    mutationFn: async (payload: { id: string; values: Partial<Omit<SkuParam, "classe_consolidada">> }) => {
      exigirEscritaCompras(podeEscrever);
      const { error } = await supabase
        .from("sku_parametros")
        .update(payload.values)
        .eq("id", payload.id);
      if (error) throw error;
    },
    onSuccess: () => {
      toast.success("Valores atualizados");
      queryClient.invalidateQueries({ queryKey: ["sku_parametros_revisao"] });
    },
    onError: (e: Error) => toast.error("Falha ao atualizar: " + e.message),
  });

  // Promove um candidato a primeira compra: preenche os parâmetros capados em sku_parametros e habilita
  // a reposição → o item entra no fluxo NORMAL (motor sugere → aprovação do pedido → disparo).
  const promoverMutation = useMutation({
    mutationFn: async (sku: number) => {
      exigirEscritaCompras(podeEscrever);
      const { data, error } = await supabase.rpc(
        "promover_candidato_primeira_compra",
        { p_empresa: empresa, p_sku: sku },
      );
      if (error) throw error;
      return (data as number) ?? 0;
    },
    onSuccess: (n) => {
      if (n && n > 0) toast.success("SKU promovido — entra na próxima sugestão de compra");
      else toast.info("Nada a promover (já promovido ou não é mais candidato)");
      queryClient.invalidateQueries({ queryKey: ["sku_parametros_revisao"] });
    },
    onError: (e: Error) => toast.error("Falha ao promover: " + e.message),
  });

  // Reativa um SKU descontinuado OU com a reposição desligada: religa a reposição automática (espelho do
  // "descontinuar SKU" dos Pedidos). Update direto — a mesma escrita PostgREST que a tela já usa pra editar
  // parâmetros (updateMutation). Por empresa+sku, simétrico ao descontinuarMutation.
  const reativarMutation = useMutation({
    mutationFn: async (sku: number) => {
      exigirEscritaCompras(podeEscrever);
      const { error } = await supabase
        .from("sku_parametros")
        .update(reativarPayload())
        .eq("empresa", empresa)
        .eq("sku_codigo_omie", sku);
      if (error) throw error;
      return fecharEventos(sku, "Reposição religada na Revisão de Parâmetros");
    },
    onSuccess: (avisoEventos) => {
      toast.success("SKU reativado — volta a ser sugerido no próximo ciclo");
      if (avisoEventos) toast.warning(avisoEventos);
      track("reposicao.sku_religado", { filtro: statusFilter });
      invalidarRevisao();
    },
    onError: (e: Error) => toast.error("Falha ao reativar: " + e.message),
  });

  // A outra saída do SKU fora do motor: "não é para comprar". Vai para Descontinuados (Reativar o traz).
  const descontinuarMutation = useMutation({
    mutationFn: async (sku: number) => {
      exigirEscritaCompras(podeEscrever);
      const { error } = await supabase
        .from("sku_parametros")
        .update(descontinuarPayload())
        .eq("empresa", empresa)
        .eq("sku_codigo_omie", sku);
      if (error) throw error;
      return fecharEventos(sku, "SKU descontinuado na Revisão de Parâmetros");
    },
    onSuccess: (avisoEventos) => {
      toast.success("SKU descontinuado — não será mais sugerido (reative em Descontinuados)");
      if (avisoEventos) toast.warning(avisoEventos);
      track("reposicao.sku_descontinuado", { filtro: statusFilter });
      invalidarRevisao();
    },
    onError: (e: Error) => toast.error("Falha ao descontinuar: " + e.message),
  });

  const toggleClasse = (c: string) => {
    setPage(0);
    setClasses((prev) => (prev.includes(c) ? prev.filter((x) => x !== c) : [...prev, c]));
  };

  // Handlers compostos (encapsulam os resets de página inline do JSX original)
  const onStatusChange = (v: StatusFilterValue) => {
    setPage(0);
    setUrl({ filtro: v });
  };
  const onSearchChange = (v: string) => {
    setPage(0);
    setSearch(v);
  };
  const clearClasses = () => setClasses([]);
  const prevPage = () => setPage((p) => Math.max(0, p - 1));
  const nextPage = () => setPage((p) => p + 1);

  return {
    empresa,
    classes,
    statusFilter,
    search,
    openSku,
    setOpenSku,
    isLoading,
    leituraSemLeitura,
    precosIndisponiveis,
    rows,
    total,
    page,
    totalPages,
    toggleClasse,
    clearClasses,
    onStatusChange,
    onSearchChange,
    prevPage,
    nextPage,
    updateMutation,
    promoverMutation,
    reativarMutation,
    descontinuarMutation,
  };
}
