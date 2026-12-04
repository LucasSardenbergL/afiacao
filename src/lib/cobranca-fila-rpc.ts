/**
 * Leitura CRUA da RPC `cobranca_fila`, com UMA chave de cache por empresa, dividida por todos os
 * leitores (a fila de /cobranca, o Combinado do dia e o placar da Visão do CEO).
 *
 * Por que existe: a home do master montava a MESMA chamada `cobranca_fila(empresa)` em duas chaves
 * diferentes (`['cobranca','fila',co]` no Combinado e `['financeiro-cockpit','cobranca-ceo',co]` no
 * placar) — 5 RPCs concorrentes onde 3 bastam. Cada uma recalcula a `v_ciclo_cliente_resumo` das
 * TRÊS empresas (o filtro de empresa não desce na view: ~1,5 s com o banco ocioso, medido em
 * 04/12/2026), e com o `retry: 2` global a rajada passava do `statement_timeout` de 8 s do
 * `authenticated` — derrubando junto leituras leves da mesma tela (a receita do dashboard, 70 ms
 * sozinha, tinha 41/41 timeouts colados num timeout da cobrança).
 *
 * Vive na plataforma (fora de `src/lib/cobranca/**`) para o financeiro e a cobrança dividirem a
 * chave sem um módulo importar o outro. Cada leitor deriva o SEU formato com `select` — a chave
 * guarda só as linhas cruas, então formato diferente não é motivo para chave diferente.
 *
 * Uma chave = UMA `queryFn`: duas funções na mesma chave dariam resultado conforme quem buscasse
 * primeiro (ver `cargo-comercial-cache.ts`). Erro LANÇA (fila não lida ≠ "ninguém deve").
 */
import { supabase } from '@/integrations/supabase/client';
import { fetchAllPages } from '@/lib/postgrest';

export type EmpresaCobranca = 'oben' | 'colacor' | 'colacor_sc';

/** Chave da fila crua de uma empresa — também a que o writer da cobrança invalida. */
export const chaveCobrancaFila = (company: EmpresaCobranca) => ['cobranca', 'fila', company] as const;

/**
 * Opções-base da query (chave + função). O leitor acrescenta `select` e, se quiser, a SUA cadência
 * (`refetchInterval` é por observador: a fila de /cobranca pola, o placar não — pôr o intervalo aqui
 * faria a home polar também a colacor_sc, que hoje só o placar lê).
 */
export const consultaCobrancaFila = (company: EmpresaCobranca) => ({
  queryKey: chaveCobrancaFila(company),
  staleTime: 60_000,
  // RPC set-returning pagina pelo canônico (capa silenciosa de 1.000 do PostgREST vale para .rpc()).
  queryFn: () =>
    fetchAllPages(
      (de, ate) =>
        supabase
          .rpc('cobranca_fila', { p_company: company })
          .select('*')
          .order('omie_codigo_cliente', { ascending: true })
          .range(de, ate),
      `cobranca_fila (${company})`,
    ),
});

/** Linha crua da RPC, como o PostgREST a devolve (tipo gerado do `types.ts`). */
export type LinhaCobrancaFila = Awaited<ReturnType<ReturnType<typeof consultaCobrancaFila>['queryFn']>>[number];
