// src/components/telefonia/KpisTelefonia.tsx
//
// Faixa de KPIs da Central (Fase 6, G5). Ausente ≠ zero: número sem denominador escreve "sem dado".
// Erro de leitura mostra o erro, nunca zeros.
import { Button } from '@/components/ui/button';
import { useCallLogKpis, JANELA_DIAS, type EscopoKpi } from '@/hooks/useCallLogKpis';
import type { KpisTelefonia as Kpis } from '@/lib/call-log/kpis';

export type EstadoKpis =
  | { tipo: 'carregando' }
  | { tipo: 'erro' }
  | { tipo: 'ok'; kpis: Kpis; incompleto: boolean };

const SEM_DADO = 'sem dado';

function formatarDuracao(seg: number): string {
  const m = Math.floor(seg / 60);
  const s = seg % 60;
  return m > 0 ? `${m}min${String(s).padStart(2, '0')}s` : `${s}s`;
}

function Kpi({ rotulo, valor, detalhe }: { rotulo: string; valor: string; detalhe?: string }) {
  return (
    <div className="min-w-[7rem] flex-1">
      <div className="text-xs text-muted-foreground">{rotulo}</div>
      <div className={valor === SEM_DADO ? 'text-sm text-muted-foreground' : 'text-lg font-semibold tabular-nums'}>{valor}</div>
      {detalhe && <div className="text-xs text-muted-foreground">{detalhe}</div>}
    </div>
  );
}

export function KpisTelefoniaView({
  escopo, estado, onTentarDeNovo,
}: { escopo: EscopoKpi; estado: EstadoKpis; onTentarDeNovo?: () => void }) {
  const titulo = `${escopo === 'time' ? 'Time' : 'Minhas ligações'} · últimos ${JANELA_DIAS} dias`;

  if (estado.tipo === 'carregando') {
    return <div className="mb-3 h-16 animate-pulse rounded-md bg-muted" aria-label="Carregando números" />;
  }
  if (estado.tipo === 'erro') {
    return (
      <div className="mb-3 flex items-center justify-between gap-2 rounded-md border border-border p-3 text-sm">
        <span className="text-status-error">Não foi possível carregar os números</span>
        {onTentarDeNovo && <Button size="sm" variant="outline" onClick={onTentarDeNovo}>Tentar de novo</Button>}
      </div>
    );
  }

  const k = estado.kpis;
  const n = (v: number | null) => (v === null ? SEM_DADO : String(v));
  const detalhePerdidas = k.perdidas === null || k.naoAtendidas === null
    ? undefined
    : `${k.perdidas} perdidas · ${k.naoAtendidas} não atendidas`;

  return (
    <section className="mb-3 rounded-md border border-border p-3" aria-label="Números da telefonia">
      <div className="mb-2 text-xs font-medium text-muted-foreground">{titulo}</div>
      <div className="flex flex-wrap gap-4">
        <Kpi rotulo="Atendidas" valor={n(k.atendidas)} />
        <Kpi rotulo="Perdidas e não atendidas" valor={k.perdidas === null || k.naoAtendidas === null ? SEM_DADO : String(k.perdidas + k.naoAtendidas)} detalhe={detalhePerdidas} />
        <Kpi rotulo="Duração média" valor={k.duracaoMediaSeg === null ? SEM_DADO : formatarDuracao(k.duracaoMediaSeg)} />
        <Kpi rotulo="Com resultado comercial" valor={k.taxaResultado === null ? SEM_DADO : `${Math.round(k.taxaResultado * 100)}%`} />
      </div>
      {estado.incompleto && (
        <p className="mt-2 text-xs text-status-warning">Números parciais: a janela passou do limite de leitura.</p>
      )}
    </section>
  );
}

export function KpisTelefonia({ escopo, userId }: { escopo: EscopoKpi; userId: string | undefined }) {
  const q = useCallLogKpis(escopo, userId);
  const estado: EstadoKpis = q.isError
    ? { tipo: 'erro' }
    : q.data
      ? { tipo: 'ok', kpis: q.data.kpis, incompleto: q.data.incompleto }
      : { tipo: 'carregando' };
  return <KpisTelefoniaView escopo={escopo} estado={estado} onTentarDeNovo={() => void q.refetch()} />;
}
