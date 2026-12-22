import { Suspense, useEffect } from "react";
import { useSearchParams } from "react-router-dom";
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { contagemOuErro } from "@/lib/leitura/contagem";
import { lazyRota, prefetchComponente } from "@/lib/preload-rota";
import { addDias, hojeSP } from "@/lib/time/sp-day";
import { TrendingUp, Tag, ArrowUpRight, Handshake, Sparkles, Building2 } from "lucide-react";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { Badge } from "@/components/ui/badge";
import { EMPRESA } from "@/components/reposicao/oportunidades/shared";
import { KpiContagem } from "@/components/reposicao/KpiContagem";
import { MercadoAbasProvider, abaDaUrl, type AbaMercado } from "@/components/reposicao/mercado/abas";
import { useSugestoesNovas } from "@/components/reposicao/mercado/useSugestoesNovas";

// Reaproveita as 4 telas originais — mesmas queries Supabase, sem duplicar.
//  - v_otimizador_compras_insumos                → AdminReposicaoOportunidades
//  - promocao_campanha + promocao_item           → AdminReposicaoPromocoes
//  - fornecedor_aumento_anunciado                → AdminReposicaoAumentos
//  - v_sugestao_negociacao_ativa + ranking       → AdminReposicaoNegociacaoParalela
const AdminReposicaoOportunidades = lazyRota(() => import("./AdminReposicaoOportunidades"));
const AdminReposicaoPromocoes = lazyRota(() => import("./AdminReposicaoPromocoes"));
const AdminReposicaoAumentos = lazyRota(() => import("./AdminReposicaoAumentos"));
const AdminReposicaoNegociacaoParalela = lazyRota(() => import("./AdminReposicaoNegociacaoParalela"));

const ABAS: Array<{ valor: AbaMercado; rotulo: string; Pagina: typeof AdminReposicaoOportunidades }> = [
  { valor: "oportunidades", rotulo: "Oportunidades", Pagina: AdminReposicaoOportunidades },
  { valor: "promocoes", rotulo: "Promoções", Pagina: AdminReposicaoPromocoes },
  { valor: "aumentos", rotulo: "Aumentos", Pagina: AdminReposicaoAumentos },
  { valor: "negociacao", rotulo: "Negociação Paralela", Pagina: AdminReposicaoNegociacaoParalela },
];

/** Baixa o código das abas ainda não abertas quando o navegador fica ocioso (só o JS, sem consultas). */
function usePreCarregarAbas() {
  useEffect(() => {
    const go = () => ABAS.forEach((a) => prefetchComponente(a.Pagina));
    if (typeof window.requestIdleCallback === "function") {
      const id = window.requestIdleCallback(go, { timeout: 4000 });
      return () => window.cancelIdleCallback(id);
    }
    // Safari/iOS não tem requestIdleCallback
    const t = window.setTimeout(go, 1500);
    return () => window.clearTimeout(t);
  }, []);
}

const TabFallback = () => <PageSkeleton variant="auto" />;

/* ─── KPI Cards ─── */
function KpiCards({ irPara }: { irPara: (aba: AbaMercado) => void }) {
  // Empresa FIXA: o módulo de reposição inteiro é OBEN (as 4 abas, pedidos, detalhes e o ciclo usam
  // a constante EMPRESA; 0 sku_parametros fora da OBEN em 2026-12). O antigo seletor OBEN/COLACOR só
  // trocava 2 destes 4 KPIs — com COLACOR na tela, as abas mostravam e o "Gerar ciclo" GRAVAVA OBEN.
  const empresa = EMPRESA;

  // Os quatro `queryFn` LANÇAM no erro (plano v7, C9). Antes "Promoções vigentes" fazia
  // `if (error) return 0`, e os outros três devolviam `{ value: 0, unavailable: true }`, que o
  // render imprimia como "0" com uma ressalva embaixo: zero com nota de rodapé. Agora quem separa
  // carregando / falhou / zero medido é o <KpiContagem>, e indisponível vira "—" com o motivo.

  // (a) Oportunidades ativas hoje: a MESMA view e o MESMO recorte da tabela da aba. Antes contava
  // v_oportunidade_economica_hoje com `dias_ate_limite > 0`, e divergia nos dois sentidos: perdia o SKU
  // com prazo HOJE (0 dias) ou sem prazo, e somava as embalagens 405ML/450ML que a tabela exclui.
  const oportunidades = useQuery({
    queryKey: ["mercado-oportunidades", empresa],
    queryFn: async () => {
      const r = await supabase
        .from("v_otimizador_compras_insumos")
        .select("*", { count: "exact", head: true })
        .eq("empresa", empresa);
      return contagemOuErro(r, "oportunidades ativas");
    },
    refetchInterval: 60000,
    staleTime: 30000,
  });

  // (b) Promoções vigentes
  const promocoes = useQuery({
    queryKey: ["mercado-promocoes-vigentes", empresa],
    queryFn: async () => {
      const today = hojeSP(); // o "hoje" de v_oportunidade_economica_hoje (dia de SP)
      const r = await supabase
        .from("promocao_campanha")
        .select("*", { count: "exact", head: true })
        .lte("data_inicio", today)
        .gte("data_fim", today)
        .eq("empresa", empresa)
        .eq("estado", "ativa");
      return contagemOuErro(r, "promoções vigentes");
    },
    refetchInterval: 60000,
    staleTime: 30000,
  });

  // (c) Aumentos com vigência nos próximos 30 dias
  const aumentos = useQuery({
    queryKey: ["mercado-aumentos-30d", empresa],
    queryFn: async () => {
      const todayISO = hojeSP();
      const in30ISO = addDias(todayISO, 30);
      const r = await supabase
        .from("fornecedor_aumento_anunciado")
        .select("*", { count: "exact", head: true })
        .eq("empresa", empresa)
        // Mesmo recorte de estado do ciclo (AdminReposicaoOportunidades): rascunho/cancelado/expirado não contam.
        .in("estado", ["ativo", "vigente"])
        .gte("data_vigencia", todayISO)
        .lte("data_vigencia", in30ISO);
      return contagemOuErro(r, "aumentos em 30 dias");
    },
    refetchInterval: 60000,
    staleTime: 30000,
  });

  // (d) Sugestões de negociação novas — o número do banner de Oportunidades e da sidebar
  const negociacoes = useSugestoesNovas();

  return (
    <div className="grid grid-cols-2 lg:grid-cols-4 gap-4">
      <button
        type="button"
        onClick={() => irPara("oportunidades")}
        data-testid="kpi-link-oportunidades-ativas"
        className="text-left rounded-lg transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <KpiContagem
          id="oportunidades-ativas"
          label="Oportunidades ativas hoje"
          icon={Sparkles}
          query={oportunidades}
          tone="text-status-success"
          border="border-status-success/40"
        />
        <span className="sr-only">Abrir a aba Oportunidades</span>
      </button>
      <button
        type="button"
        onClick={() => irPara("promocoes")}
        data-testid="kpi-link-promocoes-vigentes"
        className="text-left rounded-lg transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <KpiContagem
          id="promocoes-vigentes"
          label="Promoções vigentes"
          icon={Tag}
          query={promocoes}
          tone="text-primary"
          border="border-primary/40"
        />
        <span className="sr-only">Abrir a aba Promoções</span>
      </button>
      <button
        type="button"
        onClick={() => irPara("aumentos")}
        data-testid="kpi-link-aumentos-30d"
        className="text-left rounded-lg transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <KpiContagem
          id="aumentos-30d"
          label="Aumentos próximos 30 dias"
          icon={ArrowUpRight}
          query={aumentos}
          tone="text-status-warning"
          border="border-status-warning/40"
        />
        <span className="sr-only">Abrir a aba Aumentos</span>
      </button>
      <button
        type="button"
        onClick={() => irPara("negociacao")}
        data-testid="kpi-link-negociacoes-sugeridas"
        className="text-left rounded-lg transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <KpiContagem
          id="negociacoes-sugeridas"
          label="Negociações sugeridas"
          icon={Handshake}
          query={negociacoes}
          tone="text-primary"
          border="border-primary/40"
        />
        <span className="sr-only">Abrir a aba Negociação Paralela</span>
      </button>
    </div>
  );
}

export default function AdminReposicaoMercado() {
  const [params, setParams] = useSearchParams();
  const tab = abaDaUrl(params.get("tab"));
  usePreCarregarAbas();

  const handleTab = (v: string) => {
    // KPIs, banner e estado vazio trocam de aba por aqui (MercadoAbasProvider), sem sair da tela.
    const next = new URLSearchParams(params);
    next.set("tab", v);
    setParams(next, { replace: true });
  };

  return (
    <div className="container mx-auto px-4 sm:px-6 pt-4 sm:pt-6 pb-24 max-w-7xl space-y-6">
      <header className="flex flex-col sm:flex-row sm:items-center gap-3 justify-between">
        <div className="flex items-center gap-3">
          <TrendingUp className="h-6 w-6 text-primary" />
          <div>
            <div className="text-[10px] font-semibold tracking-wider text-primary uppercase">Etapa 1</div>
            <h1 className="text-2xl font-bold">Mercado</h1>
            <p className="text-sm text-muted-foreground">
              Oportunidades de compra, promoções ativas, aumentos anunciados e negociações paralelas — em um só lugar.
            </p>
          </div>
        </div>
        <div className="flex items-center gap-2">
          <Building2 className="h-4 w-4 text-muted-foreground" />
          <Badge variant="outline" aria-label={`Empresa: ${EMPRESA}`}>{EMPRESA}</Badge>
        </div>
      </header>

      <KpiCards irPara={handleTab} />

      <MercadoAbasProvider irPara={handleTab}>
      <Tabs value={tab} onValueChange={handleTab} className="space-y-4">
        <TabsList className="grid grid-cols-2 sm:grid-cols-4 w-full h-auto">
          {ABAS.map(({ valor, rotulo, Pagina }) => (
            <TabsTrigger
              key={valor}
              value={valor}
              onPointerEnter={() => prefetchComponente(Pagina)}
              onFocus={() => prefetchComponente(Pagina)}
            >
              {rotulo}
            </TabsTrigger>
          ))}
        </TabsList>

        {ABAS.map(({ valor, Pagina }) => (
          <TabsContent key={valor} value={valor} className="m-0">
            <Suspense fallback={<TabFallback />}>
              <Pagina />
            </Suspense>
          </TabsContent>
        ))}
      </Tabs>
      </MercadoAbasProvider>
    </div>
  );
}
