// Peças das listas filtradas do Mercado (Promoções e Aumentos): a busca que só sobe para a URL na
// pausa da digitação, e a leitura que mantém a lista anterior SEM deixá-la passar por resposta nova.
import { useCallback, useEffect, useRef, useState } from "react";
import {
  desatualizado,
  estadoDeLeitura,
  naoConsegui,
  type EstadoSemLeitura,
  type FatiaDeQuery,
} from "@/lib/leitura/estado-de-leitura";

const PAUSA_DA_BUSCA_MS = 300;

/**
 * O input é controlado por um rascunho LOCAL: a navegação roda em transição (`v7_startTransition`), e um
 * input ligado direto à URL perde o cursor. `subirJa` (no blur) existe porque um timer pendente que
 * disparasse depois do clique em outra aba regravaria a URL antiga — e desfaria a troca de aba.
 */
export function useBuscaComPausa(valor: string, aplicar: (v: string) => void) {
  const [rascunho, setRascunho] = useState(valor);
  const enviado = useRef(valor);
  const atual = useRef({ rascunho, aplicar });
  atual.current = { rascunho, aplicar };

  const subirJa = useCallback(() => {
    const { rascunho: termo, aplicar: subir } = atual.current;
    if (termo === enviado.current) return;
    enviado.current = termo;
    subir(termo);
  }, []);

  useEffect(() => {
    if (rascunho === enviado.current) return;
    const timer = window.setTimeout(subirJa, PAUSA_DA_BUSCA_MS);
    return () => window.clearTimeout(timer);
  }, [rascunho, subirJa]);

  // Mudança de FORA (voltar no histórico). O termo que nós subimos volta igual ao `enviado` e não mexe,
  // senão apagaria o que foi digitado depois.
  useEffect(() => {
    if (valor === enviado.current) return;
    enviado.current = valor;
    setRascunho(valor);
  }, [valor]);

  /** Apaga também o que ainda não subiu; quem chama limpa a URL. */
  const limpar = useCallback(() => {
    enviado.current = "";
    setRascunho("");
  }, []);

  return { rascunho, setRascunho, subirJa, limpar };
}

/**
 * Leitura de uma lista com `placeholderData: keepPreviousData`. Enquanto a anterior está na tela o
 * react-query reporta `status: 'success'` — inclusive SEM REDE, quando a resposta nova nunca vem. Por
 * isso `isPlaceholderData` decide antes de `estadoDeLeitura`.
 */
export function leituraDaLista(q: FatiaDeQuery & { data: unknown; isPlaceholderData: boolean }): {
  /** Não há resposta para ESTE filtro: mostre o aviso no lugar da lista. */
  semLeitura: EstadoSemLeitura | null;
  /** A lista é deste filtro, mas a última atualização falhou. */
  velha: EstadoSemLeitura | null;
  /** A lista na tela é a do filtro ANTERIOR; a deste está a caminho. */
  buscando: boolean;
} {
  if (q.isPlaceholderData) {
    const parada = q.fetchStatus === "paused";
    return { semLeitura: parada ? "sem-rede" : null, velha: null, buscando: !parada };
  }
  const temDado = q.data !== undefined;
  const estado = estadoDeLeitura(q);
  return {
    semLeitura: !temDado && naoConsegui(estado) ? estado : null,
    velha: desatualizado(q, temDado),
    buscando: false,
  };
}

/** Valor da URL só vale se estiver no vocabulário; link velho ou digitado errado cai no padrão. */
export function valorConhecido(raw: string, opcoes: ReadonlyArray<{ value: string }>, padrao: string): string {
  return opcoes.some((o) => o.value === raw) ? raw : padrao;
}

/** Um fornecedor vindo da URL precisa aparecer no seletor mesmo fora da lista lida — senão filtra calado. */
export function comSelecionado(fornecedores: string[], selecionado: string, todos: string): string[] {
  if (selecionado === todos || fornecedores.includes(selecionado)) return fornecedores;
  return [...fornecedores, selecionado].sort();
}
