import { beforeEach, describe, expect, it, vi, type Mock } from 'vitest';

// Sem `from`: aprovar não relê nada, quem confere é o servidor.
vi.mock('@/integrations/supabase/client', () => ({ supabase: { rpc: vi.fn(), functions: { invoke: vi.fn() } } }));
vi.mock('@/lib/logger', () => ({ logger: { error: vi.fn(), warn: vi.fn(), info: vi.fn() } }));

import { supabase } from '@/integrations/supabase/client';
import { aprovarLote, avisoAoFornecedor, contarDesfechos, montarRevisao, motivoNaoMarcavel, type LeituraDoLote, type PedidoRevisado } from '../aprovar-lote';

const rpc = vi.mocked(supabase.rpc) as unknown as Mock<(...a: unknown[]) => unknown>;
const invoke = vi.mocked(supabase.functions.invoke) as unknown as Mock<(...a: unknown[]) => unknown>;

const pedido = (id: number, over = {}) => ({
  id, empresa: 'OBEN', fornecedor_nome: `Fornecedor ${id}`, grupo_codigo: null, status: 'pendente_aprovacao',
  condicao_pagamento_codigo: '030', condicao_pagamento_descricao: '30 dias', condicao_origem: 'padrao_fornecedor', ...over,
});
const item = (id: number, pedido_id: number, over = {}) => ({
  id, pedido_id, sku_codigo_omie: `S${id}`, sku_descricao: `Item ${id}`, qtde_final: 2, preco_unitario: 10, fator_embalagem_portal: null,
  qtde_final_txt: '2', preco_unitario_txt: '10.000000000000000001', fator_embalagem_portal_txt: null, ...over,
});
const leitura = (over: Partial<LeituraDoLote> = {}): LeituraDoLote => ({
  pedidos: [pedido(1)], itens: [item(11, 1)], contatos: [], condicoesAtivas: ['030'], ...over,
});
const revisar = (over: Partial<LeituraDoLote> = {}) => montarRevisao(new Map([[1, 'Fornecedor 1']]), leitura(over))[0];

const tresPedidos = (): PedidoRevisado[] =>
  montarRevisao(new Map([[1, 'a'], [2, 'b'], [3, 'c']]), leitura({ pedidos: [1, 2, 3].map((n) => pedido(n)), itens: [item(11, 1), item(12, 2), item(13, 3)] }));

const aprovados = () => rpc.mock.calls.map((c) => (c[1] as { p_pedido_id: number }).p_pedido_id);

beforeEach(() => {
  rpc.mockReset().mockResolvedValue({ data: { status: 'ok' }, error: null });
  invoke.mockReset().mockResolvedValue({ data: { disparados: 1 }, error: null });
});
const opcoes = { usuario: 'a@b.c', continuar: () => true };

describe('montarRevisao: quem entra e por que fica fora', () => {
  it('pedido completo entra, com total dos itens e token com o texto exato do banco', () => {
    const r = revisar();
    expect(r.motivoFora).toBeNull();
    expect(r.total).toBe(20);
    expect(r.itensVistos).toEqual([
      { id: 11, sku_codigo_omie: 'S11', qtde_final: '2', fator_embalagem_portal: null, preco_unitario: '10.000000000000000001' },
    ]);
  });

  it.each([null, 0, -1])('item com preço %s fica fora, e o total não vira número', (preco_unitario) => {
    const r = revisar({ itens: [item(11, 1), item(12, 1, { preco_unitario })] });
    expect(r.motivoFora).toMatch(/1 item sem preço/);
    expect(r.total).toBeNull();
  });

  it.each([
    ['sem quantidade', { itens: [item(11, 1, { qtde_final: null })] }, /sem quantidade/],
    ['sem itens', { itens: [] }, /sem itens/],
    ['sem condição', { pedidos: [pedido(1, { condicao_pagamento_codigo: null })] }, /condição de pagamento/],
    ['condição inativa', { condicoesAtivas: ['000'] }, /condição de pagamento/],
    ['guardrail', { pedidos: [pedido(1, { status: 'bloqueado_guardrail' })] }, /guardrail/],
    ['já aprovado', { pedidos: [pedido(1, { status: 'disparado' })] }, /já está em "disparado"/],
  ])('%s fica fora com o motivo', (_n, over, motivo) => {
    expect(revisar(over).motivoFora).toMatch(motivo);
  });

  it('id que sumiu fica fora com o nome de quando foi marcado, sem pegar o pedido novo do mesmo fornecedor', () => {
    const r = montarRevisao(new Map([[1, 'Fornecedor 9']]), leitura({ pedidos: [pedido(9)], itens: [item(91, 9)] }));
    expect(r).toHaveLength(1);
    expect(r[0]).toMatchObject({ id: 1, fornecedor: 'Fornecedor 9', itensVistos: [] });
    expect(r[0].motivoFora).toMatch(/não existe mais/);
  });
});

it('só pendente de aprovação pode ser marcado', () => {
  expect(motivoNaoMarcavel('pendente_aprovacao')).toBeNull();
  expect(motivoNaoMarcavel('bloqueado_guardrail')).toMatch(/guardrail/);
  expect(motivoNaoMarcavel('disparado')).toMatch(/disparado/);
});

it('avisoAoFornecedor segue o disparo: vale o canal COM o contato preenchido', () => {
  const c = (canal_pedido: string | null, email_pedido: string | null, whatsapp_pedido: string | null) => ({ fornecedor_nome: 'X', canal_pedido, email_pedido, whatsapp_pedido });
  expect(avisoAoFornecedor('X', c('email', 'x@x.com', null))).toBe('email');
  expect(avisoAoFornecedor('X', c('whatsapp', null, '379'))).toBe('equipe');
  expect(avisoAoFornecedor('X', c('email', ' ', '379'))).toBe('por_fora');
  expect(avisoAoFornecedor('X', c(null, 'x@x.com', null))).toBe('por_fora');
  expect(avisoAoFornecedor('X', undefined)).toBe('por_fora');
  expect(avisoAoFornecedor('SAYERLACK', undefined)).toBe('portal');
});

describe('aprovarLote', () => {
  it('em sequência: o segundo só começa depois do disparo do primeiro', async () => {
    let soltar: (v: unknown) => void = () => {};
    invoke.mockReturnValueOnce(new Promise((r) => (soltar = r)));
    const lote = aprovarLote(tresPedidos(), opcoes);
    await vi.waitFor(() => expect(invoke).toHaveBeenCalledTimes(1));
    await new Promise((r) => setTimeout(r, 5));
    expect(aprovados()).toEqual([1]);
    soltar({ data: { disparados: 1 }, error: null });
    expect((await lote).map((r) => r.desfecho)).toEqual(['aprovado', 'aprovado', 'aprovado']);
    expect(aprovados()).toEqual([1, 2, 3]);
  });

  it('token divergente: aquele é recusado e não dispara; os outros seguem', async () => {
    rpc.mockResolvedValueOnce({ data: { status: 'ok' }, error: null }).mockResolvedValueOnce({ data: { error: 'os itens mudaram desde que você abriu a tela' }, error: null });
    const r = await aprovarLote(tresPedidos(), opcoes);
    expect(r.map((x) => x.desfecho)).toEqual(['aprovado', 'recusado', 'aprovado']);
    expect(r[1].mensagem).toMatch(/os itens mudaram/);
    expect(invoke.mock.calls.map((c) => (c[1] as { body: { pedido_id: number } }).body.pedido_id)).toEqual([1, 3]);
  });

  it('disparo que falha não vira "aprovado": o pedido fica aprovado, a conferir', async () => {
    invoke.mockResolvedValueOnce({ data: null, error: new Error('504') }).mockResolvedValueOnce({ data: { falhas: 1 }, error: null }).mockResolvedValueOnce({ data: {}, error: null });
    const r = await aprovarLote(tresPedidos(), opcoes);
    expect(r.map((x) => x.desfecho)).toEqual(['aprovado_conferir', 'aprovado_conferir', 'aprovado_conferir']);
  });

  it('manda ao servidor a condição e a origem do resumo, pela função do lote', async () => {
    const semOrigem = revisar({ pedidos: [pedido(1, { condicao_origem: null })] });
    await aprovarLote([...tresPedidos().slice(1, 2), semOrigem], opcoes);
    expect(rpc.mock.calls.map((c) => c[0])).toEqual(['aprovar_pedido_do_lote', 'aprovar_pedido_do_lote']);
    expect(rpc.mock.calls[0][1]).toMatchObject({ p_pedido_id: 2, p_usuario: 'a@b.c', p_condicao_codigo: '030', p_condicao_origem: 'padrao_fornecedor' });
    expect(rpc.mock.calls[1][1]).toMatchObject({ p_pedido_id: 1, p_condicao_origem: null });
  });

  it.each([
    ['sumiu', 'pedido não encontrado', /não existe mais/],
    ['virou guardrail', 'pedido bloqueado por guardrail: abra e aprove este pedido sozinho', /guardrail: abra e aprove este pedido sozinho/],
    ['trocou a condição', 'a condição de pagamento mudou depois do resumo: revise de novo', /condição de pagamento mudou/],
  ])('%s depois do resumo: recusado, com o motivo, sem disparar', async (_n, error, motivo) => {
    rpc.mockResolvedValueOnce({ data: { error }, error: null });
    const r = await aprovarLote(tresPedidos().slice(0, 1), opcoes);
    expect(r[0]).toMatchObject({ desfecho: 'recusado', mensagem: expect.stringMatching(motivo) });
    expect(invoke).not.toHaveBeenCalled();
  });

  it('resposta perdida é "incerto"; erro com código do banco é recusa certa', async () => {
    rpc
      .mockResolvedValueOnce({ data: null, error: { message: 'Failed to fetch', code: '' } })
      .mockRejectedValueOnce(new Error('abortado'))
      .mockResolvedValueOnce({ data: null, error: { message: 'Acesso negado', code: '42501' } });
    const r = await aprovarLote(tresPedidos(), opcoes);
    expect(r.map((x) => x.desfecho)).toEqual(['incerto', 'incerto', 'recusado']);
    expect(invoke).not.toHaveBeenCalled();
  });

  it.each([[502, 'incerto'], ['502', 'incerto'], ['PGRST202', 'recusado'], ['SA008', 'recusado']])('código %s do erro: %s', async (code, desfecho) => {
    rpc.mockResolvedValueOnce({ data: null, error: { message: 'x', code } });
    expect((await aprovarLote(tresPedidos().slice(0, 1), opcoes))[0].desfecho).toBe(desfecho);
  });

  it('tela fechada no meio: termina o atual e não começa o próximo', async () => {
    let aberto = true;
    const r = await aprovarLote(tresPedidos(), { usuario: 'a', continuar: () => aberto, onResultado: () => (aberto = false) });
    expect(r.map((x) => x.desfecho)).toEqual(['aprovado', 'nao_processado', 'nao_processado']);
    expect(aprovados()).toEqual([1]);
    expect(contarDesfechos(r)).toEqual({ aprovado: 1, aprovado_conferir: 0, recusado: 0, incerto: 0, nao_processado: 2 });
  });

  it('pedido fora do lote nunca chega ao servidor, mesmo se passado', async () => {
    const r = await aprovarLote([revisar({ itens: [item(11, 1, { preco_unitario: null })] })], opcoes);
    expect(r[0].desfecho).toBe('recusado');
    expect(rpc).not.toHaveBeenCalled();
  });
});
