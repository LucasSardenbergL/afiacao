import { describe, it, expect } from 'vitest';
import { enviarProposta, dedupeKeyProposta, registrarJaEnviada, TEMPLATE_PROPOSTA } from '../enviarProposta';
import { LensReadOnlyError } from '@/lib/impersonation/lens-write-guard';
import type { SupabaseWhatsappProposta } from '../enviarProposta';
import { avaliarCotacaoProposta, type CotacaoRow } from '@/lib/whatsapp/proposta-cotacao';
import type { CestaItem, CestaResult } from '@/lib/whatsapp/cesta-recompra';

function mkItem(sku: number, qtd: number): CestaItem {
  return {
    omie_codigo_produto: sku, qtdSugerida: qtd, dueRatio: 1, nPedidos: 4,
    cadenciaDias: 30, confidence: 'alta', motivo: 'recorrente_due', ultimoPrecoRef: 999,
  };
}
function mkCesta(principal: CestaItem[]): CestaResult {
  return { principal, secundarios: [], totalPedidos: 6, confianca: 'alta' };
}
function mkRow(sku: number, over: Partial<CotacaoRow> = {}): CotacaoRow {
  return {
    omie_codigo_produto: sku, product_id: `uuid-${sku}`, codigo: `C${sku}`,
    descricao: `PRODUTO ${sku}`, unidade: 'UN', ativo: true, estoque: 100,
    preco: 10.5, fonte_preco: 'praticado', ...over,
  };
}

const CORPO_REF = 'Olá, {{1}}! Entrega de {{2}}: {{3}}. Responda SIM. Para não receber mais, responda PARAR.';

const cotacaoOk = () => avaliarCotacaoProposta({
  cesta: mkCesta([mkItem(1, 2)]),
  crossSell: [],
  cotacao: [mkRow(1)],
  nomesPorSku: { 1: 'LIXA A275' },
  prazoEntrega: { iso: '2026-07-14', label: 'amanhã (14/07)' },
  primeiroNome: 'João',
  telefone: '5537999990000',
  template: { corpoReferencia: CORPO_REF, ativo: true },
});

interface MockCfg {
  invoke?: { data: unknown; error: unknown };
  sendRow?: { conversation_id: string; body_params?: unknown; phone_e164?: string } | null;
  donoConversa?: string | null;
  produtos?: Array<{ omie_codigo_produto: number; descricao: string; account?: string }>; // sem conta = oben
  orcamentoNaReleitura?: string; // outra aba grava depois da 1ª leitura
  contasComPedido?: string[];
  pedidoEm?: string; // data dos pedidos acima
  erroLeitura?: { orcamento?: string; pedidos?: string };
  invokeRejeita?: Error;
  insertRejeita?: Error; // a promessa REJEITA (write-guard da lente), em vez de devolver { error }
  insertError?: { message: string; code?: string } | null;
  orcamentoExistenteId?: string | null; // lido pelo maybeSingle de sales_orders (pós-23505)
}
interface Calls {
  padroes: string[];
  invokes: Array<{ name: string; body: Record<string, unknown> }>;
  inserts: Array<{ table: string; payload: Record<string, unknown> }>;
}

/** Response-like com o shape que o parser de erro da edge usa (context.clone().json()). */
function edgeErrorCtx(status: number, body: unknown) {
  return {
    message: 'Edge Function returned a non-2xx status code',
    status,
    context: { clone: () => ({ json: async () => body }) },
  };
}

function mkSb(cfg: MockCfg): { sb: SupabaseWhatsappProposta; calls: Calls } {
  let leiturasDoOrcamento = 0;
  const calls: Calls = { padroes: [], invokes: [], inserts: [] };
  // Dublê só do que o serviço usa; o tipo da porta é o cliente REAL (SupabaseClient<Database>), então o
  // cast mora aqui, no teste — nunca no código de produção.
  const duble = {
    functions: {
      invoke: async (name: string, opts: { body: Record<string, unknown> }) => {
        calls.invokes.push({ name, body: opts.body });
        if (cfg.invokeRejeita) throw cfg.invokeRejeita;
        return cfg.invoke ?? { data: { ok: true, conversationId: 'conv-9' }, error: null };
      },
    },
    from(table: string) {
      // conta, padrão e teto são APLICADOS: dublê que os ignora aprovaria uma busca errada
      let naConta = (_conta: string) => true;
      let desde = '';
      let casa = (_nome: string) => true;
      const chain = {
        select: () => chain,
        eq: (c: string, v: string) => { if (c === 'account') naConta = conta => conta === v; return chain; },
        neq: (c: string, v: string) => { if (c === 'account') { naConta = conta => conta !== v; } return chain; },
        gte: (_c: string, v: string) => { desde = v; return chain; },
        ilike: (_c: string, padrao: string) => {
          calls.padroes.push(padrao);
          const re = new RegExp(`^${padrao.split('%').map(p => p.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('[\\s\\S]*')}$`, 'i');
          casa = nome => re.test(nome);
          return chain;
        },
        limit: (n: number) => {
          const erro = table === 'sales_orders' ? cfg.erroLeitura?.pedidos : undefined;
          if (erro) return Promise.resolve({ data: null, error: { message: erro } });
          const linhas = table === 'sales_orders'
            ? (cfg.contasComPedido ?? ['oben']).filter(c => naConta(c) && (cfg.pedidoEm ?? '2026-07-01T12:00:00.000Z') >= desde).map(id => ({ id }))
            : (cfg.produtos ?? [{ omie_codigo_produto: 1, descricao: 'LIXA A275' }])
              .filter(p => naConta(('account' in p && p.account) || 'oben') && casa(p.descricao));
          return Promise.resolve({ data: linhas.slice(0, n), error: null });
        },
        maybeSingle: () => Promise.resolve(
          table === 'whatsapp_template_sends'
            ? { data: cfg.sendRow ? { phone_e164: '+5537999990000', ...cfg.sendRow } : null, error: null }
            : table === 'whatsapp_conversations'
            ? { data: { customer_user_id: cfg.donoConversa === undefined ? 'cust-1' : cfg.donoConversa }, error: null }
            : cfg.erroLeitura?.orcamento ? { data: null, error: { message: cfg.erroLeitura.orcamento } }
            : cfg.orcamentoNaReleitura && ++leiturasDoOrcamento > 1 ? { data: { id: cfg.orcamentoNaReleitura }, error: null }
            : { data: cfg.orcamentoExistenteId ? { id: cfg.orcamentoExistenteId } : null, error: null },
        ),
        insert: (payload: Record<string, unknown>) => {
          calls.inserts.push({ table, payload });
          return chain;
        },
        single: () => cfg.insertRejeita ? Promise.reject(cfg.insertRejeita) : Promise.resolve(
          cfg.insertError ? { data: null, error: cfg.insertError } : { data: { id: 'orc-1' }, error: null },
        ),
      };
      return chain;
    },
  };
  return { sb: duble as unknown as SupabaseWhatsappProposta, calls };
}

const baseParams = (sb: SupabaseWhatsappProposta) => ({
  supabase: sb,
  customerUserId: 'cust-1',
  account: 'oben',
  phoneE164: '5537999990000',
  primeiroNome: 'João',
  prazo: { iso: '2026-07-14', label: 'amanhã (14/07)' },
  cotacao: cotacaoOk(),
  createdBy: 'staff-1',
  customerDocument: '00.000.000/0001-00',
});

describe('enviarProposta — envio SÓ pela edge + elo no orçamento (money-path)', () => {
  it('cotação travada → NÃO envia nem grava (guard na fronteira, além da UI)', async () => {
    const { sb, calls } = mkSb({});
    const travada = avaliarCotacaoProposta({
      cesta: mkCesta([mkItem(1, 2)]), crossSell: [], nomesPorSku: {},
      cotacao: [mkRow(1, { preco: null, fonte_preco: null })],
      prazoEntrega: { iso: '2026-07-14', label: 'amanhã (14/07)' },
      primeiroNome: 'João', telefone: '5537999990000',
      template: { corpoReferencia: CORPO_REF, ativo: true },
    });
    const r = await enviarProposta({ ...baseParams(sb), cotacao: travada });
    expect(r.ok).toBe(false);
    if (!r.ok) expect(r.motivo).toBe('travada');
    expect(calls.invokes).toHaveLength(0);
    expect(calls.inserts).toHaveLength(0);
  });

  it('defesa em profundidade: cotação adulterada (travada=false mas linha inválida) → NÃO envia', async () => {
    const { sb, calls } = mkSb({});
    const adulterada = cotacaoOk();
    // simula corrupção/adulteração pós-avaliador (Codex P0: não confiar só em travada)
    adulterada.linhas[0].qtd = 0;
    const r = await enviarProposta({ ...baseParams(sb), cotacao: adulterada });
    expect(r.ok).toBe(false);
    expect(calls.invokes).toHaveLength(0);
  });

  it('caminho feliz: edge com dedupe/origem certos → orçamento com ELO + CHAVE + preços RECOTADOS', async () => {
    const { sb, calls } = mkSb({});
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(true);

    expect(calls.invokes).toHaveLength(1);
    const { name, body } = calls.invokes[0];
    expect(name).toBe('whatsapp-send-template');
    expect(body.templateNome).toBe(TEMPLATE_PROPOSTA);
    expect(body.origem).toBe('proposta');
    expect(body.dedupeKey).toBe(dedupeKeyProposta('cust-1', '2026-07-14'));
    expect(body.phoneE164).toBe('5537999990000');
    expect(body.bodyParams).toEqual(['João', 'amanhã (14/07)', '2× LIXA A275']);

    expect(calls.inserts).toHaveLength(1);
    const payload = calls.inserts[0].payload;
    expect(calls.inserts[0].table).toBe('sales_orders');
    expect(payload.whatsapp_conversation_id).toBe('conv-9'); // O ELO
    expect(payload.whatsapp_proposta_dedupe).toBe(dedupeKeyProposta('cust-1', '2026-07-14')); // idempotência atômica
    expect(payload.status).toBe('orcamento');
    expect(payload.account).toBe('oben');
    expect(payload.customer_user_id).toBe('cust-1');
    expect(payload.created_by).toBe('staff-1');
    expect(payload.customer_document).toBe('00.000.000/0001-00');
    expect(payload.total).toBeCloseTo(21); // 2 × 10.50 RECOTADO (nunca o ultimoPrecoRef 999)
    const items = payload.items as Array<Record<string, unknown>>;
    expect(items[0].valor_unitario).toBe(10.5);
    expect(items[0].quantidade).toBe(2);
    expect(items[0].omie_codigo_produto).toBe(1);
    if (r.ok) {
      expect(r.conversationId).toBe('conv-9');
      expect(r.jaEnviada).toBe(false);
      expect(r.orcamentoId).toBe('orc-1');
      expect(r.orcamentoErro).toBeNull();
    }
  });

  it('INSERT do orçamento colide (23505 — outra aba ganhou) → reusa o existente, sem duplicar', async () => {
    const { sb, calls } = mkSb({
      insertError: { message: 'duplicate key value violates unique constraint', code: '23505' },
      orcamentoExistenteId: 'orc-da-outra-aba',
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(true);
    if (r.ok) {
      expect(r.orcamentoId).toBe('orc-da-outra-aba');
      expect(r.orcamentoErro).toBeNull();
    }
    expect(calls.inserts).toHaveLength(1); // tentou 1×; não re-insere
  });

  it('409 duplicate com send ENVIADO (sent) → não re-envia; grava orçamento pós-retry com nota explícita', async () => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'sent' } }) },
      sendRow: { conversation_id: 'conv-9', body_params: ['João', 'amanhã (14/07)', '2× LIXA A275'] },
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(true);
    if (r.ok) {
      expect(r.orcamentoErro).toBeNull();
      expect(r.jaEnviada).toBe(true);
      expect(r.conversationId).toBe('conv-9');
    }
    expect(calls.invokes).toHaveLength(1); // 1 tentativa só — nunca re-envia
    expect(calls.inserts).toHaveLength(1);
    expect(calls.inserts[0].payload.whatsapp_conversation_id).toBe('conv-9');
    expect(String(calls.inserts[0].payload.notes)).toContain('após reenvio');
  });

  it.each([
    ['outra quantidade', ['João', 'amanhã (14/07)', '4× LIXA A275'], null, 'o cliente recebeu outra lista de itens (4× LIXA A275)'],
    ['itens ilegíveis', null, null, 'não consegui ler os itens'],
    ['outra quantidade, com o orçamento já gravado', ['João', 'x', '4× LIXA A275'], 'orc-certo', null],
  ])('409 duplicate/sent em que o cliente recebeu %s → nunca grava ESTA cotação como se fosse a enviada', async (_n, body_params, existente, erro) => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'sent' } }) },
      sendRow: { conversation_id: 'conv-9', body_params },
      orcamentoExistenteId: existente,
    });
    const r = await enviarProposta(baseParams(sb));
    expect(calls.inserts).toHaveLength(0);
    expect(r).toMatchObject({ ok: true, jaEnviada: true, orcamentoId: existente });
    if (!r.ok) return;
    if (erro === null) expect(r.orcamentoErro).toBeNull();
    else expect(r.orcamentoErro).toContain(erro);
  });

  it('registrar o orçamento que faltou: grava sem NENHUMA chamada ao envio (o cliente pode ter pedido PARAR depois)', async () => {
    const { sb, calls } = mkSb({ sendRow: { conversation_id: 'conv-9', body_params: ['João', 'x', '2× LIXA A275; sugestão: THINNER'] } });
    const r = await registrarJaEnviada(baseParams(sb));
    expect(calls.invokes).toHaveLength(0);
    expect(r).toMatchObject({ ok: true, jaEnviada: true, orcamentoId: 'orc-1', orcamentoErro: null }); // só a sugestão mudou
    expect(calls.inserts[0].payload.whatsapp_proposta_dedupe).toBe(dedupeKeyProposta('cust-1', '2026-07-14'));
    expect(calls.padroes).toEqual(['%LIXA%A275%']); // acha também o que só difere nos espaços
  });

  it('nome com vírgula: a busca alcança o homônimo com quebra de linha, que o envio transforma em vírgula', async () => {
    const cotacao = cotacaoOk();
    cotacao.linhas[0].nome = 'DISCO_5%, AZUL';
    const { sb, calls } = mkSb({ sendRow: { conversation_id: 'conv-9', body_params: ['João', 'x', '2× DISCO_5%, AZUL'] },
      produtos: [{ omie_codigo_produto: 1, descricao: 'DISCO_5%, AZUL' }, { omie_codigo_produto: 2, descricao: 'DISCO_5%\nAZUL' }] });
    const r = await registrarJaEnviada({ ...baseParams(sb), cotacao });
    expect(calls.padroes).toEqual(['%DISCO%5%AZUL%']);
    expect(calls.inserts).toHaveLength(0);
    expect(r.ok && r.orcamentoErro).toContain('não aponta um único produto');
  });

  describe('a conta da proposta não fica no envio: a predominante do cliente pode ter mudado de empresa', () => {
    const enviada = { conversation_id: 'conv-9', body_params: ['João', 'x', '2× LIXA A275'] };
    const naOben = { omie_codigo_produto: 1, descricao: 'LIXA A275' };
    const muitos = Array.from({ length: 200 }, (_, i) => ({ omie_codigo_produto: 1000 + i, descricao: `LIXA A275 N${i}` }));

    it.each([
      ['tem pedido nas duas → não grava, mesmo sem o nome na outra (o produto pode ter sido renomeado)', ['oben', 'colacor'], [naOben], 'mais de uma empresa'],
      ['só tem pedido nesta → grava', ['oben'], [naOben], null],
      ['homônimo na outra conta não atrapalha quem só compra nesta', ['oben'], [naOben, { ...naOben, omie_codigo_produto: 77, account: 'colacor' }], null],
      ['teto batido = pode haver outro igual → não grava', ['oben'], [naOben, ...muitos], 'não aponta um único produto'],
    ])('%s', async (_nome, contasComPedido, produtos, erro) => {
      const { sb, calls } = mkSb({ sendRow: enviada, contasComPedido, produtos });
      const r = await registrarJaEnviada(baseParams(sb));
      expect(calls.inserts).toHaveLength(erro ? 0 : 1);
      if (erro) expect(r.ok && r.orcamentoErro).toContain(erro);
      else expect(r).toMatchObject({ ok: true, orcamentoId: 'orc-1', orcamentoErro: null });
    });

    it.each([
      ['dentro dos 365 dias que escolhem a conta → não grava', '2025-07-13T12:00:00.000Z', 0],
      ['antigo demais para ter escolhido a conta → grava', '2025-01-01T12:00:00.000Z', 1],
    ])('pedido na outra empresa %s', async (_nome, pedidoEm, gravacoes) => {
      const { sb, calls } = mkSb({ sendRow: enviada, contasComPedido: ['colacor'], pedidoEm });
      await registrarJaEnviada(baseParams(sb));
      expect(calls.inserts).toHaveLength(gravacoes);
    });

    it('falha ao ler os pedidos → não grava e mostra a falha', async () => {
      const { sb, calls } = mkSb({ sendRow: enviada, erroLeitura: { pedidos: 'sem rede' } });
      const r = await registrarJaEnviada(baseParams(sb));
      expect(r.ok && r.orcamentoErro).toBe('sem rede');
      expect(calls.inserts).toHaveLength(0);
    });

    it('outra aba gravou durante a conferência → usa o dela, nunca manda registrar à mão (duplicaria)', async () => {
      const { sb, calls } = mkSb({ sendRow: enviada, contasComPedido: ['oben', 'colacor'], orcamentoNaReleitura: 'orc-da-outra-aba' });
      const r = await registrarJaEnviada(baseParams(sb));
      expect(r).toMatchObject({ ok: true, orcamentoId: 'orc-da-outra-aba', orcamentoErro: null });
      expect(calls.inserts).toHaveLength(0);
    });

    it('409 com envio confirmado passa pela mesma trava', async () => {
      const { sb, calls } = mkSb({ sendRow: enviada, contasComPedido: ['oben', 'colacor'],
        invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'sent' } }) } });
      const r = await enviarProposta(baseParams(sb));
      expect(r.ok && r.orcamentoErro).toContain('mais de uma empresa');
      expect(calls.inserts).toHaveLength(0);
    });
  });

  it('outra aba gravou (23505) e a leitura falhou → diz que não conseguiu conferir, nunca que não gravou', async () => {
    const { sb, calls } = mkSb({ insertError: { message: 'duplicate key', code: '23505' }, erroLeitura: { orcamento: 'timeout' } });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok && r.orcamentoErro).toBe('o orçamento pode já ter sido gravado por outra aba, e não consegui conferir: timeout');
    expect(calls.inserts).toHaveLength(1);
  });

  it('nome parecido, mas diferente, não atrapalha: só a igualdade conta', async () => {
    const { sb } = mkSb({ sendRow: { conversation_id: 'conv-9', body_params: ['João', 'x', '2× LIXA A275'] },
      produtos: [{ omie_codigo_produto: 1, descricao: 'LIXA A275' }, { omie_codigo_produto: 2, descricao: 'LIXA A275 GROSSA' }] });
    expect(await registrarJaEnviada(baseParams(sb))).toMatchObject({ ok: true, orcamentoId: 'orc-1' });
  });

  const ITENS_OK = { conversation_id: 'conv-9', body_params: ['João', 'x', '2× LIXA A275'] };
  it.each<[string, Partial<MockCfg>, string]>([
    ['a conversa passou a ser de outro cliente', { donoConversa: 'cust-2' }, 'mudou depois do envio'],
    ['a conversa ficou sem cliente', { donoConversa: null }, 'mudou depois do envio'],
    ['o telefone do cliente mudou', { sendRow: { ...ITENS_OK, phone_e164: '5537888880000' } }, 'mudou depois do envio'],
    ['dois produtos com o mesmo nome', { produtos: [{ omie_codigo_produto: 1, descricao: 'LIXA A275' }, { omie_codigo_produto: 2, descricao: 'LIXA  A275' }] }, 'não aponta um único produto'],
    ['o produto foi renomeado', { produtos: [] }, 'não aponta um único produto'],
    ['o nome aponta outro produto', { produtos: [{ omie_codigo_produto: 2, descricao: 'LIXA A275' }] }, 'não aponta um único produto'],
  ])('registrar quando %s → não grava, diz por quê', async (_n, cfg, erro) => {
    const { sb, calls } = mkSb({ sendRow: ITENS_OK, ...cfg });
    const r = await registrarJaEnviada(baseParams(sb));
    expect(calls.inserts).toHaveLength(0);
    expect(r.ok && r.orcamentoErro).toContain(erro);
  });

  it('resíduo de ponto flutuante (1,2000000000000002) não trava, e o orçamento grava o mesmo que o texto', async () => {
    const { sb, calls } = mkSb({});
    const cotacao = cotacaoOk();
    cotacao.linhas[0].qtd = (1.1 + 1.3) / 2;
    expect(cotacao.linhas[0].qtd).not.toBe(1.2);
    expect((await enviarProposta({ ...baseParams(sb), cotacao })).ok).toBe(true);
    expect((calls.inserts[0].payload.items as Array<{ quantidade: number }>)[0].quantidade).toBe(1.2);
  });

  it('409 duplicate com status que esta tela não conhece → incerto, nada gravado', async () => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'status_novo' } }) },
      sendRow: { conversation_id: 'conv-9', body_params: ['João', 'x', '2× LIXA A275'] },
    });
    expect(await enviarProposta(baseParams(sb))).toMatchObject({ ok: false, motivo: 'incerto' });
    expect(calls.inserts).toHaveLength(0);
  });

  it('a chamada de envio rejeita: pela lente nada saiu (propaga); por qualquer outra causa pode ter saído (incerto)', async () => {
    const lente = new LensReadOnlyError('functions.invoke');
    await expect(enviarProposta(baseParams(mkSb({ invokeRejeita: lente }).sb))).rejects.toBe(lente);
    const r = await enviarProposta(baseParams(mkSb({ invokeRejeita: new Error('conexão caiu') }).sb));
    expect(r).toMatchObject({ ok: false, motivo: 'incerto' });
  });

  it('a gravação do orçamento REJEITA depois do envio (lente "Ver como" ligada no meio) → enviada com orçamento pendente, sem exceção', async () => {
    const { sb, calls } = mkSb({ insertRejeita: new Error('bloqueado na lente') });
    const r = await enviarProposta(baseParams(sb));
    expect(calls.invokes).toHaveLength(1);
    expect(r).toMatchObject({ ok: true, conversationId: 'conv-9', orcamentoId: null, orcamentoErro: 'bloqueado na lente' });
  });

  it.each([[2.25, false], [0.04, false], [2.5, true], [3, true]])('quantidade %s: só sai se a mensagem a mostra exata (%s)', async (qtd, sai) => {
    const { sb, calls } = mkSb({});
    const cotacao = cotacaoOk();
    cotacao.linhas[0].qtd = qtd;
    const r = await enviarProposta({ ...baseParams(sb), cotacao });
    expect(r.ok).toBe(sai);
    expect(calls.invokes).toHaveLength(sai ? 1 : 0);
  });

  it('409 duplicate com send ENVIADO mas sem o envio legível → diz que JÁ foi enviada, sem "incerto" nem "recusado"', async () => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'sent' } }) },
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r).toMatchObject({ ok: false, motivo: 'ja_enviada_sem_registro' });
    expect(calls.inserts).toHaveLength(0);
  });

  it('409 duplicate com send QUEUED (outra aba em voo) → erro claro, nada gravado (Codex P1)', async () => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'queued' } }) },
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(false);
    if (!r.ok) expect(r.motivo).toBe('envio_em_andamento');
    expect(calls.inserts).toHaveLength(0);
  });

  it('409 duplicate com send FAILED (resultado incerto) → não promete reenvio; nada gravado', async () => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'duplicate', existing: { status: 'failed' } }) },
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(false);
    if (!r.ok) {
      expect(r.motivo).toBe('incerto');
      expect(r.detalhe).toContain('resultado incerto');
      expect(r.detalhe).not.toContain('reutiliza a reserva');
    }
    expect(calls.inserts).toHaveLength(0);
  });

  it.each([
    ['prazo_divergente', undefined, 'recarregue a página e recote'],
    ['data_divergente', 'o dia virou durante o envio', 'o dia virou durante o envio'], // o detail da edge vence
    ['conversa_sem_cliente', undefined, 'não está ligada a nenhum cliente'],
    ['motivo_novo', undefined, 'nada foi enviado — avise a gestão (código: motivo_novo)'], // desconhecido: texto legível + código
  ])('409 vaga_recusada/%s → diz o motivo e nada é gravado', async (motivo, detail, esperado) => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'vaga_recusada', motivo, detail }) },
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(false);
    if (!r.ok) {
      expect(r.motivo).toBe('edge');
      expect(r.detalhe).toContain(esperado);
    }
    expect(calls.inserts).toHaveLength(0);
  });

  it('409 opt_out → erro claro, NADA gravado (LGPD enforced na edge)', async () => {
    const { sb, calls } = mkSb({
      invoke: { data: null, error: edgeErrorCtx(409, { error: 'opt_out', detail: 'cliente pediu PARAR' }) },
    });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(false);
    if (!r.ok) {
      expect(r.motivo).toBe('edge');
      expect(r.detalhe).toContain('PARAR');
    }
    expect(calls.inserts).toHaveLength(0);
  });

  // Corpo REAL do 502: `detail` é o JSON do provedor (OBJETO). A tela mostrava "send_failed — [object Object]".
  const DETALHE_PROVEDOR = { error: { message: '(#131008) Required parameter is missing', code: 131008 } };
  const recusar = async (status: number, body: unknown) => {
    const { sb, calls } = mkSb({ invoke: { data: null, error: edgeErrorCtx(status, body) } });
    const r = await enviarProposta(baseParams(sb));
    expect(calls.invokes).toHaveLength(1); // nunca reenvia sozinho
    expect(calls.inserts).toHaveLength(0);
    if (r.ok) throw new Error('recusa virou sucesso');
    expect(r.detalhe).not.toContain('[object');
    return r;
  };

  it('502 send_failed (recusa provada) → diz que não saiu, sem objeto na tela', async () => {
    const r = await recusar(502, { error: 'send_failed', status: 400, detail: DETALHE_PROVEDOR });
    expect(r.motivo).toBe('edge');
    expect(r.detalhe).toContain('o WhatsApp recusou a mensagem e ela não foi enviada');
  });

  it.each([
    ['objeto do provedor', DETALHE_PROVEDOR],
    ['corpo ilegível (null)', null],
    ['texto da edge', 'falha de rede ao enviar — confira antes de reenviar'],
  ])('502 send_incerto com detail = %s → pode ter saído; não é "recusado" nem sugere reenvio', async (_nome, detail) => {
    const r = await recusar(502, { error: 'send_incerto', status: 500, detail });
    expect(r.motivo).toBe('incerto');
    expect(r.detalhe).toContain('pode ter saído');
    expect(r.detalhe).toContain('confira no WhatsApp do cliente');
    expect(r.detalhe).not.toMatch(/tente de novo|não foi enviada|recusou/);
  });

  it.each([
    // o que a send-template devolve por conta própria (index.ts)
    [500, { error: 'falha ao ler template', nada_reservado: true }, 'nada foi enviado'],
    [500, { error: 'falha ao conferir opt-out', nada_reservado: true, detail: 'canceling statement' }, 'nada foi enviado'],
    [500, { error: 'falha ao reservar envio', detail: 'reserva ambígua' }, 'nada foi enviado'],
    [429, { error: 'virada_do_dia', detail: 'x' }, 'o dia virou'],
    [429, { error: 'teto_diario', detail: 'x' }, 'limite diário de mensagens'],
    [429, { error: 'cap_meta', detail: 'x' }, 'limite diário de destinatários'],
    [409, { error: 'conflito_payload', detail: 'x' }, 'outro telefone ou conversa'],
    [409, { error: 'template inativo (aguardando aprovação Meta?)' }, 'ainda não foi aprovado'],
    [404, { error: 'template não encontrado' }, 'não está cadastrado'],
    [404, { error: 'conversa não encontrada' }, 'conversa'],
    [400, { error: 'telefone inválido' }, 'telefone'],
    [400, { error: 'telefone da conversa ilegível' }, 'telefone'],
    [400, { error: 'template exige 3 parâmetro(s) de body; recebeu 2' }, 'a mensagem ficou incompleta'],
    [400, { error: 'parâmetro 1 vazio pós-sanitize' }, 'a mensagem ficou incompleta'],
    [401, { error: 'Unauthorized' }, 'entre de novo'],
    [401, { error: 'Forbidden' }, 'entre de novo'],
    // motivos da reserva (whatsapp_template_reservar e as funções que ela chama)
    ...([
      ['sem_consentimento_ofertas', 'não autorizou receber ofertas'],
      ['opt_out', 'PARAR'],
      ['opt_out_cliente', 'PARAR'],
      ['proposta_incerta_em_voo', 'sem confirmação de envio'],
      ['sem_entrega', 'não há entrega no dia prometido'],
      ['cliente_divergente', 'outro cliente'],
      ['destino_divergente', 'número brasileiro'],
      ['conversa_divergente', 'não é o desta conversa'],
      ['origem_incompativel', 'avise a gestão'],
      ['inbound_nao_reconciliado', 'ainda não foi liberado'],
      ['parada_sem_telefone', 'ainda não processada'],
      ['parada_sem_fato', 'ainda não processada'],
      ['parada_sem_fato_cliente', 'ainda não processada'],
      ['telefone_ilegivel', 'telefone'],
      ['linha_incoerente', 'autorização'],
    ] as const).map(([motivo, trecho]) => [409, { error: 'vaga_recusada', motivo }, trecho] as const),
  ] as Array<[number, Record<string, unknown>, string]>)('%i %j → texto em português, sem o código', async (status, body, trecho) => {
    const r = await recusar(status, body);
    expect(r.motivo).toBe('edge');
    expect(r.detalhe).toContain(trecho);
    expect(r.detalhe).not.toMatch(/[a-z]_[a-z]|código:/); // nenhum código interno na tela
  });

  it.each([
    ['código novo da edge', { error: 'coisa_nova', detail: { a: 1 } }, '(código: coisa_nova)'],
    ['error que não é texto', { error: { code: 1 } }, 'sem resposta reconhecível'],
    ['corpo sem error', {}, 'sem resposta reconhecível'],
    ['corpo não-JSON', null, 'sem resposta reconhecível'],
  ])('resposta desconhecida (%s) → texto legível que não afirma que nada saiu', async (_nome, body, trecho) => {
    const r = await recusar(500, body);
    expect(r.motivo).toBe('incerto');
    expect(r.detalhe).toContain(trecho);
    expect(r.detalhe).toContain('confira no WhatsApp do cliente');
  });

  it('nada_reservado só vale como prova quando é true: 500 com a frase de falha sem a marca não some com a dúvida', async () => {
    const r = await recusar(500, { error: 'falha nova', nada_reservado: 'sim' });
    expect(r.motivo).toBe('incerto');
  });

  it('nada_reservado: true com frase desconhecida → nada foi enviado, pode tentar de novo', async () => {
    const r = await recusar(500, { error: 'falha nova', nada_reservado: true });
    expect(r.motivo).toBe('edge');
    expect(r.detalhe).toContain('nada foi enviado');
  });

  it('mensagem enviada mas INSERT falha (não-23505) → ok com orcamentoErro (não mentir que o envio falhou)', async () => {
    const { sb } = mkSb({ insertError: { message: 'RLS: nope' } });
    const r = await enviarProposta(baseParams(sb));
    expect(r.ok).toBe(true);
    if (r.ok) {
      expect(r.orcamentoId).toBeNull();
      expect(r.orcamentoErro).toContain('RLS');
    }
  });

  it('dedupeKeyProposta é determinística por cliente×prazo (1 proposta por rota)', () => {
    expect(dedupeKeyProposta('c1', '2026-07-14')).toBe('proposta:c1:2026-07-14');
    expect(dedupeKeyProposta('c1', '2026-07-14')).toBe(dedupeKeyProposta('c1', '2026-07-14'));
  });
});
