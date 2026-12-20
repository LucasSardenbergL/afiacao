import JsSIP from 'jssip';
import type { ConversaSip, RamalSipInfo, SipCallState, SipClientEvents, SipConfig } from './types';
import { classificarFalha, type DesfechoFalha } from '@/lib/call-log/desfecho';
import { resumirStats, type ResumoQualidade } from '@/lib/call/qualidade-audio';

/** G2 (Fase 6): resumo do getStats + em que segundo da conversa ele foi lido. */
export type QualidadeAmostrada = ResumoQualidade & { aosSeg: number };

/** G2: intervalo da amostra de qualidade durante a conversa. Ligação mais curta fica sem amostra (null). */
const INTERVALO_QUALIDADE_MS = 5_000;

/** Backoff da re-tentativa de registro (E5): 2s, 4s, 8s… até 60s. */
const REGISTRO_BACKOFF_MIN_MS = 2_000;
const REGISTRO_BACKOFF_MAX_MS = 60_000;
/** Senha errada não melhora re-tentando: para e espera o "Reconectar" manual. */
const CAUSAS_SEM_RETRY = new Set(['Authentication Error']);

type EventName = keyof SipClientEvents;

export class SipClient {
  private ua: JsSIP.UA;
  private state: SipCallState = 'idle';
  private listeners: { [K in EventName]?: Array<SipClientEvents[K]> } = {};
  // JsSIP's RTCSession surface used here is narrow (on/terminate/connection.getReceivers); full type import isn't worth the coupling
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  private currentSession: any = null;
  // PR-INBOUND-CALLS: sessão entrante aguardando answer pelo vendedor
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  private pendingIncoming: any = null;
  private callStartedAt: number | null = null;
  // A8: fim da conversa, marcado UMA vez (fecharRelogio). call_log e farmer_calls leem o MESMO
  // par início/fim — antes o farmer_calls contava desde o makeCall e o call_log desde o accept.
  private callEndedAt: number | null = null;
  // A6: causa da última falha da ligação FEITA, já classificada (busy/noanswer/canceled/failed).
  private ultimaFalha: DesfechoFalha | null = null;
  private currentLocalStream: MediaStream | null = null;
  private muted = false;
  // C4 (trava única): o contexto reserva o slot enquanto PREPARA a saída (resolver, microfone, aviso) —
  // antes do ua.call não há currentSession e uma entrante entraria no meio. Reservado → 486.
  private slotReservado = false;
  // E5: re-tentativa de registro com backoff (JsSIP não re-tenta depois de registrationFailed).
  private tentativasRegistro = 0;
  private retryRegistroTimer: ReturnType<typeof setTimeout> | null = null;
  // C2: peer connections já observadas (evento 'track' registrado uma vez só).
  private pcsObservadas = new WeakSet<object>();
  // Fase 7 (F3): credencial TURN vigente e se a ligação em curso saiu com ela.
  private iceServersTurn: RTCIceServer[] | null = null;
  private turnNaLigacao = false;
  // G2 (Fase 6): última amostra do getStats() durante a conversa. Com o PC fechado o getStats
  // rejeita, então o fim (local ou remoto) grava a ÚLTIMA amostra, de até INTERVALO_QUALIDADE_MS atrás.
  private qualidade: QualidadeAmostrada | null = null;
  private timerQualidade: ReturnType<typeof setInterval> | null = null;
  private inicioAmostragem = 0;

  constructor(private config: SipConfig) {
    const socket = new JsSIP.WebSocketInterface(config.wsUri);
    this.ua = new JsSIP.UA({
      sockets: [socket],
      uri: `sip:${config.username}@${config.sipDomain}`,
      password: config.password,
      register: true,
      // RFC 4028 session timers off — Nvoip server doesn't require them and they add re-INVITE churn
      session_timers: false,
      // Keepalive: durante chamada estabelecida ZERO tráfego SIP flui no WSS; com o
      // default do JsSIP (600s) o 1º re-REGISTER só viria aos ~5-9min e middleboxes
      // com idle-timeout (~100-120s) matavam o socket aos ~2min de conversa
      // (incidente 2026-06-09). O servidor pode sobrescrever via expires da resposta.
      register_expires: 90,
    });

    // ⚠️ Eventos de REGISTRO nunca tocam o estado quando há CHAMADA ativa: a sessão
    // SIP estabelecida sobrevive à perda de registro/transporte (JsSIP não a termina),
    // e estampar 'idle'/'register_failed' aqui desmontava o <audio> da UI no meio da
    // conversa — a vendedora parava de ouvir com o mic ainda aberto (LGPD).
    // O RAMAL (evento 'ramal') é atualizado sempre — inclusive durante a chamada: é outro eixo.
    this.ua.on('registered', () => {
      this.tentativasRegistro = 0;
      this.cancelarRetryRegistro();
      this.emitRamal({ status: 'online', proximaTentativaEm: null, causa: null });
      if (this.hasActiveCall()) return;
      this.setState('registered');
    });
    this.ua.on('unregistered', () => {
      // Queda do transporte: o JsSIP re-registra sozinho ao reconectar.
      this.emitRamal({ status: 'offline', proximaTentativaEm: null, causa: null });
      if (this.hasActiveCall()) return;
      this.setState('idle');
    });
    // JsSIP event payload typed loosely — only `cause` is consumed here
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    this.ua.on('registrationFailed', (e: any) => {
      const causa: string | null = e?.cause ?? null;
      // Sem toast aqui (antes: "SIP registration failed" em inglês, que repetiria a cada re-tentativa):
      // o indicador de ramal mostra o offline e o makeCall recusa com mensagem em pt-BR.
      this.agendarRetryRegistro(causa);
      if (this.hasActiveCall()) {
        console.warn('[sip] registro falhou durante chamada ativa — estado da chamada preservado:', causa);
        return;
      }
      this.setState('register_failed');
    });
    // Queda do WebSocket de sinalização: o JsSIP reconecta sozinho e a mídia
    // (RTCPeerConnection) costuma continuar — só avisa quando há chamada em curso.
    this.ua.on('disconnected', () => {
      if (this.hasActiveCall()) {
        this.emit('error', new Error('Conexão SIP caiu durante a chamada — reconectando. O áudio pode continuar; se ficar mudo, encerre e religue.'));
      }
    });

    // PR-INBOUND-CALLS: handler de chamada inbound
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    this.ua.on('newRTCSession', (e: any) => {
      const session = e.session;
      if (e.originator !== 'remote') {
        // Outbound — lifecycle já tratado em makeCall via this.currentSession
        return;
      }
      // Ocupado (ligação em curso, entrante pendente ou saída em preparação)? Auto-rejeita (busy)
      if (this.currentSession || this.pendingIncoming || this.slotReservado) {
        try { session.terminate({ status_code: 486, reason_phrase: 'Busy Here' }); } catch { /* noop */ }
        return;
      }

      this.pendingIncoming = session;
      this.observarFaixasRemotas(session, 'entrada');

      const fromUri = session.remote_identity?.uri;
      const displayName = session.remote_identity?.display_name ?? null;
      const phone = fromUri?.user ?? 'desconhecido';
      const sipCallId: string = session.id;

      this.emit('incomingCall', {
        phone,
        displayName,
        receivedAt: Date.now(),
        sipCallId,
      });

      // Caller cancelou antes do answer → missed
      session.on('failed', () => {
        if (this.pendingIncoming === session) {
          this.pendingIncoming = null;
          this.emit('incomingClosed', { sipCallId, answered: false, durationSeconds: 0 });
          this.emit('stateChange', 'idle');
        }
      });
    });
  }

  connect(): void {
    this.emitRamal({ status: 'conectando', proximaTentativaEm: null, causa: null });
    this.setState('registering');
    this.ua.start();
  }

  disconnect(): void {
    this.cancelarRetryRegistro();
    this.ua.stop();
    this.setState('idle');
  }

  /** E5: "Reconectar" manual — zera o backoff e tenta registrar já. */
  reconectar(): void {
    this.cancelarRetryRegistro();
    this.tentativasRegistro = 0;
    this.emitRamal({ status: 'conectando', proximaTentativaEm: null, causa: null });
    this.ua.register();
  }

  /** C4: reserva o slot enquanto o contexto prepara uma saída (entrante recebe 486). */
  reservarSlot(ativo: boolean): void {
    this.slotReservado = ativo;
  }

  private agendarRetryRegistro(causa: string | null): void {
    this.cancelarRetryRegistro();
    if (causa && CAUSAS_SEM_RETRY.has(causa)) {
      this.emitRamal({ status: 'offline', proximaTentativaEm: null, causa });
      return;
    }
    const espera = Math.min(REGISTRO_BACKOFF_MIN_MS * 2 ** this.tentativasRegistro, REGISTRO_BACKOFF_MAX_MS);
    this.tentativasRegistro += 1;
    this.retryRegistroTimer = setTimeout(() => {
      this.retryRegistroTimer = null;
      this.emitRamal({ status: 'conectando', proximaTentativaEm: null, causa: null });
      this.ua.register();
    }, espera);
    this.emitRamal({ status: 'offline', proximaTentativaEm: Date.now() + espera, causa });
  }

  private cancelarRetryRegistro(): void {
    if (this.retryRegistroTimer) {
      clearTimeout(this.retryRegistroTimer);
      this.retryRegistroTimer = null;
    }
  }

  private emitRamal(info: RamalSipInfo): void {
    this.emit('ramal', info);
  }

  getState(): SipCallState {
    return this.state;
  }

  /** Ramal registrado agora (verdade do UA, não do estado da UI). Checado ANTES de gravar call_log. */
  isRegistered(): boolean {
    return this.ua.isRegistered();
  }

  /**
   * Fase 7 (F3): lista ICE com TURN para a PRÓXIMA ligação (feita ou recebida). `null` ou lista
   * vazia volta ao STUN padrão. Quem decide se a credencial ainda dura a ligação é o CacheIce.
   */
  definirIceServers(lista: RTCIceServer[] | null): void {
    this.iceServersTurn = lista && lista.length > 0 ? lista : null;
  }

  /** pcConfig.iceServers da ligação que começa agora; marca se ela tem relay. */
  private iceServersDaLigacao(): RTCIceServer[] {
    this.turnNaLigacao = this.iceServersTurn !== null;
    return this.iceServersTurn ?? this.config.iceServers ?? [{ urls: 'stun:stun.l.google.com:19302' }];
  }

  makeCall(phoneE164: string, micStream: MediaStream): void {
    if (!this.ua.isRegistered()) {
      throw new Error('SIP client not registered — call connect() first');
    }
    if (this.currentSession || this.pendingIncoming) {
      throw new Error('Já existe uma ligação em curso ou uma entrante pendente');
    }

    const target = `sip:${phoneE164}@${this.config.sipDomain}`;
    // Zera a âncora de duração da chamada ANTERIOR: sem isso, uma rediscagem que
    // falha antes do accept reportava duração fantasma (medida do accept antigo)
    // e era logada como 'ended' atendida no call_log (incidente 2026-06-09).
    this.callStartedAt = null;
    this.callEndedAt = null;
    this.ultimaFalha = null;
    this.qualidade = null;
    this.setState('calling');
    this.emit('localStream', micStream);
    this.currentLocalStream = micStream;

    this.currentSession = this.ua.call(target, {
      mediaConstraints: { audio: true, video: false },
      mediaStream: micStream,
      rtcOfferConstraints: { offerToReceiveAudio: true, offerToReceiveVideo: false },
      pcConfig: {
        iceServers: this.iceServersDaLigacao(),
      },
    });

    this.observarFaixasRemotas(this.currentSession, 'saida');
    this.currentSession.on('progress', () => this.setState('ringing'));
    this.currentSession.on('accepted', () => {
      this.callStartedAt = Date.now();
      this.setState('established');
      this.extractRemoteStream();
    });
    // JsSIP event payload typed loosely — only `cause` is consumed here
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    this.currentSession.on('failed', (e: any) => {
      // A6: antes toda causa virava 'failed' + toast em inglês "Call failed: Busy". Ocupado, sem
      // resposta e cancelada pela vendedora são desfechos, não erros: só 'failed' emite erro.
      const falha = classificarFalha(e?.cause);
      this.ultimaFalha = falha;
      this.releaseCallResources();
      this.setState(falha.estado);
      if (falha.estado === 'failed' && falha.mensagem) this.emit('error', new Error(falha.mensagem));
    });
    this.currentSession.on('ended', () => {
      // Fim REMOTO (cliente desligou): libera o stream da chamada na hora — sem
      // isso as tracks seguiam transmitindo até a próxima ação do vendedor.
      this.releaseCallResources();
      this.setState('ended');
    });
  }

  /** PR-INBOUND-CALLS: atende chamada inbound pendente com mediaStream do vendedor (mic + preroll mixed) */
  acceptIncoming(micStream: MediaStream, sipCallIdEsperado: string): void {
    if (!this.pendingIncoming) {
      throw new Error('Nenhuma chamada inbound pendente');
    }
    // C3: o modal pode estar mostrando uma entrante que já desistiu — nunca atender OUTRA sessão.
    if (this.pendingIncoming.id !== sipCallIdEsperado) {
      throw new Error('A chamada pendente não é a que está na tela');
    }
    const session = this.pendingIncoming;
    this.pendingIncoming = null;
    this.currentSession = session;
    this.currentLocalStream = micStream;
    this.setState('established');
    this.emit('localStream', micStream);

    session.answer({
      mediaStream: micStream,
      rtcOfferConstraints: { offerToReceiveAudio: true, offerToReceiveVideo: false },
      pcConfig: {
        iceServers: this.iceServersDaLigacao(),
      },
    });

    this.callStartedAt = Date.now();
    this.callEndedAt = null;
    this.ultimaFalha = null;
    const sipCallId: string = session.id;

    session.on('confirmed', () => this.extractRemoteStream());
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    session.on('failed', (e: any) => {
      const durationSeconds = this.getCallDurationSeconds();
      this.releaseCallResources();
      this.setState('failed');
      this.emit('incomingClosed', { sipCallId, answered: true, durationSeconds });
      this.emit('error', new Error(e?.cause ? `A ligação recebida caiu (${e.cause}).` : 'A ligação recebida caiu.'));
    });
    session.on('ended', () => {
      const durationSeconds = this.getCallDurationSeconds();
      this.releaseCallResources();
      this.setState('ended');
      this.emit('incomingClosed', { sipCallId, answered: true, durationSeconds });
    });
  }

  /** PR-INBOUND-CALLS: rejeita chamada inbound pendente */
  rejectIncoming(): void {
    if (!this.pendingIncoming) return;
    // Zera o slot ANTES do terminate: o 'failed' local que ele dispara não pode se passar por
    // "cliente desistiu" (incomingClosed não atendida) — o contexto já fecha a linha como recusada.
    const session = this.pendingIncoming;
    this.pendingIncoming = null;
    try {
      session.terminate({ status_code: 603, reason_phrase: 'Decline' });
    } catch { /* noop */ }
    this.setState('idle');
  }

  hangUp(): void {
    if (this.currentSession) {
      try {
        this.currentSession.terminate();
      } catch {
        // session já encerrada — ok
      }
    }
    this.releaseCallResources();
    if (this.state === 'calling' || this.state === 'ringing' || this.state === 'established') {
      this.setState('ended');
    }
  }

  /** Libera os recursos da chamada corrente (stream local + slot da sessão).
   *  Chamado no hangUp local E nos fins remotos ('ended'/'failed'). NÃO zera
   *  callStartedAt — a duração ainda é lida pelos consumidores no estado terminal. */
  private releaseCallResources(): void {
    this.fecharRelogio();
    this.pararAmostragem();
    if (this.currentLocalStream) {
      for (const track of this.currentLocalStream.getTracks()) {
        track.stop();
      }
      this.currentLocalStream = null;
    }
    this.currentSession = null;
    this.muted = false; // reset pra próxima chamada
  }

  private hasActiveCall(): boolean {
    return !!(this.currentSession || this.pendingIncoming);
  }

  /**
   * E3 (Fase 5): um tom do teclado da ligação (URA do cliente: "digite 2").
   * Só com a ligação ESTABELECIDA (antes, o tom cairia no toque) e um tom por vez: o teclado manda
   * a cada toque. Devolve false em vez de lançar: quem chama mostra o aviso.
   */
  enviarDtmf(tom: string): boolean {
    if (!/^[0-9*#]$/.test(tom)) return false;
    if (!this.currentSession || this.state !== 'established') return false;
    try {
      this.currentSession.sendDTMF(tom, { duration: 160, interToneGap: 120 });
      return true;
    } catch (e) {
      console.warn('[sip] DTMF não enviado', e);
      return false;
    }
  }

  /**
   * SPIKE (descartável — flag telefoniaTransferSpike): tenta transferência via
   * feature-code DTMF do Nvoip (`*2` + ramal). O Nvoip documenta "*2 + ramal".
   * Requer chamada established. NÃO confirma a transferência — só envia os tons;
   * a validação é observar o ramal destino tocar (ver runbook do spike).
   */
  transferViaDtmf(extension: string): void {
    if (!this.currentSession) {
      console.warn('[transfer-spike] DTMF abortado: sem sessão ativa');
      return;
    }
    const tones = `*2${extension}`;
    console.info('[transfer-spike] enviando DTMF', { tones, sipCallId: this.currentSession.id });
    try {
      // JsSIP RTCSession.sendDTMF — RFC2833 por padrão (transport pode precisar de ajuste no spike)
      this.currentSession.sendDTMF(tones, { duration: 160, interToneGap: 120 });
      console.info('[transfer-spike] DTMF despachado (despacho OK ≠ transferência concluída — observe o ramal destino)');
    } catch (e) {
      console.error('[transfer-spike] falha ao despachar DTMF', e);
    }
  }

  /**
   * SPIKE (descartável): tenta transferência cega via SIP REFER p/ o ramal interno.
   * Instrumentado: loga a resposta ao REFER (202 vs 4xx/5xx) e os NOTIFY de
   * progresso (sipfrag 100/180/200/4xx). Requer chamada established.
   */
  transferViaRefer(extension: string): void {
    if (!this.currentSession) {
      console.warn('[transfer-spike] REFER abortado: sem sessão ativa');
      return;
    }
    const target = `sip:${extension}@${this.config.sipDomain}`;
    console.info('[transfer-spike] enviando REFER', { target, sipCallId: this.currentSession.id });
    try {
      this.currentSession.refer(target, {
        eventHandlers: {
          // eslint-disable-next-line @typescript-eslint/no-explicit-any
          requestSucceeded: (e: any) => console.info('[transfer-spike] REFER aceito (2xx)', e?.response?.status_code),
          // eslint-disable-next-line @typescript-eslint/no-explicit-any
          requestFailed: (e: any) => console.warn('[transfer-spike] REFER RECUSADO', { cause: e?.cause, status: e?.response?.status_code }),
          // eslint-disable-next-line @typescript-eslint/no-explicit-any
          accepted: (e: any) => console.info('[transfer-spike] NOTIFY: transferência aceita', e?.request?.body),
          // eslint-disable-next-line @typescript-eslint/no-explicit-any
          failed: (e: any) => console.warn('[transfer-spike] NOTIFY: transferência FALHOU', e?.request?.body),
          // eslint-disable-next-line @typescript-eslint/no-explicit-any
          progress: (e: any) => console.info('[transfer-spike] NOTIFY: progresso', e?.request?.body),
        },
      });
      console.info('[transfer-spike] REFER despachado (aguardando NOTIFYs do Nvoip)');
    } catch (e) {
      console.error('[transfer-spike] falha ao despachar REFER', e);
    }
  }

  getCallDurationSeconds(): number {
    return this.getConversa().duracaoSegundos ?? 0;
  }

  /**
   * A8: marca o fim da conversa (idempotente — o 1º fim vence). Chamado em todo fim (hangUp e fins
   * remotos, via releaseCallResources) e pelo contexto ANTES de consumir a sessão no endCall, para o
   * farmer_calls e o call_log lerem o mesmo instante.
   */
  fecharRelogio(): void {
    if (this.callStartedAt !== null && this.callEndedAt === null) this.callEndedAt = Date.now();
  }

  /** A8/A10: a conversa da ligação corrente (ou da última, no estado terminal). Uma âncora só: o accept. */
  /** G2: última amostra de qualidade da ligação corrente/anterior (null = sem amostra). */
  getQualidade(): QualidadeAmostrada | null {
    return this.qualidade;
  }

  /** Começa do zero a cada conversa: a 1ª amostra só sai depois de um intervalo (em t=0 tudo é 0). */
  private iniciarAmostragem(): void {
    this.pararAmostragem();
    this.qualidade = null;
    this.inicioAmostragem = Date.now();
    this.timerQualidade = setInterval(() => { void this.amostrarQualidade(); }, INTERVALO_QUALIDADE_MS);
  }

  private pararAmostragem(): void {
    if (this.timerQualidade) clearInterval(this.timerQualidade);
    this.timerQualidade = null;
  }

  private async amostrarQualidade(): Promise<void> {
    const pc = this.currentSession?.connection;
    if (!pc || typeof pc.getStats !== 'function' || pc.signalingState === 'closed') return;
    try {
      const resumo = resumirStats(await pc.getStats());
      // O fim pode ter chegado durante o await: amostra de sessão encerrada não sobrescreve nada.
      if (resumo && this.timerQualidade) {
        this.qualidade = { ...resumo, aosSeg: Math.round((Date.now() - this.inicioAmostragem) / 1000) };
      }
    } catch {
      // PC fechou no meio da leitura: fica a amostra anterior.
    }
  }

  getConversa(): ConversaSip {
    if (this.callStartedAt === null) return { aceita: false, inicioMs: null, fimMs: null, duracaoSegundos: null };
    const fim = this.callEndedAt ?? Date.now();
    // Math.round: o MESMO arredondamento do buildSessionPayload (farmer_calls).
    return { aceita: true, inicioMs: this.callStartedAt, fimMs: this.callEndedAt, duracaoSegundos: Math.max(0, Math.round((fim - this.callStartedAt) / 1000)) };
  }

  /** A6: causa classificada da última falha da ligação feita (null = não falhou). */
  getUltimaFalha(): DesfechoFalha | null {
    return this.ultimaFalha;
  }

  mute(): void {
    if (!this.currentLocalStream) return;
    for (const track of this.currentLocalStream.getTracks()) {
      if (track.kind === 'audio') {
        track.enabled = false;
      }
    }
    this.muted = true;
  }

  unmute(): void {
    if (!this.currentLocalStream) return;
    for (const track of this.currentLocalStream.getTracks()) {
      if (track.kind === 'audio') {
        track.enabled = true;
      }
    }
    this.muted = false;
  }

  isMuted(): boolean {
    return this.muted;
  }

  /**
   * C2: a faixa remota pode chegar DEPOIS do accepted/confirmed (renegociação, ICE lento) — antes o
   * extractRemoteStream rodava uma vez, achava zero faixas e a ligação ficava muda para sempre.
   * Observa o 'track' da peer connection atual e da que o JsSIP criar depois ('peerconnection').
   */
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  private observarFaixasRemotas(session: any, direcao: 'saida' | 'entrada'): void {
    const observar = (pc: RTCPeerConnection | undefined) => {
      if (!pc || typeof pc.addEventListener !== 'function' || this.pcsObservadas.has(pc)) return;
      this.pcsObservadas.add(pc);
      pc.addEventListener('track', () => {
        if (this.currentSession === session) this.extractRemoteStream();
      });
      // Fase 7: ICE que chega a 'failed' é a ligação sem caminho de mídia (UDP bloqueado, NAT
      // simétrico). Uma vez por peer connection; `turn` diz se a ligação tinha relay.
      let avisou = false;
      pc.addEventListener('iceconnectionstatechange', () => {
        if (avisou || pc.iceConnectionState !== 'failed') return;
        avisou = true;
        this.emit('iceFalhou', { direcao, turn: this.turnNaLigacao });
      });
    };
    observar(session?.connection);
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    session?.on?.('peerconnection', (e: any) => observar(e?.peerconnection));
  }

  private extractRemoteStream(): void {
    const pc: RTCPeerConnection | undefined = this.currentSession?.connection;
    if (!pc) return;
    const receivers = pc.getReceivers();
    const tracks = receivers
      .map((r) => r.track)
      .filter((t): t is MediaStreamTrack => !!t && t.kind === 'audio');
    if (tracks.length === 0) return;
    const remote = new MediaStream(tracks);
    this.emit('remoteStream', remote);
  }

  on<K extends EventName>(event: K, handler: SipClientEvents[K]): void {
    // Mapped-type array narrowing fights `push` here; the runtime push is sound
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    (this.listeners[event] ??= [] as any).push(handler);
  }

  off<K extends EventName>(event: K, handler: SipClientEvents[K]): void {
    const arr = this.listeners[event];
    if (!arr) return;
    const idx = arr.indexOf(handler);
    if (idx >= 0) arr.splice(idx, 1);
  }

  private setState(next: SipCallState): void {
    if (next === 'established' && this.state !== 'established') this.iniciarAmostragem();
    this.state = next;
    this.emit('stateChange', next);
  }

  private emit<K extends EventName>(event: K, ...args: Parameters<SipClientEvents[K]>): void {
    const arr = this.listeners[event];
    if (!arr) return;
    // Variadic call across a mapped union of handler signatures — TS can't prove the arg shape, runtime is sound
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    for (const fn of arr) (fn as any)(...args);
  }
}
