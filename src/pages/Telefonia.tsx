// src/pages/Telefonia.tsx
import { useState, useCallback, useEffect, useMemo } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { DialPad } from '@/components/telefonia/DialPad';
import { CallHistoryTabs } from '@/components/telefonia/CallHistoryTabs';
import { RamalIndicator } from '@/components/telefonia/RamalIndicator';
import { AvisoChamadaBotao } from '@/components/telefonia/AvisoChamadaBotao';
import { PreviaNumero } from '@/components/telefonia/PreviaNumero';
import { useCarteiraParaDiscar } from '@/components/telefonia/useCarteiraParaDiscar';
import { comandosLigar, type Discavel } from '@/components/telefonia/comandos-ligar';
import { useRegisterCommands } from '@/components/shell/CommandsRegistry';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { useWebRTCCallContextOptional } from '@/contexts/webrtc-call-context';
import { CallDialerView } from '@/components/call/CallDialerView';
import { ResultadoComercial } from '@/components/telefonia/ResultadoComercial';
import { useCallBackend } from '@/hooks/useCallBackend';
import { useIsTelefoniaManager } from '@/hooks/useIsTelefoniaManager';
import { normalizeBrPhone, formatBrPhone } from '@/lib/phone';
import { useUrlState } from '@/hooks/useUrlState';
import { abaDaUrl, type CallLogTab } from '@/hooks/useCallLog';
import { KpisTelefonia } from '@/components/telefonia/KpisTelefonia';

/**
 * C10 (PR 4.3): enquanto o Provider WebRTC carrega (lazy, Suspense com fallback = a árvore), a página
 * rendia SEM contexto e o `useCallBackend` estrito lançava. Sem contexto → esqueleto; a Central só
 * monta com o Provider no ar.
 */
export default function Telefonia() {
  const ctx = useWebRTCCallContextOptional();
  if (!ctx) return <PageSkeleton variant="cockpit" />;
  return <CentralTelefonia />;
}

function CentralTelefonia() {
  // Lente "Ver como": o histórico de chamadas é escopado por usuário. effectiveUserId
  // é o id do ALVO na lente e o do próprio usuário fora dela (resolveEffectiveUserId),
  // então a lista reflete as ligações de quem o master inspeciona, não as dele.
  const { effectiveUserId, isImpersonating } = useImpersonation();
  // Aba na URL (D6, convenção do DS): sobrevive a F5 e é compartilhável. A busca por número NÃO vai
  // para a URL (é telefone = PII) — fica local no CallHistoryTabs. 'time' sem papel de gestor volta
  // para Recentes pelo próprio CallHistoryTabs.
  const [filtros, setFiltros] = useUrlState({ aba: 'recentes' });
  const tab = abaDaUrl(filtros.aba);
  const setTab = useCallback((t: CallLogTab) => setFiltros({ aba: t }), [setFiltros]);
  const [dialPrefill, setDialPrefill] = useState('');
  const [activePhone, setActivePhone] = useState('');
  const [activeName, setActiveName] = useState('');
  // Remonta o painel a cada nova tentativa → reseta o "dispensar" (X) do card anterior.
  const [callSeq, setCallSeq] = useState(0);
  // Switch "Aviso e transcrição" mora na PÁGINA: o discador, o "religar" do histórico e o
  // "ligar de novo" do card seguem o MESMO valor. Re-arma (volta a ligado) após cada discagem:
  // o opt-out é do cliente DESTA ligação (política do founder, 2026-06-09).
  const [gravar, setGravar] = useState(true);
  const call = useCallBackend();
  const isManager = useIsTelefoniaManager();

  // Sessão de chamada ÚNICA: a página é dona; DialPad e o histórico só disparam.
  const startCall = useCallback(
    (phone: string, opts?: { forceRecord?: boolean; clienteOrigemId?: string | null }, name = '') => {
      // Guarda no nível da página: se já há chamada em andamento (ex.: tocar
      // "religar" no histórico durante uma chamada), NÃO troca número/nome
      // exibidos — senão o card da chamada ativa passaria a mostrar o número
      // novo e o operador poderia encerrar a chamada errada. O hook também
      // barra internamente; aqui é pra manter a UI coerente com o que está no ar.
      if (call.isActive) {
        toast.info('Já existe uma chamada em andamento');
        return;
      }
      const normalized = normalizeBrPhone(phone);
      setActivePhone(normalized);
      setActiveName(name);
      setCallSeq((n) => n + 1);
      call.makeCall(normalized, opts);
    },
    [call]
  );

  const busy = call.isActive || call.callState === 'connecting';

  // E4 (Fase 5): "Ligar para <cliente>" no Cmd-K. O comando só PREENCHE o discador; o cliente
  // escolhido vira o desempate (clienteOrigemId) e o nome do card se a vendedora ligar para ele.
  const { discaveis, nomePorId } = useCarteiraParaDiscar();
  const [escolhido, setEscolhido] = useState<Discavel | null>(null);
  const comandos = useMemo(
    () => comandosLigar(discaveis, (d) => { setEscolhido(d); setDialPrefill(d.numero); }),
    [discaveis],
  );
  useRegisterCommands(comandos);
  const renderPrevia = useCallback(
    (numero: string) => <PreviaNumero numero={numero} nomePorId={nomePorId} />,
    [nomePorId],
  );

  // C6: recebida atendida → o card passa a mostrar quem LIGOU. Antes ficava o último número discado
  // aqui na página (e o "ligar de novo" do card discava para ele). A saída a página já conhece.
  const interlocutor = call.interlocutor;
  useEffect(() => {
    if (interlocutor?.direcao !== 'inbound') return;
    setActivePhone(normalizeBrPhone(interlocutor.phone));
    setActiveName(interlocutor.nome ?? '');
    setCallSeq((n) => n + 1);
  }, [interlocutor]);

  // Fim da ligação (qualquer desfecho) → o histórico ao lado reflete na hora. Antes só o ack de
  // perdidas invalidava e a lista ficava até 30s (staleTime) sem a ligação que acabou de terminar.
  const queryClient = useQueryClient();
  const terminou = ['finished', 'noanswer', 'busy', 'failed', 'error'].includes(call.callState);
  useEffect(() => {
    if (terminou) void queryClient.invalidateQueries({ queryKey: ['call_log'] });
  }, [terminou, queryClient]);

  // No backend WebRTC mute e o aviso LGPD vivem no hook (o áudio remoto toca no Provider,
  // RemoteAudioGlobal — Fase 4, C1). Em Nvoip
  // (click-to-call, sem stream local) não há nada disso → objeto vazio.
  const webrtcExtras =
    call.backend === 'webrtc'
      ? {
          isMuted: call.isMuted,
          onToggleMute: call.toggleMute,
          prerollPlaying: call.prerollPlaying,
          prerollEndsAt: call.prerollEndsAt,
        }
      : {};

  // E6 (Fase 5.4): resultado comercial no card encerrado — feita (atendida, não atendida, ocupado) ou
  // recebida atendida. 'failed' fica de fora: a ligação nem chegou a tocar. `key` = 1 card por ligação.
  const sidEncerrada = call.isFinished && call.callState !== 'failed' ? call.sipCallIdUltima : null;

  return (
    <div className="container py-6">
      <div className="flex flex-wrap items-center justify-between gap-2 mb-4">
        <h1 className="text-xl font-semibold">Central de Telefonia</h1>
        <div className="flex flex-wrap items-center gap-3">
          <AvisoChamadaBotao bloqueado={isImpersonating} />
          <RamalIndicator ramal={call.ramal} onReconectar={call.reconectarRamal} bloqueado={isImpersonating} />
        </div>
      </div>
      <div className="flex flex-col md:flex-row gap-4">
        <div className="flex flex-col gap-3">
          <DialPad
            key={dialPrefill}
            initialPhone={dialPrefill}
            busy={busy}
            gravar={gravar}
            onGravarChange={setGravar}
            emChamada={call.isEstablished}
            onDtmf={call.enviarDtmf}
            renderPrevia={renderPrevia}
            onCall={(phone, opts) => {
              // Só vale o cliente do Cmd-K se o número não foi editado depois de escolhido.
              const doCmdK = escolhido?.numero === phone ? escolhido : null;
              startCall(phone, { ...opts, clienteOrigemId: doCmdK?.customerUserId ?? null }, doCmdK?.nome ?? '');
              setGravar(true);
            }}
          />
          {call.callState !== 'idle' && (
            <CallDialerView
              key={callSeq}
              phoneNumber={activePhone}
              customerName={activeName || formatBrPhone(activePhone)}
              callState={call.callState}
              callDuration={call.callDuration}
              audioLink={call.audioLink}
              error={call.error}
              isActive={call.isActive}
              isConnecting={call.isConnecting}
              isRinging={call.isRinging}
              isEstablished={call.isEstablished}
              isFinished={call.isFinished}
              onMakeCall={() => { startCall(activePhone, { forceRecord: gravar }, activeName); setGravar(true); }}
              onEndCall={call.endCall}
              backendLabel={call.backend === 'webrtc' ? 'WebRTC' : 'Nvoip'}
              {...webrtcExtras}
              rodapeEncerrada={sidEncerrada ? <ResultadoComercial key={sidEncerrada} sipCallId={sidEncerrada} /> : undefined}
            />
          )}
        </div>
        <div className="flex-1 rounded-lg border border-border bg-card p-3">
          {/* G5 (Fase 6): a aba Time (só gestor) troca o escopo; fora dela, as ligações de quem está na tela (lente). */}
          <KpisTelefonia escopo={tab === 'time' && isManager ? 'time' : 'minhas'} userId={effectiveUserId ?? undefined} />
          <CallHistoryTabs
            userId={effectiveUserId ?? undefined} tab={tab} onTabChange={setTab}
            isManager={isManager}
            onCallBack={(phone, name) => { setDialPrefill(phone); startCall(phone, { forceRecord: gravar }, name); setGravar(true); }}
          />
        </div>
      </div>
    </div>
  );
}
