export type SipCallState =
  | 'idle'
  | 'registering'
  | 'registered'
  | 'register_failed'
  | 'calling'
  | 'ringing'
  | 'established'
  | 'ending'
  | 'ended'
  | 'failed'
  // A6: desfechos da ligação feita que NÃO são erro (causa do JsSIP classificada em call-log/desfecho.ts).
  | 'busy'
  | 'noanswer'
  | 'canceled';

/** A8: a conversa medida do accept ao fim. `aceita=false` → sem início, sem duração (nunca 0 fabricado). */
export interface ConversaSip {
  aceita: boolean;
  inicioMs: number | null;
  /** null enquanto a conversa segue. */
  fimMs: number | null;
  duracaoSegundos: number | null;
}

export interface SipConfig {
  /** wss://sip.nvoip.com.br:7443/ws — fornecido pelo suporte Nvoip */
  wsUri: string;
  /** ex.: sip.nvoip.com.br */
  sipDomain: string;
  /** Número do ramal SIP (sipUser) */
  username: string;
  /** Senha do ramal SIP */
  password: string;
  /** URI opcional do MP3 de pre-roll LGPD (se omitido, sem pre-roll) */
  prerollAudioUrl?: string;
  /** STUN/TURN servers; default usa Google public STUN */
  iceServers?: RTCIceServer[];
}

export interface IncomingCallInfo {
  /** Telefone normalizado (E.164 ou só dígitos) extraído do FROM */
  phone: string;
  /** Display name do FROM SIP, se houver */
  displayName: string | null;
  /** Timestamp em que chegou */
  receivedAt: number;
  /** SIP Call-ID (JsSIP session.id) — chave de dedup do call_log. */
  sipCallId: string;
}

/** Estado do RAMAL (registro SIP) — separado do estado da LIGAÇÃO (Fase 4, C5/E5). */
export type RamalSipStatus = 'conectando' | 'online' | 'offline';

export interface RamalSipInfo {
  status: RamalSipStatus;
  /** Date.now() da próxima re-tentativa automática; null = nenhuma agendada. */
  proximaTentativaEm: number | null;
  /** Causa do JsSIP quando offline (ex.: 'Authentication Error'); só diagnóstico. */
  causa: string | null;
}

export interface SipClientEvents {
  /** Registro do ramal mudou (online/offline/conectando). Independe da ligação. */
  ramal: (info: RamalSipInfo) => void;
  stateChange: (state: SipCallState) => void;
  /** stream do microfone do vendedor (ou stream mixado com pre-roll) */
  localStream: (stream: MediaStream) => void;
  /** stream que chega do cliente — usado pra transcrição em PR2 */
  remoteStream: (stream: MediaStream) => void;
  error: (err: Error) => void;
  /** Chamada inbound chegou — vendedor decide accept/reject. PR-INBOUND-CALLS. */
  incomingCall: (info: IncomingCallInfo) => void;
  /** Sessão inbound terminou — answered (ended) ou não (missed/cancel). */
  incomingClosed: (info: { sipCallId: string; answered: boolean; durationSeconds: number }) => void;
  /** Fase 7: ICE da ligação chegou a 'failed' (sem caminho de mídia). `turn` = ela tinha relay. */
  iceFalhou: (info: { direcao: 'saida' | 'entrada'; turn: boolean }) => void;
}
