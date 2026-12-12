// src/components/telefonia/CallHistoryTabs.tsx
import { useMemo, useEffect, useState } from 'react';
import { Phone } from 'lucide-react';
import { Tabs, TabsList, TabsTrigger, TabsContent } from '@/components/ui/tabs';
import { useCallLog, useAcknowledgeMissed, type CallLogTab } from '@/hooks/useCallLog';
import { useCallLogNomes } from '@/hooks/useCallLogNomes';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { useAuth } from '@/contexts/AuthContext';
import { registrarHistoricoServido } from '@/lib/call-log/sensor-historico';
import { CallHistoryRow } from './CallHistoryRow';
import { AssociarClienteDialog, type AlvoAssociar } from './AssociarClienteDialog';
import { EmptyState } from '@/components/EmptyState';

const TABS: { id: CallLogTab; label: string }[] = [
  { id: 'recentes', label: 'Recentes' },
  { id: 'recebidas', label: 'Recebidas' },
  { id: 'perdidas', label: 'Perdidas' },
  { id: 'feitas', label: 'Feitas' },
];

export function CallHistoryTabs({
  userId, tab, onTabChange, onCallBack, isManager,
}: {
  userId: string | undefined; tab: CallLogTab; onTabChange: (t: CallLogTab) => void;
  onCallBack: (phone: string, name?: string) => void; isManager: boolean;
}) {
  const { isImpersonating } = useImpersonation();
  // Escrita (associar) usa SEMPRE o usuário REAL — nunca o effectiveUserId da lente.
  const { user } = useAuth();
  const { data: rows = [], isLoading, isSuccess } = useCallLog(tab, userId);
  const nomes = useCallLogNomes(rows);
  const ack = useAcknowledgeMissed(userId);
  const [alvo, setAlvo] = useState<AlvoAssociar | null>(null);

  // Ao abrir a aba Perdidas, marca como lidas (zera badge). Na lente "Ver como"
  // (somente leitura) NÃO marca — seria mutar o estado do alvo, e o write-guard
  // bloquearia gerando ruído. O master inspeciona as perdidas do alvo sem alterá-las.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  useEffect(() => { if (tab === 'perdidas' && !isImpersonating) ack.mutate(); }, [tab]);

  // Residual do Codex (Fase 2): perdeu o papel de gestor com a aba Time aberta → volta para Recentes.
  // Sem isto a aba some da lista mas o conteúdo dela (RLS de time) continuaria na tela.
  useEffect(() => { if (tab === 'time' && !isManager) onTabChange('recentes'); }, [tab, isManager, onTabChange]);

  // Sensor da Fase 3: a lista foi SERVIDA (carregou sem erro). Dedup diária por aba no ledger.
  const linhas = rows.length;
  useEffect(() => { if (isSuccess) registrarHistoricoServido(tab, linhas); }, [isSuccess, tab, linhas]);

  const allTabs = useMemo(() => isManager ? [...TABS, { id: 'time' as CallLogTab, label: 'Time' }] : TABS, [isManager]);

  const podeAssociar = !isImpersonating && !!user;

  return (
    <>
      <Tabs value={tab} onValueChange={(v) => onTabChange(v as CallLogTab)}>
        <TabsList>{allTabs.map((t) => <TabsTrigger key={t.id} value={t.id}>{t.label}</TabsTrigger>)}</TabsList>
        <TabsContent value={tab} className="mt-3">
          {isLoading ? <p className="text-sm text-muted-foreground py-6 text-center">Carregando…</p>
            : rows.length === 0 ? <EmptyState tone="operational" icon={Phone} title="Sem chamadas" description="Nada por aqui ainda." />
            : rows.map((r) => (
              <CallHistoryRow key={r.id} row={r} nome={nomes.get(r.id)} onCallBack={onCallBack}
                // Só a linha da PRÓPRIA vendedora: a RLS `call_log own update` recusaria a do time.
                onAssociar={podeAssociar && r.farmer_id === user?.id
                  ? (row) => setAlvo({ callId: row.id, phoneNormalized: row.phone_normalized })
                  : undefined} />
            ))}
        </TabsContent>
      </Tabs>
      {user && <AssociarClienteDialog alvo={alvo} farmerId={user.id} onClose={() => setAlvo(null)} />}
    </>
  );
}
