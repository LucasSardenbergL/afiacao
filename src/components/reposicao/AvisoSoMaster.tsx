import { Lock } from 'lucide-react';
import { cn } from '@/lib/utils';
import { MOTIVO_SO_MASTER } from './escrita-compras';

/** Explicação curta e VISÍVEL — o `title` de botão desabilitado não aparece (`disabled:pointer-events-none`). */
export function AvisoSoMaster({ className, complemento }: { className?: string; complemento?: string }) {
  return (
    <p role="note" data-testid="aviso-so-master" className={cn('flex items-center gap-1.5 text-sm text-muted-foreground', className)}>
      <Lock className="h-3.5 w-3.5 shrink-0" aria-hidden />
      <span>
        {MOTIVO_SO_MASTER}.{complemento ? ` ${complemento}` : ''}
      </span>
    </p>
  );
}
