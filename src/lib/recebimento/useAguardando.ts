import { useEffect, useState } from 'react';

/** `true` enquanto o horário não chega; vira sozinho com o diálogo aberto. Sem horário não segura: quem decide é o banco. */
export function useAguardando(liberadoEm: string | null): boolean {
  const alvo = liberadoEm === null ? 0 : Date.parse(liberadoEm);
  const [agora, setAgora] = useState(() => Date.now());
  const falta = alvo - agora;
  useEffect(() => {
    if (falta <= 0) return;
    const t = setTimeout(() => setAgora(Date.now()), Math.min(falta, 60_000));
    return () => clearTimeout(t);
  }, [falta]);
  return falta > 0;
}
