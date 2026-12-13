// src/components/telefonia/CallHistoryRow.tsx
import type { ReactNode } from 'react';
import { PhoneIncoming, PhoneOutgoing, PhoneMissed, Mic, FileText } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useNavigate } from 'react-router-dom';
import { formatBrPhone, normalizeBrPhone } from '@/lib/phone';
import { cn } from '@/lib/utils';
import type { CallLogRow } from '@/types/call-log';
import { estadoOrigemTelaAtual } from '@/lib/nav/origem-atual';
import { urlCliente360 } from '@/lib/nav/clientes';
import { podeCadastrarProspect, type NomeResolvido } from '@/lib/call-log/nome-historico';
import { registrarReligarClicado } from '@/lib/call-log/sensor-historico';
import { rotuloDaHora } from '@/lib/call-log/datas-historico';
import { rotuloDoDesfecho } from '@/components/farmer/tacticalPlan/BotoesDesfecho';

const STATUS_LABEL: Record<string, string> = {
  ringing: 'tocando', answered: 'atendida', missed: 'perdida', rejected: 'rejeitada',
  busy: 'ocupado', failed: 'falhou', canceled: 'cancelada', ended: 'encerrada',
};

/** Rótulo do desfecho. "perdida" é só da RECEBIDA; a feita que ninguém atendeu é "não atendida". */
export function rotuloStatus(row: Pick<CallLogRow, 'direction' | 'status'>): string {
  if (row.status === 'missed' && row.direction === 'outbound') return 'não atendida';
  return STATUS_LABEL[row.status] ?? row.status;
}

/** Duração falada. Ausente → "—" (nunca fabrica 0). */
export function formatarDuracao(seg: number | null): string {
  if (seg == null) return '—';
  const min = Math.floor(seg / 60);
  const s = seg % 60;
  return min > 0 ? `${min}min ${s}s` : `${s}s`;
}

/** Nome sem a resolução da leitura (fallback): só o que a linha gravou. */
function nomeDaPropriaLinha(row: CallLogRow): NomeResolvido {
  const known = !!row.customer_user_id;
  return {
    rotulo: row.display_name ?? (known ? 'Cliente' : 'Desconhecido'),
    fonte: known ? 'cliente' : row.display_name ? 'congelado' : 'desconhecido',
    customerUserId: row.customer_user_id,
    paraDiscagem: row.display_name ?? '',
    semDono: !known,
  };
}

export function CallHistoryRow({
  row, onCallBack, nome: nomeResolvido, onAssociar, onCadastrarProspect, agora, onResolver, naoLida, vendedora, extra,
}: {
  row: CallLogRow;
  onCallBack: (phone: string, name?: string) => void;
  /** Nome resolvido na leitura (D3); ausente → o que a linha gravou. */
  nome?: NomeResolvido;
  /** Presente = pode associar esta linha a um cliente (D4): linha própria, sem dono, fora da lente. */
  onAssociar?: (row: CallLogRow) => void;
  /** Presente = pode cadastrar prospect (Fase 3.5): linha própria, fora da lente. O botão só aparece se o
   * número não tem dono (`podeCadastrarProspect`). */
  onCadastrarProspect?: (row: CallLogRow) => void;
  /** Relógio da lista (D10): "há 5 minutos" hoje, "14:32" nos outros dias (o dia vem no separador). */
  agora?: Date;
  /** Presente = pode dar baixa (D7): perdida própria ainda não lida, fora da lente. */
  onResolver?: () => void;
  /** Perdida ainda sem baixa (conta no badge): marca visual "nova". */
  naoLida?: boolean;
  /** Aba Time (D8): quem ligou. `undefined` = não mostrar (outras abas ou ainda carregando). */
  vendedora?: string;
  /** Conteúdo extra na linha do nome (contador do grupo de tentativas, D5). */
  extra?: ReactNode;
}) {
  const navigate = useNavigate();
  const origemTela = estadoOrigemTelaAtual();
  const missed = row.direction === 'inbound' && row.status === 'missed';
  const Icon = missed ? PhoneMissed : row.direction === 'inbound' ? PhoneIncoming : PhoneOutgoing;
  const phone = row.phone_raw ?? row.phone_normalized ?? '';
  const canCall = normalizeBrPhone(phone).length >= 10;
  const nome = nomeResolvido ?? nomeDaPropriaLinha(row);
  const clienteId = nome.customerUserId;
  const inicio = new Date(row.started_at);

  return (
    <div className="flex items-center gap-3 border-b border-border py-2.5 text-sm">
      <span className={cn('flex h-7 w-7 items-center justify-center rounded-md',
        missed ? 'bg-status-error-bg text-status-error' :
        row.direction === 'inbound' ? 'bg-status-success-bg text-status-success' : 'bg-status-info-bg text-status-info')}>
        <Icon className="h-3.5 w-3.5" />
      </span>
      <div className="flex-1 min-w-0">
        <p className="font-medium truncate flex items-center gap-1.5">
          <span className={cn('truncate', nome.fonte === 'erro' && 'text-muted-foreground')}
            title={nome.fonte === 'erro' ? 'Não foi possível consultar o dono deste número agora' : undefined}>
            {nome.rotulo}
          </span>
          {row.recorded && <Mic className="h-3 w-3 text-muted-foreground" />}
          {/* A9: a conversa desta ligação virou um registro em farmer_calls (resumo/SPIN em Ligações). */}
          {row.farmer_call_id && (
            <FileText className="h-3 w-3 text-muted-foreground" role="img"
              aria-label="Conversa registrada" data-testid="vinculo-conversa">
              <title>Conversa registrada: resumo e SPIN em Ligações</title>
            </FileText>
          )}
          {naoLida && (
            <span className="rounded bg-status-error-bg px-1 text-2xs font-medium text-status-error">nova</span>
          )}
          {extra}
        </p>
        <p className="text-xs text-muted-foreground truncate">
          {phone ? formatBrPhone(phone) : '—'}
          {vendedora && <span> · por {vendedora}</span>}
        </p>
      </div>
      <div className="text-right text-xs">
        <p className={cn(missed ? 'text-status-error font-medium' : 'text-muted-foreground')}>
          {rotuloStatus(row)}
          {row.status === 'ended' && <span className="tabular-nums"> · {formatarDuracao(row.duration_seconds)}</span>}
        </p>
        {/* E6 (Fase 5.4): o resultado comercial marcado no fim da ligação. */}
        {row.resultado_comercial && (
          <p data-testid="resultado-comercial-historico" className="font-medium text-foreground">
            {rotuloDoDesfecho(row.resultado_comercial)}
          </p>
        )}
        <p className="text-muted-foreground tabular-nums" title={inicio.toLocaleString('pt-BR')}>
          {rotuloDaHora(inicio, agora ?? new Date())}
        </p>
      </div>
      <div className="flex gap-1">
        {onResolver && (
          <Button size="sm" variant="ghost" className="h-7 text-xs"
            title="Dar baixa nesta perdida (sai do contador)"
            onClick={onResolver}>resolvida</Button>
        )}
        {clienteId && (
          <Button size="sm" variant="ghost" className="h-7 text-xs"
            onClick={() => navigate(urlCliente360(clienteId), { state: origemTela })}>ver cliente</Button>
        )}
        {onAssociar && nome.semDono && nome.fonte !== 'cliente' && nome.fonte !== 'carregando' && (
          <Button size="sm" variant="ghost" className="h-7 text-xs"
            title="Associar esta ligação a um cliente"
            onClick={() => onAssociar(row)}>associar</Button>
        )}
        {onCadastrarProspect && podeCadastrarProspect(row, nome) && (
          <Button size="sm" variant="ghost" className="h-7 text-xs"
            title="Cadastrar um prospect com este número"
            onClick={() => onCadastrarProspect(row)}>cadastrar prospect</Button>
        )}
        {/* Linha expurgada pela retenção (sem phone_raw/phone_normalized): não há número para religar. */}
        {phone ? (
          <Button size="sm" variant="outline" className="h-7 text-xs"
            disabled={!canCall}
            title={canCall ? `Religar para ${formatBrPhone(phone)}` : 'Telefone inválido'}
            onClick={() => {
              registrarReligarClicado(row.id, row.direction, nome.fonte === 'cliente');
              onCallBack(phone, nome.paraDiscagem);
            }}>religar</Button>
        ) : (
          <span className="text-xs text-muted-foreground self-center" title="Número anonimizado após 90 dias (LGPD)">sem número</span>
        )}
      </div>
    </div>
  );
}
