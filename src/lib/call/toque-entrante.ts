/**
 * F1 + C11 (plano 2026-12-12-telefonia-fase-4-robustez, PR 4.3) — toque e notificação da chamada
 * recebida.
 *
 * - Som gerado na hora (Web Audio, sem arquivo, sem rede). Navegador bloqueou o autoplay (aba recarregada
 *   e ninguém clicou ainda) → `tocar()` devolve false e segue mudo: degrada, nunca quebra.
 * - Notificação do sistema só com a aba fora de foco e permissão já concedida. A permissão é pedida
 *   num CLIQUE (`pedirPermissaoNotificacao`), nunca no boot.
 * - Multi-aba (C11): só a aba que pega a trava (`navigator.locks`, liberada sozinha se a aba fecha)
 *   toca e notifica. Sem a API (navegador antigo), cada aba toca — limitação documentada.
 * - Lente "Ver como": nada toca nem notifica (o master inspecionando não é quem atende).
 */

export interface SomDeToque {
  /** true = tocando; false = o navegador bloqueou (autoplay) ou não há Web Audio. */
  tocar: () => Promise<boolean>;
  parar: () => void;
}

export interface TravaDeAba {
  /** true = esta aba é a que toca; false = outra aba já está tocando. */
  tentar: () => Promise<boolean>;
  soltar: () => void;
}

export interface NotificacaoAberta {
  fechar: () => void;
}

export interface DepsToque {
  som: SomDeToque;
  trava: TravaDeAba;
  notificar: (titulo: string, corpo: string) => NotificacaoAberta | null;
  lenteAtiva: () => boolean;
  abaVisivel: () => boolean;
}

export interface EntranteTocando {
  sipCallId: string;
  /** Quem liga, como a tela mostra (nome do SIP ou telefone formatado). */
  rotulo: string;
}

/**
 * Um toque por vez. `iniciar` é idempotente para a mesma entrante; `parar` vale a qualquer momento,
 * inclusive enquanto a trava ainda não respondeu (aí o toque nunca começa e a trava volta).
 */
export class ControleToque {
  private atual: string | null = null;
  private tocando = false;
  private notificacao: NotificacaoAberta | null = null;

  constructor(private deps: DepsToque) {}

  async iniciar(entrante: EntranteTocando): Promise<void> {
    if (this.atual === entrante.sipCallId) return;
    if (this.atual) this.parar();
    if (this.deps.lenteAtiva()) return;
    const id = entrante.sipCallId;
    this.atual = id;

    const minha = await this.deps.trava.tentar();
    if (this.atual !== id) {
      // Parou (atendeu, recusou, sumiu) antes da trava responder: devolve e não toca.
      if (minha) this.deps.trava.soltar();
      return;
    }
    if (!minha) return;
    this.tocando = true;

    if (!this.deps.abaVisivel()) {
      this.notificacao = this.deps.notificar('Chamada entrando', entrante.rotulo);
    }
    try {
      await this.deps.som.tocar();
    } catch {
      // autoplay/Web Audio indisponível: fica a notificação e o modal
    }
    // Parou durante o tocar(): o parar() já silenciou o que havia; garante que nada fique soando.
    if (this.atual !== id) this.deps.som.parar();
  }

  parar(): void {
    this.atual = null;
    if (!this.tocando) return;
    this.tocando = false;
    this.deps.som.parar();
    this.notificacao?.fechar();
    this.notificacao = null;
    this.deps.trava.soltar();
  }
}

// ─── Implementações reais (navegador) ────────────────────────────────────────────────────────────

let contextoAudio: AudioContext | null = null;

function obterContexto(): AudioContext | null {
  if (contextoAudio) return contextoAudio;
  const Ctor = typeof window !== 'undefined'
    ? (window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext)
    : undefined;
  if (!Ctor) return null;
  try {
    contextoAudio = new Ctor();
  } catch {
    return null;
  }
  return contextoAudio;
}

/**
 * Chamado num gesto do usuário (primeiro clique/tecla da sessão): cria/retoma o AudioContext enquanto
 * o navegador deixa. Sem isso, a aba recarregada não toca até alguém clicar nela.
 */
export function destravarAudio(): void {
  const ctx = obterContexto();
  if (ctx && ctx.state === 'suspended') void ctx.resume().catch(() => {});
}

const CICLO_MS = 3000;

/** Dois bipes curtos (440/480 Hz) a cada 3 s. */
export function criarSomDeToque(): SomDeToque {
  let intervalo: ReturnType<typeof setInterval> | null = null;
  let ganho: GainNode | null = null;

  const bipe = (ctx: AudioContext, destino: AudioNode, inicio: number) => {
    for (const freq of [440, 480]) {
      const osc = ctx.createOscillator();
      osc.frequency.value = freq;
      osc.connect(destino);
      osc.start(inicio);
      osc.stop(inicio + 0.35);
    }
  };

  return {
    async tocar() {
      const ctx = obterContexto();
      if (!ctx) return false;
      if (ctx.state !== 'running') {
        // Fora de gesto o resume() pode ficar pendente para sempre: espera pouco e desiste.
        await Promise.race([ctx.resume().catch(() => {}), new Promise((r) => setTimeout(r, 300))]);
      }
      if (ctx.state !== 'running') return false;
      if (intervalo) return true;
      ganho = ctx.createGain();
      ganho.gain.value = 0.08;
      ganho.connect(ctx.destination);
      const g = ganho;
      const ciclo = () => {
        const t = ctx.currentTime;
        bipe(ctx, g, t);
        bipe(ctx, g, t + 0.5);
      };
      ciclo();
      intervalo = setInterval(ciclo, CICLO_MS);
      return true;
    },
    parar() {
      if (intervalo) clearInterval(intervalo);
      intervalo = null;
      try { ganho?.disconnect(); } catch { /* noop */ }
      ganho = null;
    },
  };
}

const NOME_TRAVA = 'afiacao-telefonia-toque';

export function criarTravaDeAba(): TravaDeAba {
  let liberar: (() => void) | null = null;
  return {
    tentar() {
      const locks = typeof navigator !== 'undefined' ? navigator.locks : undefined;
      // Sem Web Locks: cada aba toca (limitação documentada em docs/agent/telefonia.md).
      if (!locks?.request) return Promise.resolve(true);
      return new Promise<boolean>((resolve) => {
        locks
          .request(NOME_TRAVA, { ifAvailable: true }, (lock) => {
            if (!lock) {
              resolve(false);
              return undefined;
            }
            resolve(true);
            // Segura a trava até o soltar() (ou até a aba fechar — o navegador libera sozinho).
            return new Promise<void>((r) => { liberar = r; });
          })
          .catch(() => resolve(true));
      });
    },
    soltar() {
      liberar?.();
      liberar = null;
    },
  };
}

export function notificarSistema(titulo: string, corpo: string): NotificacaoAberta | null {
  if (typeof Notification === 'undefined' || Notification.permission !== 'granted') return null;
  try {
    const n = new Notification(titulo, { body: corpo, tag: 'telefonia-entrante', requireInteraction: true });
    n.onclick = () => {
      window.focus();
      n.close();
    };
    return { fechar: () => n.close() };
  } catch {
    // Alguns navegadores (Android) só notificam via service worker: segue sem notificação.
    return null;
  }
}

export type PermissaoAviso = NotificationPermission | 'indisponivel';

export function permissaoNotificacao(): PermissaoAviso {
  return typeof Notification === 'undefined' ? 'indisponivel' : Notification.permission;
}

/** Só em gesto do usuário (clique): o navegador ignora/penaliza o pedido feito no boot. */
export async function pedirPermissaoNotificacao(): Promise<PermissaoAviso> {
  if (typeof Notification === 'undefined') return 'indisponivel';
  try {
    return await Notification.requestPermission();
  } catch {
    return Notification.permission;
  }
}

export function abaEstaVisivel(): boolean {
  return typeof document !== 'undefined' && document.visibilityState === 'visible' && document.hasFocus();
}
