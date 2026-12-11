import { Badge } from '@/components/ui/badge';
import { rotuloBadgePrime, type BadgePrime } from '@/lib/fila/badge-prime';

/** Badge Prime na linha da fila — gatilho de ligação (franquia restante no mês). */
export function BadgePrimeFila({ badge }: { badge: BadgePrime }) {
  const esgotada = badge.tipo === 'esgotada';
  return (
    <Badge
      variant="outline"
      className={`text-2xs ${esgotada ? 'text-status-warning' : 'text-status-info'}`}
      data-testid="badge-prime-fila"
    >
      {rotuloBadgePrime(badge)}
    </Badge>
  );
}
