import { useEffect, useState } from 'react';
import { hojeSP, spDayRangeUtc } from '@/lib/time/sp-day';

/** Folga depois da meia-noite: o timer não acorda um instante ANTES da virada (e relê o mesmo dia). */
const FOLGA_MS = 1_000;

/** Quanto falta até a próxima meia-noite de São Paulo (a virada do "hoje" do servidor), com a folga. */
export function msAteViradaSP(agora: Date = new Date()): number {
  return Math.max(0, Date.parse(spDayRangeUtc(agora).endUtc) - agora.getTime()) + FOLGA_MS;
}

/**
 * O "hoje" no fuso do SERVIDOR (America/Sao_Paulo — o mesmo de `radar_lista` e da reserva de proposta), e não no do
 * aparelho. Congelado no 1º render (`useMemo([])`), a aba aberta de um dia para o outro seguia no dia anterior: a fila
 * de ontem no /radar (Pacote L, item 6) e "entrega amanhã" no próprio dia da entrega nas propostas.
 * Recalcula na virada (timer até a meia-noite BRT) e quando a aba volta a ficar visível — o timer de aba em segundo
 * plano dorme, então a volta é o que garante. A string só muda na virada, então não há render à toa.
 */
export function useHojeSP(): string {
  const [hoje, setHoje] = useState(() => hojeSP());
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const agendar = () => {
      timer = setTimeout(() => { setHoje(hojeSP()); agendar(); }, msAteViradaSP());
    };
    const aoVoltar = () => { if (document.visibilityState === 'visible') setHoje(hojeSP()); };
    agendar();
    document.addEventListener('visibilitychange', aoVoltar);
    return () => {
      if (timer !== undefined) clearTimeout(timer);
      document.removeEventListener('visibilitychange', aoVoltar);
    };
  }, []);
  return hoje;
}
