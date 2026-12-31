import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, act, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';
import type { PedidoSugerido } from '../types';

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: vi.fn(), rpc: vi.fn(), functions: { invoke: vi.fn() } },
}));
vi.mock('sonner', () => ({
  toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() },
}));
vi.mock('@/lib/logger', () => ({ logger: { error: vi.fn(), warn: vi.fn(), info: vi.fn() } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1', email: 'lucas@x.com' }, isMaster: true }) }));
vi.mock('../aprovar-disparar', async (original) => ({ ...(await original<typeof import('../aprovar-disparar')>()), aprovarEDisparar: vi.fn() }));

import { supabase } from '@/integrations/supabase/client';
import { aprovarEDisparar } from '../aprovar-disparar';
import { useDetalhesModal } from '../useDetalhesModal';

interface Op { table: string; op: 'select' | 'update' | 'disparo'; payload?: unknown; filtros: [string, unknown][]; selectApos?: boolean }
let ops: Op[] = [];
let updateRetornaVazio = false;
let pedidoUpdateVazio = false;
const ITEM_BASE = { id: 501, pedido_id: 1, sku_codigo_omie: '123', sku_descricao: 'Tinta X', qtde_final: 10, qtde_sugerida: 10, valor_linha: null as number | null };
let itemFixture: Record<string, unknown> = { ...ITEM_BASE, preco_unitario: null };
const tabelas = (): Record<string, unknown[]> => ({
  omie_condicao_pagamento_catalogo: [
    { codigo: '001', descricao: 'À vista', num_parcelas: 1, dias_parcelas: '0' },
    { codigo: 'A07', descricao: '7 dias', num_parcelas: 1, dias_parcelas: '7' },
  ],
  pedido_compra_item: [itemFixture],
});

function builder(table: string) {
  const op: Op = { table, op: 'select', filtros: [] };
  const b = {
    select: () => { if (op.op === 'update') op.selectApos = true; return b; },
    update: (payload: unknown) => { op.op = 'update'; op.payload = payload; return b; },
    eq: (c: string, v: unknown) => { op.filtros.push([c, v]); return b; },
    is: (c: string, v: unknown) => { op.filtros.push([`is:${c}`, v]); return b; },
    in: () => b,
    order: () => b,
    then: (res: (v: unknown) => unknown, rej?: (e: unknown) => unknown) => {
      ops.push(op);
      const out = op.op === 'select'
        ? { data: tabelas()[table] ?? [], error: null }
        : { data: op.selectApos ? (updateRetornaVazio || (pedidoUpdateVazio && table === 'pedido_compra_sugerido') ? [] : [{ id: 501 }]) : null, error: null };
      return Promise.resolve(out).then(res, rej);
    },
  };
  return b;
}

const pedido = {
  id: 1, empresa: 'OBEN', fornecedor_nome: 'ACME', grupo_codigo: null, data_ciclo: '2026-09-05',
  horario_geracao: null, horario_corte_planejado: null, horario_disparo_real: null, valor_total: 0, num_skus: 1,
  pedido_anterior_valor: null, delta_vs_anterior_perc: null, status: 'pendente_aprovacao', mensagem_bloqueio: null,
  omie_pedido_compra_numero: null, aprovado_em: null, aprovado_por: null, condicao_pagamento_codigo: '001',
  condicao_pagamento_descricao: 'À vista', num_parcelas: 1, dias_parcelas: '0', condicao_origem: null,
  status_envio_portal: null, enviado_portal_em: null, portal_protocolo: null, portal_resposta: null,
  portal_screenshot_url: null, portal_tentativas: null, portal_proximo_retry_em: null, portal_erro: null,
  resposta_canal: null,
} as PedidoSugerido;

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}
const updatesDe = (table: string) => ops.filter((o) => o.table === table && o.op === 'update');

async function montarPronto(onOpenChange = vi.fn(), onApproved = vi.fn()) {
  const r = renderHook(() => useDetalhesModal({ pedido, open: true, onOpenChange, onApproved }), { wrapper });
  await waitFor(() => expect(r.result.current.linhas).toHaveLength(1));
  await waitFor(() => expect(r.result.current.condicaoSelecionada?.codigo).toBe('001'));
  return r;
}

beforeEach(() => {
  ops = []; updateRetornaVazio = false; pedidoUpdateVazio = false; itemFixture = { ...ITEM_BASE, preco_unitario: null };
  vi.mocked(supabase.from).mockReset().mockImplementation(builder as never);
  // "Salvar ajustes" = UMA RPC transacional (20261220230000): itens + cabeçalho juntos, ou nada.
  vi.mocked(supabase.rpc).mockReset().mockImplementation((async (fn: string, args: unknown) => {
    ops.push({ table: `rpc:${fn}`, op: 'update', payload: args, filtros: [] });
    if (updateRetornaVazio) {
      return { data: { error: 'itens alterados', codigo: 'conflito', itens: [501] }, error: null };
    }
    return { data: { ok: true, itens_gravados: 1, valor_total: 250 }, error: null };
  }) as never);
  vi.mocked(aprovarEDisparar).mockReset().mockImplementation(async () => {
    ops.push({ table: 'edge', op: 'disparo', filtros: [] }); // mesmo log: ordem testável
    return { ok: true, tipo: 'success', mensagem: 'ok' };
  });
});

describe('useDetalhesModal.aprovarMutation — "Aprovar e disparar" não descarta edição SÓ de preço (M-03)', () => {
  it('primeira compra (preço nulo): digitar 25 e aprovar grava o preço (com compare-and-set na quantidade) numa ÚNICA transação ANTES de disparar', async () => {
    const { result } = await montarPronto();
    expect(result.current.podeEditarPreco).toBe(true); // o fluxo real: preço nulo é o único editável
    act(() => result.current.onEditPreco(501, '25'));
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });

    const iSalvar = ops.findIndex((o) => o.table === 'rpc:salvar_ajustes_pedido_sugerido');
    const iDisparo = ops.findIndex((o) => o.op === 'disparo');
    expect(iSalvar, 'a edição só-de-preço foi descartada (era o bug)').toBeGreaterThan(-1);
    expect(iSalvar).toBeLessThan(iDisparo);
    expect(ops[iSalvar].payload).toEqual({
      p_pedido_id: 1,
      p_ajustes: [{ item_id: 501, qtde_esperada: 10, qtde_final: 10, preco_unitario: 25 }],
    });
    // Nenhuma escrita item a item nem no cabeçalho pelo PostgREST: o salvamento parcial era o bug.
    expect(updatesDe('pedido_compra_item')).toEqual([]);
    expect(updatesDe('pedido_compra_sugerido')).toEqual([]);
    expect(aprovarEDisparar).toHaveBeenCalledWith(expect.objectContaining({ pedidoId: 1 }));
  });

  it('edição só de quantidade (preço já conhecido) continua salvando (regressão)', async () => {
    itemFixture = { ...ITEM_BASE, preco_unitario: 20, valor_linha: 200 };
    const { result } = await montarPronto();
    act(() => result.current.onEditQty(501, '12'));
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });
    const salvar = ops.filter((o) => o.table === 'rpc:salvar_ajustes_pedido_sugerido');
    expect(salvar.map((o) => o.payload)).toEqual([
      { p_pedido_id: 1, p_ajustes: [{ item_id: 501, qtde_esperada: 10, qtde_final: 12 }] },
    ]);
    expect(aprovarEDisparar).toHaveBeenCalledTimes(1);
  });

  it('sem nenhuma edição: aprova sem gravar nada no item', async () => {
    const { result } = await montarPronto();
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });
    expect(updatesDe('pedido_compra_item')).toEqual([]);
    expect(ops.filter((o) => o.table.startsWith('rpc:'))).toEqual([]);
    expect(aprovarEDisparar).toHaveBeenCalledTimes(1);
  });

  it('preço inválido (0) na edição só-de-preço BLOQUEIA a aprovação (não dispara com custo fabricado)', async () => {
    const { result } = await montarPronto();
    act(() => result.current.onEditPreco(501, '0'));
    await expect(act(async () => { await result.current.aprovarMutation.mutateAsync(); })).rejects.toThrow(/Custo inválido/);
    expect(aprovarEDisparar).not.toHaveBeenCalled();
    expect(ops.filter((o) => o.table.startsWith('rpc:'))).toEqual([]);
  });

  it('compare-and-set não casa (outra aba mudou a quantidade): a aprovação falha com erro visível e NADA dispara', async () => {
    updateRetornaVazio = true;
    const { result } = await montarPronto();
    act(() => result.current.onEditPreco(501, '25'));
    // O erro é capturado DENTRO do act: um act que rejeita descarta a fila de atualizações do React,
    // e o descarte da edição (estado) nunca seria aplicado no teste.
    let msg = '';
    await act(async () => {
      try { await result.current.aprovarMutation.mutateAsync(); } catch (e) { msg = String(e); }
    });
    expect(msg).toMatch(/Item 123 foi alterado por outra pessoa — nada foi salvo/);
    expect(aprovarEDisparar).not.toHaveBeenCalled();
    expect(updatesDe('pedido_compra_sugerido')).toEqual([]);
    // A edição do item em conflito sai da tela: o 2º clique não pode sobrescrever a outra pessoa
    // com uma base de CAS que mudou por baixo (Codex P1-3).
    await waitFor(() => expect(result.current.precoEdits[501]).toBeUndefined());
  });
});

describe('useDetalhesModal — recusa não se disfarça de aprovação (4493/4497, 2026-11-18)', () => {
  it('RPC recusa (ok:false): o modal NÃO fecha e onApproved NÃO roda', async () => {
    vi.mocked(aprovarEDisparar).mockResolvedValue({ ok: false, tipo: 'error', mensagem: 'Este pedido não existe mais' });
    const onOpenChange = vi.fn();
    const onApproved = vi.fn();
    const { result } = await montarPronto(onOpenChange, onApproved);
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });
    expect(onOpenChange).not.toHaveBeenCalledWith(false);
    expect(onApproved).not.toHaveBeenCalled();
    const { toast } = await import('sonner');
    expect(toast.error).toHaveBeenCalledWith('Este pedido não existe mais', expect.anything());
  });

  it('aprovado (ok:true): o modal fecha (regressão)', async () => {
    const onOpenChange = vi.fn();
    const onApproved = vi.fn();
    const { result } = await montarPronto(onOpenChange, onApproved);
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });
    expect(onApproved).toHaveBeenCalledTimes(1);
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it('sem trocar a condição, manda ao servidor a que o pedido tinha ao abrir', async () => {
    const { result } = await montarPronto();
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });
    expect(aprovarEDisparar).toHaveBeenCalledWith(expect.objectContaining({ condicaoVista: { codigo: '001', origem: null } }));
    expect(vi.mocked(aprovarEDisparar).mock.calls[0][0].lote, 'guardrail continua aprovável no individual').toBeUndefined();
  });

  it('trocando a condição, grava antes e manda a nova como escolha humana', async () => {
    const { result } = await montarPronto();
    act(() => result.current.setCondicaoCodigo('A07'));
    await waitFor(() => expect(result.current.condicaoSelecionada?.codigo).toBe('A07'));
    await act(async () => { await result.current.aprovarMutation.mutateAsync(); });
    const iGrava = ops.findIndex((o) => o.table === 'pedido_compra_sugerido' && o.op === 'update');
    expect(ops[iGrava].payload).toMatchObject({ condicao_pagamento_codigo: 'A07', condicao_origem: 'manual_humano' });
    expect(iGrava).toBeLessThan(ops.findIndex((o) => o.op === 'disparo'));
    expect(aprovarEDisparar).toHaveBeenCalledWith(expect.objectContaining({ condicaoVista: { codigo: 'A07', origem: 'manual_humano' } }));
  });

  it('trocar a condição num pedido que sumiu (UPDATE 0 linhas): erro visível e NADA dispara', async () => {
    pedidoUpdateVazio = true;
    const { result } = await montarPronto();
    act(() => result.current.setCondicaoCodigo('A07'));
    await waitFor(() => expect(result.current.condicaoSelecionada?.codigo).toBe('A07'));
    let msg = '';
    try { await act(async () => { await result.current.aprovarMutation.mutateAsync(); }); } catch (e) { msg = String(e); }
    expect(msg).toMatch(/não existe mais/);
    expect(aprovarEDisparar).not.toHaveBeenCalled();
    const upd = ops.filter((o) => o.table === 'pedido_compra_sugerido' && o.op === 'update');
    expect(upd.map((o) => o.selectApos), 'sem .select() o 0-linhas é invisível').toEqual([true]);
  });
});
