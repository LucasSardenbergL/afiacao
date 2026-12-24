import { AlertTriangle } from 'lucide-react';
import { textoRecomprado, type Recompra } from './falha-recomprada';

/** No lugar do botão de disparo: por que não dá para reenviar. O Cancelar vem ao lado. */
export function AvisoRecomprado({ recompra }: { recompra: Recompra }) {
  return (
    <span
      className="self-center inline-flex items-center gap-1 text-xs text-status-warning"
      title={`Reenviar compraria em dobro (SKU ${recompra.skus.join(', ')}). Cancele este pedido; o que faltar volta no próximo ciclo.`}
    >
      <AlertTriangle className="w-3.5 h-3.5 shrink-0" />
      {textoRecomprado(recompra)}
    </span>
  );
}
