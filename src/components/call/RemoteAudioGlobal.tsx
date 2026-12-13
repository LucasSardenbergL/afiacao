import { useEffect, useRef } from 'react';
import { toast } from 'sonner';

/**
 * Áudio remoto da ligação — UM elemento, montado no WebRTCCallProvider (Fase 4, C1).
 *
 * Antes o `<audio>` morava no CallDialerView: a entrante atendida fora da Central, o discador
 * `compact` ocioso e o card dispensado (X) não renderizavam o elemento e a vendedora ficava
 * sem ouvir o cliente. Aqui ele independe da página.
 *
 * `play()` explícito: o `autoPlay` falha calado quando o navegador bloqueia a reprodução. O
 * bloqueio vira toast com ação "Ativar áudio" (o clique é o gesto que o navegador exige).
 */
const ID_TOAST = 'audio-remoto-bloqueado';

export function RemoteAudioGlobal({ stream }: { stream: MediaStream | null }) {
  const ref = useRef<HTMLAudioElement>(null);
  const avisouRef = useRef(false);

  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    el.srcObject = stream;
    if (!stream) {
      if (avisouRef.current) toast.dismiss(ID_TOAST);
      avisouRef.current = false;
      return;
    }
    const tocar = () => el.play();
    let tentativa: Promise<void> | undefined;
    try {
      tentativa = tocar();
    } catch (err) {
      console.warn('[RemoteAudioGlobal] play lançou:', err);
      return;
    }
    // jsdom/navegadores antigos devolvem undefined em vez de Promise.
    void tentativa?.catch((err: unknown) => {
      if (el.srcObject !== stream) return; // stream já trocou: tentativa velha
      console.warn('[RemoteAudioGlobal] áudio remoto bloqueado:', err);
      avisouRef.current = true;
      toast.error('O navegador bloqueou o áudio da ligação.', {
        id: ID_TOAST,
        duration: Infinity,
        action: {
          label: 'Ativar áudio',
          onClick: () => { void tocar()?.catch(() => { /* segue bloqueado: o toast já explicou */ }); },
        },
      });
    });
  }, [stream]);

  return <audio ref={ref} autoPlay playsInline data-testid="audio-remoto-global" style={{ display: 'none' }} />;
}
