import { useEffect, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { getQueuedByKind, subscribeToOfflineQueue } from '@/lib/offline-queue';
import {
  KIND_CONTAGEM,
  KIND_RECARGA,
  type ContagemPayload,
  type ContextoContagem,
  type RecargaPayload,
} from '@/lib/tint/contagem-wp';
import { lerACaminho, lerCatalogoWp, lerConversoes, lerEstimado, lerMaquinasAtivas } from '@/lib/tint/contagem-wp-rpc';

export const CHAVE_CONTAGEM_WP = ['tint-contagem-wp'] as const;

export interface ContextoComAviso extends ContextoContagem {
  /** A leitura do a caminho falhou (a pergunta do "chegou" vira obrigatória para todo WP). */
  aCaminhoFalhou: boolean;
}

/**
 * O que a tela precisa ANTES de contar: os WP, as máquinas ativas, as tabelas dos canisters e o a caminho.
 * Catálogo, máquinas e tabelas são obrigatórios (falha LANÇA — a tela mostra o erro, nunca uma lista vazia).
 * O a caminho é tolerado: sem ele a tela pergunta o "chegou" em todo WP (fail-closed), em vez de supor zero.
 */
export function useContextoContagemWp() {
  return useQuery({
    queryKey: [...CHAVE_CONTAGEM_WP, 'contexto'],
    queryFn: async (): Promise<ContextoComAviso> => {
      const agora = new Date();
      const [catalogo, maquinas, conversoes, aCaminho] = await Promise.all([
        lerCatalogoWp(),
        lerMaquinasAtivas(agora),
        lerConversoes(),
        lerACaminho(agora).then(
          (m) => ({ ok: true as const, m }),
          () => ({ ok: false as const }),
        ),
      ]);
      return {
        catalogo,
        maquinas,
        conversoes,
        aCaminhoMl: aCaminho.ok ? aCaminho.m : null,
        aCaminhoFalhou: !aCaminho.ok,
      };
    },
  });
}

/**
 * O estimado. Só o componente que aparece DEPOIS de uma contagem salva chama este hook (não ancorar a
 * leitura de quem conta); `contagemId` versiona a leitura, para cada contagem buscar a sua.
 */
export function useEstimadoWp(contagemId: string) {
  return useQuery({
    queryKey: [...CHAVE_CONTAGEM_WP, 'estimado', contagemId],
    queryFn: () => lerEstimado(new Date()),
  });
}

export interface PendentesNoAparelho {
  contagens: number;
  recargas: number;
  /** Maior nº de tentativas entre os pendentes (> 0 = já falhou ao reenviar). */
  maxTentativas: number;
}

function lerPendentes(userId: string | null): PendentesNoAparelho {
  const c = getQueuedByKind<ContagemPayload>(KIND_CONTAGEM, userId);
  const r = getQueuedByKind<RecargaPayload>(KIND_RECARGA, userId);
  return {
    contagens: c.length,
    recargas: r.length,
    maxTentativas: Math.max(0, ...c.map((m) => m.attempts), ...r.map((m) => m.attempts)),
  };
}

/** Contagens/recargas DESTE usuário ainda na fila offline do aparelho (re-renderiza quando a fila muda). */
export function usePendentesContagemWp(userId: string | null): PendentesNoAparelho {
  const [estado, setEstado] = useState<PendentesNoAparelho>(() => lerPendentes(userId));
  useEffect(() => subscribeToOfflineQueue(() => setEstado(lerPendentes(userId))), [userId]);
  return estado;
}
