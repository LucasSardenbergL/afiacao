export type Status =
  | 'pendente_aprovacao'
  | 'aprovado_aguardando_disparo'
  | 'bloqueado_guardrail'
  | 'disparado'
  | 'cancelado'
  | 'cancelado_humano'
  | 'expirado_sem_aprovacao'
  | string;

export type StatusEnvioPortal =
  | 'nao_aplicavel'
  | 'pendente_envio_portal'
  | 'enviando_portal'
  | 'enviado_portal'
  | 'sucesso_portal'
  | 'aceito_portal_sem_protocolo'
  | 'indeterminado_requer_conciliacao'
  | 'erro_retentavel'
  | 'erro_nao_retentavel'
  | 'falha_envio_portal';

export interface PedidoSugerido {
  id: number;
  empresa: string;
  fornecedor_nome: string;
  grupo_codigo: string | null;
  data_ciclo: string;
  horario_geracao: string | null;
  horario_corte_planejado: string | null;
  horario_disparo_real: string | null;
  valor_total: number;
  num_skus: number;
  pedido_anterior_valor: number | null;
  delta_vs_anterior_perc: number | null;
  status: Status;
  /** Disparo que não chegou ao desfecho: o Omie pode ter este PO. Com ele, o banco recusa o cancelamento. */
  disparo_claim_em?: string | null;
  /** Última tentativa de disparo; `disparo_claim_em` guarda a primeira. */
  disparo_claim_ultimo_em?: string | null;
  mensagem_bloqueio: string | null;
  omie_pedido_compra_numero: string | null;
  aprovado_em: string | null;
  aprovado_por: string | null;
  condicao_pagamento_codigo: string | null;
  condicao_pagamento_descricao: string | null;
  num_parcelas: number | null;
  dias_parcelas: string | null;
  condicao_origem: string | null;
  // Tracking de envio ao portal B2B
  status_envio_portal: StatusEnvioPortal | null;
  enviado_portal_em: string | null;
  portal_protocolo: string | null;
  portal_resposta: unknown;
  portal_screenshot_url: string | null;
  portal_tentativas: number | null;
  portal_proximo_retry_em: string | null;
  portal_erro: string | null;
  // Onda 5A: situação do pedido NO PORTAL Sayerlack, última observação aceita (escritor único: a varredura e a
  // importadora). `portal_situacao_protocolo` ≠ `portal_protocolo` ⇒ a leitura é de um protocolo anterior.
  // Situação 6 bloqueia o disparo no banco (claim). `select('*')` traz; antes da migration, ausentes.
  portal_situacao_codigo?: string | null;
  portal_situacao_texto?: string | null;
  portal_situacao_em?: string | null;
  portal_situacao_protocolo?: string | null;
  omie_pedido_compra_id?: string | null;
  // 5.2: divergência portal × app aberta (sayerlack_portal_divergencia.id). Não nula ⇒ o claim recusa; a saída é
  // aceitar o portal (sayerlack_aceitar_portal) ou o portal voltar. Escritor único: sayerlack_conferir_portal.
  portal_divergencia_aberta_id?: number | null;
  // Calendário de operação: a edge de disparo grava a chegada prevista e se o calendário (recesso/fechamento do
  // fornecedor ou da empresa) EMPURROU essa data. `select('*')` traz; antes da migration, ausentes.
  data_recebimento_prevista?: string | null;
  // Entrega confirmada no portal do fornecedor (YYYY-MM-DD) — base da prévia "recebe em" antes do disparo.
  portal_data_entrega?: string | null;
  recebimento_ajustado_calendario?: boolean | null;
  // Resposta do disparo (edge disparar-pedidos-aprovados). Em status='falha_envio',
  // resposta_canal.erro carrega o MOTIVO real da falha (ex.: "SKU(s) sem custo (preço
  // unitário 0)..."). Antes só era visível no banco — não aparecia na UI.
  resposta_canal: { erro?: string; [key: string]: unknown } | null;
  criado_em?: string | null;
  atualizado_em?: string | null;
  cancelado_em?: string | null;
  cancelado_por?: string | null;
  justificativa_cancelamento?: string | null;
  omie_registrado_em?: string | null;
  // PR5: split de pedidos grandes Sayerlack. Pai tem split_total preenchido
  // e status='split_em_filhos'. Filhos têm split_parent_id+split_lote+split_total
  // e status normal (aprovado_aguardando_disparo / disparado / etc).
  split_parent_id?: number | null;
  split_lote?: number | null;
  split_total?: number | null;
}

export interface CondicaoPagamento {
  codigo: string;
  descricao: string;
  num_parcelas: number | null;
  dias_parcelas: string | null;
}

export interface PedidoItem {
  id: number;
  // Os três números como TEXTO, do jeito que estão no banco. A aprovação os devolve para o servidor comparar: o preço com
  // promoção passa das 15 casas que o número do JavaScript guarda, e a comparação acusaria mudança que não houve.
  qtde_final_txt?: string | null;
  preco_unitario_txt?: string | null;
  fator_embalagem_portal_txt?: string | null;
  pedido_id: number;
  sku_codigo_omie: string;
  sku_descricao: string | null;
  estoque_atual: number | null; // efetivo no momento da geração = físico + a caminho − comprometido + código antigo
  // Snapshot do split do efetivo (migration 20260626150457). NULL em itens anteriores → UI cai no efetivo.
  estoque_fisico: number | null; // saldo físico = o que aparece no Omie
  estoque_a_caminho: number | null; // pendente de entrada + em trânsito
  // Vendido em pedido de venda aberto no Omie (sem NF), descontado pelo motor (migration 20261010210000).
  // NULL = o desconto não se aplica (SKU de grupo de equivalência, desligado, ou item anterior).
  estoque_comprometido?: number | null;
  // Saldo do código substituído que o motor somou ao efetivo (migration 20261224210000). NULL = nada entrou na conta.
  estoque_codigo_antigo?: number | null;
  estoque_minimo: number | null;
  // Enriquecido (JOIN manual em useDetalhesModal): produto ficou inativo no Omie DEPOIS da geração
  // do pedido (o pedido é snapshot congelado; a exibição não filtra). undefined = não checado.
  // Só visual (selo) — a trava money-path é no disparo (disparo-gate-helpers/edge).
  inativo_no_omie?: boolean;
  ponto_pedido: number | null;
  estoque_maximo: number | null;
  qtde_sugerida: number;
  qtde_final: number | null;
  preco_unitario: number | null;
  valor_linha: number | null;
  primeira_compra: boolean | null;
  ajustado_humano: boolean | null;
  modo_promocao: string | null; // 'flat' | 'forward_buying' | null — distingue o ajuste promocional do mínimo forçado
  // Unidades do PORTAL por unidade do Omie (sku_fornecedor_externo.fator_conversao) quando o MOTOR arredondou
  // qtde_final ao múltiplo da embalagem (36 L → 40 L = 8 baldes). null/undefined = não arredondou. 1 escritor:
  // gerar_pedidos_sugeridos_ciclo. Só visual (badge); a compra física é garantida pela edge no envio.
  fator_embalagem_portal?: number | null;
  // Rastro do TETO DE COBERTURA (B/C) do motor: a linha foi capada abaixo do "encher até o Emax".
  // qtde_sem_teto = o que o motor compraria sem o cap. Só visual (explica final < sugerida).
  teto_cobertura_aplicado?: boolean | null;
  qtde_sem_teto?: number | null;
  // Preço buscado no portal para item sem preço (migration 20261226233000). Só vale como origem enquanto
  // preco_portal_unitario for igual a preco_unitario: depois disso alguém, ou o envio, trocou o preço.
  preco_portal_unitario?: number | null;
  preco_portal_lido_em?: string | null;
  preco_portal_condicao?: string | null;
  preco_portal_motivo?: string | null; // por que segue sem preço
}
