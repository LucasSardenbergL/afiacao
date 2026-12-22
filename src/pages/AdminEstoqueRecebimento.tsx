import { lazy, Suspense } from "react";
import { useSearchParams } from "react-router-dom";
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { hojeSP, spDayRangeUtc } from "@/lib/time/sp-day";
import { useUrlState } from "@/hooks/useUrlState";
import { resolverArmazem, useArmazensAtivos } from "@/lib/recebimento/armazem";
import {
  resumirFila,
  STATUS_ABERTOS,
  STATUS_ABA_CONFERENCIA,
  STATUS_ABA_HISTORICO,
  STATUS_ABA_NFES,
  TETO_FILA,
} from "@/lib/recebimento/fila";
import {
  PackageCheck,
  FileWarning,
  AlertOctagon,
  Receipt,
  Hourglass,
  CheckCircle2,
  Inbox,
  Building2,
} from "lucide-react";
import { Card, CardContent } from "@/components/ui/card";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { Skeleton } from "@/components/ui/skeleton";
import {
  estadoDeLeitura,
  naoConsegui,
  type EstadoLeitura,
} from "@/lib/leitura/estado-de-leitura";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";

const Recebimento = lazy(() => import("./Recebimento"));
const NfeReceipt = lazy(() => import("./NfeReceipt"));

const TabFallback = () => <PageSkeleton variant="auto" />;

type Tom = { tone: string; border: string };

/**
 * Um card, três estados que NÃO se confundem (docs/historico/fase-sem-sinal.md):
 *  - carregando → esqueleto; nunca "0" (o zero do 1º paint era lido como fato);
 *  - sem leitura (erro/sem rede) → "—" tracejado + "Indisponível", sem a cor do zero;
 *  - pronta → o número observado, e aí sim o zero é verdade.
 */
function CardKpi({
  id,
  label,
  icon: Icon,
  estado,
  valor,
  tom,
  nota,
  dica,
}: {
  id: string;
  label: string;
  icon: typeof Inbox;
  estado: EstadoLeitura;
  valor: string | number | null;
  tom: Tom;
  nota?: string | null;
  /** O que o número quer dizer (tooltip): rótulo curto não carrega a definição. */
  dica?: string;
}) {
  const semLeitura = naoConsegui(estado);
  const pronta = estado === "pronta" && valor != null;
  // Leitura OK sem número possível (ex.: fila vazia não tem idade): "—" sem o aviso de falha.
  const semValor = estado === "pronta" && valor == null;
  const tone = pronta ? tom.tone : "text-muted-foreground/60";
  const border = semLeitura ? "border-dashed border-border" : pronta ? tom.border : "border-border";
  return (
    <Card className={border} title={dica} data-testid={`kpi-receb-${id}`} data-estado={pronta ? "pronta" : estado}>
      <CardContent className="pt-4 flex items-center justify-between">
        <div>
          <div className="text-xs text-muted-foreground">{label}</div>
          {pronta ? (
            <div className={`text-2xl font-bold mt-1 ${tone}`}>{valor}</div>
          ) : semValor ? (
            <div className={`text-2xl font-bold mt-1 ${tone}`}>—</div>
          ) : semLeitura ? (
            <>
              <div className={`text-2xl font-bold mt-1 ${tone}`}>—</div>
              <div className="text-[11px] text-status-warning">Indisponível</div>
            </>
          ) : (
            <Skeleton className="h-8 w-16 mt-1" aria-label={`Carregando ${label}`} />
          )}
          {(pronta || semValor) && nota && <div className="text-[11px] text-status-warning">{nota}</div>}
        </div>
        <Icon className={`h-8 w-8 ${tone} opacity-60`} />
      </CardContent>
    </Card>
  );
}

const NEUTRO: Tom = { tone: "text-muted-foreground", border: "border-border" };
const tomContagem = (n: number | undefined, tone: string, border: string): Tom =>
  (n ?? 0) > 0 ? { tone, border } : NEUTRO;

const fmtBRL = (v: number) => v.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

function KpiCards({ warehouseId }: { warehouseId: string }) {
  // UMA leitura da fila aberta alimenta pendentes, divergências, falhas, valor e idade: os
  // números saem da MESMA classificação (`resumirFila`) e não podem divergir entre si (spec
  // 2026-12-13, Fase 0 · 0.3 — antes eram 3 queries com 3 definições de "pendente").
  // As queries LANÇAM: sem o `throw`, a falha virava `count ?? 0` / `data ?? []` e a query
  // ficava `success` com zero — "0 divergências" dito como fato.
  const filaQuery = useQuery({
    queryKey: ["estoque-receb-fila", warehouseId],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("nfe_recebimentos")
        .select("status, data_emissao, valor_total")
        .eq("warehouse_id", warehouseId)
        .in("status", [...STATUS_ABERTOS])
        // ordem estável: sem ela o corte do `.range` é arbitrário (gate G7)
        .order("id", { ascending: true })
        .range(0, TETO_FILA - 1);
      if (error) throw error;
      // `data` nulo SEM erro é resposta malformada: ausência, não "fila vazia".
      if (!data) throw new Error("fila de recebimento: resposta sem linhas");
      return resumirFila(data, hojeSP());
    },
    refetchInterval: 60000,
  });

  const efetivadasHojeQuery = useQuery({
    queryKey: ["estoque-receb-efetivadas-hoje", warehouseId],
    queryFn: async () => {
      // Por efetivado_at (momento da efetivação), não data_emissao (data da nota no fornecedor).
      // Janela [início, fim) do dia em America/Sao_Paulo (recalculada a cada refetch → robusta à virada de dia).
      const { startUtc, endUtc } = spDayRangeUtc();
      const { count, error } = await supabase
        .from("nfe_recebimentos")
        .select("*", { count: "exact", head: true })
        .eq("warehouse_id", warehouseId)
        .eq("status", "efetivado")
        .gte("efetivado_at", startUtc)
        .lt("efetivado_at", endUtc);
      if (error) throw error;
      if (count == null) throw new Error("contagem de NF-e efetivadas hoje não retornada");
      return count;
    },
    refetchInterval: 60000,
  });

  const estadoFila = estadoDeLeitura(filaQuery);
  const estadoEfetivadas = estadoDeLeitura(efetivadasHojeQuery);
  // Um card mudo já tira o painel da condição de base de decisão; `sem-rede` tem precedência
  // na mensagem por ser a única causa sobre a qual o usuário pode agir (mesmo critério do Picking).
  const semLeitura = [estadoFila, estadoEfetivadas].filter(naoConsegui);
  const estadoBloco = semLeitura.find((e) => e === "sem-rede") ?? semLeitura[0];

  const fila = filaQuery.data;
  const efetivadasHoje = efetivadasHojeQuery.data;

  // Página cheia no teto: toda contagem e a soma são PISO ("≥ X"), nunca o total afirmado.
  const piso = fila?.truncado ? "≥ " : "";
  const contagem = (n: number | undefined) => (n == null ? null : `${piso}${n}`);
  const notaTeto = fila?.truncado ? `Piso — mais de ${TETO_FILA} NF-e na fila` : null;
  const valorParcial = !!fila && (fila.valor.nfsSemValor > 0 || fila.truncado);
  const notaValor = !fila
    ? null
    : (notaTeto ?? (fila.valor.nfsSemValor > 0 ? `Soma parcial — ${fila.valor.nfsSemValor} NF-e sem valor` : null));
  const notaIdade = !fila
    ? null
    : !fila.idade
      ? fila.abertas === 0
        ? "Fila vazia"
        : "Nenhuma NF-e com data de emissão"
      : fila.idade.semData > 0
        ? `${fila.idade.semData} NF-e sem data de emissão fora da conta`
        : notaTeto;

  return (
    <div className="space-y-3">
      {estadoBloco && (
        <AvisoLeituraFalhou
          oque="os indicadores de recebimento"
          estado={estadoBloco}
          testId="aviso-receb-kpis"
        />
      )}
      <div className="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-6 gap-4">
        <CardKpi
          id="pendentes"
          label="NF-es Pendentes"
          icon={Inbox}
          estado={estadoFila}
          valor={contagem(fila?.pendentes)}
          tom={tomContagem(fila?.pendentes, "text-warning", "border-warning/40")}
          nota={notaTeto}
          dica="A conferir ou em conferência no app."
        />
        <CardKpi
          id="divergencias"
          label="Divergências"
          icon={FileWarning}
          estado={estadoFila}
          valor={contagem(fila?.divergencias)}
          tom={tomContagem(fila?.divergencias, "text-destructive", "border-destructive/40")}
          nota={notaTeto}
        />
        <CardKpi
          id="falhas"
          label="Não efetivadas"
          icon={AlertOctagon}
          estado={estadoFila}
          valor={contagem(fila?.falhas)}
          tom={tomContagem(fila?.falhas, "text-destructive", "border-destructive/40")}
          nota={notaTeto}
          dica="Conferida e ainda não lançada no Omie (efetivação recusada, falhou ou ficou parcial): veja o motivo na linha e reprocesse."
        />
        <CardKpi
          id="aguardando"
          label="Aguardando fechamento"
          icon={Receipt}
          estado={estadoFila}
          valor={fila ? `${valorParcial ? "≥ " : ""}${fmtBRL(fila.valor.total)}` : null}
          tom={{ tone: "text-primary", border: "border-border" }}
          nota={notaValor}
          dica="Valor das NF-es já lançadas no Omie e ainda não fechadas no app (não é mercadoria em trânsito)."
        />
        <CardKpi
          id="idade"
          label="Idade da fila (P50 / P90)"
          icon={Hourglass}
          estado={estadoFila}
          valor={fila?.idade ? `${fila.idade.p50} / ${fila.idade.p90} d` : null}
          tom={NEUTRO}
          nota={notaIdade}
          dica="Dias desde a emissão das NF-es em aberto: mediana e 90º percentil."
        />
        <CardKpi
          id="efetivadas"
          label="Efetivadas Hoje"
          icon={CheckCircle2}
          estado={estadoEfetivadas}
          valor={efetivadasHoje ?? null}
          tom={tomContagem(efetivadasHoje, "text-success", "border-success/40")}
        />
      </div>
    </div>
  );
}

export default function AdminEstoqueRecebimento() {
  const [params, setParams] = useSearchParams();
  const tab = params.get("tab") ?? "nfes";
  // Fonte ÚNICA da empresa: a URL. KPIs, lista e aba Manual derivam dela (spec 2026-12-13, D6).
  const [{ armazem: codigoArmazem }, setUrl] = useUrlState({ armazem: "" });
  const armazensQuery = useArmazensAtivos();
  const armazem = resolverArmazem(armazensQuery.data, codigoArmazem);
  const estadoArmazens = estadoDeLeitura(armazensQuery);

  const handleTab = (v: string) => {
    const next = new URLSearchParams(params);
    next.set("tab", v);
    setParams(next, { replace: true });
  };

  return (
    <div className="container mx-auto p-4 sm:p-6 space-y-6 max-w-7xl">
      <header className="flex flex-col sm:flex-row sm:items-center gap-3 justify-between">
        <div className="flex items-center gap-3">
          <PackageCheck className="h-6 w-6 text-primary" />
          <div>
            <h1 className="text-2xl font-bold">Recebimento de NF-e</h1>
            <p className="text-sm text-muted-foreground">
              Conferência, histórico e processamento de notas fiscais de entrada.
            </p>
          </div>
        </div>
        <div className="flex items-center gap-2">
          <Building2 className="h-4 w-4 text-muted-foreground" />
          <Select
            value={armazem?.code ?? ""}
            onValueChange={(code) => setUrl({ armazem: code })}
            disabled={!armazem}
          >
            <SelectTrigger className="w-[180px]" aria-label="Empresa">
              <SelectValue placeholder="Empresa" />
            </SelectTrigger>
            <SelectContent>
              {(armazensQuery.data ?? []).map((a) => (
                <SelectItem key={a.id} value={a.code}>
                  {a.name} ({a.code})
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </div>
      </header>

      {naoConsegui(estadoArmazens) ? (
        // Sem a lista de empresas não há como saber de QUAL empresa mostrar números: avisa,
        // em vez de cair num armazém chutado (era o default fixo que divergia da lista).
        <AvisoLeituraFalhou
          oque="as empresas do recebimento"
          estado={estadoArmazens}
          testId="aviso-receb-armazens"
        />
      ) : !armazem ? (
        <PageSkeleton variant="auto" />
      ) : (
        <>
      <KpiCards warehouseId={armazem.id} />

      <Tabs value={tab} onValueChange={handleTab} className="space-y-4">
        <TabsList className="grid grid-cols-2 sm:grid-cols-4 w-full h-auto">
          <TabsTrigger value="nfes">NF-es</TabsTrigger>
          <TabsTrigger value="conferencia">Em Conferência</TabsTrigger>
          <TabsTrigger value="historico">Histórico</TabsTrigger>
          <TabsTrigger value="manual">Buscar</TabsTrigger>
        </TabsList>

        <TabsContent value="nfes" className="m-0">
          <Suspense fallback={<TabFallback />}>
            {/* Fila aberta menos a conferência em andamento (aba própria) — mesma classificação dos cards */}
            <Recebimento warehouseId={armazem.id} statusFilter={[...STATUS_ABA_NFES]} />
          </Suspense>
        </TabsContent>

        <TabsContent value="conferencia" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <Recebimento key="conferencia" warehouseId={armazem.id} mostrarAcoes={false} statusFilter={[...STATUS_ABA_CONFERENCIA]} />
          </Suspense>
        </TabsContent>

        <TabsContent value="historico" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <Recebimento key="historico" warehouseId={armazem.id} mostrarAcoes={false} statusFilter={[...STATUS_ABA_HISTORICO]} />
          </Suspense>
        </TabsContent>

        <TabsContent value="manual" className="m-0">
          <Suspense fallback={<TabFallback />}>
            <NfeReceipt armazemId={armazem.id} />
          </Suspense>
        </TabsContent>
      </Tabs>
        </>
      )}
    </div>
  );
}
