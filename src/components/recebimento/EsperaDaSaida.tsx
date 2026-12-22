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

/** Por que ainda não dá: o Omie precisa mostrar a mesma coisa por 1 hora antes de o app encerrar ou aceitar. */
export function AvisoDeEspera({ liberadoEm, aguardando }: { liberadoEm: string | null; aguardando: boolean }) {
  if (liberadoEm !== null && !aguardando) return null;
  const quando = liberadoEm === null ? null
    : new Intl.DateTimeFormat('pt-BR', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit', timeZone: 'America/Sao_Paulo' }).format(new Date(liberadoEm));
  return (
    <p data-testid="espera-saida" className="rounded-md bg-status-info-bg p-3 text-sm text-status-info-foreground">
      O Omie precisa mostrar a mesma coisa por 1 hora. {quando ? `Libera em ${quando}.` : 'Se ainda não deu esse tempo, o app avisa e nada é gravado.'}
    </p>
  );
}
