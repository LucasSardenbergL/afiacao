import { lazy, Suspense } from "react";
import { useSearchParams } from "react-router-dom";
import { useQuery } from "@tanstack/react-query";
import { Plug, RefreshCw, CheckCircle2, AlertCircle, Hourglass, CircleX } from "lucide-react";
import { Card, CardContent } from "@/components/ui/card";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/contexts/AuthContext";

const TintImport = lazy(() => import("./TintImport"));
const TintIntegrations = lazy(() => import("./TintIntegrations"));
const TintSyncRuns = lazy(() => import("./TintSyncRuns"));
const TintReconciliation = lazy(() => import("./TintReconciliation"));
const TintApiContract = lazy(() => import("./TintApiContract"));
const PublicadorReleaseSayersync = lazy(() => import("@/components/tint/PublicadorReleaseSayersync"));

const TabFallback = () => <PageSkeleton variant="auto" />;

function KpiCards() {
  const { data, isError } = useQuery({
    queryKey: ["tint-integracao-kpis"],
    queryFn: async () => {
      const [total, completos, erros, promoPendente, promoErro] = await Promise.all([
        supabase.from("tint_sync_runs").select("id", { count: "exact", head: true }),
        supabase
          .from("tint_sync_runs")
          .select("id", { count: "exact", head: true })
          .eq("status", "complete"),
        supabase
          .from("tint_sync_runs")
          .select("id", { count: "exact", head: true })
          .eq("status", "error"),
        // Fila de promoção (migration 20260925210000): status = ingestão; promocao_status = catálogo.
        supabase
          .from("tint_sync_runs")
          .select("id", { count: "exact", head: true })
          .eq("promocao_status", "pendente"),
        supabase
          .from("tint_sync_runs")
          .select("id", { count: "exact", head: true })
          .eq("promocao_status", "erro"),
      ]);
      // Falha LANÇA: antes `count ?? 0` fazia erro de leitura virar "0 erros · 0 pendentes"
      // — o painel de saúde da integração afirmando verde sobre o que não leu.
      for (const r of [total, completos, erros, promoPendente, promoErro]) {
        if (r.error) throw r.error;
        if (r.count == null) throw new Error("tint-integracao: contagem exata não veio do PostgREST");
      }
      return {
        total: total.count,
        completos: completos.count,
        erros: erros.count,
        promoPendente: promoPendente.count,
        promoErro: promoErro.count,
      };
    },
  });

  const cards = [
    { label: "Total Sync Runs", value: data?.total, icon: RefreshCw },
    { label: "Completos", value: data?.completos, icon: CheckCircle2 },
    { label: "Erros", value: data?.erros, icon: AlertCircle },
    { label: "Promoção pendente", value: data?.promoPendente, icon: Hourglass },
    { label: "Promoção com erro", value: data?.promoErro, icon: CircleX },
  ];

  return (
    <div className="space-y-2">
    {isError && (
      <p className="text-sm text-status-error">Não consegui ler o estado da integração — os números abaixo estão indisponíveis, não zerados.</p>
    )}
    <div className="grid grid-cols-2 lg:grid-cols-5 gap-4">
      {cards.map((c) => (
        <Card key={c.label} className="border-border">
          <CardContent className="pt-4 flex items-center justify-between">
            <div>
              <div className="text-xs text-muted-foreground">{c.label}</div>
              <div className="text-2xl font-bold mt-1">{c.value ?? "—"}</div>
            </div>
            <c.icon className="h-8 w-8 text-muted-foreground opacity-60" />
          </CardContent>
        </Card>
      ))}
    </div>
    </div>
  );
}

export default function TintIntegracao() {
  const [params, setParams] = useSearchParams();
  const { isMaster } = useAuth();
  const tabPedida = params.get("tab") ?? "integracoes";
  // Releases do conector é master-only (a RLS do bucket também barra; aqui é só não mostrar).
  const tab = tabPedida === "releases" && !isMaster ? "integracoes" : tabPedida;

  const handleTab = (v: string) => {
    const next = new URLSearchParams(params);
    next.set("tab", v);
    setParams(next, { replace: true });
  };

  return (
    <div className="container mx-auto p-4 sm:p-6 space-y-6 max-w-7xl">
      <header className="flex flex-col sm:flex-row sm:items-center gap-3 justify-between">
        <div className="flex items-center gap-3">
          <Plug className="h-6 w-6 text-primary" />
          <div>
            <h1 className="text-2xl font-bold">Integração e Sync</h1>
            <p className="text-sm text-muted-foreground">
              Integrações de loja, execuções de sincronização e reconciliação tintométrica.
            </p>
          </div>
        </div>
      </header>

      <KpiCards />

      <Tabs value={tab} onValueChange={handleTab} className="space-y-4">
        <TabsList className={`grid grid-cols-2 w-full h-auto ${isMaster ? "sm:grid-cols-6" : "sm:grid-cols-5"}`}>
          <TabsTrigger value="importar">Produtos Omie</TabsTrigger>
          <TabsTrigger value="integracoes">Integrações</TabsTrigger>
          <TabsTrigger value="sync-runs">Sync Runs</TabsTrigger>
          <TabsTrigger value="reconciliacao">Reconciliação</TabsTrigger>
          <TabsTrigger value="api-contract">API Contract</TabsTrigger>
          {isMaster && <TabsTrigger value="releases">Releases do conector</TabsTrigger>}
        </TabsList>

        <TabsContent value="importar" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <TintImport />
          </Suspense>
        </TabsContent>
        <TabsContent value="integracoes" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <TintIntegrations />
          </Suspense>
        </TabsContent>
        <TabsContent value="sync-runs" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <TintSyncRuns />
          </Suspense>
        </TabsContent>
        <TabsContent value="reconciliacao" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <TintReconciliation />
          </Suspense>
        </TabsContent>
        <TabsContent value="api-contract" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <TintApiContract />
          </Suspense>
        </TabsContent>
        {isMaster && (
          <TabsContent value="releases" className="m-0">
            <Suspense fallback={<TabFallback />}>
              <PublicadorReleaseSayersync />
            </Suspense>
          </TabsContent>
        )}
      </Tabs>
    </div>
  );
}
