import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';

/**
 * Política de lote da CONFERÊNCIA (Recebimento Fase 1 · PR 1.5 — lote não bloqueante, R0.4).
 *
 * Até o 1.5 a tela exigia lote + validade em TODA unidade contada, e a edge de efetivação recusava
 * qualquer NF com lote escaneado — beco sem saída (D1). Agora o lote é obrigatório só para a
 * CATEGORIA de produto que controla lote no cadastro do Omie (`produto_lote = "S"`); nas demais é
 * opcional (contar sem lote = não gravar linha em `nfe_lotes_escaneados`).
 *
 * Isto é só UX. Quem decide se a NF pode ir ao Omie é a edge `omie-nfe-recebimento`, consultando o
 * cadastro do Omie AO VIVO (o cache pode estar velho — caso cache "N" × Omie "S"). Por isso aqui o
 * desconhecido é "opcional": travar a contagem por falta de cache não protege nada que a edge já
 * não proteja, e prenderia a conferência da Colacor SC, que não tem cache.
 */
export type CategoriaLote = 'controla_lote' | 'sem_lote' | 'desconhecida';

/** Conta do cache `omie_products` por armazém. CC (Colacor SC) não tem cache — fica sem conta. */
const CONTA_DO_ARMAZEM: Readonly<Record<string, string>> = { OB: 'oben' };

export function contaDoArmazem(codigo: string | null | undefined): string | null {
  return CONTA_DO_ARMAZEM[(codigo ?? '').trim().toUpperCase()] ?? null;
}

/** Flag do cadastro → categoria. Ausente/outro valor = desconhecida (nunca "sem lote"). */
export function categoriaDoFlag(flag: unknown): CategoriaLote {
  if (typeof flag !== 'string') return 'desconhecida';
  const f = flag.trim().toUpperCase();
  if (f === 'S') return 'controla_lote';
  if (f === 'N') return 'sem_lote';
  return 'desconhecida';
}

export type DecisaoUnidade =
  | { ok: true; gravarLote: boolean }
  | { ok: false; motivo: 'lote_obrigatorio' | 'validade_sem_lote' };

/**
 * A unidade pode ser confirmada com o que o conferente preencheu?
 * - produto que controla lote: lote E validade obrigatórios (a captura é o insumo da Fase 5);
 * - demais: tudo opcional; validade sozinha não tem a que se ligar (o lote é a chave da linha).
 */
export function decidirUnidade(
  categoria: CategoriaLote,
  campos: { lote: string; validade: string },
): DecisaoUnidade {
  const temLote = campos.lote.trim() !== '';
  const temValidade = campos.validade.trim() !== '';
  if (categoria === 'controla_lote' && (!temLote || !temValidade)) return { ok: false, motivo: 'lote_obrigatorio' };
  if (!temLote && temValidade) return { ok: false, motivo: 'validade_sem_lote' };
  return { ok: true, gravarLote: temLote };
}

/**
 * Categoria de lote por produto (`produto_omie_id`) da NF, lida do cache da conta do armazém.
 * Erro de leitura LANÇA (o chamador mostra "desconhecida" — que é opcional — e a edge segue o gate).
 */
export function usePoliticaLote(armazem: string | null | undefined, produtoIds: ReadonlyArray<number>) {
  const conta = contaDoArmazem(armazem);
  const ids = [...new Set(produtoIds)].sort((a, b) => a - b);
  return useQuery({
    queryKey: ['recebimento_politica_lote', conta, ids],
    enabled: conta != null && ids.length > 0,
    queryFn: async (): Promise<Map<number, CategoriaLote>> => {
      const { data, error } = await supabase
        .from('omie_products')
        .select('omie_codigo_produto, metadata')
        .eq('account', conta as string)
        .in('omie_codigo_produto', ids)
        .order('omie_codigo_produto')
        .range(0, 999);
      if (error) throw error;
      const mapa = new Map<number, CategoriaLote>();
      for (const linha of data ?? []) {
        const meta = linha.metadata as Record<string, unknown> | null;
        mapa.set(Number(linha.omie_codigo_produto), categoriaDoFlag(meta?.produto_lote));
      }
      return mapa;
    },
  });
}
