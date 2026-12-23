import { useAuth } from '@/contexts/AuthContext';

/** Frase única da tela para ação de compra que o funcionário não tem. */
export const MOTIVO_SO_MASTER = 'Só o master aprova e dispara compras';

/**
 * Gate ÚNICO de escrita em compras (aprovar, disparar, cancelar, ajustar, conciliar, importar do portal,
 * upload de promoção/aumento). O servidor recusa quem não é master (403 / 42501); aqui a tela só deixa de
 * oferecer o botão que seria recusado — funcionário continua VENDO tudo.
 *
 * `useAuth()` é a identidade REAL, nunca a da lente "Ver como" (é escrita — docs/agent/impersonation.md).
 * Fail-closed: role ainda carregando ou ilegível = não escreve.
 */
export function usePodeEscreverCompras(): boolean {
  const { isMaster } = useAuth();
  return isMaster === true;
}

/** Frase da tela para os DADOS que o motor de compras lê (parâmetros, grupos, embalagens, prazos, preços). */
export const MOTIVO_DADOS_SO_MASTER = 'Só o master altera os dados de compras';

/**
 * Primeira linha de toda gravação nesses dados. Sem ela a tela MENTE: UPDATE/DELETE barrado por RLS não devolve
 * erro, altera 0 linhas, e o `onSuccess` anunciaria "salvo".
 */
export function exigirEscritaCompras(podeEscrever: boolean): void {
  if (!podeEscrever) throw new Error(MOTIVO_DADOS_SO_MASTER);
}
