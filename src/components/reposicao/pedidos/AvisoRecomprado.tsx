import { AlertTriangle } from 'lucide-react';
import { AVISO_APROVADO_SEM_DESFECHO, AVISO_DISPARO_PENDENTE, AVISO_SEM_DESFECHO, AVISO_SEM_DESFECHO_COM_PROTOCOLO, textoRecomprado, type Recompra } from './falha-recomprada';

/** No lugar do botão de disparo: por que não dá para reenviar. Ao lado vem Cancelar ou, com disparo pendente, Conferir no Omie. */
export function AvisoRecomprado({ recompra, disparoPendente = false }: { recompra: Recompra; disparoPendente?: boolean }) {
  return (
    <span
      className="self-center inline-flex items-center gap-1 text-xs text-status-warning"
      title={`Reenviar compraria em dobro (SKU ${recompra.skus.join(', ')}). ${disparoPendente ? AVISO_DISPARO_PENDENTE : 'Cancele este pedido; o que faltar volta no próximo ciclo'}.`}
    >
      <AlertTriangle className="w-3.5 h-3.5 shrink-0" />
      {textoRecomprado(recompra)}
    </span>
  );
}

/** Falha em que o Omie pode ter recebido o pedido: por que o item parou de ser sugerido, e o que resolve. */
export function AvisoSemDesfecho({ comProtocolo = false, aprovado = false }: { comProtocolo?: boolean; aprovado?: boolean }) {
  return (
    <span className="self-center inline-flex items-center gap-1 text-xs text-status-warning" title={`${aprovado ? AVISO_APROVADO_SEM_DESFECHO : comProtocolo ? AVISO_SEM_DESFECHO_COM_PROTOCOLO : AVISO_SEM_DESFECHO}.`}>
      <AlertTriangle className="w-3.5 h-3.5 shrink-0" />
      Sem resposta do Omie
    </span>
  );
}
