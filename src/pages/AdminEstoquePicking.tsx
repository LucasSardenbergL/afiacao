import { useState, useMemo, Fragment, useEffect } from "react";
import { useSearchParams, useNavigate } from "react-router-dom";
import { useQuery, useInfiniteQuery } from "@tanstack/react-query";
import { useIsTouchDevice } from "@/hooks/useIsTouchDevice";
import { shouldRedirectToMobile, getForceFullPref, setForceFull } from "@/lib/picking/view-pref";
import { supabase } from "@/integrations/supabase/client";
import {
  Boxes,
  ClipboardList,
  Clock,
  AlertTriangle,
  PauseCircle,
  PackageCheck,
  Hourglass,
  Building2,
  ChevronDown,
  ChevronRight,
  Search,
  Smartphone,
  Send,
  PackagePlus,
} from "lucide-react";
import { Card, CardContent } from "@/components/ui/card";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { toast } from "sonner";
import { ScanBar } from "@/components/picking/ScanBar";
import { EmptyState } from "@/components/EmptyState";
import { estadoDeLeitura, naoConsegui } from "@/lib/leitura/estado-de-leitura";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { usePedidosASeparar } from "@/queries/usePedidosASeparar";
import { useEnviarParaSeparacao } from "@/queries/useEnviarParaSeparacao";
import { linhasCom } from "@/lib/linha-view";
import { PainelSupervisor } from "@/components/picking/PainelSupervisor";
import { useFilaPickingSupervisor } from "@/hooks/picking/useFilaPickingSupervisor";
import { formatarDuracao, kpisDaFila } from "@/lib/picking/classificacao-fila";
import {
  classificarPosicao,
  consultaEstoque,
  contagemOuNull,
  ehRuptura,
  FILTROS_ESTOQUE,
  idadeDoSync,
  lerFiltroEstoque,
  ROTULO_FILTRO,
  type ContagemRuptura,
  type SituacaoPosicao,
} from "@/lib/picking/estoque-ruptura";
import { useUrlState } from "@/hooks/useUrlState";
import { useDebouncedValue } from "@/hooks/useDebouncedValue";
import { useInfiniteScroll } from "@/hooks/useInfiniteScroll";
import { track } from "@/lib/analytics";

const truncate = (s: string | null | undefined, n = 8) =>
  s ? s.slice(0, n) : "—";

const fmtDate = (v: string | null | undefined) =>
  v ? new Date(v).toLocaleString("pt-BR") : "—";

const fmtBRL = (v: number | null | undefined) =>
  Number(v ?? 0).toLocaleString("pt-BR", {
    style: "currency",
    currency: "BRL",
  });

function StatusBadge({ status }: { status: string | null }) {
  const map: Record<string, string> = {
    pendente: "bg-warning/15 text-warning border-warning/40",
    em_andamento: "bg-primary/15 text-primary border-primary/40",
    concluido: "bg-success/15 text-success border-success/40",
  };
  const cls = map[status ?? ""] ?? "bg-muted text-muted-foreground border-border";
  return (
    <Badge variant="outline" className={cls}>
      {status ?? "—"}
    </Badge>
  );
}

/* ─── KPIs ─── */
/**
 * Conta do ESTOQUE da empresa escolhida no seletor. A posição de inventário usa os nomes de conta
 * do Omie (`vendas`, `colacor_vendas`), não `OBEN`/`COLACOR` — comparar com o valor do seletor
 * zerava a aba Estoque e o KPI de zerados nas duas empresas. `syncInventory` é o dono dessas duas
 * contas (src/lib/gates/estoque-escritores-registro.ts); `oben`/`colacor` são espelhos com o MESMO
 * saldo (medido 2026-10-11: 864/864 iguais) — somar duplicaria cada produto.
 */
const CONTA_ESTOQUE: Record<string, string> = { OBEN: "vendas", COLACOR: "colacor_vendas" };

function KpiCards({ account }: { account: string }) {
  // Os KPIs de separação leem o picking V2 (`picking_tarefas`) — o v1 (`picking_tasks`) tem 0 linhas
  // em prod e só fabricava "0 Tasks Abertas" (spec 2026-12-13 A1). A classificação é a MESMA da
  // fila do separador (`classificacao-fila.ts`): ausentes ≥2× ficam FORA dos contadores
  // operacionais. FEFO saiu (A5): o v2 não tem lote, e um "—" permanente é ruído.
  // Leitura que falha → "—" sem cor (nunca "0": um número fabricado tem a cara de um medido).
  const { fila, separadasHoje } = useFilaPickingSupervisor(account);

  // "Ruptura" (spec A7): SKU ATIVO com saldo conhecido ≤ 0 — mesma regra de `classificarPosicao`.
  // O antigo "SKUs Críticos" contava `saldo <= 0` cru (vendas, 2026-12-13: 138 = 102 ativos + 33
  // inativos + 3 sem cadastro). Saldo NULL fica FORA e é contado à parte ("desconhecido").
  const rupturaQuery = useQuery({
    queryKey: ["pk-ruptura", account],
    queryFn: async (): Promise<ContagemRuptura> => {
      const conta = CONTA_ESTOQUE[account] ?? account.toLowerCase();
      // Porta OPERACIONAL (FU4-F fase 2): saldo sem custo. `head:true` não retorna linhas — mas a
      // tabela crua exigiria cap_custo_ler e devolveria 0 ao separador (count-exact-vira-0).
      const base = () =>
        supabase
          .from("inventory_position_operacional")
          .select("id, omie_products!inner(ativo)", { count: "exact", head: true })
          .eq("account", conta)
          .eq("omie_products.ativo", true);
      const [ruptura, desconhecido] = await Promise.all([base().lte("saldo", 0), base().is("saldo", null)]);
      if (ruptura.error) throw ruptura.error;
      if (desconhecido.error) throw desconhecido.error;
      return { ruptura: contagemOuNull(ruptura.count), desconhecido: contagemOuNull(desconhecido.count) };
    },
    refetchInterval: 60000,
  });

  const estadoFila = estadoDeLeitura(fila);
  const estadoSeparadas = estadoDeLeitura(separadasHoje);
  const estadoSkus = estadoDeLeitura(rupturaQuery);
  // O aviso é do BLOCO: um card mudo já basta para o painel não servir de base de decisão. Entre
  // as causas, `sem-rede` tem precedência na mensagem — é a única sobre a qual o usuário age.
  const semLeitura = [estadoFila, estadoSeparadas, estadoSkus].filter(naoConsegui);
  const estadoBloco = semLeitura.find((e) => e === "sem-rede") ?? semLeitura[0];

  // `kpisDaFila(undefined)` = null: sem leitura não há número (nem durante o loading).
  const k = estadoFila === "pronta" ? kpisDaFila(fila.data, fila.dataUpdatedAt || Date.now()) : null;
  const separadas = estadoSeparadas === "pronta" ? (separadasHoje.data ?? null) : null;
  const ruptura = estadoSkus === "pronta" ? (rupturaQuery.data?.ruptura ?? null) : null;
  const desconhecido = estadoSkus === "pronta" ? (rupturaQuery.data?.desconhecido ?? null) : null;

  const MUDO = { tone: "text-muted-foreground/60", border: "border-dashed border-border" };
  const card = (
    label: string,
    valor: number | null,
    icon: typeof Clock,
    corSeMaiorQueZero: { tone: string; border: string },
    texto?: string,
  ) =>
    valor == null
      ? { label, value: "—", icon, ...MUDO }
      : {
          label,
          value: texto ?? String(valor),
          icon,
          ...(valor > 0 ? corSeMaiorQueZero : { tone: "text-muted-foreground", border: "border-border" }),
        };

  const PRIMARIO = { tone: "text-primary", border: "border-primary/40" };
  const ATENCAO = { tone: "text-status-warning", border: "border-status-warning/40" };
  const ERRO = { tone: "text-status-error", border: "border-status-error/40" };
  const cards = [
    card("Aguardando", k?.aguardando ?? null, Clock, ATENCAO),
    card("Em separação", k?.emSeparacao ?? null, ClipboardList, PRIMARIO),
    card("Suspensas / bloqueadas", k?.suspensasBloqueadas ?? null, PauseCircle, ERRO),
    card("Separadas hoje", separadas, PackageCheck, { tone: "text-status-success", border: "border-status-success/40" }),
    // Fila vazia não tem "mais velha": "—" (não "0 min").
    card("Mais velha na fila", k?.idadeMaisVelhaMs ?? null, Hourglass, ATENCAO, formatarDuracao(k?.idadeMaisVelhaMs)),
    card("Ruptura", ruptura, AlertTriangle, ERRO),
  ];

  return (
    <div className="space-y-3">
      {estadoBloco && (
        <AvisoLeituraFalhou
          oque="os indicadores de picking e estoque"
          estado={estadoBloco}
          testId="aviso-picking-kpis"
        />
      )}
      <div className="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-6 gap-4">
      {cards.map((c) => (
        <Card key={c.label} className={c.border}>
          <CardContent className="pt-4 flex items-center justify-between">
            <div>
              <div className="text-xs text-muted-foreground">{c.label}</div>
              <div className={`text-2xl font-bold mt-1 ${c.tone}`}>
                {c.value}
              </div>
            </div>
            <c.icon className={`h-8 w-8 ${c.tone} opacity-60`} />
          </CardContent>
        </Card>
      ))}
      </div>
      {k && k.foraDaListagem > 0 && (
        <p className="text-xs text-muted-foreground" data-testid="kpi-fora-da-listagem">
          + {k.foraDaListagem} fora da listagem do Omie em 2+ coletas — fora dos contadores (não separar; não
          prova saída da etapa). Veja a aba Supervisor.
        </p>
      )}
      {desconhecido != null && desconhecido > 0 && (
        <p className="text-xs text-muted-foreground" data-testid="kpi-saldo-desconhecido">
          + {desconhecido} SKU{desconhecido === 1 ? "" : "s"} ativo{desconhecido === 1 ? "" : "s"} com saldo
          desconhecido — fora da Ruptura (sem saldo não é zero). Veja a aba Estoque.
        </p>
      )}
    </div>
  );
}

/* ─── Pedidos a separar tab ─── */
function PedidosASepararTab({ account }: { account: string }) {
  const isOben = account.toLowerCase() === "oben";
  const { data, isLoading } = usePedidosASeparar(account, isOben);
  const enviar = useEnviarParaSeparacao();
  const [sendingId, setSendingId] = useState<string | null>(null);

  const handleEnviar = (id: string) => {
    setSendingId(id);
    enviar.mutate(id, {
      onSuccess: (r) =>
        toast.success(r.created ? "Pedido enviado para separação" : "Pedido já estava em separação"),
      onError: (e: Error) => toast.error(`Falha ao enviar: ${e.message}`),
      onSettled: () => setSendingId(null),
    });
  };

  // v1 é Oben-only (a RPC ensure rejeita não-Oben) → não mostrar lista acionável p/ outra empresa.
  if (!isOben)
    return (
      <EmptyState
        icon={PackagePlus}
        tone="operational"
        title="Separação manual disponível só para Oben"
        description="Selecione OBEN no seletor de empresa para enviar pedidos à separação."
      />
    );

  if (isLoading)
    return <PageSkeleton variant="list" />;

  const pedidos = data ?? [];

  return (
    <div className="space-y-3">
      <p className="text-xs text-warning flex items-center gap-1.5">
        <AlertTriangle className="h-3.5 w-3.5 shrink-0" />
        O status vem do Omie e pode estar desatualizado — confira o pedido antes de enviar.
      </p>
      <Card>
        <CardContent className="p-0">
          {pedidos.length === 0 ? (
            <EmptyState
              icon={PackagePlus}
              tone="operational"
              title="Nenhum pedido aguardando separação"
              description="Pedidos recentes da Oben sem task de separação aparecem aqui."
            />
          ) : (
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Cliente</TableHead>
                  <TableHead className="text-right">Total</TableHead>
                  <TableHead>Status (Omie)</TableHead>
                  <TableHead>Data</TableHead>
                  <TableHead className="text-right">Itens</TableHead>
                  <TableHead className="text-right">Ação</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {pedidos.map((p) => (
                  <TableRow key={p.id}>
                    <TableCell className="text-sm">{p.customerName}</TableCell>
                    <TableCell className="text-right text-xs">{fmtBRL(p.total)}</TableCell>
                    <TableCell className="text-xs text-muted-foreground">{p.status}</TableCell>
                    <TableCell className="text-xs font-tabular">
                      {p.data ? p.data.split("-").reverse().join("/") : "—"}
                    </TableCell>
                    <TableCell className="text-right text-xs">
                      {p.itemCount}
                      {p.hasFractional && (
                        <Badge variant="outline" className="ml-1 bg-warning/15 text-warning border-warning/40">
                          frac
                        </Badge>
                      )}
                    </TableCell>
                    <TableCell className="text-right">
                      <Button
                        size="sm"
                        className="gap-1.5"
                        disabled={enviar.isPending}
                        onClick={() => handleEnviar(p.id)}
                      >
                        <Send className="h-3.5 w-3.5" />
                        {enviar.isPending && sendingId === p.id ? "Enviando..." : "Enviar para separação"}
                      </Button>
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </CardContent>
      </Card>
    </div>
  );
}

/* ─── Picking tab ─── */
function PickingTab({ account }: { account: string }) {
  const [expanded, setExpanded] = useState<string | null>(null);
  const [lastScan, setLastScan] = useState<{ raw: string; kind: string; method: string; at: number } | null>(null);

  // `const { data } = await …; return data ?? []` ENGOLIA o erro: a query ficava
  // `success` com [] e a frase "Nenhuma task de picking." era dita com a mesma
  // convicção do vazio real. O conserto começa aqui — sem o throw, o aviso da UI
  // seria inalcançável por construção.
  const listaQuery = useQuery({
    queryKey: ["pk-picking-list", account],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("picking_tasks")
        .select("id, sales_order_id, status, assigned_to, created_at")
        .eq("account", account.toLowerCase())
        .order("created_at", { ascending: false })
        .limit(200);
      if (error) throw error;
      return data ?? [];
    },
  });
  const { data, isLoading } = listaQuery;
  const estadoLista = estadoDeLeitura(listaQuery);

  // Os itens da task expandida tinham DUAS saídas erradas para a mesma falha: engolindo o erro,
  // `data` virava `[]` e a gaveta dizia "Sem itens." sobre uma task que tem itens; e um `throw`
  // sozinho deixaria `data === undefined`, que o render lê como "Carregando itens..." — um
  // spinner ETERNO, a forma que some disfarçada de lentidão. Por isso o throw vem junto com o
  // estado, e o render passa a distinguir os três.
  const itensQuery = useQuery({
    queryKey: ["pk-picking-items", expanded],
    enabled: !!expanded,
    queryFn: async () => {
      const { data, error } = await supabase
        .from("picking_task_items")
        .select(
          "id, product_descricao, quantidade, quantidade_separada, status, lote_fefo, lote_separado",
        )
        .eq("picking_task_id", expanded ?? "");
      if (error) throw error;
      return data ?? [];
    },
  });
  const { data: items } = itensQuery;
  const estadoItens = estadoDeLeitura(itensQuery);

  // Handler de scan — v1: registra o último bipe e mostra feedback. A integração com a task ativa
  // (auto-foco no item correspondente, optimistic update) virá quando #19 (TouchPickingView) for
  // implementado a fundo. Hoje serve como hook + canal de feedback ao separador.
  const handleScan = (result: { raw: string; kind: 'address' | 'sku'; method: 'wedge' | 'manual' }) => {
    setLastScan({ raw: result.raw, kind: result.kind, method: result.method, at: Date.now() });
    // Latência alvo <100ms — toast com kind detectado
    toast.success(
      result.kind === 'address' ? `Endereço: ${result.raw}` : `Produto: ${result.raw}`,
      { description: result.method === 'wedge' ? 'Lido por scanner' : 'Digitado', duration: 1500 },
    );
  };

  if (isLoading)
    return <PageSkeleton variant="list" />;

  return (
    <div className="space-y-4">
      <ScanBar onScan={handleScan} />
      {lastScan && (
        <div className="text-xs text-muted-foreground px-1">
          Último bipe: <span className="font-mono text-foreground">{lastScan.raw}</span> ({lastScan.kind}) — {new Date(lastScan.at).toLocaleTimeString('pt-BR')}
        </div>
      )}
      <Card>
      <CardContent className="p-0">
        {naoConsegui(estadoLista) && (
          <div className="p-3">
            <AvisoLeituraFalhou
              oque="as tasks de picking"
              estado={estadoLista}
              testId="aviso-picking-lista"
              className="mb-0"
            />
          </div>
        )}
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead className="w-8" />
              <TableHead>ID</TableHead>
              <TableHead>Pedido</TableHead>
              <TableHead>Status</TableHead>
              <TableHead>Responsável</TableHead>
              <TableHead>Criado</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {!naoConsegui(estadoLista) && (data ?? []).length === 0 && (
              <TableRow>
                <TableCell colSpan={6} className="text-center text-muted-foreground py-8">
                  Nenhuma task de picking.
                </TableCell>
              </TableRow>
            )}
            {(data ?? []).map((t) => (
              <Fragment key={t.id}>
                <TableRow key={t.id}>
                  <TableCell>
                    <Button
                      variant="ghost"
                      size="icon"
                      className="h-7 w-7"
                      onClick={() => setExpanded(expanded === t.id ? null : t.id)}
                    >
                      {expanded === t.id ? (
                        <ChevronDown className="h-4 w-4" />
                      ) : (
                        <ChevronRight className="h-4 w-4" />
                      )}
                    </Button>
                  </TableCell>
                  <TableCell className="font-tabular text-xs">{truncate(t.id)}</TableCell>
                  <TableCell className="font-tabular text-xs">{truncate(t.sales_order_id)}</TableCell>
                  <TableCell><StatusBadge status={t.status} /></TableCell>
                  <TableCell className="font-tabular text-xs">{truncate(t.assigned_to)}</TableCell>
                  <TableCell className="text-xs">{fmtDate(t.created_at)}</TableCell>
                </TableRow>
                {expanded === t.id && (
                  <TableRow>
                    <TableCell colSpan={6} className="bg-muted/30 p-4">
                      {naoConsegui(estadoItens) ? (
                        <AvisoLeituraFalhou
                          oque="os itens desta task"
                          estado={estadoItens}
                          testId="aviso-picking-itens"
                        />
                      ) : !items ? (
                        <div className="text-sm text-muted-foreground">Carregando itens...</div>
                      ) : items.length === 0 ? (
                        <div className="text-sm text-muted-foreground">Sem itens.</div>
                      ) : (
                        <Table>
                          <TableHeader>
                            <TableRow>
                              <TableHead>Produto</TableHead>
                              <TableHead className="text-right">Qtd</TableHead>
                              <TableHead className="text-right">Separada</TableHead>
                              <TableHead>Status</TableHead>
                              <TableHead>Lote FEFO</TableHead>
                              <TableHead>Lote Separado</TableHead>
                            </TableRow>
                          </TableHeader>
                          <TableBody>
                            {items.map((it) => (
                              <TableRow key={it.id}>
                                <TableCell className="text-xs">{it.product_descricao}</TableCell>
                                <TableCell className="text-right text-xs">{it.quantidade}</TableCell>
                                <TableCell className="text-right text-xs">{it.quantidade_separada ?? 0}</TableCell>
                                <TableCell><StatusBadge status={it.status} /></TableCell>
                                <TableCell className="font-tabular text-xs">{it.lote_fefo ?? "—"}</TableCell>
                                <TableCell className="font-tabular text-xs">
                                  {it.lote_separado ? (
                                    <span className={it.lote_separado !== it.lote_fefo ? "text-warning" : ""}>
                                      {it.lote_separado}
                                    </span>
                                  ) : "—"}
                                </TableCell>
                              </TableRow>
                            ))}
                          </TableBody>
                        </Table>
                      )}
                    </TableCell>
                  </TableRow>
                )}
              </Fragment>
            ))}
          </TableBody>
        </Table>
      </CardContent>
    </Card>
    </div>
  );
}

/* ─── Estoque tab ─── */
const PAGINA_ESTOQUE = 100;

interface LinhaEstoque {
  id: string;
  omie_codigo_produto: number;
  saldo: number | null;
  synced_at: string | null;
  omie_products: { codigo: string | null; descricao: string | null; ativo: boolean | null } | null;
}

/**
 * Linha da view `inventory_position_operacional` (FU4-F fase 2): saldo e identidade do SKU,
 * SEM cmc/preco_medio — o custo exige `private.cap_custo_ler`, que o separador não tem. Código e
 * descrição vêm do embed `omie_products` (FK `inventory_position_product_id_fkey`; RLS staff).
 * `saldo` é nullable na base e segue `| null` (ausente ≠ zero → "—", situação "desconhecido").
 *
 * Busca e filtros rodam NO SERVIDOR (spec A6): a versão anterior trazia 500 posições e filtrava no
 * navegador — SKU fora do recorte aparecia como "não existe". Paginação `.range()` com ordem
 * estável (saldo, id).
 */
function EstoqueTab({ account }: { account: string }) {
  const [url, setUrl] = useUrlState({ eq_busca: "", eq_filtro: "todos" });
  const filtro = lerFiltroEstoque(url.eq_filtro);
  const [termo, setTermo] = useState(url.eq_busca);
  const busca = useDebouncedValue(termo, 350);
  useEffect(() => {
    if (busca !== url.eq_busca) setUrl({ eq_busca: busca });
  }, [busca, url.eq_busca, setUrl]);

  const consulta = useMemo(() => consultaEstoque(filtro, url.eq_busca), [filtro, url.eq_busca]);
  useEffect(() => {
    if (!consulta.buscaOr && filtro === "todos") return;
    track("picking.estoque_busca", {
      empresa: account.toLowerCase(),
      filtro,
      tem_busca: consulta.buscaOr !== null,
    });
  }, [consulta.buscaOr, filtro, account]);

  // Única aba com fonte VIVA (`inventory_position`, ~3.400 linhas em prod). O erro engolido virava
  // `[]` e a tabela dizia "Nenhum SKU encontrado." — e a negativa de permissão da view operacional
  // é justamente o modo de falha esperado aqui.
  const inventarioQuery = useInfiniteQuery({
    queryKey: ["pk-inventory", account, filtro, url.eq_busca],
    initialPageParam: 0,
    queryFn: async ({ pageParam }): Promise<LinhaEstoque[]> => {
      const embed = consulta.produtoInner
        ? "omie_products!inner(codigo, descricao, ativo)"
        : "omie_products(codigo, descricao, ativo)";
      let q = supabase
        // Porta OPERACIONAL: saldo sem custo (FU4-F fase 2).
        .from("inventory_position_operacional")
        .select(`id, omie_codigo_produto, saldo, synced_at, ${embed}`)
        .eq("account", CONTA_ESTOQUE[account] ?? account.toLowerCase());
      if (consulta.saldo?.op === "eq") q = q.eq("saldo", 0);
      else if (consulta.saldo?.op === "lt") q = q.lt("saldo", 0);
      else if (consulta.saldo?.op === "lte") q = q.lte("saldo", 0);
      else if (consulta.saldo?.op === "is-null") q = q.is("saldo", null);
      if (consulta.ativo !== null) q = q.eq("omie_products.ativo", consulta.ativo);
      if (consulta.buscaOr) q = q.or(consulta.buscaOr, { referencedTable: "omie_products" });
      const { data, error } = await q
        .order("saldo", { ascending: true, nullsFirst: true })
        .order("id", { ascending: true })
        .range(pageParam, pageParam + PAGINA_ESTOQUE - 1);
      if (error) throw error;
      return linhasCom(data as LinhaEstoque[] | null, ["id", "omie_codigo_produto"], "inventory_position_operacional");
    },
    getNextPageParam: (ultima, todas) =>
      ultima.length < PAGINA_ESTOQUE ? undefined : todas.length * PAGINA_ESTOQUE,
  });
  const { isLoading, hasNextPage, isFetchingNextPage, fetchNextPage } = inventarioQuery;
  const estadoInventario = estadoDeLeitura(inventarioQuery);
  const linhas = useMemo(() => inventarioQuery.data?.pages.flat() ?? [], [inventarioQuery.data]);
  const sentinelRef = useInfiniteScroll(() => fetchNextPage(), !!hasNextPage && !isFetchingNextPage);
  const agora = inventarioQuery.dataUpdatedAt || Date.now();

  return (
    <Card>
      <CardContent className="p-4 space-y-4">
        <div className="flex flex-wrap items-center gap-2">
          <div className="relative w-full max-w-sm">
            <Search className="h-4 w-4 absolute left-2 top-1/2 -translate-y-1/2 text-muted-foreground" />
            <Input
              value={termo}
              onChange={(e) => setTermo(e.target.value)}
              placeholder="Buscar por código ou descrição..."
              className="pl-8"
              aria-label="Buscar SKU por código ou descrição"
            />
          </div>
          <Select value={filtro} onValueChange={(v) => setUrl({ eq_filtro: v === "todos" ? "" : v })}>
            <SelectTrigger className="w-56" aria-label="Filtrar posições">
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              {FILTROS_ESTOQUE.map((f) => (
                <SelectItem key={f} value={f}>
                  {ROTULO_FILTRO[f]}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </div>
        <p className="text-xs text-muted-foreground">
          Saldo do Omie (o app só lê). "Atualizado" de um saldo zerado é quando o zero foi confirmado no Omie
          — ele não é regravado a cada coleta.
        </p>
        {naoConsegui(estadoInventario) ? (
          <AvisoLeituraFalhou
            oque="as posições de estoque"
            estado={estadoInventario}
            variante="bloco"
            testId="aviso-picking-inventario"
          />
        ) : isLoading ? (
          <PageSkeleton variant="list" />
        ) : (
          <>
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Código</TableHead>
                  <TableHead>Descrição</TableHead>
                  <TableHead className="text-right">Saldo</TableHead>
                  <TableHead>Situação</TableHead>
                  <TableHead>Atualizado</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {linhas.length === 0 && (
                  <TableRow>
                    <TableCell colSpan={5} className="text-center text-muted-foreground py-8">
                      Nenhum SKU encontrado.
                    </TableCell>
                  </TableRow>
                )}
                {linhas.map((r) => {
                  const prod = r.omie_products;
                  const situacao = classificarPosicao({ saldo: r.saldo, ativo: prod?.ativo, temCadastro: prod != null });
                  return (
                    <TableRow key={r.id} data-situacao={situacao}>
                      <TableCell className="font-tabular text-xs">
                        <div>{prod?.codigo ?? "—"}</div>
                        <div className="text-muted-foreground">Omie {r.omie_codigo_produto}</div>
                      </TableCell>
                      <TableCell className="text-xs max-w-md truncate" title={prod?.descricao ?? undefined}>
                        {prod?.descricao ?? <span className="text-muted-foreground">sem cadastro</span>}
                      </TableCell>
                      <TableCell className="text-right font-tabular">
                        {r.saldo === null ? (
                          <span className="text-muted-foreground">—</span>
                        ) : (
                          <span className={ehRuptura(situacao) ? "text-status-error font-medium" : undefined}>
                            {r.saldo.toFixed(2)}
                          </span>
                        )}
                      </TableCell>
                      <TableCell>
                        <BadgeSituacao situacao={situacao} />
                      </TableCell>
                      <TableCell className="text-xs" title={fmtDate(r.synced_at)}>
                        {idadeDoSync(r.synced_at, agora) ?? "—"}
                      </TableCell>
                    </TableRow>
                  );
                })}
              </TableBody>
            </Table>
            {hasNextPage && (
              <div ref={sentinelRef} className="min-h-10 py-1 flex items-center justify-center text-xs text-muted-foreground">
                {isFetchingNextPage ? (
                  "Carregando mais…"
                ) : (
                  <Button variant="ghost" size="sm" onClick={() => fetchNextPage()}>
                    Carregar mais
                  </Button>
                )}
              </div>
            )}
          </>
        )}
      </CardContent>
    </Card>
  );
}

const ESTILO_SITUACAO: Record<SituacaoPosicao, { rotulo: string; classe: string }> = {
  ruptura: { rotulo: "Ruptura", classe: "text-status-error border-status-error/40" },
  negativo: { rotulo: "Negativo", classe: "text-status-error border-status-error/40" },
  desconhecido: { rotulo: "Saldo desconhecido", classe: "text-status-warning border-status-warning/40" },
  inativo: { rotulo: "Inativo", classe: "text-muted-foreground" },
  "sem-cadastro": { rotulo: "Sem cadastro", classe: "text-muted-foreground" },
  ok: { rotulo: "OK", classe: "text-status-success border-status-success/40" },
};

function BadgeSituacao({ situacao }: { situacao: SituacaoPosicao }) {
  const e = ESTILO_SITUACAO[situacao];
  return (
    <Badge variant="outline" className={`text-xs ${e.classe}`}>
      {e.rotulo}
    </Badge>
  );
}

/* ─── Movimentações tab ─── */
function MovimentacoesTab() {
  const eventosQuery = useQuery({
    queryKey: ["pk-events"],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("picking_events")
        .select("id, event_type, picking_task_id, lote_esperado, lote_informado, justificativa, created_at")
        .order("created_at", { ascending: false })
        .limit(300);
      if (error) throw error;
      return data ?? [];
    },
  });
  const { data, isLoading } = eventosQuery;
  const estadoEventos = estadoDeLeitura(eventosQuery);

  if (isLoading)
    return <PageSkeleton variant="list" />;

  return (
    <Card>
      <CardContent className="p-0">
        {naoConsegui(estadoEventos) && (
          <div className="p-3">
            <AvisoLeituraFalhou
              oque="as movimentações de picking"
              estado={estadoEventos}
              testId="aviso-picking-eventos"
              className="mb-0"
            />
          </div>
        )}
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>Evento</TableHead>
              <TableHead>Task</TableHead>
              <TableHead>Lote Esperado</TableHead>
              <TableHead>Lote Informado</TableHead>
              <TableHead>Justificativa</TableHead>
              <TableHead>Quando</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {!naoConsegui(estadoEventos) && (data ?? []).length === 0 && (
              <TableRow>
                <TableCell colSpan={6} className="text-center text-muted-foreground py-8">
                  Sem movimentações.
                </TableCell>
              </TableRow>
            )}
            {(data ?? []).map((e) => (
              <TableRow key={e.id}>
                <TableCell className="text-xs"><Badge variant="outline">{e.event_type}</Badge></TableCell>
                <TableCell className="font-tabular text-xs">{truncate(e.picking_task_id)}</TableCell>
                <TableCell className="font-tabular text-xs">{e.lote_esperado ?? "—"}</TableCell>
                <TableCell className="font-tabular text-xs">
                  {e.lote_informado ? (
                    <span className={e.lote_esperado && e.lote_informado !== e.lote_esperado ? "text-warning" : ""}>
                      {e.lote_informado}
                    </span>
                  ) : "—"}
                </TableCell>
                <TableCell className="text-xs max-w-[280px] truncate">{e.justificativa ?? "—"}</TableCell>
                <TableCell className="text-xs">{fmtDate(e.created_at)}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </CardContent>
    </Card>
  );
}

/* ─── Auditoria tab ─── */
function AuditoriaTab({ account }: { account: string }) {
  const auditoriaQuery = useQuery({
    queryKey: ["pk-auditoria", account],
    queryFn: async () => {
      const { data: tasks, error: erroTasks } = await supabase
        .from("picking_tasks")
        .select("id, sales_order_id, completed_at, notes")
        .eq("account", account.toLowerCase())
        .eq("status", "concluido")
        .order("completed_at", { ascending: false })
        .limit(200);
      if (erroTasks) throw erroTasks;
      const ids = (tasks ?? []).map((t) => t.id);
      const divCount: Record<string, number> = {};
      if (ids.length) {
        // A 2ª leitura também lança: contar 0 divergência porque os ITENS não vieram
        // é o mesmo dano da aba inteira, só que num número — e a coluna "Divergências"
        // pintaria um badge VERDE de 0 sobre uma conferência que ninguém leu.
        const { data: items, error: erroItens } = await supabase
          .from("picking_task_items")
          .select("picking_task_id, lote_fefo, lote_separado, quantidade, quantidade_separada")
          .in("picking_task_id", ids);
        if (erroItens) throw erroItens;
        for (const it of items ?? []) {
          const isDiv =
            (it.lote_separado && it.lote_fefo && it.lote_separado !== it.lote_fefo) ||
            (it.quantidade_separada ?? 0) !== (it.quantidade ?? 0);
          if (isDiv) {
            divCount[it.picking_task_id] = (divCount[it.picking_task_id] ?? 0) + 1;
          }
        }
      }
      return (tasks ?? []).map((t) => ({ ...t, divergencias: divCount[t.id] ?? 0 }));
    },
  });
  const { data, isLoading } = auditoriaQuery;
  const estadoAuditoria = estadoDeLeitura(auditoriaQuery);

  if (isLoading)
    return <PageSkeleton variant="list" />;

  return (
    <Card>
      <CardContent className="p-0">
        {naoConsegui(estadoAuditoria) && (
          <div className="p-3">
            <AvisoLeituraFalhou
              oque="a auditoria de tasks concluídas"
              estado={estadoAuditoria}
              testId="aviso-picking-auditoria"
              className="mb-0"
            />
          </div>
        )}
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>Task</TableHead>
              <TableHead>Pedido</TableHead>
              <TableHead>Concluído</TableHead>
              <TableHead className="text-right">Divergências</TableHead>
              <TableHead>Notas</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {!naoConsegui(estadoAuditoria) && (data ?? []).length === 0 && (
              <TableRow>
                <TableCell colSpan={5} className="text-center text-muted-foreground py-8">
                  Nenhuma task concluída.
                </TableCell>
              </TableRow>
            )}
            {(data ?? []).map((t) => (
              <TableRow key={t.id}>
                <TableCell className="font-tabular text-xs">{truncate(t.id)}</TableCell>
                <TableCell className="font-tabular text-xs">{truncate(t.sales_order_id)}</TableCell>
                <TableCell className="text-xs">{fmtDate(t.completed_at)}</TableCell>
                <TableCell className="text-right">
                  {t.divergencias > 0 ? (
                    <Badge variant="outline" className="bg-warning/15 text-warning border-warning/40">
                      {t.divergencias}
                    </Badge>
                  ) : (
                    <Badge variant="outline" className="bg-success/15 text-success border-success/40">0</Badge>
                  )}
                </TableCell>
                <TableCell className="text-xs max-w-[320px] truncate">{t.notes ?? "—"}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </CardContent>
    </Card>
  );
}

export default function AdminEstoquePicking() {
  const [params, setParams] = useSearchParams();
  const navigate = useNavigate();
  const isTouch = useIsTouchDevice();
  const tab = params.get("tab") ?? "a-separar";
  const [account, setAccount] = useState("OBEN");

  // Separador touch cai direto na visão de chão (salvo override "ver versão completa").
  useEffect(() => {
    if (shouldRedirectToMobile({ isTouch, forceFull: getForceFullPref() })) {
      navigate('/admin/estoque/picking/mobile', { replace: true });
    }
  }, [isTouch, navigate]);

  const handleTab = (v: string) => {
    const next = new URLSearchParams(params);
    next.set("tab", v);
    setParams(next, { replace: true });
  };

  return (
    <div className="container mx-auto p-4 sm:p-6 space-y-6 max-w-7xl">
      <header className="flex flex-col sm:flex-row sm:items-center gap-3 justify-between">
        <div className="flex items-center gap-3">
          <Boxes className="h-6 w-6 text-primary" />
          <div>
            <h1 className="text-2xl font-bold">Picking & Estoque</h1>
            <p className="text-sm text-muted-foreground">
              Separação de pedidos, posição de inventário e auditoria de movimentações.
            </p>
          </div>
        </div>
        <div className="flex items-center gap-2">
          <Button
            variant="ghost"
            size="sm"
            className="gap-1.5 text-muted-foreground"
            onClick={() => { setForceFull(false); navigate('/admin/estoque/picking/mobile'); }}
          >
            <Smartphone className="h-4 w-4" />
            <span className="hidden sm:inline">Versão de chão</span>
          </Button>
          <Building2 className="h-4 w-4 text-muted-foreground" />
          <Select value={account} onValueChange={setAccount}>
            <SelectTrigger className="w-[140px]">
              <SelectValue placeholder="Account" />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="OBEN">OBEN</SelectItem>
              <SelectItem value="COLACOR">COLACOR</SelectItem>
            </SelectContent>
          </Select>
        </div>
      </header>

      <KpiCards account={account} />

      <Tabs value={tab} onValueChange={handleTab} className="space-y-4">
        <TabsList className="grid grid-cols-3 sm:grid-cols-6 w-full">
          <TabsTrigger value="supervisor">Supervisor</TabsTrigger>
          <TabsTrigger value="a-separar">A separar</TabsTrigger>
          <TabsTrigger value="picking">Picking</TabsTrigger>
          <TabsTrigger value="estoque">Estoque</TabsTrigger>
          <TabsTrigger value="movimentacoes">Movimentações</TabsTrigger>
          <TabsTrigger value="auditoria">Auditoria</TabsTrigger>
        </TabsList>

        <TabsContent value="supervisor" className="m-0">
          <PainelSupervisor seletor={account} />
        </TabsContent>
        <TabsContent value="a-separar" className="m-0">
          <PedidosASepararTab account={account} />
        </TabsContent>
        <TabsContent value="picking" className="m-0">
          <PickingTab account={account} />
        </TabsContent>
        <TabsContent value="estoque" className="m-0">
          <EstoqueTab account={account} />
        </TabsContent>
        <TabsContent value="movimentacoes" className="m-0">
          <MovimentacoesTab />
        </TabsContent>
        <TabsContent value="auditoria" className="m-0">
          <AuditoriaTab account={account} />
        </TabsContent>
      </Tabs>
    </div>
  );
}
