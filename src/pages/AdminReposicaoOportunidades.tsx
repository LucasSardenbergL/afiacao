import { useState, useMemo } from "react";
import { useNavigate } from "react-router-dom";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { addDias, hojeSP } from "@/lib/time/sp-day";
import { toast } from "sonner";
import { Sparkles, RefreshCw, PlayCircle } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { TooltipProvider } from "@/components/ui/tooltip";
import { Sheet, SheetContent } from "@/components/ui/sheet";

import { Cenario, Oportunidade, OportunidadeComDecisao, comoOportunidade } from "@/components/reposicao/oportunidades/types";
import {
  numeroInvalido,
  numeroParaOrdenar, EMPRESA, ALL, CENARIOS, formatBRL, diasEntre, somarEconomiaConhecida, somarGanhoLiquido } from "@/components/reposicao/oportunidades/shared";
import { avaliarComprarMais, type InsumoSku } from "@/lib/reposicao/compras-otimizador-helpers";
import { DrawerConteudo } from "@/components/reposicao/oportunidades/components";
import { KpiCards } from "@/components/reposicao/oportunidades/KpiCards";
import { NegociacaoBanner } from "@/components/reposicao/oportunidades/NegociacaoBanner";
import { OportunidadesFiltros } from "@/components/reposicao/oportunidades/OportunidadesFiltros";
import { OportunidadesTable } from "@/components/reposicao/oportunidades/OportunidadesTable";
import { GerarCicloDialog } from "@/components/reposicao/oportunidades/GerarCicloDialog";
import { lerResultadoCiclo, descreverMotivo } from "@/components/reposicao/oportunidades/ciclo";
import { UltimaExecucao } from "@/components/execucoes/UltimaExecucao";
import { ULTIMA_EXECUCAO_QUERY_KEY } from "@/components/execucoes/tipos";
import { desatualizado, estadoDeLeitura, naoConsegui } from "@/lib/leitura/estado-de-leitura";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { useAbasMercado } from "@/components/reposicao/mercado/abas";
import { invalidarMercado } from "@/components/reposicao/mercado/invalidar";
import { comSelecionado } from "@/components/reposicao/mercado/lista-filtrada";
import { useSugestoesNovas } from "@/components/reposicao/mercado/useSugestoesNovas";
import { FILTROS_PADRAO, gravarCenarios, lerCenarios, lerOrdem } from "@/components/reposicao/oportunidades/filtros-url";
import { contagemOuErro } from "@/lib/leitura/contagem";
import { fetchAllPages } from "@/lib/postgrest";
import { useUrlState } from "@/hooks/useUrlState";

// Escritor deste slug é a PRÓPRIA função SQL ciclo_oportunidade_do_dia (migration
// 20260722110000): captura o clique manual E o cron das 11:05. O frontend só LÊ.
const ACAO_GERAR_CICLO = "reposicao.gerar_ciclo_oportunidade";

// Monta o InsumoSku consumido pelo helper de decisão net-R$ a partir da linha da view.
function montarInsumo(o: Oportunidade): InsumoSku {
  const qtdeOportunidade = Number(o.qtde_oportunidade ?? 0);
  const descPromo = Number(o.desconto_promo_perc ?? 0);
  // curva fase 1: 1 faixa — o desconto promocional vale a partir de qtde_oportunidade (qtd que o
  // sistema já sugere pra capturar a oportunidade). Sem desconto/qtd → curva vazia.
  // Desconto inválido NÃO é "sem desconto": segue na curva e o helper devolve falta_dado. (Quantidade
  // inválida o helper já pega em `qtd_oportunidade`.)
  const curva =
    !Number.isFinite(descPromo) || descPromo < 0 || (descPromo > 0 && qtdeOportunidade > 0)
      ? [{ volume_minimo: qtdeOportunidade, desconto_promo_perc: descPromo }]
      : [];
  return {
    empresa: o.empresa,
    sku: String(o.sku_codigo_omie),
    fornecedor: o.fornecedor_nome ?? "—",
    preco_unit: Number(o.preco_item_eoq ?? 0),
    demanda_diaria: o.demanda_diaria != null ? Number(o.demanda_diaria) : null,
    qtde_base: o.qtde_base != null ? Number(o.qtde_base) : null,
    lote_minimo_fornecedor:
      o.lote_minimo_fornecedor != null ? Number(o.lote_minimo_fornecedor) : null,
    minimo_forcado_manual:
      o.minimo_forcado_manual != null ? Number(o.minimo_forcado_manual) : null, // Frente B — fonte: sku_parametros via view
    cm_anual: Number(o.custo_capital_efetivo_perc ?? 0) / 100, // view expõe em %/ano → fração
    prazo_padrao_perc: o.prazo_padrao_perc != null ? Number(o.prazo_padrao_perc) : null,
    frete_perc_valor: o.frete_perc_valor != null ? Number(o.frete_perc_valor) : null,
    frete_fixo: o.frete_fixo != null ? Number(o.frete_fixo) : null,
    frete_taxa_pedido: o.frete_taxa_pedido != null ? Number(o.frete_taxa_pedido) : null,
    aumento_evitado_perc:
      o.aumento_evitado_perc != null ? Number(o.aumento_evitado_perc) : null,
    dias_ate_aumento: diasEntre(o.proxima_vigencia_aumento), // helper de shared.tsx (pode ser null)
    ruptura_valor_estimado: null,
    ruptura_dias: null,
    curva_desconto: curva,
    qtd_oportunidade: o.qtde_oportunidade != null ? Number(o.qtde_oportunidade) : null,
    escopo: "sku", // fase 1
  };
}

export default function AdminReposicaoOportunidades() {
  const navigate = useNavigate();
  const queryClient = useQueryClient();

  // Filtros na URL (F5, voltar do detalhe, link). "Ignorar hoje" segue local, de propósito.
  const [filtros, setFiltros] = useUrlState(FILTROS_PADRAO);
  const cenariosSelecionados = useMemo(() => lerCenarios(filtros.op_cenarios), [filtros.op_cenarios]);
  const filtroFornecedor = filtros.op_fornecedor || ALL;
  const ordenacao = lerOrdem(filtros.op_ordem);
  const apenasComEconomia = !filtros.op_sem_economia;
  const [ignoradosLocal, setIgnoradosLocal] = useState<Set<number>>(new Set());
  const { embutido, irPara } = useAbasMercado();
  // Volta ao recorte padrão (todos os cenários, todos os fornecedores, sem exigir economia) e
  // desfaz o "Ignorar" local — senão, com todos ignorados, o botão não traz nenhuma linha de volta.
  const limparFiltros = () => {
    setFiltros({ op_cenarios: "", op_fornecedor: "", op_sem_economia: true });
    setIgnoradosLocal(new Set());
  };
  const [drawerSku, setDrawerSku] = useState<OportunidadeComDecisao | null>(null);
  const [confirmCicloOpen, setConfirmCicloOpen] = useState(false);
  const [executandoCiclo, setExecutandoCiclo] = useState(false);
  const [bannerNegociacaoFechado, setBannerNegociacaoFechado] = useState(
    () => typeof window !== 'undefined' && sessionStorage.getItem('banner-negociacao-fechado') === '1',
  );

  // Contador de sugestões "novas" de negociação paralela (banner)
  const negociacaoQuery = useSugestoesNovas();
  const negociacaoNovasCount = negociacaoQuery.data ?? 0;
  const estadoNegociacao = estadoDeLeitura(negociacaoQuery);

  // ============ QUERIES ============
  // Plano v7, C10: o `queryFn` já lançava, mas o consumidor fazia `data: oportunidades = []` sem
  // ler o estado — a falha saía como "0 SKUs, economia R$ 0", idêntica a um dia sem oportunidade
  // (reprodução do Codex). Agora KPIs E tabela leem o MESMO `estadoDeLeitura` desta query.
  const oportunidadesQuery = useQuery({
    queryKey: ["oportunidades-hoje", EMPRESA],
    queryFn: async () => {
      // Paginada: a capa de 1.000 do PostgREST é calada, e o KPI do topo (count) discordaria da tabela.
      // Um SKU pode repetir (uma linha por item de promoção) — o item desempata a ordem.
      const linhas = await fetchAllPages(
        (de, ate) =>
          supabase
            .from("v_otimizador_compras_insumos")
            .select("*")
            .eq("empresa", EMPRESA)
            .order("sku_codigo_omie", { ascending: true })
            .order("promo_item_id", { ascending: true })
            .range(de, ate),
        "v_otimizador_compras_insumos/oportunidades",
      );
      const base = linhas.map(comoOportunidade);
      // Decisão net-R$ marginal por SKU via helper puro (compras-otimizador-helpers).
      return base.map((o): OportunidadeComDecisao => ({
        ...o,
        decisao: avaliarComprarMais(montarInsumo(o)),
      }));
    },
  });
  const { isFetching } = oportunidadesQuery;
  const estadoOportunidades = estadoDeLeitura(oportunidadesQuery);
  const temOportunidades = oportunidadesQuery.data !== undefined;
  // Falha de ATUALIZAÇÃO com dado anterior em mãos: o dado fica, marcado como desatualizado.
  const oportunidadesVelhas = desatualizado(oportunidadesQuery, temOportunidades);
  // Falha SEM dado em mãos: os números são desconhecidos — "—", nunca R$ 0.
  const oportunidadesSemLeitura =
    !temOportunidades && naoConsegui(estadoOportunidades) ? estadoOportunidades : null;
  const oportunidades = useMemo(() => oportunidadesQuery.data ?? [], [oportunidadesQuery.data]);

  const skusAtivosQuery = useQuery({
    queryKey: ["sku-parametros-count", EMPRESA],
    queryFn: async () => {
      const r = await supabase
        .from("sku_parametros")
        .select("*", { count: "exact", head: true })
        .eq("empresa", EMPRESA)
        .eq("ativo", true);
      return contagemOuErro(r, "SKUs ativos");
    },
  });

  const cicloHojeQuery = useQuery({
    queryKey: ["ciclo-hoje", EMPRESA],
    queryFn: async () => {
      // O mesmo "hoje" do DEFAULT de ciclo_oportunidade_do_dia (dia de SP desde a 20261001023000): com
      // o toISOString, das 21h BRT em diante esta faixa contava o corte de AMANHÃ.
      const today = hojeSP();
      const tomorrow = addDias(today, 1);

      const [promo, aumento] = await Promise.all([
        supabase
          .from("promocao_campanha")
          .select("id", { count: "exact", head: true })
          .eq("empresa", EMPRESA)
          .eq("estado", "ativa")
          .eq("data_corte_pedido", today),
        supabase
          .from("fornecedor_aumento_anunciado")
          .select("id", { count: "exact", head: true })
          .eq("empresa", EMPRESA)
          .in("estado", ["ativo", "vigente"])
          .eq("data_vigencia", tomorrow),
      ]);

      // Lança: com o erro descartado a falha virava "Sem ciclo hoje" e o botão sumia.
      return contagemOuErro(promo, "campanhas com corte hoje") + contagemOuErro(aumento, "aumentos de amanhã");
    },
  });
  const cicloHoje = cicloHojeQuery.data ?? 0;

  // Quick reference: histórico total de campanhas de promoção
  const { data: historicoPromocoes } = useQuery({
    queryKey: ["historico-promocoes-count", EMPRESA],
    queryFn: async () => {
      const rows = await fetchAllPages(
        (de, ate) =>
          supabase
            .from("promocao_campanha")
            .select("id, data_inicio")
            .eq("empresa", EMPRESA)
            .order("id", { ascending: true })
            .range(de, ate),
        "promocao_campanha/historico",
      );
      const meses = new Set<string>();
      for (const r of rows) {
        const k = r.data_inicio?.slice(0, 7);
        if (k) meses.add(k);
      }
      return { campanhas: rows.length, meses: meses.size };
    },
  });

  // ============ DERIVED STATE ============
  const fornecedoresUnicos = useMemo(() => {
    const set = new Set<string>();
    oportunidades.forEach((o) => {
      if (o.fornecedor_nome) set.add(o.fornecedor_nome);
    });
    return comSelecionado(Array.from(set).sort(), filtroFornecedor, ALL);
  }, [oportunidades, filtroFornecedor]);

  const oportunidadesFiltradas = useMemo(() => {
    let arr = oportunidades.filter((o) => !ignoradosLocal.has(o.sku_codigo_omie));
    arr = arr.filter((o) => cenariosSelecionados.has(o.cenario));
    if (filtroFornecedor !== ALL) {
      arr = arr.filter((o) => o.fornecedor_nome === filtroFornecedor);
    }
    if (apenasComEconomia) {
      // Economia INVÁLIDA não é economia zero: a linha fica, com "Falta dado", senão o aviso some no filtro padrão.
      arr = arr.filter((o) => numeroInvalido(o.economia_bruta_estimada) || Number(o.economia_bruta_estimada ?? 0) > 0);
    }
    arr.sort((a, b) => {
      switch (ordenacao) {
        case "net":
          return b.decisao.beneficio_liquido_rs - a.decisao.beneficio_liquido_rs;
        case "economia":
          return numeroParaOrdenar(b.economia_bruta_estimada) - numeroParaOrdenar(a.economia_bruta_estimada);
        case "data_limite":
          return (a.dias_ate_limite ?? 9999) - (b.dias_ate_limite ?? 9999);
        case "desconto":
          return numeroParaOrdenar(b.desconto_total_perc) - numeroParaOrdenar(a.desconto_total_perc);
        case "sku":
          return (a.sku_descricao ?? "").localeCompare(b.sku_descricao ?? "");
      }
    });
    return arr;
  }, [oportunidades, ignoradosLocal, cenariosSelecionados, filtroFornecedor, apenasComEconomia, ordenacao]);

  // ============ KPIs ============
  // Somas partem de zero SÓ quando há leitura: sem ela o KPI recebe `null` ("—"), não R$ 0.
  // Economia DESCONHECIDA de um SKU não entra como R$ 0 — mas também não apaga o total: soma-se o
  // que é conhecido e o card diz QUANTOS SKUs ficaram de fora (um "—" sem motivo, com a leitura
  // "pronta", contradizia a tabela e quebrava o contrato do KpiCards).
  const { totalEconomia, economiaSemEstimativa } = useMemo(
    () => somarEconomiaConhecida(oportunidades),
    [oportunidades],
  );

  // Ganho líquido potencial = soma do net-R$ apenas dos SKUs com recomendação "comprar_mais".
  const { ganhoLiquidoPotencial, ganhoSemDado } = useMemo(
    () => somarGanhoLiquido(oportunidades),
    [oportunidades],
  );

  const dataLimiteMaisProxima = useMemo(() => {
    const datas = oportunidades
      .map((o) => o.data_limite_acao)
      .filter((d): d is string => !!d)
      .sort();
    return datas[0] ?? null;
  }, [oportunidades]);

  const diasAteLimite = useMemo(
    () => diasEntre(dataLimiteMaisProxima),
    [dataLimiteMaisProxima],
  );

  // ============ HANDLERS ============
  const toggleCenario = (c: Cenario, checked: boolean) => {
    setFiltros((prev) => {
      const next = lerCenarios(prev.op_cenarios);
      if (checked) next.add(c);
      else next.delete(c);
      return { ...prev, op_cenarios: gravarCenarios(next) };
    });
  };

  // O toast só sai DEPOIS do refetch e diz o que aconteceu: antes "Posição atualizada" era
  // anunciado no clique, antes de qualquer resposta — inclusive quando a releitura falhava.
  const handleAtualizar = async () => {
    await Promise.all([
      queryClient.invalidateQueries({ queryKey: ["sku-parametros-count"] }),
      invalidarMercado(queryClient),
    ]);
    const falhou = [
      ["oportunidades-hoje", EMPRESA],
      ["sku-parametros-count", EMPRESA],
      ["ciclo-hoje", EMPRESA],
    ].some((key) => queryClient.getQueryState(key)?.status === "error");
    if (falhou) toast.error("Não consegui atualizar a posição — os números podem estar desatualizados");
    else toast.success("Posição atualizada");
  };

  const handleIgnorar = (sku: number) => {
    setIgnoradosLocal((prev) => new Set(prev).add(sku));
    toast.info("SKU oculto até o próximo refresh");
  };

  const handleGerarCiclo = async () => {
    setExecutandoCiclo(true);
    try {
      const { data, error } = await supabase.rpc("ciclo_oportunidade_do_dia", {
        p_empresa: EMPRESA,
      });
      if (error) throw error;

      // Lista de 1 linha (RETURNS TABLE) — ver ciclo.ts. Sem `?? 0`: ausente é "—".
      const r = lerResultadoCiclo(data);
      if (r.tipo === "executou") {
        const n = (v: number | null) => (v == null ? "—" : String(v));
        toast.success(
          `Ciclo gerado: ${n(r.pedidos)} pedidos · ${n(r.skus)} SKUs · ${formatBRL(r.valor)}`,
        );
      } else if (r.tipo === "nao_executou") {
        toast.info(`Ciclo não gerado: ${descreverMotivo(r.motivo)}`);
      } else {
        toast.warning("O ciclo respondeu num formato inesperado — confira em Pedidos de compra");
      }
      setConfirmCicloOpen(false);
      void invalidarMercado(queryClient);
      // O registro foi gravado pelo SQL — refresca a caption <UltimaExecucao>.
      queryClient.invalidateQueries({ queryKey: [ULTIMA_EXECUCAO_QUERY_KEY] });
    } catch (e) {
      toast.error(e instanceof Error ? e.message : "Erro ao gerar ciclo de oportunidade");
    } finally {
      setExecutandoCiclo(false);
    }
  };

  const cenariosLabel =
    cenariosSelecionados.size === CENARIOS.length
      ? "Todos os cenários"
      : `${cenariosSelecionados.size} cenário${cenariosSelecionados.size === 1 ? "" : "s"}`;

  return (
    <TooltipProvider>
      <div className={embutido ? "space-y-4" : "container mx-auto p-4 sm:p-6 space-y-6 max-w-7xl"}>
        <header className={`flex flex-col sm:flex-row sm:items-center gap-3 ${embutido ? "sm:justify-end" : "sm:justify-between"}`}>
          {/* Dentro do Mercado o título já está no topo e na aba — sem repetir. */}
          {!embutido && (
            <div className="flex items-center gap-3">
              <Sparkles className="h-6 w-6 text-primary" />
              <div>
                <h1 className="text-2xl font-bold">Oportunidades</h1>
                <p className="text-sm text-muted-foreground">
                  Promoções e aumentos com janela de captura ativa hoje
                </p>
              </div>
            </div>
          )}
          <div className="flex flex-col items-start sm:items-end gap-1">
            <div className="flex flex-wrap items-center gap-2">
              {cicloHoje > 0 && (
                <Button size="sm" onClick={() => setConfirmCicloOpen(true)}>
                  <PlayCircle className="h-4 w-4" /> Gerar ciclo oportunidade
                </Button>
              )}
              <Button size="sm" variant="outline" onClick={handleAtualizar}>
                <RefreshCw className={`h-4 w-4 ${isFetching ? "animate-spin" : ""}`} />
                Atualizar posição
              </Button>
            </div>
            {/* Fora do condicional: mostra também o "automática" diário do cron das 11:05. */}
            <UltimaExecucao acao={ACAO_GERAR_CICLO} />
          </div>
        </header>

        {naoConsegui(estadoNegociacao) && (
          <AvisoLeituraFalhou
            oque="as sugestões de negociação paralela"
            estado={estadoNegociacao}
            testId="aviso-negociacao"
          />
        )}

        {!bannerNegociacaoFechado && negociacaoNovasCount > 0 && (
          <NegociacaoBanner
            count={negociacaoNovasCount}
            onVerSugestoes={() => irPara("negociacao")}
            onFechar={() => {
              sessionStorage.setItem('banner-negociacao-fechado', '1');
              setBannerNegociacaoFechado(true);
            }}
          />
        )}

        {historicoPromocoes && historicoPromocoes.campanhas > 0 && (
          <div className="text-xs text-muted-foreground -mt-2">
            Histórico de promoções:{" "}
            <button
              type="button"
              onClick={() => irPara("promocoes")}
              className="font-medium text-foreground hover:underline"
            >
              {historicoPromocoes.campanhas}{" "}
              {historicoPromocoes.campanhas === 1 ? "campanha" : "campanhas"}
            </button>{" "}
            em {historicoPromocoes.meses}{" "}
            {historicoPromocoes.meses === 1 ? "mês" : "meses"}
          </div>
        )}

        {/* KPI Cards */}
        {oportunidadesVelhas && (
          <AvisoLeituraFalhou
            oque="a atualização das oportunidades (os números abaixo são da leitura anterior)"
            estado={oportunidadesVelhas}
            testId="aviso-oportunidades-desatualizadas"
          />
        )}

        <KpiCards
          estados={{
            oportunidades: temOportunidades ? "pronta" : estadoOportunidades,
            skusAtivos: skusAtivosQuery.data !== undefined ? "pronta" : estadoDeLeitura(skusAtivosQuery),
            ciclo: cicloHojeQuery.data !== undefined ? "pronta" : estadoDeLeitura(cicloHojeQuery),
          }}
          totalEconomia={temOportunidades ? totalEconomia : null}
          economiaSemEstimativa={temOportunidades ? economiaSemEstimativa : 0}
          ganhoLiquidoPotencial={temOportunidades ? ganhoLiquidoPotencial : null}
          ganhoSemDado={temOportunidades ? ganhoSemDado : 0}
          oportunidadesCount={temOportunidades ? oportunidades.length : null}
          totalSkusAtivos={skusAtivosQuery.data ?? null}
          dataLimiteMaisProxima={dataLimiteMaisProxima}
          diasAteLimite={diasAteLimite}
          cicloHoje={cicloHojeQuery.data ?? null}
          onGerarCiclo={() => setConfirmCicloOpen(true)}
        />

        {/* Filtros + Tabela */}
        <Card>
          <CardHeader>
            <CardTitle className="text-base">Oportunidades ativas</CardTitle>
          </CardHeader>
          <CardContent className="space-y-4">
            <OportunidadesFiltros
              cenariosSelecionados={cenariosSelecionados}
              cenariosLabel={cenariosLabel}
              toggleCenario={toggleCenario}
              filtroFornecedor={filtroFornecedor}
              setFiltroFornecedor={(v) => setFiltros({ op_fornecedor: v === ALL ? "" : v })}
              fornecedoresUnicos={fornecedoresUnicos}
              ordenacao={ordenacao}
              setOrdenacao={(v) => setFiltros({ op_ordem: v === "net" ? "" : v })}
              apenasComEconomia={apenasComEconomia}
              setApenasComEconomia={(v) => setFiltros({ op_sem_economia: !v })}
            />

            <OportunidadesTable
              isLoading={estadoOportunidades === "carregando"}
              semLeitura={oportunidadesSemLeitura}
              totalCount={oportunidades.length}
              rows={oportunidadesFiltradas}
              onLimparFiltros={limparFiltros}
              navigate={navigate}
              onOpenDrawer={setDrawerSku}
              onIgnorar={handleIgnorar}
            />
          </CardContent>
        </Card>

        {/* Drawer de detalhes */}
        <Sheet open={!!drawerSku} onOpenChange={(o) => !o && setDrawerSku(null)}>
          <SheetContent className="w-full sm:max-w-lg overflow-y-auto">
            {drawerSku && <DrawerConteudo o={drawerSku} navigate={navigate} />}
          </SheetContent>
        </Sheet>

        {/* Confirmação ciclo */}
        <GerarCicloDialog
          open={confirmCicloOpen}
          onOpenChange={setConfirmCicloOpen}
          oportunidadesCount={temOportunidades ? oportunidades.length : null}
          totalEconomia={temOportunidades ? totalEconomia : null}
          economiaSemEstimativa={temOportunidades ? economiaSemEstimativa : 0}
          executando={executandoCiclo}
          onConfirm={handleGerarCiclo}
        />
      </div>
    </TooltipProvider>
  );
}
