import { AlertTriangle, CheckCircle2, HelpCircle } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { cn } from '@/lib/utils';
import type { ChaveContador, Contador } from './contadores';

const TOM: Record<Contador['tom'], string> = {
  erro: 'border-status-error/40 bg-status-error/10 text-status-error hover:bg-status-error/20 hover:text-status-error',
  aviso: 'border-status-warning/40 bg-status-warning/10 text-status-warning hover:bg-status-warning/20 hover:text-status-warning',
  neutro: 'text-muted-foreground',
};

/**
 * Contadores do cabeçalho: um por categoria, cada um é atalho para a sua seção. "Tudo em dia" só quando
 * `montarContadores` provou as três leituras zeradas.
 */
export function ContadoresPendencias({
  contadores, tudoEmDia, onIr,
}: { contadores: Contador[]; tudoEmDia: boolean; onIr: (chave: ChaveContador, n: number | null) => void }) {
  return (
    <div className="flex flex-wrap items-center gap-2" data-testid="contadores-pendencias">
      {tudoEmDia && (
        <span className="inline-flex items-center gap-1 text-xs text-status-success" data-testid="tudo-em-dia">
          <CheckCircle2 className="w-3.5 h-3.5" aria-hidden /> Tudo em dia
        </span>
      )}
      {contadores.map((c) => (
        <Button
          key={c.chave}
          size="sm"
          variant="outline"
          className={cn('h-8', TOM[c.tom])}
          data-testid={c.chave === 'travados' && c.n === null ? 'atencao-sem-leitura' : `contador-${c.chave}`}
          onClick={() => onIr(c.chave, c.n)}
        >
          {c.n === null ? <HelpCircle className="w-3.5 h-3.5 mr-1" aria-hidden /> : c.tom !== 'neutro' && <AlertTriangle className="w-3.5 h-3.5 mr-1" aria-hidden />}
          {c.rotulo}
        </Button>
      ))}
    </div>
  );
}
