import { Lock } from 'lucide-react';
import { cn } from '@/lib/utils';
import { MOTIVO_DADOS_SO_MASTER, MOTIVO_SO_MASTER, usePodeEscreverCompras } from './escrita-compras';

/** Explicação curta e VISÍVEL — o `title` de botão desabilitado não aparece (`disabled:pointer-events-none`). */
export function AvisoSoMaster({
  className,
  complemento,
  motivo = MOTIVO_SO_MASTER,
}: { className?: string; complemento?: string; motivo?: string }) {
  return (
    <p role="note" data-testid="aviso-so-master" className={cn('flex items-center gap-1.5 text-sm text-muted-foreground', className)}>
      <Lock className="h-3.5 w-3.5 shrink-0" aria-hidden />
      <span>
        {motivo}.{complemento ? ` ${complemento}` : ''}
      </span>
    </p>
  );
}

/** No topo das telas de cadastro do motor: quem não é master fica sabendo, antes de clicar, que ali só consulta. */
export function AvisoDadosSoMaster({ className }: { className?: string }) {
  const podeEscrever = usePodeEscreverCompras();
  if (podeEscrever) return null;
  return <AvisoSoMaster className={className} motivo={MOTIVO_DADOS_SO_MASTER} complemento="Aqui você só consulta." />;
}
