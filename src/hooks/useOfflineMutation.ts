import { useState } from 'react';
import { useMutation, type UseMutationOptions } from '@tanstack/react-query';
import { useAuth } from '@/contexts/AuthContext';
import { enqueue } from '@/lib/offline-queue';
import { isLensActive, LensReadOnlyError } from '@/lib/impersonation/lens-write-guard';

/**
 * Detecta erro de rede vs erro de aplicação. Erros de rede vão pra fila;
 * erros de validação (400/422 etc) propagam normalmente.
 */
export function isNetworkError(err: unknown): boolean {
  // `=== false`, NUNCA `!navigator.onLine`: sonda AUSENTE não é prova de offline. Onde
  // `navigator` existe mas `onLine` é `undefined` (Node 21+ define `globalThis.navigator`
  // sem ele), `!undefined` é `true` e TODO erro — `permission denied`, violação de
  // constraint — vira "erro de rede", vai pra fila, e a UI diz "salvo offline" por cima de
  // um erro real. Pior: `flush` só faz `attempts++`, sem teto, então o item envenenado
  // nunca sai da fila. Sem `onLine`, erro de rede DE VERDADE ainda cai nos regexes abaixo
  // (`Failed to fetch`/`NetworkError`/`Load failed`). Coberto por `useOfflineMutation.node.test.ts`.
  if (typeof navigator !== 'undefined' && navigator.onLine === false) return true;
  if (err instanceof TypeError && /network|fetch|failed/i.test(err.message)) return true;
  // PostgREST sem rede pode estourar genérico — checkar mensagem
  if (err instanceof Error && /networkerror|failed to fetch|load failed/i.test(err.message)) return true;
  // .rpc()/.from() do supabase devolvem `{ error: { message } }` (objeto plain, não Error) em falha de fetch.
  if (
    err && typeof err === 'object' && 'message' in err &&
    typeof (err as { message: unknown }).message === 'string' &&
    /networkerror|failed to fetch|load failed|network request failed/i.test((err as { message: string }).message)
  ) return true;
  return false;
}

export interface UseOfflineMutationOptions<TData, TVars> {
  /** Identificador estável da mutação (ex: 'recebimento.confirm-unit'). */
  kind: string;
  /** Função executada online. */
  mutationFn: (vars: TVars) => Promise<TData>;
  /** Callbacks opcionais (passa direto pro useMutation). */
  onSuccess?: UseMutationOptions<TData, Error, TVars>['onSuccess'];
  onError?: UseMutationOptions<TData, Error, TVars>['onError'];
}

export interface UseOfflineMutationReturn<TData, TVars> {
  mutateAsync: (vars: TVars) => Promise<TData | null>;
  isPending: boolean;
  /** True quando última chamada caiu na fila offline. */
  queued: boolean;
  /** Limpa flag queued (UI reset). */
  resetQueued: () => void;
}

/**
 * Envolve useMutation com fallback offline: se navigator.onLine === false
 * OU mutationFn falha com erro de rede, chama `enqueue(kind, variables, user.id)`.
 * Retorna `null` quando enfileira (caller decide UX).
 *
 * Padrão de uso:
 *   const m = useOfflineMutation({
 *     kind: 'recebimento.confirm-unit',
 *     mutationFn: async (vars) => supabase.from('nfe_recebimentos').update(...).eq('id', vars.id),
 *   });
 *   const r = await m.mutateAsync({ id, status });
 *   if (m.queued) toast.info('Salvo offline — vai sincronizar quando conectar');
 */
export function useOfflineMutation<TData, TVars>({
  kind,
  mutationFn,
  onSuccess,
  onError,
}: UseOfflineMutationOptions<TData, TVars>): UseOfflineMutationReturn<TData, TVars> {
  const [queued, setQueued] = useState(false);
  // Dono do item da fila = a identidade REAL (`useAuth().user`). Nunca o display da lente
  // "Ver como": quem envia no flush é a sessão, e só a sessão do dono envia o item.
  const { user } = useAuth();
  const userId = user?.id ?? null;

  // Sem usuário não há dono — `enqueue` lançaria; aqui devolvemos o erro ORIGINAL (ou um de
  // rede) em vez de dizer "salvo offline" sobre algo que ninguém poderá enviar.
  const enfileirar = async (vars: TVars, erroOriginal: unknown): Promise<null> => {
    // Lente "Ver como" (recebimento 1.7, R13.6): a fila FURA o write-guard. Offline, o hook enfileira
    // sem tentar (o guard do client nunca é chamado) e o flush envia depois com a sessão REAL do master
    // — gravando como ele o que foi feito "vendo como" outra pessoa. Gate na fonte: nada entra na fila.
    if (isLensActive()) throw new LensReadOnlyError(kind);
    if (!userId) throw erroOriginal;
    await enqueue(kind, vars, userId);
    setQueued(true);
    return null;
  };

  const mutation = useMutation<TData, Error, TVars>({
    // Só `vars`: os services aceitam um 2º arg (`cliente`, o do dono no flush offline) — se o
    // react-query passar o contexto da mutação como 2º arg, ele não pode cair ali.
    mutationFn: (vars) => mutationFn(vars),
    onSuccess,
    onError,
  });

  const mutateAsync = async (vars: TVars): Promise<TData | null> => {
    // 1. Offline imediato → enfileira sem nem tentar.
    // `=== false` pelo mesmo motivo do guard de `isNetworkError`: com `onLine` ausente,
    // `!undefined` faria o hook enfileirar SEM SEQUER TENTAR a mutação.
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      return enfileirar(vars, new Error('Sem conexão e sem sessão — a ação não foi salva offline.'));
    }

    // 2. Online → tenta. Cai pra fila se erro de rede.
    try {
      setQueued(false);
      return await mutation.mutateAsync(vars);
    } catch (err) {
      if (isNetworkError(err)) return enfileirar(vars, err);
      throw err;
    }
  };

  return {
    mutateAsync,
    isPending: mutation.isPending,
    queued,
    resetQueued: () => setQueued(false),
  };
}
