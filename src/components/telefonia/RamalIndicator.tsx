import { useEffect, useState } from 'react';
import { RefreshCw } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { cn } from '@/lib/utils';
import type { RamalInfo } from '@/contexts/webrtc-call-context';

const ROTULO: Record<RamalInfo['status'], string> = {
  online: 'Ramal online',
  conectando: 'Conectando ramal…',
  offline: 'Ramal offline',
  sem_ramal: 'Sem ramal cadastrado',
};

const COR: Record<RamalInfo['status'], string> = {
  online: 'bg-status-success',
  conectando: 'bg-status-warning',
  offline: 'bg-status-error',
  sem_ramal: 'bg-status-error',
};

function segundosAte(ts: number | null): number | null {
  if (ts === null) return null;
  return Math.max(0, Math.ceil((ts - Date.now()) / 1000));
}

/**
 * Indicador do ramal na Central (Fase 4, E5): antes o ramal offline era invisível até a vendedora
 * tentar ligar. Offline mostra a próxima re-tentativa automática e o botão "Reconectar".
 */
export function RamalIndicator({ ramal, onReconectar, bloqueado }: {
  ramal: RamalInfo;
  onReconectar: () => void;
  /** Lente "Ver como": o botão fica desabilitado (o contexto também recusa). */
  bloqueado?: boolean;
}) {
  const [restante, setRestante] = useState(() => segundosAte(ramal.proximaTentativaEm));

  useEffect(() => {
    setRestante(segundosAte(ramal.proximaTentativaEm));
    if (ramal.proximaTentativaEm === null) return;
    const id = window.setInterval(() => setRestante(segundosAte(ramal.proximaTentativaEm)), 1000);
    return () => clearInterval(id);
  }, [ramal.proximaTentativaEm]);

  return (
    <div className="flex items-center gap-2 text-sm" role="status" aria-live="polite">
      <span className={cn('h-2 w-2 rounded-full', COR[ramal.status])} aria-hidden />
      <span>{ROTULO[ramal.status]}</span>
      {/* F2 (Fase 7): sem REGISTER, o INVITE da Nvoip não tem para onde vir. Texto neutro: não promete
          desvio para o celular, que depende de regra no painel Nvoip. */}
      {ramal.status === 'offline' && (
        <span className="text-muted-foreground">· ligações para o ramal não tocam aqui</span>
      )}
      {ramal.status === 'offline' && restante !== null && (
        <span className="text-muted-foreground">· nova tentativa em {restante}s</span>
      )}
      {ramal.status === 'offline' && (
        <Button size="sm" variant="outline" className="h-7 gap-1 text-xs" onClick={onReconectar} disabled={bloqueado}>
          <RefreshCw className="h-3 w-3" /> Reconectar
        </Button>
      )}
    </div>
  );
}
