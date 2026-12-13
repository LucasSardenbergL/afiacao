import { useEffect, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { consultarDonoDoTelefone } from '@/lib/call-session/resolve-customer';
import { descreverPrevia } from '@/lib/call/previa-numero';
import { cn } from '@/lib/utils';

const DEBOUNCE_PREVIA_MS = 400;

const COR = {
  conhecido: 'text-status-success',
  desconhecido: 'text-muted-foreground',
  erro: 'text-status-warning',
} as const;

/**
 * E4 (Fase 5): quem é o número, antes de ligar. Espera a digitação parar (debounce) e consulta o
 * dono pelo ponto único da RPC. Resposta de um número que já não está no campo não aparece: só a
 * do número atual.
 */
export function PreviaNumero({ numero, nomePorId }: { numero: string; nomePorId: ReadonlyMap<string, string> }) {
  // Debounce ESTRITO: vale também na montagem (o `useDebouncedValue` nasce com o valor e consultaria
  // na hora o 1º número válido, que costuma ser um passo da digitação).
  const [consultado, setConsultado] = useState<string | null>(null);
  useEffect(() => {
    const t = window.setTimeout(() => setConsultado(numero), DEBOUNCE_PREVIA_MS);
    return () => window.clearTimeout(t);
  }, [numero]);
  const atual = consultado === numero;
  const q = useQuery({
    queryKey: ['telefonia-previa-numero', consultado],
    enabled: atual,
    staleTime: 60_000,
    retry: false,
    queryFn: () => consultarDonoDoTelefone(numero),
  });

  // A consulta não lança (devolve ok:false), mas se o hook falhar a falha AFIRMA erro, nunca "desconhecido".
  if (atual && q.error) {
    return <p className={cn('mt-1 text-center text-xs font-medium', COR.erro)} aria-live="polite" data-tom="erro">Não consegui identificar o número</p>;
  }
  if (!atual || !q.data) {
    return <p className="mt-1 text-center text-[11px] text-muted-foreground" aria-live="polite">Identificando…</p>;
  }
  const p = descreverPrevia(q.data, nomePorId);
  return (
    <p className={cn('mt-1 text-center text-xs font-medium', COR[p.tom])} aria-live="polite" data-tom={p.tom}>
      {p.texto}
    </p>
  );
}
