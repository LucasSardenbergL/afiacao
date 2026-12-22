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

import { Cenario, Oportunidade, OportunidadeComDecisao, OrdemKey, comoOportunidade } from "@/components/reposicao/oportunidades/types";
import { EMPRESA, ALL, CENARIOS, formatBRL, diasEntre, somarEconomiaConhecida, somarGanhoLiquido } from "@/components/reposicao/oportunidades/shared";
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

// Escritor deste slug é a PRÓPRIA função SQL ciclo_oportunidade_do_dia (migration
// 20260722110000): captura o clique manual E o cron das 11:05. O frontend só LÊ.
const ACAO_GERAR_CICLO = "reposicao.gerar_ciclo_oportunidade";

// Monta o InsumoSku consumido pelo helper de decisão net-R$ a partir da linha da view.
function montarInsumo(o: Oportunidade): InsumoSku {
  const qtdeOportunidade = Number(o.qtde_oportunidade ?? 0);
  const descPromo = Number(o.desconto_promo_perc ?? 0);
  // curva fase 1: 1 faixa — o desconto promocional vale a partir de qtde_oportunidade (qtd que o
  // sistema já sugere pra capturar a oportunidade). Sem desconto/qtd → curva vazia.
  const curva =
    descPromo > 0 && qtdeOportunidade > 0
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

  const [cenariosSelecionados, setCenariosSelecionados] = useState<Set<Cenario>>(
    new Set(CENARIOS.map((c) => c.value)),
  );
  const [filtroFornecedor, setFiltroFornecedor] = useState<string>(ALL);
  const [ordenacao, setOrdenacao] = useState<OrdemKey>("net");
  const [apenasComEconomia, setApenasComEconomia] = useState(true);
  const [ignoradosLocal, setIgnoradosLocal] = useState<Set<number>>(new Set());
  const { embutido, irPara } = useAbasMercado();
  // Volta ao recorte padrão (todos os cenários, todos os fornecedores, sem exigir economia) e
  // desfaz o "Ignorar" local — senão, com todos ignorados, o botão não traz nenhuma linha de volta.
  const limparFiltros = () => {
    setCenariosSelecionados(new Set(CENARIOS.map((c) => c.value)));
    setFiltroFornecedor(ALL);
    setApenasComEconomia(false);
    setIgnoradosLocal(new Set());
  };
  const [drawerSku, setDrawerSku] = useState<OportunidadeComDecisao | null>(null);
  const [confirmCicloOpen, setConfirmCicloOpen] = useState(false);
  const [executandoCiclo, setExecutandoCiclo] = useState(false);
  const [bannerNegociacaoFechado, setBannerNegociacaoFechado] = useState(
    () => typeof window !== 'undefined' && sessionStorage.getItem('banner-negociacao-fechado') === '1',
  );

  // Contador de sugestões "novas" de negociação paralela (banner)
  const negociacaoQuery = useQuery({
    queryKey: ["negociacao-paralela-sugestoes-count"],
    queryFn: async () => {
      const { count, error } = await supabase
        .from("v_sugestao_negociacao_ativa")
        .select("*", { count: "exact", head: true })
        .eq("empresa", EMPRESA)
        .eq("status", "nova");
      // Sem este throw a query fica `success` com 0 e <AvisoLeituraFalhou> seria
      // INALCANÇÁVEL por construção — o conserto tem de começar aqui, não no `&&`.
      if (error) throw error;
      return count ?? 0;
    },
    staleTime: 30_000,
  });
  const negociacaoNovasCount = negociacaoQuery.data ?? 0;
  const estadoNegociacao = estadoDeLeitura(negociacaoQuery);

  // ============ QUERIES ============
  // Plano v7, C10: o `queryFn` já lançava, mas o consumidor fazia `data: oportunidades = []` sem
  // ler o estado — a falha saía como "0 SKUs, economia R$ 0", idêntica a um dia sem oportunidade
  // (reprodução do Codex). Agora KPIs E tabela leem o MESMO `estadoDeLeitura` desta query.
  const oportunidadesQuery = useQuery({
    queryKey: ["oportunidades-hoje", EMPRESA],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("v_otimizador_compras_insumos")
        .select("*")
        .eq("empresa", EMPRESA);
      if (error) throw error;
      const base = (data || []).map(comoOportunidade);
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
      const { count, error } = await supabase
        .from("sku_parametros")
        .select("*", { count: "exact", head: true })
        .eq("empresa", EMPRESA)
        .eq("ativo", true);
      if (error) throw error;
      return count ?? 0;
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
      if (promo.error) throw promo.error;
      if (aumento.error) throw aumento.error;
      return (promo.count ?? 0) + (aumento.count ?? 0);
    },
  });
  const cicloHoje = cicloHojeQuery.data ?? 0;

  // Quick reference: histórico total de campanhas de promoção
  const { data: historicoPromocoes } = useQuery({
    queryKey: ["historico-promocoes-count", EMPRESA],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("promocao_campanha")
        .select("data_inicio")
        .eq("empresa", EMPRESA);
      if (error) throw error;
      const rows = (data ?? []);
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
    return Array.from(set).sort();
  }, [oportunidades]);

  const oportunidadesFiltradas = useMemo(() => {
    let arr = oportunidades.filter((o) => !ignoradosLocal.has(o.sku_codigo_omie));
    arr = arr.filter((o) => cenariosSelecionados.has(o.cenario));
    if (filtroFornecedor !== ALL) {
      arr = arr.filter((o) => o.fornecedor_nome === filtroFornecedor);
    }
    if (apenasComEconomia) {
      arr = arr.filter((o) => Number(o.economia_bruta_estimada ?? 0) > 0);
    }
    arr.sort((a, b) => {
      switch (ordenacao) {
        case "net":
          return b.decisao.beneficio_liquido_rs - a.decisao.beneficio_liquido_rs;
        case "economia":
          return Number(b.economia_bruta_estimada ?? 0) - Number(a.economia_bruta_estimada ?? 0);
        case "data_limite":
          return (a.dias_ate_limite ?? 9999) - (b.dias_ate_limite ?? 9999);
        case "desconto":
          return Number(b.desconto_total_perc ?? 0) - Number(a.desconto_total_perc ?? 0);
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
    setCenariosSelecionados((prev) => {
      const next = new Set(prev);
      if (checked) next.add(c);
      else next.delete(c);
      return next;
    });
  };

  // Os 4 KPIs do topo do Mercado (chaves `mercado-*`, AdminReposicaoMercado) ficavam velhos depois
  // destas ações — ninguém os invalidava e o KpiCards não remonta ao trocar de aba.
  const invalidarKpisDoMercado = () =>
    queryClient.invalidateQueries({
      predicate: (q) => typeof q.queryKey[0] === "string" && q.queryKey[0].startsWith("mercado-"),
    });

  // O toast só sai DEPOIS do refetch e diz o que aconteceu: antes "Posição atualizada" era
  // anunciado no clique, antes de qualquer resposta — inclusive quando a releitura falhava.
  const handleAtualizar = async () => {
    await Promise.all([
      queryClient.invalidateQueries({ queryKey: ["oportunidades-hoje"] }),
      queryClient.invalidateQueries({ queryKey: ["sku-parametros-count"] }),
      queryClient.invalidateQueries({ queryKey: ["ciclo-hoje"] }),
      invalidarKpisDoMercado(),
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
      queryClient.invalidateQueries({ queryKey: ["oportunidades-hoje"] });
      queryClient.invalidateQueries({ queryKey: ["ciclo-hoje"] });
      invalidarKpisDoMercado();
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
              setFiltroFornecedor={setFiltroFornecedor}
              fornecedoresUnicos={fornecedoresUnicos}
              ordenacao={ordenacao}
              setOrdenacao={setOrdenacao}
              apenasComEconomia={apenasComEconomia}
              setApenasComEconomia={setApenasComEconomia}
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
