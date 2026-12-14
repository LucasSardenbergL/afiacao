import { useEffect, useMemo, useRef, useState, useCallback, type ReactNode } from 'react';
import { SipClient } from '@/lib/sip/sip-client';
import type { SipCallState, IncomingCallInfo } from '@/lib/sip/types';
import { invokeFunction } from '@/lib/invoke-function';
import { supabase } from '@/integrations/supabase/client';
import { toast } from 'sonner';
import { normalizeBrPhone, formatBrPhone } from '@/lib/phone';
import { mixPrerollWithMic } from '@/lib/sip/audio-preroll';
import { useTranscription } from '@/hooks/useTranscription';
import type { TranscriptTurn } from '@/lib/transcription/types';
import { useSpinAnalysis } from '@/lib/call/spin/useSpinAnalysis';
import type { SpinAnalysis } from '@/lib/call/spin/types';
import { resolveCustomerByPhone } from '@/lib/call-session/resolve-customer';
import { buildSessionPayload } from '@/lib/call-session/build-session-payload';
import { resolveCallParty, shouldAutoRecord, type ResolvedCallParty } from '@/lib/call-log/recording-policy';
import { logCallStart, logAnswered, logClosed, enrichCallLog, markRecorded, vincularFarmerCall, registrarQualidade } from '@/lib/call-log/record';
import { registrar } from '@/lib/call-log/aviso-falha';
import { statusFechamentoSaida, type DesfechoFalha } from '@/lib/call-log/desfecho';
import { trackLigacao } from '@/lib/call-log/telemetria';
import { isLensActive } from '@/lib/impersonation/lens-write-guard';
import { track } from '@/lib/analytics';
import { buscarIceServers, CacheIce } from '@/lib/call/ice-servidores';
import { RemoteAudioGlobal } from '@/components/call/RemoteAudioGlobal';
import {
  ControleToque, criarSomDeToque, criarTravaDeAba, notificarSistema, abaEstaVisivel, destravarAudio,
} from '@/lib/call/toque-entrante';
// O context OBJECT + hooks + types vivem no módulo LEVE webrtc-call-context.ts
// (sem jssip). Este .tsx é o Provider PESADO — só o ConditionalWebRTCProvider
// pode importá-lo (via dynamic import); consumidores usam o módulo leve.
// Guardrail: src/contexts/__tests__/webrtc-context-split.test.ts.
import {
  WebRTCCallContext,
  type WebRTCCallContextValue,
  type WebRTCCallState,
  type RamalInfo,
  type Interlocutor,
} from './webrtc-call-context';

// Estado da LIGAÇÃO. O registro do ramal NÃO entra aqui (Fase 4, C5): antes `registering` virava
// 'connecting' e a Central mostrava um card "Conectando…" sem ligação nenhuma; `register_failed`
// virava 'error'. O ramal tem estado próprio (`ramal`, evento 'ramal' do SipClient).
const SIP_TO_PUBLIC: Record<SipCallState, WebRTCCallState> = {
  idle: 'idle',
  registering: 'idle',
  registered: 'idle',
  register_failed: 'idle',
  calling: 'calling_destination',
  ringing: 'calling_destination',
  established: 'established',
  ending: 'established',
  ended: 'finished',
  failed: 'failed',
  // A6: desfechos classificados pelo SipClient. Cancelada pela própria vendedora = fim normal.
  busy: 'busy',
  noanswer: 'noanswer',
  canceled: 'finished',
};

const AVISO_REGISTRO_FALHOU = 'A conversa não foi salva no histórico. Registre pelo /farmer/calls e avise o gestor.';

/**
 * Falha ao gravar a conversa NUNCA fica só no console (design, anti-meta "erro engolido"): a vendedora
 * precisa saber na hora para registrar à mão, e o track mede a taxa de perda.
 */
function avisarRegistroFalhou(motivo: 'insert' | 'excecao', codigo: string, detalhe: unknown): void {
  console.error(`[WebRTCCallContext] persistCallSession ${motivo}:`, detalhe);
  toast.error(AVISO_REGISTRO_FALHOU);
  track('telefonia.registro_falhou', { motivo, codigo });
}

/**
 * Persiste a sessão de chamada em `farmer_calls` ao final.
 * Fire-and-forget: não interrompe o cleanup da chamada, mas a falha é visível (toast + track).
 * Definido fora do Provider pra não ser recriado a cada render.
 */
async function persistCallSession(opts: {
  startedAt: Date;
  endedAt: Date;
  turns: TranscriptTurn[];
  analyses: SpinAnalysis[];
  dialedPhone: string;
  atendimentoId: string | null;
  clienteOrigemId: string | null;
  /** Linha do call_log desta ligação: recebe o `farmer_call_id` do insert (A9). */
  sipCallId: string | null;
}): Promise<void> {
  try {
    const { data: { user } } = await supabase.auth.getUser();
    if (!user) return;

    const { customerUserId, phoneDialed } = await resolveCustomerByPhone(opts.dialedPhone, {
      clienteOrigemId: opts.clienteOrigemId,
    });

    // Reverse-link best-effort: grava atendimento_id em farmer_calls quando disponível.
    // O link primário confiável é sales_orders.atendimento_id — este é auxiliar (só existe
    // quando a ligação gravada tem conteúdo — fim pelo endCall OU pelo lado remoto; sem transcrição
    // não gera linha).
    const payload = buildSessionPayload({
      farmerId: user.id,
      customerUserId,
      phoneDialed,
      callBackend: 'webrtc',
      startedAt: opts.startedAt,
      endedAt: opts.endedAt,
      turns: opts.turns,
      analyses: opts.analyses,
      atendimentoId: opts.atendimentoId,
    });

    const { data: inserted, error } = await supabase.from('farmer_calls').insert(payload).select('id').single();
    if (error || !inserted) {
      avisarRegistroFalhou('insert', error?.code || 'sem_linha', error);
      return;
    }

    // A9: a linha do call_log aponta para ESTA sessão (o histórico sabe de qual ligação veio a conversa).
    if (opts.sipCallId) void registrar(vincularFarmerCall(opts.sipCallId, inserted.id));

    // Extração pós-call dos 4 sinais (não bloqueia o término da ligação). Só dispara
    // quando há call + cliente resolvido + farmer; se falhar, a varredura cron reprocessa.
    if (customerUserId && user.id) {
      void supabase.functions.invoke('extrair-sinais-ligacao', {
        body: { callId: inserted.id, transcript: payload.transcript, customerUserId, farmerId: user.id },
      }).catch((e) => console.error('[WebRTCCallContext] dispatch extração falhou (varredura pega depois):', e));
    }
  } catch (err) {
    avisarRegistroFalhou('excecao', err instanceof Error ? err.name : 'desconhecido', err);
  }
}

interface ProviderProps {
  children: ReactNode;
}

export function WebRTCCallProvider({ children }: ProviderProps) {
  const [callState, setCallState] = useState<WebRTCCallState>('idle');
  const [callDuration, setCallDuration] = useState(0);
  const [localStream, setLocalStream] = useState<MediaStream | null>(null);
  const [remoteStream, setRemoteStream] = useState<MediaStream | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [isMuted, setIsMuted] = useState(false);
  const [prerollPlaying, setPrerollPlaying] = useState(false);
  // LGPD: a transcrição só liga DEPOIS do fim do aviso (antes ligava em 'established', junto com ele).
  const [avisoConcluido, setAvisoConcluido] = useState(false);
  const [prerollEndsAt, setPrerollEndsAt] = useState<number | null>(null);
  const [vendorMicStream, setVendorMicStream] = useState<MediaStream | null>(null);
  // Ownership de UI: qual <WebRTCDialer> iniciou a chamada atual (ver type).
  const [callOwnerId, setCallOwnerId] = useState<string | null>(null);
  // PR-INBOUND-CALLS
  const [incomingCall, setIncomingCall] = useState<IncomingCallInfo | null>(null);
  // Onda 1 / Fase 1 — contexto da ligação ATIVA exposto pro HUD global.
  const [currentParty, setCurrentParty] = useState<ResolvedCallParty | null>(null);
  const [currentAtendimentoId, setCurrentAtendimentoId] = useState<string | null>(null);
  const [callDirection, setCallDirection] = useState<'inbound' | 'outbound' | null>(null);
  const [interlocutor, setInterlocutor] = useState<Interlocutor | null>(null);
  // E6: não é limpo no fim (ao contrário do interlocutor) — o card encerrado precisa dele.
  const [sipCallIdUltima, setSipCallIdUltima] = useState<string | null>(null);
  const [ramal, setRamal] = useState<RamalInfo>({ status: 'conectando', proximaTentativaEm: null });

  const clientRef = useRef<SipClient | null>(null);
  // Fase 7 (F3): credencial TURN da edge `telefonia-turn-creds`. A busca é LEITURA (quem guarda a
  // lente é makeCall/acceptIncoming) e NUNCA bloqueia a ligação: falhou ou demorou → STUN padrão.
  // `invoke` direto (não `invokeFunction`): a edge dormente responde 503 e não pode encher o Sentry.
  const turnAvisadoRef = useRef(false);
  const cacheIceRef = useRef<CacheIce | null>(null);
  const cacheIce = useCallback((): CacheIce => {
    cacheIceRef.current ??= new CacheIce(
      () => buscarIceServers((signal) => supabase.functions.invoke('telefonia-turn-creds', { body: {}, signal })),
      (codigo) => {
        // Uma vez por página: a edge dormente falharia a cada ligação e a cada volta à aba.
        if (turnAvisadoRef.current) return;
        turnAvisadoRef.current = true;
        track('telefonia.turn_indisponivel', { codigo });
      },
    );
    return cacheIceRef.current;
  }, []);
  /** Garante a credencial (≤ TIMEOUT_BUSCA_MS) e a entrega ao SipClient para a PRÓXIMA ligação. */
  const prepararIce = useCallback(async (): Promise<void> => {
    try {
      const lista = await cacheIce().garantir(Date.now());
      clientRef.current?.definirIceServers(lista);
    } catch {
      // nunca bloqueia: sem lista nova, o SipClient segue com a que tinha (ou o STUN)
    }
  }, [cacheIce]);
  const durationTimerRef = useRef<number | null>(null);
  const callerIdRef = useRef<string | null>(null);
  const rawMicRef = useRef<MediaStream | null>(null);
  const prerollCloseRef = useRef<(() => void) | null>(null);
  const prerollPlayRef = useRef<(() => void) | null>(null);
  const prerollDurationRef = useRef<number | null>(null);
  const prerollFinishTimerRef = useRef<number | null>(null);
  // Default pro MP3 servido em public/ — o aviso LGPD NÃO pode depender de uma env
  // estar setada no build (não estava em produção → o pre-roll era pulado e a gravação
  // saía sem aviso). A env fica como override opcional (CDN/arquivo custom).
  const prerollUrl =
    (import.meta.env.VITE_NVOIP_SIP_PREROLL_URL as string | undefined) ||
    '/preroll/aviso-gravacao-lgpd.mp3';

  // PR4 — Refs pra persistência da sessão de chamada
  const analysisHistoryRef = useRef<SpinAnalysis[]>([]);
  // Telefonia — call_log do outbound + gate de gravação
  const dialedSipCallIdRef = useRef<string | null>(null);
  const recordingRef = useRef<boolean>(false);
  // userId capturado no init — evita await de getUser no caminho quente do inbound
  // (reduz a janela em que um incomingClosed rápido correria na frente do insert).
  const currentUserIdRef = useRef<string | null>(null);

  /**
   * G2 (Fase 6): grava a última amostra de qualidade da ligação ATENDIDA. Sem amostra (ligação mais
   * curta que o intervalo) não grava nada: ausente fica ausente. Falha não toasta (é diagnóstico):
   * vai para a telemetria, sem telefone nem nome. Lê só refs → identidade estável.
   */
  const gravarQualidade = useCallback((sid: string) => {
    const qualidade = clientRef.current?.getQualidade() ?? null;
    const uid = currentUserIdRef.current;
    if (!qualidade || !uid) return;
    void registrarQualidade(uid, sid, qualidade).then((r) => {
      if (!r.ok && r.codigo !== 'lente') track('telefonia.qualidade_falhou', { codigo: r.codigo });
    });
  }, []);
  // Ref atualizado por effect pra evitar problema de hoisting com transcription
  // (transcription é declarado depois dos useCallbacks). C7: o fim lê os turnos pelo `finalizar`.
  const finalizarTranscricaoRef = useRef<(sessao: string | null) => Promise<TranscriptTurn[]>>(
    () => Promise.resolve([]),
  );
  // Onda 1 / Fase 1 — guards do contexto da ligação:
  const callGenerationRef = useRef(0);                          // guard de async-race (resolução tardia de party descartada)
  const startingCallRef = useRef(false);                        // start-mutex (anti-concorrência de makeCall/accept)
  // Sessão de gravação em aberto: nasce no makeCall/acceptIncoming e é consumida UMA vez — pelo
  // endCall ou pelo fim remoto (consumirSessao). Carrega o PRÓPRIO telefone/atendimento — o fim de
  // uma ligação não lê estado global que a seguinte já sobrescreveu. `estabelecida` só vira true quando a
  // ligação conecta: antes disso não existe conversa DESTA sessão — os turns no ref podem ser da
  // ligação anterior (o useTranscription só os zera ao conectar).
  const sessaoRef = useRef<{
    startedAt: Date;
    phone: string;
    atendimentoId: string | null;
    estabelecida: boolean;
    /** Ficha de onde a ligação saiu (só na feita) — candidato a dono no persist. */
    clienteOrigemId: string | null;
    /** Linha do call_log desta sessão: `recorded` só vira true quando houve conteúdo transcrito. */
    sipCallId: string | null;
  } | null>(null);
  const callStateRef = useRef<WebRTCCallState>('idle');         // espelho p/ o makeCall (callback estável) ler o estado
  const incomingPartyRef = useRef<{ sipCallId: string; party: ResolvedCallParty } | null>(null);
  // A5: insert do toque da entrante EM VOO, por sipCallId. O fim (perdida, recusada, atendida) espera
  // por ele: antes o UPDATE do fim podia chegar primeiro, achar 0 linhas, e o insert criava depois
  // uma linha 'ringing' que ninguém fechava (o backstop a marcava 'failed' — a perdida sumia).
  const insercaoEntranteRef = useRef(new Map<string, Promise<void>>());
  const aposInsercaoEntrante = useCallback(async (sipCallId: string) => {
    await insercaoEntranteRef.current.get(sipCallId);
  }, []);
  // Espelho do slot da entrante para callbacks/awaits (C3): o atender reconfere depois de cada await.
  const incomingCallRef = useRef<IncomingCallInfo | null>(null);
  const definirEntrante = useCallback((info: IncomingCallInfo | null) => {
    incomingCallRef.current = info;
    setIncomingCall(info);
  }, []);

  // F1 + C11: toque e notificação da entrante (uma aba só, nunca na lente). Um controle por Provider.
  const toqueRef = useRef<ControleToque | null>(null);
  if (!toqueRef.current) {
    toqueRef.current = new ControleToque({
      som: criarSomDeToque(),
      trava: criarTravaDeAba(),
      notificar: notificarSistema,
      lenteAtiva: isLensActive,
      abaVisivel: abaEstaVisivel,
    });
  }
  // Toca enquanto houver entrante no slot: sair do slot (atendeu, recusou, desistiu) para o toque.
  useEffect(() => {
    const toque = toqueRef.current;
    if (!toque) return;
    if (incomingCall) {
      void toque.iniciar({
        sipCallId: incomingCall.sipCallId,
        rotulo: incomingCall.displayName ?? formatBrPhone(incomingCall.phone),
      });
    } else {
      toque.parar();
    }
  }, [incomingCall]);
  useEffect(() => () => toqueRef.current?.parar(), []);
  // Autoplay: o 1º gesto da sessão destrava o áudio — sem ele a aba recarregada toca muda.
  useEffect(() => {
    const destravar = () => destravarAudio();
    window.addEventListener('pointerdown', destravar, { once: true });
    window.addEventListener('keydown', destravar, { once: true });
    return () => {
      window.removeEventListener('pointerdown', destravar);
      window.removeEventListener('keydown', destravar);
    };
  }, []);

  useEffect(() => {
    let cancelled = false;
    (async () => {
      try {
        const creds = await invokeFunction<{
          wsUri: string; sipDomain: string; username: string; password: string; callerId?: string | null;
        }>('nvoip-sip-creds', {});
        if (cancelled) return;

        callerIdRef.current = creds.callerId ?? null;
        const { data: { user: initUser } } = await supabase.auth.getUser();
        if (cancelled) return;
        currentUserIdRef.current = initUser?.id ?? null;
        const client = new SipClient(creds);
        clientRef.current = client;

        client.on('stateChange', (s) => setCallState(SIP_TO_PUBLIC[s]));
        client.on('localStream', (s) => setLocalStream(s));
        client.on('remoteStream', (s) => setRemoteStream(s));
        client.on('ramal', ({ status, proximaTentativaEm }) => setRamal({ status, proximaTentativaEm }));
        // PR-INBOUND-CALLS: emite quando chamada entra
        client.on('incomingCall', async (info) => {
          definirEntrante(info);
          // Fase 7: a credencial já fica pronta enquanto toca (o atender ainda a garante de novo).
          void prepararIce();
          const uid = currentUserIdRef.current;
          if (!uid) return;
          // Insere ASAP (sem BINA); o fim espera esta promessa (A5) — nunca corre na frente dela.
          const insercao = registrar(logCallStart({
            farmerId: uid,
            direction: 'inbound',
            provider: 'nvoip_sip',
            phoneRaw: info.phone,
            party: { kind: 'desconhecido', customerUserId: null, matchConfidence: 'none', phoneNormalized: normalizeBrPhone(info.phone) },
            recorded: false,
            sipCallId: info.sipCallId,
          }));
          insercaoEntranteRef.current.set(info.sipCallId, insercao);
          await insercao;
          // Enriquece com BINA (query mais lenta) — não bloqueia o ring.
          const party = await resolveCallParty(info.phone);
          // Guarda o party do ring por sipCallId pro acceptIncoming reusar sem
          // re-resolver (se o accept chegar depois do lookup terminar).
          incomingPartyRef.current = { sipCallId: info.sipCallId, party };
          if (party.customerUserId) {
            await registrar(enrichCallLog(info.sipCallId, party, false));
          }
        });
        // PR-INBOUND-CALLS: fecha a linha do call_log (atendida/perdida)
        client.on('incomingClosed', async ({ sipCallId, answered, durationSeconds }) => {
          // C3: o cliente desistiu no toque → o modal some (antes ficava aberto e "Atender" lançava ou
          // pegava OUTRA sessão). Só o slot DESTA entrante; uma nova que já tomou o lugar fica.
          if (!answered && incomingCallRef.current?.sipCallId === sipCallId) {
            const quem = incomingCallRef.current.displayName ?? formatBrPhone(incomingCallRef.current.phone);
            definirEntrante(null);
            if (incomingPartyRef.current?.sipCallId === sipCallId) incomingPartyRef.current = null;
            toast.info('Chamada perdida', { description: `${quem} desligou antes de você atender.` });
          }
          await aposInsercaoEntrante(sipCallId);
          insercaoEntranteRef.current.delete(sipCallId);
          // Recebida atendida pela vendedora = 'ended' (aqui não há caixa postal: quem atendeu foi ela).
          await registrar(logClosed(sipCallId, { status: answered ? 'ended' : 'missed', durationSeconds }));
          if (answered) gravarQualidade(sipCallId);
        });
        client.on('error', (e) => {
          setError(e.message);
          toast.error('Problema na ligação', { description: e.message });
        });

        // Fase 7: ICE sem caminho de mídia (UDP bloqueado, NAT simétrico) — `turn` diz se havia relay.
        client.on('iceFalhou', (info) => track('telefonia.ice_falhou', info));

        client.connect();
        // Fase 7: busca a credencial TURN em paralelo ao registro — nunca o segura.
        void prepararIce();
      } catch (err) {
        if (cancelled) return;
        const msg = err instanceof Error ? err.message : 'Falha ao inicializar WebRTC';
        setError(msg);
        setCallState('error');
        setRamal({ status: 'sem_ramal', proximaTentativaEm: null });
      }
    })();

    return () => {
      cancelled = true;
      if (durationTimerRef.current) clearInterval(durationTimerRef.current);
      cleanupAudioResources();
      clientRef.current?.disconnect();
    };
  }, [definirEntrante, aposInsercaoEntrante, gravarQualidade, prepararIce]);

  // Fase 7: aba que volta ao primeiro plano renova a credencial antes da próxima ligação.
  useEffect(() => {
    const aoVoltar = () => {
      if (document.visibilityState === 'visible') void prepararIce();
    };
    document.addEventListener('visibilitychange', aoVoltar);
    return () => document.removeEventListener('visibilitychange', aoVoltar);
  }, [prepararIce]);

  useEffect(() => {
    if (callState === 'established' && !durationTimerRef.current) {
      durationTimerRef.current = window.setInterval(() => {
        setCallDuration((d) => d + 1);
      }, 1000);
      // Telefonia — marca a linha outbound como 'answered' assim que conecta. Sem isso a
      // linha fica 'ringing' a chamada inteira e o cron backstop (90s) marca uma chamada
      // VIVA como 'failed'. logAnswered é idempotente (WHERE status='ringing') e o cron só
      // toca em 'ringing' → não falha chamada ativa. O fechamento terminal ainda seta 'ended'.
      if (dialedSipCallIdRef.current) {
        void registrar(logAnswered(dialedSipCallIdRef.current));
        trackLigacao('atendida', { direcao: 'outbound', sessao: dialedSipCallIdRef.current });
      }
    } else if (callState !== 'established' && durationTimerRef.current) {
      clearInterval(durationTimerRef.current);
      durationTimerRef.current = null;
    }
  }, [callState]);

  /**
   * Persiste a sessão em farmer_calls — no máximo UMA vez por sessão, venha o fim de onde vier.
   * Antes só o botão "Encerrar" persistia: a ligação que o CLIENTE encerrava (o caso comum) sumia do
   * histórico e o cliente seguia "nunca contatado". Regras: sessão que conectou (`estabelecida`),
   * gravada, e com conteúdo. Lê só refs → identidade estável.
   *
   * C7: os turnos vêm do `finalizar` da transcrição — DEPOIS da descarga do motor (o último trecho de
   * áudio e os finais que o Deepgram devolve depois do fim). Tudo que a ligação seguinte pode
   * sobrescrever (sessão, gravação, relógio, análises) é capturado ANTES do await.
   */
  const consumirSessao = useCallback(() => {
    const sessao = sessaoRef.current;
    if (!sessao) return;
    sessaoRef.current = null;
    if (!sessao.estabelecida || !recordingRef.current) return;
    const analyses = [...analysisHistoryRef.current];
    // A8: a duração do farmer_calls usa a MESMA âncora do call_log — o accept (relógio do SipClient),
    // não o makeCall. Sessão estabelecida sempre tem accept; o fallback só cobre um cliente ausente.
    const conversa = clientRef.current?.getConversa();
    const inicioMs = conversa?.inicioMs ?? sessao.startedAt.getTime();
    const fimMs = conversa?.fimMs ?? Date.now();
    void finalizarTranscricaoRef.current(sessao.atendimentoId).then((turns) => {
      if (turns.length === 0 && analyses.length === 0) return;
      // `recorded` = HOUVE conteúdo capturado (não "o aviso tocou"): só aqui, depois do guard acima.
      if (sessao.sipCallId) void registrar(markRecorded(sessao.sipCallId));
      void persistCallSession({
        startedAt: new Date(inicioMs),
        endedAt: new Date(fimMs),
        turns,
        analyses,
        dialedPhone: sessao.phone,
        atendimentoId: sessao.atendimentoId,
        clienteOrigemId: sessao.clienteOrigemId,
        sipCallId: sessao.sipCallId,
      });
    });
  }, []);

  useEffect(() => {
    callStateRef.current = callState;
    if (callState === 'established' && sessaoRef.current) sessaoRef.current.estabelecida = true;
  }, [callState]);

  /**
   * Fecha a linha da ligação FEITA com o status verdadeiro (A6/A10): uma decisão só, para o endCall e
   * para o fim remoto. `falha` = causa classificada do JsSIP (null quando a vendedora desligou).
   * Lê só refs → identidade estável.
   */
  const fecharSaida = useCallback((sid: string, falha: DesfechoFalha | null, causa: string) => {
    const conversa = clientRef.current?.getConversa();
    const aceita = conversa?.aceita ?? false;
    const duracaoSegundos = conversa?.duracaoSegundos ?? null;
    const status = statusFechamentoSaida({ aceita, duracaoSegundos, falha });
    if (status === 'ended') void registrar(logAnswered(sid));
    // duration_seconds é NOT NULL (default 0): sem accept não há conversa → 0, como antes.
    void registrar(logClosed(sid, { status, durationSeconds: duracaoSegundos ?? 0 }));
    if (status === 'ended') gravarQualidade(sid);
    trackLigacao('encerrada', { direcao: 'outbound', sessao: sid, duracaoSeg: duracaoSegundos ?? 0, causa: `${causa}:${status}` });
  }, [gravarQualidade]);

  // Telefonia — fecha o call_log do outbound quando a chamada termina por QUALQUER via
  // (no-answer, busy, failed, error ou remote hangup), não só pelo botão "Encerrar" (endCall).
  // Sem isso, linhas outbound ficavam presas em 'ringing' pra sempre (o cron backstop só varria inbound).
  // Não duplica vs endCall: endCall já zera dialedSipCallIdRef.current antes do hangUp(), então
  // quando o hangUp dispara o stateChange terminal o guard abaixo vira no-op. E logClosed é
  // monotônico (só fecha ringing/answered — A5). Inbound não passa por aqui (dialedSipCallIdRef fica null).
  useEffect(() => {
    const TERMINAL: WebRTCCallState[] = ['finished', 'noanswer', 'busy', 'failed', 'error'];
    if (!TERMINAL.includes(callState)) return;
    // LGPD: libera mic/preroll também quando o fim veio do lado REMOTO (BYE do
    // cliente, falha) — sem isso o rawMic ficava capturado (red dot aceso) até a
    // próxima ação do vendedor. Idempotente com o cleanup do endCall.
    cleanupAudioResources();
    // Onda 1 / Fase 1 — fim da ligação: limpa o contexto exposto pro HUD e
    // invalida qualquer resolução de party em voo (gen++). Reseta o mutex como
    // backstop (se algum caminho de saída do makeCall não chegou no finally).
    callGenerationRef.current += 1;
    startingCallRef.current = false;
    setCurrentParty(null);
    setCurrentAtendimentoId(null);
    setCallDirection(null);
    setInterlocutor(null);
    setRemoteStream(null);
    incomingPartyRef.current = null;
    if (dialedSipCallIdRef.current) {
      const sid = dialedSipCallIdRef.current;
      dialedSipCallIdRef.current = null;
      fecharSaida(sid, clientRef.current?.getUltimaFalha() ?? null, callState);
      // A6: ocupado/sem resposta é desfecho, não erro — aviso informativo em pt-BR (o 'failed' já
      // chegou como erro pelo SipClient).
      const falha = clientRef.current?.getUltimaFalha();
      if (falha?.mensagem && falha.estado !== 'failed') toast.info(falha.mensagem);
    }
  }, [callState, fecharSaida]);

  /**
   * Timing fix: dispara o pre-roll APENAS quando o cliente atende ('established').
   * Se chamássemos play() em makeCall (antes do INVITE), o áudio tocaria durante
   * a fase de ringing — quando RTP ainda não flui — e o cliente perderia o aviso.
   * O play() é idempotente, então re-renders durante 'established' não duplicam.
   */
  useEffect(() => {
    if (callState !== 'established') return;
    if (prerollPlayRef.current) {
      prerollPlayRef.current();
      prerollPlayRef.current = null;

      const duration = prerollDurationRef.current;
      if (duration && duration > 0) {
        setPrerollPlaying(true);
        setPrerollEndsAt(Date.now() + duration * 1000);

        // Fim do aviso: encerra o feedback E libera a transcrição (nunca antes).
        prerollFinishTimerRef.current = window.setTimeout(() => {
          setPrerollPlaying(false);
          setPrerollEndsAt(null);
          setAvisoConcluido(true);
          prerollFinishTimerRef.current = null;
        }, duration * 1000);
      } else {
        setAvisoConcluido(true);
      }
    } else if (!prerollFinishTimerRef.current) {
      // Sem aviso nesta ligação (sem gravação, ou sem MP3 configurado): nada a esperar.
      setAvisoConcluido(true);
    }
  }, [callState]);

  function cleanupAudioResources() {
    setVendorMicStream(null);
    setAvisoConcluido(false);
    if (prerollFinishTimerRef.current) {
      clearTimeout(prerollFinishTimerRef.current);
      prerollFinishTimerRef.current = null;
    }
    setPrerollPlaying(false);
    setPrerollEndsAt(null);
    prerollDurationRef.current = null;
    prerollPlayRef.current = null;
    if (prerollCloseRef.current) {
      try { prerollCloseRef.current(); } catch { /* noop */ }
      prerollCloseRef.current = null;
    }
    if (rawMicRef.current) {
      for (const track of rawMicRef.current.getTracks()) {
        track.stop();
      }
      rawMicRef.current = null;
    }
  }

  // C9: devolve se o INVITE saiu — o formulário Farmer não pode operar sobre ligação que não começou.
  const makeCall = useCallback(async (
    phoneNumber: string,
    opts?: { forceRecord?: boolean; clienteOrigemId?: string | null },
  ): Promise<boolean> => {
    if (isLensActive()) {
      toast.error('Ligação indisponível na lente (somente leitura). Saia da lente para ligar.');
      return false;
    }
    // Start-mutex: serializa makeCall concorrente (a sessão SIP é única/global).
    // Sem isso, duplo-toque/race abriria 2 INVITEs e o atendimento minted ficaria
    // inconsistente. Nota: acceptIncoming NÃO usa este mutex (atende chamada já
    // existente, não abre novo INVITE). Auto-limpo no finally em TODOS os caminhos.
    if (startingCallRef.current) {
      toast.error('Já há uma chamada sendo iniciada.');
      return false;
    }
    // Uma ligação por vez: o mutex acima só cobre a INICIALIZAÇÃO. Com uma ligação em curso (a agenda
    // deixa clicar "Ligar" nela), a nova sobrescreveria a sessão, e o fim da antiga persistiria a
    // conversa dela no telefone/atendimento da nova (revisão adversária, 2026-10-10). Entrante não
    // precisa disto: o SipClient já recusa com 486 Busy quando há sessão ativa.
    if (['calling_origin', 'calling_destination', 'established'].includes(callStateRef.current)) {
      toast.error('Encerre a ligação atual antes de iniciar outra.');
      return false;
    }
    // C4 (trava única): entrante tocando → atender ou recusar primeiro.
    if (incomingCallRef.current) {
      toast.error('Atenda ou recuse a chamada recebida antes de ligar.');
      return false;
    }
    startingCallRef.current = true;
    // Enquanto a saída se prepara (resolver, microfone, aviso) o SipClient ainda não tem sessão:
    // a reserva faz uma entrante nesse intervalo receber 486, como com ligação em curso.
    clientRef.current?.reservarSlot(true);
    try {
      setError(null);
      setCallDuration(0);

      const normalized = normalizeBrPhone(phoneNumber);
      if (normalized.length < 10) {
        const msg = 'Telefone inválido. É necessário DDD + número.';
        setError(msg);
        toast.error('Erro', { description: msg });
        return false;
      }

      if (!clientRef.current) {
        setError('WebRTC não inicializado');
        return false;
      }

      const sipCallId = crypto.randomUUID();
      const funil = { direcao: 'outbound' as const, sessao: sipCallId };
      trackLigacao('tentativa', { ...funil, origem: opts?.clienteOrigemId ? 'cliente' : 'discador' });

      // Ramal fora ANTES de cunhar atendimento e de gravar call_log: antes a linha nascia
      // 'ringing' e o SipClient.makeCall lançava "not registered" em inglês, deixando-a presa.
      if (!clientRef.current.isRegistered()) {
        trackLigacao('registro_ausente', funil);
        const msg = 'Ramal desconectado. Aguarde reconectar ou recarregue a página.';
        setError(msg);
        toast.error(msg);
        return false;
      }

      // Cunha o atendimento + direção SÓ depois das validações de telefone/clientRef/ramal
      // (telefone inválido não deve gerar atendimento). gen é capturado ANTES do
      // await de resolveCallParty → uma resolução tardia de geração antiga é descartada.
      const gen = ++callGenerationRef.current;
      const atendimentoId = crypto.randomUUID();
      setCurrentAtendimentoId(atendimentoId);
      setCallDirection('outbound');
      setInterlocutor({ direcao: 'outbound', phone: normalized, nome: null });
      const desfazerAtendimento = () => {
        callGenerationRef.current += 1;
        setCurrentAtendimentoId(null);
        setCallDirection(null);
        setInterlocutor(null);
        setCurrentParty(null);
      };

      // Telefonia — resolve quem é o número e decide se grava. `forceRecord` explícito
      // (switch da Central) MANDA nos dois sentidos: false = cliente pediu para não gravar,
      // mesmo sendo cliente conhecido. Ausente → regra automática (cliente/fornecedor grava).
      const { data: { user } } = await supabase.auth.getUser();
      const clienteOrigemId = opts?.clienteOrigemId ?? null;
      const party = await resolveCallParty(phoneNumber, { clienteOrigemId });
      if (callGenerationRef.current === gen) setCurrentParty(party);
      const record = opts?.forceRecord ?? shouldAutoRecord(party.kind);
      recordingRef.current = record;
      if (opts?.forceRecord === false) trackLigacao('gravacao_desligada', funil);

      cleanupAudioResources();

      // Microfone ANTES do call_log: permissão negada não pode deixar linha 'ringing'.
      let rawMic: MediaStream;
      try {
        rawMic = await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
      } catch (err) {
        const negado = err instanceof Error && (err.name === 'NotAllowedError' || err.name === 'SecurityError');
        trackLigacao(negado ? 'mic_negado' : 'falhou', { ...funil, causa: negado ? undefined : 'microfone' });
        const msg = negado ? 'Permita o microfone para ligar.' : 'Não consegui abrir o microfone.';
        setError(msg);
        toast.error(msg);
        desfazerAtendimento();
        return false;
      }
      rawMicRef.current = rawMic;

      dialedSipCallIdRef.current = sipCallId;
      setSipCallIdUltima(sipCallId);
      if (user) {
        await registrar(logCallStart({
          farmerId: user.id,
          direction: 'outbound',
          provider: 'nvoip_sip',
          phoneRaw: phoneNumber,
          party,
          // Nasce false: `recorded` só vira true no fim, se houve transcrição (consumirSessao).
          recorded: false,
          sipCallId,
          callerIdUsed: callerIdRef.current,
        }));
      }

      // PR4 — Reset refs de sessão antes de iniciar nova chamada
      analysisHistoryRef.current = [];
      sessaoRef.current = { startedAt: new Date(), phone: normalized, atendimentoId, estabelecida: false, clienteOrigemId, sipCallId };

      try {
        // Fase 7: credencial TURN em paralelo ao preroll; teto de 1,5 s, nunca lança.
        const iceProntos = prepararIce();
        let streamForCall: MediaStream = rawMic;
        if (record) {
          // Gravação ON: expõe vendorMicStream (liga transcrição) + mixa preroll LGPD.
          setVendorMicStream(rawMic);
          if (prerollUrl) {
            const mix = await mixPrerollWithMic(prerollUrl, rawMic);
            streamForCall = mix.stream;
            // play() é disparado pelo useEffect ao detectar callState === 'established'
            prerollPlayRef.current = mix.play;
            prerollCloseRef.current = mix.close;
            prerollDurationRef.current = mix.durationSeconds;
          }
        }
        // Gravação OFF (switch desligado, ou número avulso sem regra): liga direto com o
        // mic cru — sem preroll, sem transcrição (vendorMicStream fica null → useTranscription
        // não inicia), sem prerollPlaying. Áudio bidirecional segue funcionando.

        await iceProntos;
        clientRef.current.makeCall(normalized, streamForCall);
        trackLigacao('invite', funil);
        toast.success('📞 Chamada iniciada', { description: `Ligando para ${formatBrPhone(normalized)}...` });
        return true;
      } catch (err) {
        // A linha já existe: fecha como 'failed' aqui (o efeito terminal não roda — o estado
        // SIP nunca saiu de 'registered'). Sem isso ela ficava 'ringing' para sempre.
        console.error('[WebRTCCallContext] makeCall', err);
        trackLigacao('falhou', { ...funil, causa: 'invite' });
        if (dialedSipCallIdRef.current === sipCallId) {
          dialedSipCallIdRef.current = null;
          void registrar(logClosed(sipCallId, { status: 'failed', durationSeconds: 0 }));
        }
        sessaoRef.current = null;
        const msg = 'Não consegui iniciar a ligação. Tente de novo em instantes.';
        setError(msg);
        cleanupAudioResources();
        desfazerAtendimento();
        toast.error(msg);
        return false;
      }
    } finally {
      startingCallRef.current = false;
      clientRef.current?.reservarSlot(false);
    }
  }, [prerollUrl, prepararIce]);

  const endCall = useCallback(async () => {
    // Persiste (fire-and-forget) e CONSOME a sessão antes do hangUp: o stateChange terminal que ele
    // dispara encontra a sessão nula e não grava de novo. Lê refs — refs/state ainda válidos aqui.
    // A8: marca o fim ANTES de consumir — farmer_calls e call_log leem o mesmo instante.
    clientRef.current?.fecharRelogio();
    consumirSessao();
    const sid = dialedSipCallIdRef.current;
    dialedSipCallIdRef.current = null;

    clientRef.current?.hangUp();
    cleanupAudioResources();
    setIsMuted(false);
    toast.success('Chamada encerrada');

    // call_log: a vendedora desligou — atendida (A10) → ended; aceita e curta → missed; antes do
    // accept → canceled (antes virava 'missed', como se o cliente não tivesse atendido).
    if (sid) fecharSaida(sid, null, 'vendedora');
  }, [consumirSessao, fecharSaida]);

  const toggleMute = useCallback(() => {
    if (isLensActive()) {
      toast.error('Mudo indisponível na lente (somente leitura).');
      return;
    }
    if (!clientRef.current) return;
    const mutar = !clientRef.current.isMuted();
    if (mutar) clientRef.current.mute();
    else clientRef.current.unmute();
    // O SIP muta o stream MIXADO; o canal "vendedor" da transcrição lê o mic CRU. Sem isto, o mudo
    // silenciava a ligação e seguia transcrevendo o que a vendedora dizia "em off" (LGPD, Tarefa 2.3).
    rawMicRef.current?.getTracks().forEach((t) => { t.enabled = !mutar; });
    setIsMuted(mutar);
  }, []);

  // SPIKE (flag telefoniaTransferSpike): dispara transferência da chamada ativa.
  // Guard de lente igual ao makeCall (mutação SIP fura o write-guard do client → gateia na fonte).
  const spikeTransfer = useCallback((extension: string, method: 'dtmf' | 'refer') => {
    if (isLensActive()) {
      toast.error('Transferência indisponível na lente (somente leitura).');
      return;
    }
    if (!clientRef.current) return;
    if (method === 'dtmf') clientRef.current.transferViaDtmf(extension);
    else clientRef.current.transferViaRefer(extension);
  }, []);

  /** Corpo do acceptIncoming, já sob a trava única. */
  const atenderEntrante = useCallback(async (incomingCall: IncomingCallInfo, opts?: { forceRecord?: boolean }) => {
    if (!clientRef.current) return;
    // C3: depois de cada await o cliente pode ter desistido — nunca atender uma entrante que já se foi.
    const sipId = incomingCall.sipCallId;
    const aindaTocando = () => incomingCallRef.current?.sipCallId === sipId;

    // Onda 1 / Fase 1 — cunha o atendimento + direção (inbound) e resolve o party.
    const gen = ++callGenerationRef.current;
    const atendimentoId = crypto.randomUUID();
    setCurrentAtendimentoId(atendimentoId);
    setCallDirection('inbound');
    // C6: o card da Central mostra quem LIGOU (antes ficava o último número discado na página).
    setInterlocutor({ direcao: 'inbound', phone: incomingCall.phone, nome: incomingCall.displayName ?? null });
    const funil = { direcao: 'inbound' as const, sessao: sipId };

    // Quem ligou DECIDE se grava (plano 2026-12-11, Tarefa 2.1): antes a entrante atendida gravava
    // e transcrevia SEMPRE, inclusive desconhecido. Reusa o party do toque; se o toque ainda não
    // resolveu (atendimento rápido), espera a resolução — falha dela vale como desconhecido.
    const ringParty = incomingPartyRef.current?.sipCallId === sipId ? incomingPartyRef.current.party : null;
    let party: ResolvedCallParty;
    if (ringParty) {
      party = ringParty;
    } else {
      try {
        party = await resolveCallParty(incomingCall.phone);
      } catch {
        party = { kind: 'desconhecido', customerUserId: null, matchConfidence: 'none', phoneNormalized: normalizeBrPhone(incomingCall.phone) };
      }
    }
    if (callGenerationRef.current === gen) setCurrentParty(party);
    const record = opts?.forceRecord ?? shouldAutoRecord(party.kind);
    if (opts?.forceRecord === false) trackLigacao('gravacao_desligada', funil);

    // Reset refs de sessão (mesma lógica do makeCall pro persist funcionar)
    analysisHistoryRef.current = [];
    sessaoRef.current = { startedAt: new Date(), phone: incomingCall.phone, atendimentoId, estabelecida: false, clienteOrigemId: null, sipCallId: sipId };
    setSipCallIdUltima(sipId);
    // dialedSipCallIdRef fica null: o fechamento da call_log do inbound é feito pelo
    // listener 'incomingClosed' (SipClient), não pelo endCall.
    recordingRef.current = record;
    dialedSipCallIdRef.current = null;

    cleanupAudioResources();

    const desistiu = () => {
      trackLigacao('falhou', { ...funil, causa: 'desistiu' });
      sessaoRef.current = null;
      cleanupAudioResources();
      callGenerationRef.current += 1;
      setCurrentAtendimentoId(null);
      setCallDirection(null);
      setInterlocutor(null);
      setCurrentParty(null);
      // Sem toast aqui: o incomingClosed que limpou o slot já avisou "Chamada perdida".
    };
    if (!aindaTocando()) { desistiu(); return; }

    try {
      // Fase 7: credencial TURN em paralelo ao microfone; teto de 1,5 s, nunca lança.
      const iceProntos = prepararIce();
      const rawMic = await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
      rawMicRef.current = rawMic;

      let streamForCall: MediaStream = rawMic;
      if (record) {
        // Gravação ON: liga a transcrição (vendorMicStream) e mixa o aviso LGPD.
        setVendorMicStream(rawMic);
        if (prerollUrl) {
          const mix = await mixPrerollWithMic(prerollUrl, rawMic);
          streamForCall = mix.stream;
          prerollPlayRef.current = mix.play;
          prerollCloseRef.current = mix.close;
          prerollDurationRef.current = mix.durationSeconds;
        }
      }

      await iceProntos;
      if (!aindaTocando() || !clientRef.current) { desistiu(); return; }
      clientRef.current.acceptIncoming(streamForCall, sipId);
      trackLigacao('atendida', funil);
      // call_log: marca answered (idempotente — só atualiza se ainda 'ringing'). `recorded` só no
      // fim, se houver transcrição (consumirSessao).
      if (sipId) {
        await aposInsercaoEntrante(sipId);
        await registrar(logAnswered(sipId));
      }
      const callerLabel = incomingCall.displayName ?? formatBrPhone(incomingCall.phone);
      definirEntrante(null);
      toast.success('📞 Chamada atendida', { description: callerLabel });
    } catch (err) {
      console.error('[WebRTCCallContext] acceptIncoming', err);
      trackLigacao('falhou', { ...funil, causa: 'atender' });
      sessaoRef.current = null;
      setError('Não consegui atender a ligação.');
      cleanupAudioResources();
      definirEntrante(null);
      toast.error('Não consegui atender a ligação. Verifique o microfone.');
    }
  }, [prerollUrl, definirEntrante, aposInsercaoEntrante, prepararIce]);

  // PR-INBOUND-CALLS: atende chamada pendente. Mesmo setup de áudio do makeCall (mic + preroll).
  const acceptIncoming = useCallback(async (opts?: { forceRecord?: boolean }) => {
    if (isLensActive()) {
      toast.error('Atender chamada indisponível na lente (somente leitura).');
      return;
    }
    if (!incomingCall || !clientRef.current) return;
    // C4 (trava única): o mesmo mutex do makeCall — saída em preparação ou duplo clique em "Atender".
    if (startingCallRef.current) {
      toast.error('Aguarde: já há uma ligação sendo iniciada.');
      return;
    }
    startingCallRef.current = true;
    // F1: o toque para no CLIQUE — o slot só esvazia depois do microfone e do aviso (vários awaits).
    toqueRef.current?.parar();
    try {
      await atenderEntrante(incomingCall, opts);
    } finally {
      startingCallRef.current = false;
    }
  }, [incomingCall, atenderEntrante]);

  const rejectIncoming = useCallback(() => {
    if (isLensActive()) {
      toast.error('Recusar chamada indisponível na lente (somente leitura).');
      return;
    }
    if (!clientRef.current) return;
    // call_log: fecha como rejected ANTES de limpar o incomingCall (precisa do sipCallId)
    if (incomingCall?.sipCallId) {
      const sid = incomingCall.sipCallId;
      // A5: espera o insert do toque (recusar logo no 1º toque corria na frente dele).
      void aposInsercaoEntrante(sid).then(() => {
        insercaoEntranteRef.current.delete(sid);
        return registrar(logClosed(sid, { status: 'rejected', durationSeconds: 0 }));
      });
    }
    toqueRef.current?.parar();
    clientRef.current.rejectIncoming();
    definirEntrante(null);
    incomingPartyRef.current = null;
    toast.info('Chamada rejeitada');
  }, [incomingCall, definirEntrante, aposInsercaoEntrante]);

  const reconectarRamal = useCallback(() => {
    if (isLensActive()) {
      toast.error('Reconectar o ramal indisponível na lente (somente leitura).');
      return;
    }
    clientRef.current?.reconectar();
  }, []);

  // E3 (Fase 5): DTMF é ação SIP — fura o write-guard do client como o makeCall, então guarda aqui.
  const enviarDtmf = useCallback((tom: string): boolean => {
    if (isLensActive()) {
      toast.error('Teclado da ligação indisponível na lente (somente leitura).');
      return false;
    }
    return clientRef.current?.enviarDtmf(tom) ?? false;
  }, []);

  const isActive = !['idle', 'finished', 'noanswer', 'busy', 'failed', 'error'].includes(callState);
  const isConnecting = callState === 'connecting';
  const isRinging = callState === 'calling_origin' || callState === 'calling_destination';
  const isEstablished = callState === 'established';
  const isFinished = ['finished', 'noanswer', 'busy', 'failed'].includes(callState);

  const transcription = useTranscription({
    vendorStream: vendorMicStream,
    clientStream: remoteStream,
    enabled: callState === 'established' && avisoConcluido,
    sessao: currentAtendimentoId,
  });

  const spin = useSpinAnalysis({
    turns: transcription.turns,
    enabled: callState === 'established',
  });

  // PR4 — Acumula cada nova análise SPIN ao longo da chamada (deduplica por ref)
  useEffect(() => {
    if (spin.analysis && !analysisHistoryRef.current.includes(spin.analysis)) {
      analysisHistoryRef.current.push(spin.analysis);
    }
  }, [spin.analysis]);

  // C7: o consumirSessao (identidade estável) chama o finalizar da transcrição por ref.
  useEffect(() => {
    finalizarTranscricaoRef.current = transcription.finalizar;
  }, [transcription.finalizar]);

  // Fim pelo lado REMOTO (o cliente desligou, queda, sem resposta): consome a sessão como o endCall.
  // Declarado DEPOIS dos efeitos que sincronizam turns/análises DE PROPÓSITO: quando o último turno e o
  // BYE chegam no mesmo commit, os efeitos rodam em ordem de declaração e o ref já tem o turno aqui.
  // Sessão não estabelecida (sem resposta/ocupado) não persiste — consumirSessao exige `estabelecida`.
  useEffect(() => {
    const TERMINAL: WebRTCCallState[] = ['finished', 'noanswer', 'busy', 'failed', 'error'];
    if (TERMINAL.includes(callState)) consumirSessao();
  }, [callState, consumirSessao]);

  // Ownership: o <WebRTCDialer> que vai discar se declara dono ANTES do makeCall.
  const claimCall = useCallback((ownerId: string) => setCallOwnerId(ownerId), []);

  // Libera o dono quando a chamada volta a idle (a próxima chamada re-reivindica).
  useEffect(() => {
    if (callState === 'idle') setCallOwnerId(null);
  }, [callState]);

  // value memoizado: quando um provider ANCESTRAL (Auth/Company) re-renderiza,
  // este provider re-renderiza junto — sem o memo, o objeto novo re-renderizava
  // todos os consumidores (dialers/HUD/modal) mesmo sem nada de chamada mudar.
  // Todas as funções do value já são useCallback (pré-condição do memo valer).
  const value = useMemo<WebRTCCallContextValue>(() => ({
    callState,
    callId: null,
    callDuration,
    audioLink: null,
    makeCall,
    endCall,
    callOwnerId,
    claimCall,
    isActive, isConnecting, isRinging, isEstablished, isFinished,
    error,
    localStream,
    remoteStream,
    isMuted,
    toggleMute,
    spikeTransfer,
    prerollPlaying,
    prerollEndsAt,
    vendorMicStream,
    transcriptionStatus: transcription.status,
    transcriptionTurns: transcription.turns,
    transcriptionError: transcription.error,
    spinAnalysis: spin.analysis,
    spinAnalysisStatus: spin.status,
    spinAnalysisError: spin.error,
    incomingCall,
    acceptIncoming,
    rejectIncoming,
    currentParty,
    currentCustomerUserId: currentParty?.customerUserId ?? null,
    currentAtendimentoId,
    callDirection,
    interlocutor,
    ramal,
    reconectarRamal,
    enviarDtmf,
    sipCallIdUltima,
  }), [
    callState, callDuration, makeCall, endCall, callOwnerId, claimCall,
    isActive, isConnecting, isRinging, isEstablished, isFinished,
    error, localStream, remoteStream, isMuted, toggleMute, spikeTransfer,
    prerollPlaying, prerollEndsAt, vendorMicStream,
    transcription.status, transcription.turns, transcription.error,
    spin.analysis, spin.status, spin.error,
    incomingCall, acceptIncoming, rejectIncoming,
    currentParty, currentAtendimentoId, callDirection, interlocutor, ramal, reconectarRamal, enviarDtmf, sipCallIdUltima,
  ]);

  // C1: o áudio remoto mora no PROVIDER — toca em qualquer página, com ou sem discador montado.
  return (
    <WebRTCCallContext.Provider value={value}>
      {children}
      <RemoteAudioGlobal stream={remoteStream} />
    </WebRTCCallContext.Provider>
  );
}
