// Abas Movimentações e Auditoria de /admin/estoque/picking, lendo o picking v2 (plano 2026-12-13
// PR 0.2). Leitura que falha → aviso visível (nunca lista vazia fingindo "nada"); enquanto não há
// nenhuma leitura de separação na conta, o estado vazio diz isso com todas as letras.
import { useEffect } from "react";
import { History, ScanLine, ShieldCheck } from "lucide-react";
import { Card, CardContent } from "@/components/ui/card";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { EmptyState } from "@/components/EmptyState";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { estadoDeLeitura, naoConsegui, type EstadoLeitura } from "@/lib/leitura/estado-de-leitura";
import { useUrlState } from "@/hooks/useUrlState";
import { useInfiniteScroll } from "@/hooks/useInfiniteScroll";
import { track } from "@/lib/analytics";
import { contaPickingV2 } from "@/hooks/picking/useFilaPickingSupervisor";
import {
  useAuditoriaPicking,
  useMovimentacoesPicking,
  useTotalLeiturasPicking,
  type FiltroFonte,
} from "@/hooks/picking/useMovimentacoesPicking";
import {
  ROTULO_CATEGORIA,
  ROTULO_STATUS_TAREFA,
  TIPOS_EVENTO,
  TIPOS_LEITURA,
  faltaResolvida,
  rotuloDeTipo,
} from "@/lib/picking/auditoria-movimentacoes";

const fmtQuando = (v: string) => new Date(v).toLocaleString("pt-BR");
const fmtStatus = (s: string | null) => (s ? (ROTULO_STATUS_TAREFA[s] ?? s) : "—");
const fmtQtd = (n: number | null) => (n === null ? "—" : n.toLocaleString("pt-BR"));

function Pedido({ numero, cliente }: { numero: string | null; cliente: string | null }) {
  return (
    <div className="min-w-0">
      <div className="font-tabular text-xs">{numero ?? "—"}</div>
      {cliente && <div className="text-xs text-muted-foreground truncate max-w-[220px]">{cliente}</div>}
    </div>
  );
}

function SemConta() {
  return <EmptyState icon={History} title="Conta sem picking" description="Esta empresa não separa pelo app." tone="operational" />;
}

/**
 * Faixa "ainda não houve separação pelo app". Só fala com a contagem LIDA: total desconhecido
 * (erro) vira aviso de leitura, nunca a afirmação de que não houve separação.
 */
function AvisoSemSeparacao({ total, estado }: { total: number | undefined; estado: EstadoLeitura }) {
  if (naoConsegui(estado)) {
    return <AvisoLeituraFalhou oque="se já houve separação pelo app" estado={estado} testId="aviso-picking-total-leituras" />;
  }
  if (estado !== "pronta" || total !== 0) return null;
  return (
    <EmptyState
      icon={ScanLine}
      title="Ainda não houve separação pelo app"
      description="Nenhum bipe registrado nesta empresa — o piloto aguarda o coletor Zebra. Faltas e estornos aparecem aqui quando a separação começar."
      tone="operational"
      className="py-6"
    />
  );
}

function RodapeLista({
  temMais,
  buscando,
  erroProxima,
  aoCarregar,
  sentinela,
}: {
  temMais: boolean;
  buscando: boolean;
  erroProxima: boolean;
  aoCarregar: () => void;
  sentinela: (n: HTMLDivElement | null) => void;
}) {
  if (erroProxima) {
    return (
      <div className="p-3 flex items-center gap-3">
        <AvisoLeituraFalhou oque="a próxima página" estado="erro" className="mb-0 flex-1" testId="aviso-picking-proxima-pagina" />
        <Button size="sm" variant="outline" onClick={aoCarregar}>Tentar de novo</Button>
      </div>
    );
  }
  if (!temMais) return null;
  return (
    <div ref={sentinela} className="p-3 text-center">
      <Button size="sm" variant="ghost" disabled={buscando} onClick={aoCarregar}>
        {buscando ? "Carregando…" : "Carregar mais"}
      </Button>
    </div>
  );
}

/* ─── Movimentações ─── */

export function MovimentacoesPicking({ seletor }: { seletor: string }) {
  const conta = contaPickingV2(seletor);
  const [filtros, setFiltros] = useUrlState({ mov_fonte: "todas", mov_tipo: "" });
  const fonte = (["todas", "eventos", "leituras"].includes(filtros.mov_fonte) ? filtros.mov_fonte : "todas") as FiltroFonte;
  const tipo = filtros.mov_tipo;
  const q = useMovimentacoesPicking(conta, { fonte, tipo });
  const total = useTotalLeiturasPicking(conta);
  const estado = estadoDeLeitura(q);
  const sentinela = useInfiniteScroll(() => q.fetchNextPage(), !!q.hasNextPage && !q.isFetchingNextPage && !q.isFetchNextPageError);

  useEffect(() => {
    if (conta) track("picking.movimentacoes_visto", { conta });
  }, [conta]);

  if (!conta) return <SemConta />;

  const itens = q.data?.pages.flatMap((p) => p.itens) ?? [];
  const tiposDisponiveis = fonte === "eventos" ? TIPOS_EVENTO : fonte === "leituras" ? TIPOS_LEITURA : [...TIPOS_EVENTO, ...TIPOS_LEITURA];

  return (
    <div className="space-y-3">
      <AvisoSemSeparacao total={total.data} estado={estadoDeLeitura(total)} />
      <div className="flex flex-wrap gap-2">
        <Select value={fonte} onValueChange={(v) => setFiltros({ mov_fonte: v, mov_tipo: "" })}>
          <SelectTrigger className="w-[200px]" aria-label="Fonte"><SelectValue /></SelectTrigger>
          <SelectContent>
            <SelectItem value="todas">Tudo</SelectItem>
            <SelectItem value="eventos">Mudanças da tarefa</SelectItem>
            <SelectItem value="leituras">Leituras (bipes)</SelectItem>
          </SelectContent>
        </Select>
        <Select value={tipo || "_todos"} onValueChange={(v) => setFiltros({ mov_tipo: v === "_todos" ? "" : v })}>
          <SelectTrigger className="w-[220px]" aria-label="Tipo"><SelectValue /></SelectTrigger>
          <SelectContent>
            <SelectItem value="_todos">Todos os tipos</SelectItem>
            {tiposDisponiveis.map((t) => (
              <SelectItem key={t} value={t}>{rotuloDeTipo(t)}</SelectItem>
            ))}
          </SelectContent>
        </Select>
      </div>

      {estado === "carregando" ? (
        <PageSkeleton variant="list" />
      ) : (
        <Card>
          <CardContent className="p-0">
            {naoConsegui(estado) && (
              <div className="p-3">
                <AvisoLeituraFalhou oque="as movimentações de picking" estado={estado} testId="aviso-picking-eventos" className="mb-0" />
              </div>
            )}
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Quando</TableHead>
                  <TableHead>Movimento</TableHead>
                  <TableHead>Pedido</TableHead>
                  <TableHead>Produto</TableHead>
                  <TableHead className="text-right">Unid.</TableHead>
                  <TableHead>Status</TableHead>
                  <TableHead>Quem</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {estado === "pronta" && itens.length === 0 && (
                  <TableRow>
                    <TableCell colSpan={7} className="text-center text-muted-foreground py-8">
                      Nenhuma movimentação com estes filtros.
                    </TableCell>
                  </TableRow>
                )}
                {itens.map((m) => (
                  <TableRow key={m.chave} className={m.recusado ? "opacity-70" : undefined}>
                    <TableCell className="text-xs whitespace-nowrap">{fmtQuando(m.quando)}</TableCell>
                    <TableCell className="text-xs">
                      <div className="flex flex-wrap items-center gap-1">
                        <Badge variant="outline">{m.rotulo}</Badge>
                        {m.recusado && (
                          <Badge variant="outline" className="text-status-warning border-status-warning/40" title={m.motivo ?? undefined}>
                            {m.fonte === "leitura" ? "rejeitada" : "recusado"}
                          </Badge>
                        )}
                      </div>
                      {m.recusado && m.motivo && <div className="text-muted-foreground mt-0.5">{m.motivo}</div>}
                    </TableCell>
                    <TableCell><Pedido numero={m.numero_pedido} cliente={m.cliente_nome} /></TableCell>
                    <TableCell className="text-xs max-w-[240px] truncate">{m.produto ?? "—"}</TableCell>
                    <TableCell className={`text-right font-tabular text-xs ${m.unidades !== null && m.unidades < 0 ? "text-status-warning" : ""}`}>
                      {fmtQtd(m.unidades)}
                    </TableCell>
                    <TableCell className="text-xs whitespace-nowrap">
                      {m.fonte === "evento" && (m.de_status || m.para_status)
                        ? `${fmtStatus(m.de_status)} → ${fmtStatus(m.para_status)}`
                        : "—"}
                    </TableCell>
                    <TableCell className="text-xs">{m.operador_id ? (m.operador_nome ?? "—") : "Sistema (Omie)"}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
            <RodapeLista
              temMais={!!q.hasNextPage}
              buscando={q.isFetchingNextPage}
              erroProxima={q.isFetchNextPageError}
              aoCarregar={() => q.fetchNextPage()}
              sentinela={sentinela}
            />
          </CardContent>
        </Card>
      )}
    </div>
  );
}

/* ─── Auditoria ─── */

export function AuditoriaPicking({ seletor }: { seletor: string }) {
  const conta = contaPickingV2(seletor);
  const q = useAuditoriaPicking(conta);
  const total = useTotalLeiturasPicking(conta);
  const estado = estadoDeLeitura(q);
  const sentinela = useInfiniteScroll(() => q.fetchNextPage(), !!q.hasNextPage && !q.isFetchingNextPage && !q.isFetchNextPageError);

  useEffect(() => {
    if (conta) track("picking.auditoria_visto", { conta });
  }, [conta]);

  if (!conta) return <SemConta />;

  const itens = q.data?.pages.flatMap((p) => p.itens) ?? [];

  return (
    <div className="space-y-3">
      <AvisoSemSeparacao total={total.data} estado={estadoDeLeitura(total)} />
      {estado === "carregando" ? (
        <PageSkeleton variant="list" />
      ) : (
        <Card>
          <CardContent className="p-0">
            {naoConsegui(estado) && (
              <div className="p-3">
                <AvisoLeituraFalhou oque="a auditoria do picking" estado={estado} testId="aviso-picking-auditoria" className="mb-0" />
              </div>
            )}
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Quando</TableHead>
                  <TableHead>Ocorrência</TableHead>
                  <TableHead>Pedido</TableHead>
                  <TableHead>Produto</TableHead>
                  <TableHead className="text-right">Qtd.</TableHead>
                  <TableHead>Detalhe</TableHead>
                  <TableHead>Situação atual</TableHead>
                  <TableHead>Quem</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {estado === "pronta" && itens.length === 0 && !q.hasNextPage && (
                  <TableRow>
                    <TableCell colSpan={8} className="text-center text-muted-foreground py-8">
                      <ShieldCheck className="h-4 w-4 inline mr-1" />
                      Nenhuma falta, estorno, suspensão ou bloqueio registrado nesta empresa.
                    </TableCell>
                  </TableRow>
                )}
                {itens.map((l) => {
                  const resolvida = l.categoria === "falta" ? faltaResolvida(l.status_tarefa) : null;
                  return (
                    <TableRow key={l.chave}>
                      <TableCell className="text-xs whitespace-nowrap">{fmtQuando(l.quando)}</TableCell>
                      <TableCell className="text-xs">
                        <Badge variant="outline" className="text-status-warning border-status-warning/40">
                          {ROTULO_CATEGORIA[l.categoria]}
                        </Badge>
                      </TableCell>
                      <TableCell><Pedido numero={l.numero_pedido} cliente={l.cliente_nome} /></TableCell>
                      <TableCell className="text-xs max-w-[220px] truncate">{l.produto ?? "—"}</TableCell>
                      <TableCell className="text-right font-tabular text-xs">{fmtQtd(l.quantidade)}</TableCell>
                      <TableCell className="text-xs max-w-[260px] truncate" title={l.detalhe ?? undefined}>{l.detalhe ?? "—"}</TableCell>
                      <TableCell className="text-xs whitespace-nowrap">
                        {fmtStatus(l.status_tarefa)}
                        {resolvida === true && <span className="text-status-success"> · resolvida</span>}
                        {resolvida === false && <span className="text-status-warning"> · em aberto</span>}
                      </TableCell>
                      <TableCell className="text-xs">{l.operador_id ? (l.operador_nome ?? "—") : "Sistema (Omie)"}</TableCell>
                    </TableRow>
                  );
                })}
              </TableBody>
            </Table>
            <RodapeLista
              temMais={!!q.hasNextPage}
              buscando={q.isFetchingNextPage}
              erroProxima={q.isFetchNextPageError}
              aoCarregar={() => q.fetchNextPage()}
              sentinela={sentinela}
            />
          </CardContent>
        </Card>
      )}
    </div>
  );
}
