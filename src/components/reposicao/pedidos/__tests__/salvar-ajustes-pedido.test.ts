import { describe, it, expect, vi } from 'vitest';

vi.mock('@/integrations/supabase/client', () => ({ supabase: { rpc: vi.fn() } }));

import { AjusteRecusado, ItemEditadoSumiu, montarAjustes, salvarAjustesDoPedido, semOsGravados } from '../salvar-ajustes-pedido';

const item = (o: Record<string, unknown>) =>
  ({ id: 1, qtde_final: 10, qtde_sugerida: 10, preco_unitario: 5, fator_embalagem_portal: null, ...o }) as never;

describe('montarAjustes', () => {
  it('um ajuste por item editado (quantidade OU preço); qtde_esperada é o valor CRU lido', () => {
    const itens = [item({ id: 1 }), item({ id: 2, qtde_final: null, qtde_sugerida: 4, preco_unitario: null })];
    expect(montarAjustes(itens, { 1: 12 }, { 2: 2.5 })).toEqual([
      { item_id: 1, qtde_esperada: 10, qtde_final: 12 },
      { item_id: 2, qtde_esperada: null, qtde_final: 4, preco_unitario: 2.5 },
    ]);
  });
  it('item editado que sumiu do pedido ABORTA o lote (nunca grava só o resto)', () => {
    expect(() => montarAjustes([item({ id: 1 })], { 1: 3, 99: 7 }, {})).toThrow(ItemEditadoSumiu);
    expect(() => montarAjustes([item({ id: 1 })], {}, { 98: 2 })).toThrow(/não está mais no pedido \(98\)/);
  });
  it('quantidade gravada é a canônica (múltiplo da embalagem), como a tela exibe', () => {
    const [a] = montarAjustes([item({ id: 1, qtde_final: 37, fator_embalagem_portal: 0.2, preco_unitario: null })], {}, { 1: 25 });
    expect(a).toEqual({ item_id: 1, qtde_esperada: 37, qtde_final: 40, preco_unitario: 25 });
  });
});

describe('semOsGravados', () => {
  it('limpa só o que foi gravado com o MESMO valor; edição feita durante a gravação fica', () => {
    expect(semOsGravados({ 1: 12, 2: 17, 3: 5 }, { 1: 12, 2: 9 })).toEqual({ 2: 17, 3: 5 });
  });
});

describe('salvarAjustesDoPedido', () => {
  const cliente = (data: unknown, error: unknown = null) => ({ rpc: vi.fn(async () => ({ data, error })) }) as never;

  it('ok: devolve o total do servidor', async () => {
    const dois = [
      { item_id: 1, qtde_esperada: 1, qtde_final: 2 },
      { item_id: 2, qtde_esperada: 1, qtde_final: 2 },
    ];
    await expect(salvarAjustesDoPedido(1, dois, cliente({ ok: true, itens_gravados: 2, valor_total: 116 }))).resolves.toEqual({
      itensGravados: 2,
      valorTotal: 116,
    });
  });
  it('total ausente vira null, não zero', async () => {
    await expect(salvarAjustesDoPedido(1, [], cliente({ ok: true, itens_gravados: 0 }))).resolves.toEqual({ itensGravados: 0, valorTotal: null });
  });
  it('contagem gravada diferente da enviada lança (sem "salvo" com contrato quebrado)', async () => {
    const um = [{ item_id: 1, qtde_esperada: 1, qtde_final: 2 }];
    await expect(salvarAjustesDoPedido(1, um, cliente({ ok: true, valor_total: 5 }))).rejects.toThrow(/gravou undefined de 1/);
    await expect(salvarAjustesDoPedido(1, um, cliente({ ok: true, itens_gravados: 0 }))).rejects.toThrow(/gravou 0 de 1/);
  });
  it('conflito vira AjusteRecusado com o código e os itens', async () => {
    const p = salvarAjustesDoPedido(1, [], cliente({ error: 'itens alterados', codigo: 'conflito', itens: [11, 13] }));
    await expect(p).rejects.toBeInstanceOf(AjusteRecusado);
    await expect(p).rejects.toMatchObject({ codigo: 'conflito', itensEmConflito: [11, 13] });
  });
  it('{error: null} não vira sucesso', async () => {
    await expect(salvarAjustesDoPedido(1, [], cliente({ error: null }))).rejects.toThrow(/recusados pelo servidor/);
  });
  it('resposta sem ok: true lança (nunca "salvo" sem confirmação)', async () => {
    await expect(salvarAjustesDoPedido(1, [], cliente(null))).rejects.toThrow(/sem ok/);
    await expect(salvarAjustesDoPedido(1, [], cliente({ ok: 'true' }))).rejects.toThrow(/sem ok/);
  });
  it('erro de transporte lança com a mensagem', async () => {
    await expect(salvarAjustesDoPedido(1, [], cliente(null, { message: 'permission denied' }))).rejects.toThrow(/permission denied/);
  });
});
