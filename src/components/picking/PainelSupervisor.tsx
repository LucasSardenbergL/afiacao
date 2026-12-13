// Painel do supervisor do picking v2 (spec 2026-12-13 A2/A8/A9/B2): fila classificada, quem pegou e
// parado há quanto tempo, saúde da coleta e adoção por coorte. Só LÊ — o Omie é dono do pedido.
import { useEffect, useMemo, useState } from "react";
import { ChevronDown, ChevronRight, PackageCheck } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { EmptyState } from "@/components/EmptyState";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { estadoDeLeitura, naoConsegui } from "@/lib/leitura/estado-de-leitura";
import { track } from "@/lib/analytics";
import { agruparFila, classificar, formatarDuracao, ROTULO_CLASSE, type ClasseFila } from "@/lib/picking/classificacao-fila";
import {
  useAdocaoPicking,
  useFilaPickingSupervisor,
  useSaudeColetaPicking,
  type TarefaSupervisor,
} from "@/hooks/picking/useFilaPickingSupervisor";

const fmtDataHora = (v: string | null | undefined) => (v ? new Date(v).toLocaleString("pt-BR") : "—");
const fmtPct = (v: number | null | undefined) =>
  v == null ? "—" : `${(v * 100).toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%`;

const TOM_CLASSE: Record<ClasseFila, string> = {
  trabalhavel: "border-border",
  ausente_1x: "border-status-warning/50 text-status-warning",
  ausente_bloqueada: "border-border text-muted-foreground",
  suspensa: "border-status-warning/50 text-status-warning",
  aguardando_ajuste: "border-status-warning/50 text-status-warning",
  bloqueado_dado: "border-status-error/50 text-status-error",
  fora_da_fila: "border-border text-muted-foreground",
};

function LinhaTarefa({ t, agora }: { t: TarefaSupervisor; agora: number }) {
  const classe = classificar(t);
  // "Parado há": desde a pega (em separação) ou desde a última mudança de estado.
  const desde = t.status === "em_separacao" ? (t.pega_em ?? t.atualizado_em) : t.atualizado_em;
  const parado = desde ? agora - Date.parse(desde) : null;
  const idade = t.incluido_em ? agora - Date.parse(t.incluido_em) : null;
  return (
    <TableRow>
      <TableCell className="font-medium">{t.numero_pedido ?? t.omie_codigo_pedido}</TableCell>
      <TableCell className="max-w-[220px] truncate">{t.cliente_nome ?? "—"}</TableCell>
      <TableCell>
        <Badge variant="outline" className={TOM_CLASSE[classe]}>
          {ROTULO_CLASSE[classe]}
        </Badge>
        {t.status === "bloqueado_dado" && t.motivo_bloqueio && (
          <div className="mt-1 text-xs text-status-error">{t.motivo_bloqueio}</div>
        )}
      </TableCell>
      <TableCell>{t.operador_id ? (t.operador_nome ?? "Separador sem nome") : "—"}</TableCell>
      <TableCell className="tabular-nums">{formatarDuracao(parado)}</TableCell>
      <TableCell className="tabular-nums">{formatarDuracao(idade)}</TableCell>
    </TableRow>
  );
}

function TabelaFila({ tarefas, agora }: { tarefas: TarefaSupervisor[]; agora: number }) {
  return (
    <Table>
      <TableHeader>
        <TableRow>
          <TableHead>Pedido</TableHead>
          <TableHead>Cliente</TableHead>
          <TableHead>Situação</TableHead>
          <TableHead>Separador</TableHead>
          <TableHead>Parado há</TableHead>
          <TableHead>Idade no Omie</TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {tarefas.map((t) => (
          <LinhaTarefa key={t.id} t={t} agora={agora} />
        ))}
      </TableBody>
    </Table>
  );
}

function CardSaudeColeta({ conta }: { conta: "oben" | "colacor" }) {
  const q = useSaudeColetaPicking(conta);
  const estado = estadoDeLeitura(q);
  const s = q.data;
  return (
    <Card data-testid="card-saude-coleta">
      <CardHeader className="pb-2">
        <CardTitle className="text-sm font-medium">Coleta do Omie (últimas 24 h)</CardTitle>
      </CardHeader>
      <CardContent className="space-y-1 text-sm">
        {naoConsegui(estado) ? (
          <AvisoLeituraFalhou oque="a saúde da coleta" estado={estado} testId="aviso-saude-coleta" />
        ) : !s ? (
          <div className="text-muted-foreground">Carregando…</div>
        ) : (
          <>
            <div>
              Última coleta completa: <span className="font-medium">{fmtDataHora(s.ultimaCompletaEm)}</span>
            </div>
            <div className="text-muted-foreground">
              {s.execucoes24h} execuções · {s.erros24h} com erro ({fmtPct(s.taxaErro24h)}) · {s.incompletas24h} sem
              listagem completa
            </div>
          </>
        )}
      </CardContent>
    </Card>
  );
}

function CardAdocao({ conta }: { conta: "oben" | "colacor" }) {
  const q = useAdocaoPicking(conta);
  const estado = estadoDeLeitura(q);
  const semanas = (q.data ?? []).slice(0, 4);
  return (
    <Card data-testid="card-adocao">
      <CardHeader className="pb-2">
        <CardTitle className="text-sm font-medium">Adoção do picking (coorte semanal)</CardTitle>
      </CardHeader>
      <CardContent className="text-sm">
        {naoConsegui(estado) ? (
          <AvisoLeituraFalhou oque="a adoção do picking" estado={estado} testId="aviso-adocao" />
        ) : !q.data ? (
          <div className="text-muted-foreground">Carregando…</div>
        ) : semanas.length === 0 ? (
          <div className="text-muted-foreground">Nenhuma tarefa admitida nas últimas 8 semanas.</div>
        ) : (
          <ul className="space-y-1">
            {semanas.map((c) => (
              <li key={c.semana} className="flex flex-wrap gap-x-2">
                <span className="font-medium">
                  {new Date(`${c.semana}T00:00:00`).toLocaleDateString("pt-BR", { day: "2-digit", month: "2-digit" })}
                </span>
                <span>
                  {c.concluidas}/{c.denominador} separadas pelo app ({fmtPct(c.taxa)})
                </span>
                <span className="text-muted-foreground">
                  · {c.admitidas} admitidas · {c.ausentesBloqueadas} fora da listagem · {c.bloqueadasDado} bloqueadas
                  {c.foraDoCorte > 0 && ` · ${c.foraDoCorte} além de 30 dias`}
                  {c.semEstado > 0 && ` · ${c.semEstado} sem estado lido`}
                </span>
              </li>
            ))}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}

export function PainelSupervisor({ seletor }: { seletor: string }) {
  const { conta, fila } = useFilaPickingSupervisor(seletor);
  const [verRecolhidas, setVerRecolhidas] = useState(false);
  const estado = estadoDeLeitura(fila);
  const agora = fila.dataUpdatedAt || Date.now();
  const grupos = useMemo(() => agruparFila(fila.data ?? []), [fila.data]);

  useEffect(() => {
    if (conta) track("picking.supervisor_visto", { conta });
  }, [conta]);

  if (!conta) {
    return <EmptyState icon={PackageCheck} title="Conta sem picking" description="Esta empresa não separa pelo app." tone="operational" />;
  }

  return (
    <div className="space-y-4">
      <div className="grid gap-4 md:grid-cols-2">
        <CardSaudeColeta conta={conta} />
        <CardAdocao conta={conta} />
      </div>
      <Card>
        <CardContent className="pt-4 space-y-3">
          {naoConsegui(estado) ? (
            <AvisoLeituraFalhou oque="a fila de separação" estado={estado} testId="aviso-fila-supervisor" />
          ) : fila.isLoading ? (
            <PageSkeleton variant="list" />
          ) : (
            <>
              {grupos.visiveis.length === 0 ? (
                <EmptyState icon={PackageCheck} title="Nada a separar" description="Nenhum pedido da etapa 10 na operação desta conta." tone="operational" />
              ) : (
                <TabelaFila tarefas={grupos.visiveis} agora={agora} />
              )}
              {grupos.recolhidas.length > 0 && (
                <div className="border-t pt-3">
                  <Button
                    variant="ghost"
                    size="sm"
                    className="gap-1.5 text-muted-foreground"
                    onClick={() => setVerRecolhidas((v) => !v)}
                    data-testid="alternar-recolhidas"
                  >
                    {verRecolhidas ? <ChevronDown className="h-4 w-4" /> : <ChevronRight className="h-4 w-4" />}
                    Fora da listagem do Omie em 2+ coletas ({grupos.recolhidas.length}) — não separar; não prova
                    que saíram da etapa
                  </Button>
                  {verRecolhidas && <TabelaFila tarefas={grupos.recolhidas} agora={agora} />}
                </div>
              )}
            </>
          )}
        </CardContent>
      </Card>
    </div>
  );
}
