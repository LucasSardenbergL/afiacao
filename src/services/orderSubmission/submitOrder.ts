import { syncOrderToOmie } from '@/services/omieService';
import { logger } from '@/lib/logger';
import { mensagemDoErroEdge } from '@/lib/invoke-function';
import { DELIVERY_FEES, TIME_SLOTS } from '@/types';
import type {
  SubmitOrderParams,
  SubmitOrderResult,
  SubmitErrorEntry,
  LastOrderItem,
  BloqueioCreditoPedido,
  ParVencidoCredito,
} from './types';
import type { ServiceCartItem } from '@/hooks/unifiedOrder/types';
import {
  observacoesDaOsAfiacao,
  precoServicoParaExibicao,
  subtotalServicosParaExibicao,
  formatCustomerAddress,
  getToolName,
  missingAccountIdentities,
  resolveCustomerPhone,
  titularDoPedido,
} from './helpers';
import { buildPrintData } from './buildPrintData';
import { contasConfirmadasDoEnvio, todasConfirmadas } from './contasConfirmadas';
import { ensureSalesOrderRow, gravarCarrinhoDoEnvio } from './idempotency';
import { validarVendabilidade, bloqueioVendabilidade } from './vendabilidade';
import { findInvalidPricedProductItems, invalidPriceMessage } from './priceGuard';
import { parseBloqueioAtp, mensagemRecusasAtp } from './atp';
import type { BloqueioAtpPedido } from './atp';
import { aguardarRegistrosComTeto, desfechoDosErros, registrarDecisaoPrazo } from './prazoDecisao';
import { assinaturaServicosAfiacao, avisoOsAfiacaoDesatualizada } from './checkout-envelope';
import { falhasDaOrdemProducao, falhasDeTransporteOp } from './ordemProducao';
// O nome do cliente que sai do app (bloqueio de crédito, e-mail, lastOrderData) sem o CPF de MEI (M1, 2026-11-11).
import { nomeClienteExibicao } from '@/lib/omie/razao-exibicao';
// 2.2 · PR-B3: recibo por conta. Com o gate desligado (`rc === null`) nenhum destes é chamado.
import { reciboPorContaNoFront } from '@/lib/pedido/recibo-por-conta-gate';
import { abrirRascunhoConferindoPendentes, concluirContaPorRecibo, decidirEnvioDaConta, PASSO_ANTERIOR_NO_OMIE, type ContextoRecibo } from './recibo/fluxo';
import { linhasDaOs, linhasDoPv, precoDoServicoNoRecibo, type ContaRecibo, type ItemPvCorpo } from './recibo/linhas';
import { contaEnviada, type AcaoPreparo } from './recibo/estado';
import { comprovantePorRecibo } from './recibo/comprovante';

/** Resposta estruturada dos gates do edge (crédito Fase 2 / tint Fase 3 — não cria o PV). */
interface GateCreditoPayload {
  blocked?: string;
  gate?: { vencido?: number | null; titulos?: number | null; pares?: unknown; motivo?: string } | null;
  /** Fase 3: bloqueios do gate tintométrico (preço obsoleto/fórmula morta). */
  bloqueios?: Array<{ cor_id?: string; motivo?: string; detalhe?: string }>;
}

/** Mensagem acionável do bloqueio tintométrico (gate da fronteira, Fase 3). */
function mensagemBloqueioTint(
  conta: string,
  bloqueios?: Array<{ cor_id?: string; motivo?: string; detalhe?: string }>,
): string {
  const cores = [...new Set((bloqueios ?? []).map(b => b.cor_id).filter(Boolean))].join(', ');
  const detalhe = bloqueios?.[0]?.detalhe ? ` ${bloqueios[0].detalhe}.` : '';
  return (
    `Pedido ${conta} BLOQUEADO: o preço da tinta${cores ? ` (cor ${cores})` : ''} está desatualizado ou a fórmula mudou.${detalhe} ` +
    `Reprecifique o item pela tela de tinta (remova e adicione de novo) e reenvie.`
  );
}

const NOME_EMPRESA: Record<ParVencidoCredito['company'], string> = {
  oben: 'Oben',
  colacor: 'Colacor',
  colacor_sc: 'Colacor SC',
};

/** Pares do gate do grupo, validados — item malformado é DESCARTADO (nunca vira R$ 0).
 *  `vencido: null` explícito é VÁLIDO: par que segura com valor indeterminado (PAGTO PARCIAL). */
function paresDoGate(gate?: { pares?: unknown } | null): ParVencidoCredito[] {
  if (!Array.isArray(gate?.pares)) return [];
  return gate.pares.filter((p): p is ParVencidoCredito => {
    const q = p as Partial<ParVencidoCredito> | null;
    return !!q && typeof q.company === 'string' && q.company in NOME_EMPRESA
      && (q.vencido === null
        || (typeof q.vencido === 'number' && Number.isFinite(q.vencido) && q.vencido > 0));
  });
}

function mensagemBloqueioCredito(
  conta: string,
  gate?: { vencido?: number | null; titulos?: number | null; pares?: unknown; motivo?: unknown } | null,
): string {
  const sufixo = 'O pedido ficou salvo: um gestor pode aprovar uma exceção para ESTE pedido e aí é só reenviar.';
  // indeterminado ≠ atraso comprovado: não afirmar "vencido há 60+ dias" (Codex diff P2-4)
  if (gate?.motivo === 'piso_indeterminado') {
    return `Pedido ${conta} BLOQUEADO por crédito — há título em aberto no grupo com saldo ou vencimento ` +
      `não informado (a confirmar com o financeiro). ${sufixo}`;
  }
  if (gate?.motivo === 'excecao_anterior_nao_cobre_parcial') {
    return `Pedido ${conta} BLOQUEADO por crédito — a exceção aprovada não viu um título com pagamento ` +
      `parcial ou valor a confirmar. Peça ao gestor uma NOVA aprovação para este pedido e reenvie.`;
  }
  const pares = paresDoGate(gate);
  if (pares.length > 0) {
    const porEmpresa = pares
      .map((p) => `${NOME_EMPRESA[p.company]} ${p.vencido === null
        ? 'valor a confirmar'
        : `R$ ${p.vencido.toLocaleString('pt-BR', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`}`)
      .join(' · ');
    return (
      `Pedido ${conta} BLOQUEADO por crédito — vencido há 60+ dias no grupo: ${porEmpresa}. ` +
      `O pedido ficou salvo: um gestor pode aprovar uma exceção para ESTE pedido e aí é só reenviar.`
    );
  }
  const valor =
    typeof gate?.vencido === 'number'
      ? ` — R$ ${gate.vencido.toFixed(2)} vencido há 60+ dias${gate?.titulos ? ` (${gate.titulos} título${gate.titulos > 1 ? 's' : ''})` : ''}`
      : '';
  return (
    `Pedido ${conta} BLOQUEADO por crédito${valor}. O pedido ficou salvo: ` +
    `um gestor pode aprovar uma exceção para ESTE pedido e aí é só reenviar.`
  );
}

/**
 * Pure submitOrder function. Orchestrates:
 *  1. Insert sales_order Oben (abort everything if fails) + Omie sync (non-blocking).
 *  2. Insert sales_order Colacor (abort if fails) + Omie sync + auto-create production
 *     orders for "produto acabado" (tipo_produto 04/4).
 *  3. Sync afiação OS to Omie (non-blocking).
 *  4. Build print data and last-order summary.
 */
export async function submitOrder(params: SubmitOrderParams): Promise<SubmitOrderResult> {
  const {
    customer, customerUserId, user, cart, subtotals, volumes,
    payment, delivery, meta, companyProfiles, defaultProductionAssigneeId,
    getServicePrice, supabase, isCustomerMode = false,
    checkoutId, origem = null, atendimentoId = null, atpBackorder, prazoDecisao,
    afiacaoJaEnviada = null, aoConfirmarOsAfiacao, afiacaoPendente = false, aoIniciarOsAfiacao,
    reciboPorConta = reciboPorContaNoFront(),
    envelopeEmConflito = false,
  } = params;
  const { obenProductItems, colacorProductItems, serviceItems } = cart;
  const errors: SubmitErrorEntry[] = [];
  const results: string[] = [];
  const bloqueiosCredito: BloqueioCreditoPedido[] = [];
  let bloqueioAtp: BloqueioAtpPedido | null = null;
  // Frente B (PR1): registros da decisão de prazo correm em PARALELO ao resto do envio e são
  // esperados com teto só no fim — a auditoria da Oben nunca segura o PV da Colacor (Codex P1 #3).
  const registrosPrazo: Promise<void>[] = [];

  if (!obenProductItems.length && !colacorProductItems.length && !serviceItems.length) {
    return {
      success: false,
      results: [],
      printDataList: [],
      lastOrderData: null,
      errors: [{ step: 'validate', message: 'Carrinho vazio' }],
      allConfirmed: false,
    };
  }

  // ── Guard PR 8.2: o cliente do pedido NUNCA é o vendedor ──
  // Antes, staff sem `customerUserId` (busca do cadastro falhou ou cliente sem cadastro no app) gravava
  // `customer_user_id = user.id` — o pedido nascia no nome do VENDEDOR e o telefone dele sobrescrevia o
  // do Omie. Autoatendimento: o cliente é o próprio usuário. Staff sem cadastro confirmado: aborta antes
  // de qualquer insert ou chamada ao ERP (a tela manda "Trocar" e selecionar de novo).
  // Mesmo helper do orçamento (onda D 4b-2, #4251): staff sem vínculo → null → recusa antes de gravar.
  const clienteDoPedidoId = titularDoPedido(customerUserId, user.id, isCustomerMode);
  if (!clienteDoPedidoId) {
    return {
      success: false,
      results: [],
      printDataList: [],
      lastOrderData: null,
      errors: [{
        step: 'validate_cliente',
        message: 'Não foi possível identificar o cliente no app. Use “Trocar” e selecione o cliente de novo antes de enviar.',
      }],
      allConfirmed: false,
    };
  }

  // ── Guard ATP (fase 2): modo cliente NÃO vende produto Oben ──
  // Por UI o autoatendimento só monta serviços de afiação, mas não havia guard
  // imperativo — e a reserva de estoque assume ator staff (a RPC recusaria com
  // 42501, que NUNCA pode virar painel de backorder). Item Oben aqui = anomalia:
  // aborta ANTES de qualquer insert, com mensagem honesta (achado Codex, P0).
  if (isCustomerMode && obenProductItems.length > 0) {
    return {
      success: false,
      results: [],
      printDataList: [],
      lastOrderData: null,
      errors: [{
        step: 'validate_atp_modo_cliente',
        message: 'Produtos Oben não são vendidos pelo autoatendimento — fale com seu vendedor para fechar este pedido.',
      }],
      allConfirmed: false,
    };
  }

  // ── Guard money-path: nenhum item de PRODUTO pode ter preço ≤ 0 ──
  // O input do carrinho vira 0 ao esvaziar (parseFloat||0) e o cockpit/Régua filtram
  // preco>0, então um produto zerado fica invisível e enviaria um PV com valor zerado
  // (prejuízo / pedido inválido no Omie). Bloqueia o pedido INTEIRO (fail-closed) antes
  // de qualquer insert ou chamada ao ERP. Serviço de afiação fica de fora (preço 0 = "a orçar").
  const invalidPriced = findInvalidPricedProductItems([...obenProductItems, ...colacorProductItems]);
  if (invalidPriced.length > 0) {
    return {
      success: false,
      results: [],
      printDataList: [],
      lastOrderData: null,
      errors: [{ step: 'validate_price', message: invalidPriceMessage(invalidPriced) }],
      allConfirmed: false,
    };
  }

  // ── Preflight de identidade por-conta (fail-closed) — APENAS staff ──
  // Cada conta Omie tem código de cliente próprio; NUNCA enviar o código de uma
  // conta para outra (o fallback antigo `|| codigo_cliente` registrava o pedido
  // no cliente errado). Se uma conta COM itens não tem identidade resolvida,
  // bloqueia o envio INTEIRO antes de qualquer insert — não enviar pela metade
  // num pedido multi-conta nem registrar na conta errada.
  // Modo cliente (autoatendimento) usa cliente sintético (codigo_cliente=0, sem
  // código por-conta) e só tem itens de afiação; lá o edge resolve a identidade
  // por user/documento → não aplicar o preflight (senão bloquearia toda OS).
  if (!isCustomerMode) {
    const missingIdentities = missingAccountIdentities({
      hasOben: obenProductItems.length > 0,
      hasColacor: colacorProductItems.length > 0,
      hasAfiacao: serviceItems.length > 0,
      codigoCliente: customer.codigo_cliente,
      codigoClienteColacor: customer.codigo_cliente_colacor,
      codigoClienteAfiacao: customer.codigo_cliente_afiacao,
    });
    if (missingIdentities.length > 0) {
      return {
        success: false,
        results: [],
        printDataList: [],
        lastOrderData: null,
        errors: [{
          step: 'validate_identity',
          message: `Não foi possível confirmar o cadastro do cliente na(s) conta(s): ${missingIdentities.join(', ')} (provável falha temporária do Omie). O pedido NÃO foi enviado — evita registrar na conta errada. Para revalidar, re-selecione o cliente (atenção: isso limpa o carrinho).`,
        }],
        allConfirmed: false,
      };
    }
  }

  // ── Preflight de vendabilidade (fail-closed) — fronteira money-path ──
  // O filtro de catálogo (wizard/tint) é UX; a GARANTIA de não vender inativo é aqui.
  // Rascunho restaurado e o cache de 10min do catálogo podem trazer um produto que
  // ficou inativo no Omie DEPOIS da seleção (useCart aceita qualquer Product) →
  // revalida `ativo` no banco antes de criar qualquer sales_order/PV. Serviços de
  // afiação não passam (não são omie_products vendáveis).
  const vend = await validarVendabilidade(supabase, [...obenProductItems, ...colacorProductItems]);
  const bloqueioVend = bloqueioVendabilidade(vend);
  if (bloqueioVend) {
    return {
      success: false,
      results: [],
      printDataList: [],
      lastOrderData: null,
      errors: [{ step: 'validate_vendabilidade', message: bloqueioVend }],
      allConfirmed: false,
    };
  }

  const storedAddress = formatCustomerAddress(delivery.selectedAddress, customer);
  const storedPhone = await resolveCustomerPhone(supabase, customer, clienteDoPedidoId, user.id);

  // ── 2.2 · PR-B3: recibo por conta (gate do front; autoatendimento fica no legado) ──
  // O rascunho no servidor deste checkout passa a ser a identidade do pedido: o `checkout_id` dos PVs e o `order_id`
  // da OS. Falhar aqui aborta ANTES de qualquer insert ou chamada ao ERP.
  let rc: ContextoRecibo | null = null;
  // B8 (P1): o envelope em conflito (outro carrinho comprometido no mesmo checkout) só segue pelo recibo, onde o
  // `preparar_envio` e a resolução da tentativa anterior decidem. Fora dele vale a barreira antiga: nada sai.
  const recusaDoConflito = (): SubmitOrderResult => ({
    success: false,
    results: [],
    printDataList: [],
    lastOrderData: null,
    errors: [{
      step: 'conflito_envelope',
      message: 'Há um envio pendente para este cliente com outro carrinho. Reenvie o pedido pendente (mesmo carrinho) ou limpe o cliente para começar um novo. Nada foi enviado.',
    }],
    allConfirmed: false,
  });
  if (envelopeEmConflito && (!reciboPorConta || isCustomerMode)) return recusaDoConflito();
  if (reciboPorConta && !isCustomerMode) {
    const contas: ContaRecibo[] = [
      ...(obenProductItems.length > 0 ? ['oben' as const] : []),
      ...(colacorProductItems.length > 0 ? ['colacor' as const] : []),
      ...(serviceItems.length > 0 ? ['afiacao' as const] : []),
    ];
    const aberto = await abrirRascunhoConferindoPendentes(supabase, clienteDoPedidoId, checkoutId);
    if (!aberto.ok) {
      return {
        success: false,
        results: [],
        printDataList: [],
        lastOrderData: null,
        // B9: o aviso do pedido anterior no Omie tem passo próprio — a tela o mostra fixo, não como erro que some.
        errors: [{ step: 'anteriorNoOmie' in aberto && aberto.anteriorNoOmie ? PASSO_ANTERIOR_NO_OMIE : 'recibo_rascunho', message: aberto.mensagem }],
        allConfirmed: false,
      };
    }
    // B4a (P1-4): envelope começado no legado termina no legado (o servidor decide, sob o lock do vendedor+titular).
    if (aberto.legado && envelopeEmConflito) return recusaDoConflito();
    if (!aberto.legado) rc = { rascunhoId: aberto.rascunhoId, contas, estados: {} };
  }
  const checkoutDoPedido = rc ? rc.rascunhoId : checkoutId;

  // B8 (P2): o carrinho da linha que já existia só é gravado depois de o `preparar_envio` decidir `enviar` numa tentativa
  // NOVA. No reenvio da mesma tentativa (`reenvio`), no "já enviado" e na recusa, a linha fica com o carrinho da
  // tentativa que foi ao Omie. Falhar a gravação vira recusa: o PV não sai com itens que a linha não tem.
  const comCarrinhoGravado = async (
    acao: AcaoPreparo,
    salesOrderId: string,
    adiado: boolean,
    carrinho: Parameters<typeof gravarCarrinhoDoEnvio>[2],
  ): Promise<AcaoPreparo> => {
    if (!adiado || acao.tipo !== 'enviar' || acao.reenvio === true) return acao;
    const gravado = await gravarCarrinhoDoEnvio(supabase, salesOrderId, carrinho);
    return gravado.ok ? acao : { tipo: 'recusar', reciboId: acao.reciboId, mensagem: gravado.mensagem };
  };

  // ──────────────── Oben ────────────────
  if (obenProductItems.length > 0) {
    const itemsPayload = obenProductItems.map(c => ({
      product_id: c.product.id,
      omie_codigo_produto: c.product.omie_codigo_produto,
      codigo: c.product.codigo,
      descricao: c.product.descricao,
      unidade: c.product.unidade,
      quantidade: c.quantity,
      valor_unitario: c.unit_price,
      valor_total: c.quantity * c.unit_price,
      ...(c.tint_cor_id ? {
        tint_cor_id: c.tint_cor_id,
        tint_nome_cor: c.tint_nome_cor,
        tint_formula_id: c.tint_formula_id,
        // Fase 3: fonte/desconto declarados — auditoria no jsonb + insumo do gate
        ...(c.tint_price_source ? {
          tint_price_source: c.tint_price_source,
          tint_discount_pct: c.tint_discount_pct ?? 0,
          ...(c.tint_preco_sem_desconto != null ? { tint_preco_sem_desconto: c.tint_preco_sem_desconto } : {}),
        } : {}),
      } : {}),
    }));

    // B8: os campos da linha num lugar só — o insert, o reuso (legado) e a gravação depois do `enviar` (recibo).
    const camposDaLinhaOben = {
      customer_user_id: clienteDoPedidoId,
      created_by: user.id,
      items: itemsPayload,
      subtotal: subtotals.oben,
      total: subtotals.oben,
      notes: meta.notes || null,
      // Âncora money-path (P0-B): documento do cliente REAL (raw) p/ o edge derivar o código Omie
      // por-conta na fronteira — imune ao cliente do pedido (que antes do 8.2 podia virar o vendedor).
      customer_document: customer.cnpj_cpf || null,
      customer_address: storedAddress,
      customer_phone: storedPhone,
      ready_by_date: meta.readyByDate || null,
    };
    let salesOrderId: string;
    let alreadySent: boolean;
    let pvDivergente = false;
    let carrinhoAdiado = false;
    try {
      const ensured = await ensureSalesOrderRow(supabase, {
        checkoutId: checkoutDoPedido, account: 'oben', origem, atendimentoId,
        adiarCarrinho: rc !== null,
        fields: camposDaLinhaOben,
      });
      salesOrderId = ensured.id;
      alreadySent = ensured.alreadySent;
      pvDivergente = ensured.pvDivergente === true;
      carrinhoAdiado = ensured.carrinhoAdiado === true;
    } catch (e: unknown) {
      const message = e instanceof Error ? e.message : 'Erro ao inserir pedido Oben';
      logger.critical('Failed to ensure sales_order in Supabase — aborting', {
        stage: 'supabase_insert',
        account: 'oben',
        customerId: customer.codigo_cliente,
        customerUserId: clienteDoPedidoId,
        itemCount: obenProductItems.length,
        error: e,
      });
      return {
        rascunhoId: rc?.rascunhoId ?? null,
        success: false,
        results,
        printDataList: [],
        lastOrderData: null,
        errors: [{ step: 'insert_oben', message }],
        allConfirmed: false,
      };
    }

    const errosAntesOben = errors.length;
    const resultadosAntesOben = results.length;
    const itensCorpoOben = obenProductItems.map(c => ({
      omie_codigo_produto: c.product.omie_codigo_produto,
      quantidade: c.quantity,
      valor_unitario: c.unit_price,
      descricao: c.product.descricao,
      ...(c.tint_cor_id ? {
        tint_cor_id: c.tint_cor_id,
        tint_nome_cor: c.tint_nome_cor,
        // Fase 3: o gate da fronteira revalida a fonte declarada
        ...(c.tint_formula_id ? { tint_formula_id: c.tint_formula_id } : {}),
        ...(c.tint_price_source ? {
          tint_price_source: c.tint_price_source,
          tint_discount_pct: c.tint_discount_pct ?? 0,
          ...(c.tint_preco_sem_desconto != null ? { tint_preco_sem_desconto: c.tint_preco_sem_desconto } : {}),
        } : {}),
      } : {}),
    }));
    // 2.2 · B3: com recibo, quem decide "já enviado" é o `preparar_envio`, não o PID local nem a marca do navegador.
    const acaoOben: AcaoPreparo | null = rc
      ? await comCarrinhoGravado(await decidirEnvioDaConta(supabase, rc, {
        account: 'oben', linhas: linhasDoPv(itensCorpoOben as ItemPvCorpo[]), salesOrderId,
        condicoes: { codigo_parcela: payment.parcelaOben || null },
      }), salesOrderId, carrinhoAdiado, camposDaLinhaOben)
      : null;
    if (acaoOben && acaoOben.tipo !== 'enviar') {
      // recusa ou já enviado: nenhuma chamada ao ERP — o fecho pelo recibo abaixo decide o estado.
    } else if (alreadySent && pvDivergente && !acaoOben) {
      // ATP 3.3: o PV foi vinculado por duplicidade e tem OUTROS itens — o carrinho atual NÃO
      // está no Omie. Nunca "já enviado" (limparia o carrinho e imprimiria itens que o ERP não tem).
      results.push('PV Oben (já no Omie com itens diferentes)');
      errors.push({ step: 'pv_divergente_oben', message: 'O pedido Oben já existe no Omie com os itens de uma tentativa anterior, diferentes do carrinho atual. Corrija os itens direto no Omie — não reenvie.' });
    } else if (alreadySent && !acaoOben) {
      results.push('PV Oben (já enviado)');
    } else {
      try {
        const { data: omieResult, error: omieError } = await supabase.functions.invoke('omie-vendas-sync', {
          body: {
            action: 'criar_pedido', account: 'oben', sales_order_id: salesOrderId,
            codigo_cliente: customer.codigo_cliente,
            codigo_vendedor: customer.codigo_vendedor,
            items: itensCorpoOben,
            observacao: meta.notes,
            codigo_parcela: payment.parcelaOben,
            quantidade_volumes: volumes.oben || undefined,
            ordem_compra: meta.ordemCompra || undefined,
            // ATP fase 2: capability — este caller entende blocked:'atp' (sem
            // ela o edge fica em modo advisory p/ não quebrar bundle antigo).
            atp_capaz: true,
            ...(atpBackorder ? { atp_backorder: atpBackorder } : {}),
            ...(acaoOben?.tipo === 'enviar' ? { recibo_id: acaoOben.reciboId } : {}),
          },
        });
        if (!omieError) {
          const gatePayload = omieResult as GateCreditoPayload | null;
          const atpOben = parseBloqueioAtp(omieResult);
          if (gatePayload?.blocked === 'credito') {
            // Trava Fase 2: o edge NÃO criou o PV — degradar honesto, nunca "parecer enviado".
            results.push('PV Oben (bloqueado: crédito)');
            errors.push({ step: 'bloqueio_credito_oben', message: mensagemBloqueioCredito('Oben', gatePayload.gate) });
            bloqueiosCredito.push({
              account: 'oben',
              salesOrderId,
              omieCodigoCliente: customer.codigo_cliente,
              nomeCliente: nomeClienteExibicao(customer),
              vencido: typeof gatePayload.gate?.vencido === 'number' ? gatePayload.gate.vencido : null,
              titulos: typeof gatePayload.gate?.titulos === 'number' ? gatePayload.gate.titulos : null,
              pares: paresDoGate(gatePayload.gate),
            });
          } else if (gatePayload?.blocked === 'tint_preco') {
            // Gate tint Fase 3: preço obsoleto/fórmula morta — o edge NÃO criou o PV.
            // O pedido local fica salvo; reprecificar no balcão e reenviar.
            results.push('PV Oben (bloqueado: preço tinta)');
            errors.push({ step: 'bloqueio_tint_oben', message: mensagemBloqueioTint('Oben', gatePayload.bloqueios) });
          } else if (atpOben) {
            // Gate ATP fase 2: sem saldo p/ reservar (ou verificação indisponível) —
            // o edge NÃO criou o PV. O pedido local fica salvo; a UI abre o painel
            // de backorder EXPLÍCITO com o contexto estruturado (nunca silencioso).
            bloqueioAtp = atpOben;
            results.push('PV Oben (bloqueado: estoque)');
            const porSku = new Map(obenProductItems.map(c => [c.product.omie_codigo_produto, c.product.descricao]));
            errors.push({
              step: 'bloqueio_atp_oben',
              message: atpOben.tipo === 'verificacao_indisponivel'
                ? `Pedido Oben BLOQUEADO: não foi possível verificar a disponibilidade de estoque${atpOben.detalhe ? ` (${atpOben.detalhe})` : ''}. O pedido ficou salvo.`
                : `Pedido Oben BLOQUEADO: ${mensagemRecusasAtp(atpOben.recusas, porSku)} O pedido ficou salvo para a decisão de backorder.`,
            });
          } else if ((omieResult as { success?: boolean } | null)?.success === false || (omieResult as { blocked?: string } | null)?.blocked) {
            // Fail-closed p/ bloqueio DESCONHECIDO (gate futuro do edge que esta
            // versão não conhece): tratar como sucesso pareceria enviado sem PV
            // no Omie (lição Codex 2026-08-06 — era o furo do bundle antigo).
            const b = (omieResult as { blocked?: string }).blocked ?? 'sem detalhe';
            results.push(`PV Oben (bloqueado: ${b})`);
            errors.push({
              step: 'bloqueio_desconhecido_oben',
              message: `Pedido Oben bloqueado pelo servidor (${b}) — o PV NÃO foi criado. Atualize a página (pode haver versão nova do app) e reenvie.`,
            });
          } else {
            results.push(`PV Oben ${omieResult?.omie_numero_pedido || ''}`);
          }
        } else {
          results.push('PV Oben (pendente ERP)');
          errors.push({ step: 'sync_oben_omie', message: (await mensagemDoErroEdge(omieError)) || omieError.message || 'Falha ao sincronizar Oben com Omie' });
        }
      } catch (e: unknown) {
        const message = e instanceof Error ? e.message : 'Falha ao sincronizar Oben com Omie';
        logger.error('Oben Omie sync exception', {
          stage: 'omie_sync',
          account: 'oben',
          customerId: customer.codigo_cliente,
          salesOrderId,
          error: e,
        });
        results.push('PV Oben (pendente ERP)');
        errors.push({ step: 'sync_oben_omie', message });
      }
    }
    if (rc && acaoOben) {
      await concluirContaPorRecibo(supabase, rc, {
        account: 'oben', acao: acaoOben, rotulo: 'PV Oben', errors, results,
        errosAntes: errosAntesOben, resultadosAntes: resultadosAntesOben,
      });
    }
    // Frente B (PR1): decisão de prazo do aviso, gravada com o DESFECHO desta tentativa. Fail-open.
    if (prazoDecisao?.oben) {
      registrosPrazo.push(registrarDecisaoPrazo(supabase, {
        estado: prazoDecisao.oben, salesOrderId, parcelaEscolhida: payment.parcelaOben, formas: payment.formasPagamentoOben,
        desfecho: desfechoDosErros(errors.slice(errosAntesOben).map(e => e.step), acaoOben ? acaoOben.tipo === 'ja_enviado' : alreadySent, 'oben'),
      }));
    }
  }

  // ──────────────── Colacor ────────────────
  if (colacorProductItems.length > 0) {
    const itemsPayload = colacorProductItems.map(c => ({
      product_id: c.product.id,
      omie_codigo_produto: c.product.omie_codigo_produto,
      codigo: c.product.codigo,
      descricao: c.product.descricao,
      unidade: c.product.unidade,
      quantidade: c.quantity,
      valor_unitario: c.unit_price,
      valor_total: c.quantity * c.unit_price,
    }));

    // B8: os campos da linha num lugar só — o insert, o reuso (legado) e a gravação depois do `enviar` (recibo).
    const camposDaLinhaColacor = {
      customer_user_id: clienteDoPedidoId,
      created_by: user.id,
      items: itemsPayload,
      subtotal: subtotals.colacor,
      total: subtotals.colacor,
      notes: meta.notes || null,
      customer_document: customer.cnpj_cpf || null,
      customer_address: storedAddress,
      customer_phone: storedPhone,
      ready_by_date: meta.readyByDate || null,
    };
    let salesOrderId: string;
    let alreadySent: boolean;
    let pvDivergente = false;
    let carrinhoAdiado = false;
    try {
      const ensured = await ensureSalesOrderRow(supabase, {
        checkoutId: checkoutDoPedido, account: 'colacor', origem, atendimentoId,
        adiarCarrinho: rc !== null,
        fields: camposDaLinhaColacor,
      });
      salesOrderId = ensured.id;
      alreadySent = ensured.alreadySent;
      pvDivergente = ensured.pvDivergente === true;
      carrinhoAdiado = ensured.carrinhoAdiado === true;
    } catch (e: unknown) {
      const message = e instanceof Error ? e.message : 'Erro ao inserir pedido Colacor';
      logger.critical('Failed to ensure sales_order in Supabase — aborting', {
        stage: 'supabase_insert',
        account: 'colacor',
        customerId: customer.codigo_cliente_colacor || customer.codigo_cliente,
        customerUserId: clienteDoPedidoId,
        itemCount: colacorProductItems.length,
        error: e,
      });
      return {
        rascunhoId: rc?.rascunhoId ?? null,
        success: false,
        results,
        printDataList: [],
        lastOrderData: null,
        errors: [...errors, { step: 'insert_colacor', message }],
        allConfirmed: false,
      };
    }

    const errosAntesColacor = errors.length;
    // 2.2 · B3: a OP de produto acabado só roda no ramo de SUCESSO da edge; o fecho pelo recibo precisa saber se passou.
    let opColacorTratada = false;
    const resultadosAntesColacor = results.length;
    const itensCorpoColacor = colacorProductItems.map(c => ({
      omie_codigo_produto: c.product.omie_codigo_produto,
      quantidade: c.quantity,
      valor_unitario: c.unit_price,
    }));
    const acaoColacor: AcaoPreparo | null = rc
      ? await comCarrinhoGravado(await decidirEnvioDaConta(supabase, rc, {
        account: 'colacor', linhas: linhasDoPv(itensCorpoColacor as ItemPvCorpo[]), salesOrderId,
        condicoes: { codigo_parcela: payment.parcelaColacor || null },
      }), salesOrderId, carrinhoAdiado, camposDaLinhaColacor)
      : null;
    if (acaoColacor && acaoColacor.tipo !== 'enviar') {
      // recusa ou já enviado: nenhuma chamada ao ERP (nem OP) — o fecho pelo recibo abaixo decide o estado.
    } else if (alreadySent && pvDivergente && !acaoColacor) {
      // ATP 3.3: o PV foi vinculado por duplicidade e tem OUTROS itens — o carrinho atual NÃO
      // está no Omie. Nunca "já enviado" (limparia o carrinho e imprimiria itens que o ERP não tem).
      results.push('PV Colacor (já no Omie com itens diferentes)');
      errors.push({ step: 'pv_divergente_colacor', message: 'O pedido Colacor já existe no Omie com os itens de uma tentativa anterior, diferentes do carrinho atual. Corrija os itens direto no Omie — não reenvie.' });
    } else if (alreadySent && !acaoColacor) {
      results.push('PV Colacor (já enviado)');
    } else {
      try {
        const { data: omieResult, error: omieError } = await supabase.functions.invoke('omie-vendas-sync', {
          body: {
            action: 'criar_pedido', account: 'colacor', sales_order_id: salesOrderId,
            // Identidade Colacor garantida pelo preflight (staff; Colacor não existe em modo cliente).
            codigo_cliente: customer.codigo_cliente_colacor!,
            // Vendedor é por-conta: NUNCA cair no vendedor Oben (comissão na conta errada). Ausente = null (edge tolera).
            codigo_vendedor: customer.codigo_vendedor_colacor ?? null,
            items: itensCorpoColacor,
            observacao: meta.notes,
            codigo_parcela: payment.parcelaColacor,
            quantidade_volumes: volumes.colacor || undefined,
            ordem_compra: meta.ordemCompra || undefined,
            ...(acaoColacor?.tipo === 'enviar' ? { recibo_id: acaoColacor.reciboId } : {}),
          },
        });
        const gatePayloadColacor = !omieError ? (omieResult as GateCreditoPayload | null) : null;
        const colacorBloqueadoDesconhecido = !omieError
          && gatePayloadColacor?.blocked !== 'credito'
          && (((omieResult as { success?: boolean } | null)?.success === false)
            || Boolean((omieResult as { blocked?: string } | null)?.blocked));
        if (!omieError && gatePayloadColacor?.blocked === 'credito') {
          // Trava Fase 2: o edge NÃO criou o PV — degradar honesto, nunca "parecer enviado".
          results.push('PV Colacor (bloqueado: crédito)');
          errors.push({ step: 'bloqueio_credito_colacor', message: mensagemBloqueioCredito('Colacor', gatePayloadColacor.gate) });
          bloqueiosCredito.push({
            account: 'colacor',
            salesOrderId,
            // Identidade Colacor garantida pelo preflight (o invoke acima já a usou).
            omieCodigoCliente: customer.codigo_cliente_colacor!,
            nomeCliente: nomeClienteExibicao(customer),
            vencido: typeof gatePayloadColacor.gate?.vencido === 'number' ? gatePayloadColacor.gate.vencido : null,
            titulos: typeof gatePayloadColacor.gate?.titulos === 'number' ? gatePayloadColacor.gate.titulos : null,
            pares: paresDoGate(gatePayloadColacor.gate),
          });
        } else if (colacorBloqueadoDesconhecido) {
          // Fail-closed p/ bloqueio DESCONHECIDO no Colacor (inclui tint_preco,
          // que este bloco nunca tratou, e gates futuros): sucesso aparente sem
          // PV no Omie era o furo do bundle antigo (lição Codex 2026-08-06).
          const b = (omieResult as { blocked?: string } | null)?.blocked ?? 'sem detalhe';
          results.push(`PV Colacor (bloqueado: ${b})`);
          errors.push({
            step: 'bloqueio_desconhecido_colacor',
            message: `Pedido Colacor bloqueado pelo servidor (${b}) — o PV NÃO foi criado. Atualize a página (pode haver versão nova do app) e reenvie.`,
          });
        } else if (!omieError) {
          results.push(`PV Colacor ${omieResult?.omie_numero_pedido || ''}`);
          opColacorTratada = true;
          // Auto-create production orders for "produto acabado"
          const produtoAcabadoItems = colacorProductItems.filter(c => {
            // Coluna dedicada tipo_produto (Migration 2026-06-04) com fallback ao metadata legado.
            const tp = c.product.tipo_produto ?? c.product.metadata?.tipo_produto;
            return tp === '04' || tp === 4 || tp === '4';
          });
          if (produtoAcabadoItems.length > 0) {
            if (!defaultProductionAssigneeId) {
              errors.push({
                step: 'create_production_order',
                message: 'Responsável padrão de produção não configurado (Governance > Settings).',
              });
              logger.warn('Skipping production order: default_production_assignee_id is not set', {
                stage: 'op_creation',
                account: 'colacor',
                salesOrderId,
                produtoAcabadoCount: produtoAcabadoItems.length,
              });
            } else {
              // Para o aviso de transporte (sem quantidade: a conferência é de quem cuida da produção).
              const itensEnviadosOp = produtoAcabadoItems.map(c => c.product.descricao || c.product.codigo);
              try {
                // 8.4: o invoke NÃO lança — antes `error` e o desfecho eram ignorados e a OP recusada pelo
                // Omie saía como "criada". A edge v1.48 devolve o desfecho por item (./ordemProducao.ts lê também a resposta da v1.47).
                const { data: opData, error: opError } = await supabase.functions.invoke('omie-vendas-sync', {
                  body: {
                    action: 'criar_ordem_producao', account: 'colacor',
                    sales_order_id: salesOrderId,
                    items: produtoAcabadoItems.map(c => ({
                      product_id: c.product.id,
                      omie_codigo_produto: c.product.omie_codigo_produto,
                      codigo: c.product.codigo,
                      descricao: c.product.descricao,
                      quantidade: c.quantity,
                      unidade: c.product.unidade,
                      assigned_to: defaultProductionAssigneeId,
                      // Data prometida → previsão da OP no Omie e prazo da OP local (antes ia hoje / nulo).
                      ready_by_date: meta.readyByDate || null,
                    })),
                  },
                });
                // Erro de transporte: a edge pode ter criado parte das OPs — aviso por produto, erro cru só no log.
                const erroTransporteOp = opError
                  ? (await mensagemDoErroEdge(opError)) || opError.message || 'Falha ao criar a ordem de produção'
                  : null;
                const falhasOp = opError ? falhasDeTransporteOp(itensEnviadosOp) : falhasDaOrdemProducao(opData);
                for (const m of falhasOp) errors.push({ step: 'create_production_order', message: m });
                logger[falhasOp.length ? 'warn' : 'info']('Production orders', {
                  stage: 'op_creation',
                  account: 'colacor',
                  salesOrderId,
                  count: produtoAcabadoItems.length,
                  falhas: falhasOp.length,
                  erro: erroTransporteOp,
                });
              } catch (opErr: unknown) {
                logger.critical('Failed to create production orders for produto acabado', {
                  stage: 'op_creation',
                  account: 'colacor',
                  customerId: customer.codigo_cliente_colacor || customer.codigo_cliente,
                  salesOrderId,
                  itemCount: produtoAcabadoItems.length,
                  error: opErr,
                });
                for (const m of falhasDeTransporteOp(itensEnviadosOp)) {
                  errors.push({ step: 'create_production_order', message: m });
                }
              }
            }
          }
        } else {
          results.push('PV Colacor (pendente ERP)');
          errors.push({ step: 'sync_colacor_omie', message: (await mensagemDoErroEdge(omieError)) || omieError.message || 'Falha ao sincronizar Colacor com Omie' });
        }
      } catch (e: unknown) {
        const message = e instanceof Error ? e.message : 'Falha ao sincronizar Colacor com Omie';
        logger.error('Colacor Omie sync exception', {
          stage: 'omie_sync',
          account: 'colacor',
          customerId: customer.codigo_cliente_colacor || customer.codigo_cliente,
          salesOrderId,
          error: e,
        });
        results.push('PV Colacor (pendente ERP)');
        errors.push({ step: 'sync_colacor_omie', message });
      }
    }
    if (rc && acaoColacor) {
      const estadoColacor = await concluirContaPorRecibo(supabase, rc, {
        account: 'colacor', acao: acaoColacor, rotulo: 'PV Colacor', errors, results,
        errosAntes: errosAntesColacor, resultadosAntes: resultadosAntesColacor,
      });
      // PV confirmado pelo recibo SEM passar pelo sucesso da edge (resposta perdida ou já enviado): a OP de produto
      // acabado não rodou. Aviso (não desconfirma a conta) — nunca "tudo certo" com a OP faltando.
      if (contaEnviada(estadoColacor) && !opColacorTratada) {
        const acabados = colacorProductItems.filter(c => {
          const tp = c.product.tipo_produto ?? c.product.metadata?.tipo_produto;
          return tp === '04' || tp === 4 || tp === '4';
        });
        if (acabados.length > 0) {
          errors.push({
            step: 'create_production_order',
            message: `PV Colacor${estadoColacor.numero ? ` ${estadoColacor.numero}` : ''} confirmado, mas a ordem de produção de ${acabados.map(c => c.product.descricao || c.product.codigo).join(', ')} NÃO foi criada automaticamente — confira/crie a OP no Omie.`,
          });
        }
      }
    }
    if (prazoDecisao?.colacor) {
      registrosPrazo.push(registrarDecisaoPrazo(supabase, {
        estado: prazoDecisao.colacor, salesOrderId, parcelaEscolhida: payment.parcelaColacor, formas: payment.formasPagamentoColacor,
        desfecho: desfechoDosErros(errors.slice(errosAntesColacor).map(e => e.step), acaoColacor ? acaoColacor.tipo === 'ja_enviado' : alreadySent, 'colacor'),
      }));
    }
  }

  // ──────────────── Afiação ────────────────
  // A1 (rodada 2): com a OS confirmada neste envelope, o reenvio ("Tentar novamente" do ATP,
  // backorder, falha parcial) nem chama a edge. Quando a confirmação NÃO chegou (rede/timeout), a
  // edge v1.15 é idempotente pelo orderId = checkoutId: devolve a OS que já existe em vez de criar
  // outra (follow-up Codex do #4042).
  const assinaturaAfiacao = assinaturaServicosAfiacao(serviceItems.map(c => ({
    userToolId: c.userTool.id, codigoServico: c.servico?.omie_codigo_servico, quantity: c.quantity,
    preco: getServicePrice(c) || 0,
  })), { pagamento: payment.afiacaoMethod, entrega: delivery.option });
  // O que vai no `cObsOS` (horário da coleta + observação + ferramentas): fora da assinatura.
  const observacaoOsAfiacao = observacoesDaOsAfiacao(serviceItems, delivery, TIME_SLOTS, meta.notes);
  // 2.2 · B3: com recibo, a marca do navegador ("OS já enviada") não decide nada — pergunta ao recibo.
  let acaoOs: AcaoPreparo | null = null;
  const errosAntesOs = errors.length;
  const resultadosAntesOs = results.length;
  if (!rc && serviceItems.length > 0 && afiacaoJaEnviada && afiacaoJaEnviada.assinatura === assinaturaAfiacao) {
    results.push(afiacaoJaEnviada.numero ? `OS ${afiacaoJaEnviada.numero} (já enviada)` : 'OS Afiação (já enviada)');
    // Follow-up do #4068: horário trocado depois da OS existir → avisa que a OS ficou no antigo.
    // Step fora de `afiacao_*`: é aviso ("criado com avisos"), não bloqueia nem desconfirma o envio.
    const avisoOs = avisoOsAfiacaoDesatualizada(afiacaoJaEnviada, observacaoOsAfiacao);
    if (avisoOs) errors.push({ step: 'aviso_os_afiacao_desatualizada', message: avisoOs });
  } else if (!rc && afiacaoJaEnviada) {
    // OS de afiação mudou DEPOIS de existir no Omie (ferramentas, pagamento, entrega — ou TODAS as
    // ferramentas removidas, que confirmaria um resumo sem a OS aberta; Codex P1): nem "já enviada"
    // (mentiria sobre o que o ERP tem) nem 2ª OS em silêncio. Mesmo desenho do pv_divergente.
    results.push('OS Afiação (já no Omie com ferramentas diferentes)');
    errors.push({
      step: 'afiacao_divergente',
      message: `A OS de Afiação${afiacaoJaEnviada.numero ? ` ${afiacaoJaEnviada.numero}` : ''} já foi criada no Omie numa tentativa anterior, com ferramentas ou condições diferentes do carrinho atual. Corrija direto no Omie — não reenvie.`,
    });
  } else if (serviceItems.length === 0 && afiacaoPendente) {
    // Uma tentativa anterior chamou a edge da OS e a confirmação não chegou: a OS pode existir no
    // Omie. Tirar todas as ferramentas e reenviar confirmaria o pedido por cima dela (Codex P1).
    results.push('OS Afiação (tentativa anterior sem confirmação)');
    errors.push({
      step: 'afiacao_inconferivel',
      message: 'Uma tentativa anterior deste pedido enviou a OS de Afiação e a confirmação não chegou — ela pode ter sido criada no Omie. Confira no Omie antes de seguir sem as ferramentas.',
    });
  } else if (serviceItems.length > 0) {
    try {
      // Estável entre reenvios do MESMO checkout: a edge deriva o cCodIntOS dele e reserva o pedido.
      const orderId = rc ? rc.rascunhoId : checkoutId;
      const orderItems = serviceItems.map((c: ServiceCartItem) => {
        const price = getServicePrice(c);
        return {
          rascunhoId: rc?.rascunhoId ?? null,
          category: c.servico?.descricao || '',
          quantity: c.quantity,
          omie_codigo_servico: c.servico?.omie_codigo_servico,
          userToolId: c.userTool.id,
          toolName: getToolName(c.userTool),
          notes: c.notes,
          photos: c.photos || [],
          // Legado: a orçar vira 0 (inalterado). Recibo: a orçar fica null ANTES do 0 — a edge só casa o item sem preço
          // com a linha "a orçar" do recibo, e 0 seria gratuidade (desenho v2 §3).
          unitPrice: rc ? precoDoServicoNoRecibo(price) : price || 0,
          toolCategoryId: c.userTool.tool_category_id,
          toolSpecs: c.userTool.specifications || {},
        };
      });
      const addr = delivery.selectedAddress;
      const addressPayload = addr ? {
        street: addr.street, number: addr.number,
        complement: addr.complement || undefined,
        neighborhood: addr.neighborhood, city: addr.city,
        state: addr.state, zip_code: addr.zipCode,
      } : undefined;
      const orderData = {
        items: orderItems,
        service_type: 'padrao',
        subtotal: subtotals.service,
        delivery_fee: DELIVERY_FEES[delivery.option],
        total: subtotals.service + DELIVERY_FEES[delivery.option],
        notes: observacaoOsAfiacao,
        payment_method: payment.afiacaoMethod,
        // A modalidade escolhida vai à OS (orders.delivery_option): a edge gravava 'retirada' fixo.
        // Com ela a OS entra no roteirizador, que precisa do turno (o endereço já vai em addressData).
        delivery_option: delivery.option,
        time_slot: delivery.option !== 'balcao' ? delivery.timeSlot || null : null,
      };
      const profileData = {
        name: nomeClienteExibicao(customer),
        document: customer.cnpj_cpf || undefined,
      };
      const staffContext = {
        // Staff: identidade Afiação garantida pelo preflight. Modo cliente (autoatendimento):
        // cliente sintético sem código afiação → mantém o fallback (o edge resolve por user/doc).
        customerOmieCode: isCustomerMode
          ? (customer.codigo_cliente_afiacao || customer.codigo_cliente)
          : customer.codigo_cliente_afiacao!,
        customerUserId: customerUserId || null,
        // Vendedor é por-conta: NUNCA cair no vendedor Oben (comissão errada). Ausente = null (edge tolera).
        customerCodigoVendedor: customer.codigo_vendedor_afiacao ?? null,
      };
      acaoOs = rc
        ? await decidirEnvioDaConta(supabase, rc, {
          account: 'afiacao',
          linhas: linhasDaOs(orderItems),
          condicoes: { payment_method: payment.afiacaoMethod || null, delivery_option: delivery.option },
        })
        : null;
      if (!acaoOs || acaoOs.tipo === 'enviar') {
        let marcou = true;
        try {
          // Com recibo a tentativa é registrada no SERVIDOR (o despacho); a marca do navegador não entra.
          if (aoIniciarOsAfiacao && !rc) marcou = aoIniciarOsAfiacao() === true;
        } catch (persistErr: unknown) {
          marcou = false;
          logger.error('Falha ao marcar a OS de Afiação como pendente no envelope', { stage: 'afiacao_pendente', error: persistErr });
        }
        if (!marcou) {
          // Sem a marca gravada, um refresh confirmaria o pedido sem a OS: não envia (Codex P2).
          throw new Error('Não foi possível registrar a tentativa da OS neste navegador — nada foi enviado ao Omie. Libere o armazenamento do navegador e reenvie.');
        }
        const result = await syncOrderToOmie(
          orderId, orderData, profileData, addressPayload, staffContext, assinaturaAfiacao,
          acaoOs?.tipo === 'enviar' ? acaoOs.reciboId : undefined,
        );
        const numeroExistente = result.omie_os?.cNumOS ? ` ${result.omie_os.cNumOS}` : '';
        if (!result.success && result.motivo === 'aguardar') {
          // Uma tentativa anterior ainda pode estar criando a OS: reenviar DEPOIS é a instrução certa.
          results.push('OS Afiação (aguardando tentativa anterior)');
          errors.push({ step: 'aguardar_os_afiacao', message: result.error || 'Uma tentativa anterior ainda pode criar a OS. Aguarde alguns minutos e reenvie.' });
        } else if (!result.success && result.motivo) {
          // Cancelada, excluída ou pedido que mudou durante a criação: ação no Omie, não reenvio.
          results.push('OS Afiação (conferir no Omie)');
          errors.push({
            step: `afiacao_${result.motivo}`,
            message: result.error || `A OS de Afiação${numeroExistente} precisa ser conferida no Omie antes de reenviar.`,
          });
        } else if (!result.success && result.conferencia === 'diverge') {
          results.push('OS Afiação (já no Omie com ferramentas diferentes)');
          errors.push({
            step: 'afiacao_divergente',
            message: `A OS de Afiação${numeroExistente} já foi criada no Omie numa tentativa anterior, com ferramentas ou condições diferentes do carrinho atual. Corrija direto no Omie — não reenvie.`,
          });
        } else if (result.success) {
          results.push(result.reconciliada
            ? `OS ${result.omie_os?.cNumOS || ''} (já existia)`
            : `OS ${result.omie_os?.cNumOS || ''}`);
          const numero = result.omie_os?.cNumOS ? String(result.omie_os.cNumOS) : null;
          try {
            // OS reconciliada (já existia): a observação dela é a da 1ª tentativa, que não sabemos → null.
            if (!rc) aoConfirmarOsAfiacao?.({ assinatura: assinaturaAfiacao, numero, observacao: result.reconciliada ? null : observacaoOsAfiacao });
          } catch (persistErr: unknown) {
            // Persistir a marca é do caller; falhar aqui NÃO desfaz a OS criada — só loga.
            logger.error('Falha ao registrar a OS de Afiação no envelope', { stage: 'afiacao_marca', error: persistErr });
          }
        } else {
          results.push('OS Afiação (pendente ERP)');
          errors.push({ step: 'sync_os_omie', message: result.error || 'Falha ao sincronizar OS com Omie' });
        }
      }
    } catch (e: unknown) {
      const message = e instanceof Error ? e.message : 'Falha ao sincronizar OS com Omie';
      logger.error('Afiação OS Omie sync exception', {
        stage: 'omie_sync',
        account: 'afiacao',
        customerId: customer.codigo_cliente_afiacao || customer.codigo_cliente,
        error: e,
      });
      results.push('OS Afiação (pendente ERP)');
      errors.push({ step: 'sync_os_omie', message });
    }
  }
  // Exceção antes do preparo (acaoOs null): o `sync_os_omie` já desconfirma e nada foi enviado; o comprovante trata a
  // conta sem estado como pendente.
  if (rc && serviceItems.length > 0 && acaoOs) {
    await concluirContaPorRecibo(supabase, rc, {
      account: 'afiacao', acao: acaoOs, rotulo: 'OS', errors, results,
      errosAntes: errosAntesOs, resultadosAntes: resultadosAntesOs,
    });
  }

  // ──────────────── Print + Last-order data ────────────────
  const customerAddressFull = formatCustomerAddress(delivery.selectedAddress, customer) || undefined;
  const customerPhone = storedPhone || '';

  // Uma decisão só por conta: o cupom e o `allConfirmed` leem a MESMA confirmação (L2-b).
  const confirmacao = contasConfirmadasDoEnvio(errors);

  const itensOben: LastOrderItem[] = obenProductItems.map(c => ({
    description: c.product.descricao,
    quantity: c.quantity,
    unitPrice: c.unit_price,
    codigo: c.product.codigo,
    unidade: c.product.unidade,
    tintCorId: c.tint_cor_id,
    tintNomeCor: c.tint_nome_cor,
  }));
  const itensColacor: LastOrderItem[] = colacorProductItems.map(c => ({
    description: c.product.descricao,
    quantity: c.quantity,
    unitPrice: c.unit_price,
    codigo: c.product.codigo,
    unidade: c.product.unidade,
  }));
  const itensServico: LastOrderItem[] = serviceItems.map(c => ({
    description: c.servico?.descricao || getToolName(c.userTool),
    quantity: c.quantity,
    // B4 (rodada 2): a orçar fica null na APRESENTAÇÃO (o payload da OS acima não muda).
    unitPrice: precoServicoParaExibicao(getServicePrice(c)),
  }));
  // 2.2 · B3: com recibo, comprovante e cupom saem do estado de cada conta (a trava do cupom mora em `comprovante.ts`).
  const viaRecibo = rc
    ? comprovantePorRecibo({
      contas: rc.contas,
      estados: rc.estados,
      itensPorConta: { oben: itensOben, colacor: itensColacor, afiacao: itensServico },
      frete: DELIVERY_FEES[delivery.option],
    })
    : null;

  const printDataList = buildPrintData({
    customer,
    customerAddress: customerAddressFull,
    customerPhone,
    obenProductItems,
    colacorProductItems,
    serviceItems,
    obenSubtotal: subtotals.oben,
    colacorSubtotal: subtotals.colacor,
    // Cupom = apresentação: só preço > 0, como a linha (follow-up do #4068). O payload da OS não muda.
    serviceSubtotal: subtotalServicosParaExibicao(serviceItems, getServicePrice),
    parcelaOben: payment.parcelaOben,
    parcelaColacor: payment.parcelaColacor,
    formasPagamentoOben: payment.formasPagamentoOben,
    formasPagamentoColacor: payment.formasPagamentoColacor,
    afiacaoMethod: payment.afiacaoMethod,
    deliveryOption: delivery.option,
    notes: meta.notes,
    results,
    companyProfiles,
    getServicePrice,
    contasConfirmadas: confirmacao,
    ...(viaRecibo ? { recibo: { numeros: viaRecibo.numeros, totais: viaRecibo.totaisCupom } } : {}),
  });

  const allItems: LastOrderItem[] = [...itensOben, ...itensColacor, ...itensServico];
  const itensAOrcar = allItems.filter(i => i.unitPrice === null).length;

  // Resumo pós-envio (apresentação): serviço soma só preço > 0, como a linha "A orçar".
  const total =
    subtotals.oben + subtotals.colacor +
    subtotalServicosParaExibicao(serviceItems, getServicePrice) + DELIVERY_FEES[delivery.option];

  const lastOrderData = {
    customerName: nomeClienteExibicao(customer),
    customerDocument: customer.cnpj_cpf || '',
    items: viaRecibo ? viaRecibo.items : allItems,
    total: viaRecibo ? viaRecibo.total : total,
    itensAOrcar: viaRecibo ? viaRecibo.itensAOrcar : itensAOrcar,
    orderNumbers: results,
    printDataList,
    ...(viaRecibo ? { contasRecibo: viaRecibo.contas } : {}),
  };

  await aguardarRegistrosComTeto(registrosPrazo);

  return {
    rascunhoId: rc?.rascunhoId ?? null,
    recibosParaVisto: rc?.vistos ?? [],
    success: true,
    results,
    printDataList,
    lastOrderData,
    errors,
    allConfirmed: todasConfirmadas(confirmacao),
    bloqueiosCredito,
    bloqueioAtp,
  };
}
