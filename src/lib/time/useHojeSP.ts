import { useEffect, useState } from 'react';
import { hojeSP, spDayRangeUtc } from '@/lib/time/sp-day';

/** Folga depois da meia-noite: o timer não acorda um instante ANTES da virada (e relê o mesmo dia). */
const FOLGA_MS = 1_000;

/** Quanto falta até a próxima meia-noite de São Paulo (a virada do "hoje" do servidor), com a folga. */
/** Espera máxima entre duas conferências do dia (ver useHojeSP). */
const TETO_ESPERA_MS = 60_000;

export function msAteViradaSP(agora: Date = new Date()): number {
  return Math.max(0, Date.parse(spDayRangeUtc(agora).endUtc) - agora.getTime()) + FOLGA_MS;
}

/**
 * O "hoje" no fuso do SERVIDOR (America/Sao_Paulo — o mesmo de `radar_lista` e da reserva de proposta), e não no do
 * aparelho. Congelado no 1º render (`useMemo([])`), a aba aberta de um dia para o outro seguia no dia anterior: a fila
 * de ontem no /radar (Pacote L, item 6) e "entrega amanhã" no próprio dia da entrega nas propostas.
 * Recalcula na virada e quando a aba volta (visível, em foco ou restaurada). O timer nunca espera mais de 1 min: com o
 * aparelho suspenso ele congela, e um timer único até a meia-noite acordava horas atrasado, com a aba visível o tempo
 * todo (nenhum evento de volta) e a tela presa no dia anterior. A string só muda na virada, então não há render à toa.
 */
export function useHojeSP(): string {
  const [hoje, setHoje] = useState(() => hojeSP());
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const agendar = () => {
      timer = setTimeout(() => { setHoje(hojeSP()); agendar(); }, Math.min(msAteViradaSP(), TETO_ESPERA_MS));
    };
    const aoVoltar = () => { if (document.visibilityState === 'visible') setHoje(hojeSP()); };
    agendar();
    document.addEventListener('visibilitychange', aoVoltar);
    window.addEventListener('focus', aoVoltar);
    window.addEventListener('pageshow', aoVoltar);
    return () => {
      if (timer !== undefined) clearTimeout(timer);
      document.removeEventListener('visibilitychange', aoVoltar);
      window.removeEventListener('focus', aoVoltar);
      window.removeEventListener('pageshow', aoVoltar);
    };
  }, []);
  return hoje;
}
