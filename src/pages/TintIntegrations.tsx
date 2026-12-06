import { useState } from "react";
import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import type { Tables, TablesUpdate } from "@/integrations/supabase/types";

type IntegrationSetting = Tables<"tint_integration_settings">;
type SyncRun = Tables<"tint_sync_runs">;
import { Card, CardContent, CardHeader, CardTitle, CardDescription } from "@/components/ui/card";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { Input } from "@/components/ui/input";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogTrigger } from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import { toast } from "sonner";
import { Plus, Copy, Wifi, WifiOff, Eye, EyeOff, FlaskConical, GitCompare, Loader2 } from "lucide-react";
import { formatDistanceToNow } from "date-fns";
import { ptBR } from "date-fns/locale";

// preparations_only: 2ª máquina da conta — só manda preparações (doses); catálogo e fórmulas vêm da primária.
type IntegrationMode = "csv_only" | "shadow_mode" | "automatic_primary" | "preparations_only";
// O enum de types.ts segue o banco de PROD, e o bot do Lovable o regenera a cada mensagem: até a migration
// 20261205200000 ser aplicada, ele não tem preparations_only. O cast fica só na fronteira do update; o valor
// vai ao banco como está. Antes da migration, escolher a opção dá erro de enum (toast) e nada é gravado.
// Depois do apply, o cast vira no-op.
type ModoNoBanco = NonNullable<TablesUpdate<"tint_integration_settings">["integration_mode"]>;

const modeLabels: Record<IntegrationMode, string> = {
  csv_only: "CSV Only",
  shadow_mode: "Shadow Mode",
  automatic_primary: "Automático",
  preparations_only: "Só preparações (2ª máquina)",
};
const modeColors: Record<IntegrationMode, string> = {
  csv_only: "bg-muted text-muted-foreground",
  shadow_mode: "bg-status-warning-bg text-status-warning",
  automatic_primary: "bg-status-success-bg text-status-success",
  preparations_only: "bg-status-info-bg text-status-info",
};

export default function TintIntegrations() {
  const qc = useQueryClient();
  const [showDialog, setShowDialog] = useState(false);
  const [newStore, setNewStore] = useState({ store_code: "", store_name: "", account: "oben" });
  const [visibleTokens, setVisibleTokens] = useState<Record<string, boolean>>({});

  const { data: settings = [], isLoading } = useQuery({
    queryKey: ["tint-integration-settings"],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("tint_integration_settings")
        .select("*")
        .order("created_at", { ascending: true });
      if (error) throw error;
      return data || [];
    },
  });

  const { data: recentRuns = [] } = useQuery({
    queryKey: ["tint-sync-runs-recent"],
    queryFn: async () => {
      const { data } = await supabase
        .from("tint_sync_runs")
        .select("*")
        .order("started_at", { ascending: false })
        .limit(50);
      return data || [];
    },
  });

  const createMutation = useMutation({
    mutationFn: async (store: typeof newStore) => {
      const { error } = await supabase.from("tint_integration_settings").insert({
        account: store.account,
        store_code: store.store_code,
        store_name: store.store_name,
      });
      if (error) throw error;
    },
    onSuccess: () => {
      toast.success("Loja adicionada");
      qc.invalidateQueries({ queryKey: ["tint-integration-settings"] });
      setShowDialog(false);
      setNewStore({ store_code: "", store_name: "", account: "oben" });
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const updateModeMutation = useMutation({
    mutationFn: async ({ id, mode }: { id: string; mode: IntegrationMode }) => {
      const { error } = await supabase
        .from("tint_integration_settings")
        .update({ integration_mode: mode as ModoNoBanco })
        .eq("id", id);
      if (error) throw error;
    },
    onSuccess: () => {
      toast.success("Modo atualizado");
      qc.invalidateQueries({ queryKey: ["tint-integration-settings"] });
    },
  });

  const toggleSyncMutation = useMutation({
    mutationFn: async ({ id, enabled }: { id: string; enabled: boolean }) => {
      const { error } = await supabase
        .from("tint_integration_settings")
        .update({ sync_enabled: enabled })
        .eq("id", id);
      if (error) throw error;
    },
    onSuccess: () => {
      toast.success("Sincronização atualizada");
      qc.invalidateQueries({ queryKey: ["tint-integration-settings"] });
    },
  });

  const simulateMutation = useMutation({
    mutationFn: async (settingId: string) => {
      const { data, error } = await supabase.functions.invoke("tint-sync-agent/simulate", {
        body: { setting_id: settingId },
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (data) => {
      toast.success(`Simulação completa: ${data.inserts} registros, ${data.errors} erros`);
      qc.invalidateQueries({ queryKey: ["tint-sync-runs-recent"] });
      qc.invalidateQueries({ queryKey: ["tint-sync-runs-all"] });
      qc.invalidateQueries({ queryKey: ["tint-reconciliation-runs"] });
    },
    onError: (e: Error) => toast.error(`Erro na simulação: ${e.message}`),
  });

  const reconcileMutation = useMutation({
    mutationFn: async (syncRunId: string) => {
      const { data, error } = await supabase.functions.invoke("tint-sync-agent/reconcile", {
        body: { sync_run_id: syncRunId },
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (data) => {
      toast.success(`Reconciliação: ${data.matches} iguais, ${data.divergences} divergências, ${data.only_sync} só sync`);
      qc.invalidateQueries({ queryKey: ["tint-reconciliation-runs"] });
    },
    onError: (e: Error) => toast.error(`Erro na reconciliação: ${e.message}`),
  });

  function getStoreRuns(storeCode: string) {
    return (recentRuns as SyncRun[]).filter((r) => r.store_code === storeCode);
  }

  function getHealthStatus(setting: IntegrationSetting) {
    if (!setting.sync_enabled) return { label: "Desabilitado", color: "text-muted-foreground" };
    if (!setting.last_heartbeat_at) return { label: "Sem heartbeat", color: "text-status-warning" };
    const diff = Date.now() - new Date(setting.last_heartbeat_at).getTime();
    if (diff < 5 * 60 * 1000) return { label: "Online", color: "text-status-success" };
    if (diff < 30 * 60 * 1000) return { label: "Lento", color: "text-status-warning" };
    return { label: "Offline", color: "text-destructive" };
  }

  return (
    <div className="space-y-6">
      <div className="flex items-center justify-between">
        <div>
          <h1 className="text-2xl font-bold">Integrações Tintométricas</h1>
          <p className="text-sm text-muted-foreground">Gerencie os conectores por loja/unidade</p>
        </div>
        <Dialog open={showDialog} onOpenChange={setShowDialog}>
          <DialogTrigger asChild>
            <Button><Plus className="h-4 w-4 mr-2" />Nova Loja</Button>
          </DialogTrigger>
          <DialogContent>
            <DialogHeader><DialogTitle>Adicionar Loja</DialogTitle></DialogHeader>
            <div className="space-y-4">
              <div>
                <Label>Código da Loja</Label>
                <Input value={newStore.store_code} onChange={(e) => setNewStore(s => ({ ...s, store_code: e.target.value }))} placeholder="loja-01" />
              </div>
              <div>
                <Label>Nome da Loja</Label>
                <Input value={newStore.store_name} onChange={(e) => setNewStore(s => ({ ...s, store_name: e.target.value }))} placeholder="Loja Centro" />
              </div>
              <Button onClick={() => createMutation.mutate(newStore)} disabled={!newStore.store_code || createMutation.isPending}>
                Criar
              </Button>
            </div>
          </DialogContent>
        </Dialog>
      </div>

      {isLoading ? (
        <p className="text-muted-foreground">Carregando...</p>
      ) : settings.length === 0 ? (
        <Card><CardContent className="p-8 text-center text-muted-foreground">Nenhuma loja configurada. Adicione uma loja para começar.</CardContent></Card>
      ) : (
        <div className="grid gap-4 md:grid-cols-2">
          {(settings as IntegrationSetting[]).map((s) => {
            const health = getHealthStatus(s);
            const runs = getStoreRuns(s.store_code);
            const lastSuccess = runs.find((r) => r.status === "complete");
            const lastError = runs.find((r) => r.status === "error");
            const lastRun = runs[0];

            return (
              <Card key={s.id}>
                <CardHeader className="pb-3">
                  <div className="flex items-center justify-between">
                    <CardTitle className="text-lg flex items-center gap-2">
                      {health.label === "Online" ? <Wifi className={`h-4 w-4 ${health.color}`} /> : <WifiOff className={`h-4 w-4 ${health.color}`} />}
                      {s.store_name || s.store_code}
                    </CardTitle>
                    <Badge className={modeColors[s.integration_mode as IntegrationMode]}>
                      {modeLabels[s.integration_mode as IntegrationMode]}
                    </Badge>
                  </div>
                  <CardDescription>Código: {s.store_code} · Conta: {s.account}</CardDescription>
                </CardHeader>
                <CardContent className="space-y-3">
                  <div className="grid grid-cols-2 gap-2 text-sm">
                    <div><span className="text-muted-foreground">Saúde:</span> <span className={health.color}>{health.label}</span></div>
                    <div><span className="text-muted-foreground">Sync:</span> {s.sync_enabled ? "Habilitado" : "Desabilitado"}</div>
                    <div><span className="text-muted-foreground">Último heartbeat:</span> {s.last_heartbeat_at ? formatDistanceToNow(new Date(s.last_heartbeat_at), { addSuffix: true, locale: ptBR }) : "—"}</div>
                    <div><span className="text-muted-foreground">Versão agent:</span> {s.agent_version || "—"}</div>
                    <div><span className="text-muted-foreground">Último sync OK:</span> {lastSuccess ? formatDistanceToNow(new Date(lastSuccess.started_at), { addSuffix: true, locale: ptBR }) : "—"}</div>
                    <div><span className="text-muted-foreground">Última falha:</span> {lastError ? formatDistanceToNow(new Date(lastError.started_at), { addSuffix: true, locale: ptBR }) : "—"}</div>
                  </div>

                  {/* Token */}
                  <div className="flex items-center gap-2">
                    <Input
                      readOnly
                      type={visibleTokens[s.id] ? "text" : "password"}
                      value={s.sync_token}
                      className="font-mono text-xs"
                    />
                    <Button size="icon" variant="ghost" onClick={() => setVisibleTokens(v => ({ ...v, [s.id]: !v[s.id] }))}>
                      {visibleTokens[s.id] ? <EyeOff className="h-4 w-4" /> : <Eye className="h-4 w-4" />}
                    </Button>
                    <Button size="icon" variant="ghost" onClick={() => { navigator.clipboard.writeText(s.sync_token); toast.success("Token copiado"); }}>
                      <Copy className="h-4 w-4" />
                    </Button>
                  </div>

                  {/* Controls */}
                  <div className="flex gap-2 flex-wrap">
                    <Select
                      value={s.integration_mode}
                      onValueChange={(v) => updateModeMutation.mutate({ id: s.id, mode: v as IntegrationMode })}
                    >
                      <SelectTrigger className="w-56"><SelectValue /></SelectTrigger>
                      <SelectContent>
                        <SelectItem value="csv_only">CSV Only</SelectItem>
                        <SelectItem value="shadow_mode">Shadow Mode</SelectItem>
                        <SelectItem value="automatic_primary">Automático</SelectItem>
                        <SelectItem value="preparations_only">Só preparações (2ª máquina)</SelectItem>
                      </SelectContent>
                    </Select>
                    <Button
                      variant={s.sync_enabled ? "destructive" : "default"}
                      size="sm"
                      onClick={() => toggleSyncMutation.mutate({ id: s.id, enabled: !s.sync_enabled })}
                    >
                      {s.sync_enabled ? "Desabilitar" : "Habilitar"} Sync
                    </Button>
                  </div>

                  {/* Simulation & Reconciliation */}
                  <div className="flex gap-2 flex-wrap border-t pt-3">
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => simulateMutation.mutate(s.id)}
                      disabled={simulateMutation.isPending}
                    >
                      {simulateMutation.isPending ? (
                        <Loader2 className="h-4 w-4 mr-2 animate-spin" />
                      ) : (
                        <FlaskConical className="h-4 w-4 mr-2" />
                      )}
                      Simular Sync
                    </Button>
                    {lastRun && (
                      <Button
                        variant="outline"
                        size="sm"
                        onClick={() => reconcileMutation.mutate(lastRun.id)}
                        disabled={reconcileMutation.isPending}
                      >
                        {reconcileMutation.isPending ? (
                          <Loader2 className="h-4 w-4 mr-2 animate-spin" />
                        ) : (
                          <GitCompare className="h-4 w-4 mr-2" />
                        )}
                        Reconciliar
                      </Button>
                    )}
                  </div>

                  {/* Last simulation result */}
                  {lastRun?.source === "simulation" && (
                    <div className="text-xs bg-muted/50 rounded p-2 space-y-1">
                      <p className="font-medium">Última simulação:</p>
                      <p>Status: <Badge variant={lastRun.status === "complete" ? "default" : "destructive"} className="text-xs">{lastRun.status}</Badge></p>
                      <p>Inserts: {lastRun.inserts} · Updates: {lastRun.updates} · Erros: {lastRun.errors}</p>
                      {lastRun.duration_ms && <p>Duração: {(lastRun.duration_ms / 1000).toFixed(1)}s</p>}
                    </div>
                  )}
                </CardContent>
              </Card>
            );
          })}
        </div>
      )}
    </div>
  );
}
