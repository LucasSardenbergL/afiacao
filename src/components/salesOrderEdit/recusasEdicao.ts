/** Vocabulário de `blocked` da ação `alterar_pedido` da edge `omie-vendas-sync` (o case `alterar_pedido` de
 *  index.ts + `BloqueioEdicao`/`recusaDo*` de ./edicao-omie.ts). Um valor NOVO na edge que não entre aqui cai em
 *  desfecho desconhecido ("recarregue e salve de novo") e o motivo some — `vocabularioBlocked.test.ts` compara as
 *  duas pontas e fica vermelho até este arquivo aprender o valor (revisão final /sales, P1 `cfop_ambiguo`). */

/** Recusas que a edge dá ANTES de tocar o Omie: o desfecho é conhecido (nada mudou). Qualquer outro `blocked`
 *  (ou nenhum, sem `success: true`) é desfecho desconhecido. */
export const RECUSAS_ANTES_DO_OMIE: readonly string[] = [
  'credito', 'tint_preco', 'atp', 'desconto_omie', 'edicao_concorrente', 'versao_ausente',
  'gemeo_omie', 'etapa_omie', 'leitura_omie_incompleta', 'cliente_omie', 'origem_omie', 'status_pedido',
  'conta_desconhecida', 'pedido_excluido', 'edicao_em_curso', 'edicao_divergente', 'cfop_ambiguo', 'pv_mudou_no_omie',
  'edicao_desligada',
];

/** `blocked` que trazem `motivo` legível: a tela só mostra o texto da edge. */
export const BLOQUEIOS_COM_MOTIVO: readonly string[] = [
  'gemeo_omie', 'etapa_omie', 'leitura_omie_incompleta', 'cliente_omie',
  'origem_omie', 'status_pedido', 'conta_desconhecida', 'pedido_excluido', 'versao_ausente', 'cfop_ambiguo',
  'pv_mudou_no_omie', 'edicao_desligada',
];

/** Diagnóstico do `cfop_ambiguo` (`DiagnosticoCfop` de `supabase/functions/omie-vendas-sync/edicao-omie.ts`, N4 da
 *  revisão final /sales): vai ao `track('pedido.edicao_bloqueada')`. As duas pontas são casadas em teste. */
export const DIAGNOSTICOS_CFOP = ['pv_sem_cfop', 'pv_misto', 'sku_ambiguo', 'sku_novo_cfop_por_produto'] as const;
