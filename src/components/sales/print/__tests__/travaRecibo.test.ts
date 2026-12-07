import { describe, expect, it, vi } from 'vitest';

import { MOTIVO_RECIBO_NAO_LIDO, motivoReciboDoCupom, travasReciboDoCupom } from '../travaRecibo';
import type { SubmitClient } from '@/services/orderSubmission/types';

const conf = {
  sales_order_id: 'so1', os_order_id: null, seq: 1, estado: 'confirmada',
  valor_observado: '30.01', total_enviado: 30.01, total_completo: true,
};

describe('motivoReciboDoCupom', () => {
  it('sem recibo (legado) ou confirmado com o valor = total → imprime', () => {
    expect(motivoReciboDoCupom([])).toBeNull();
    expect(motivoReciboDoCupom([conf])).toBeNull();
  });
  it('confirmado com valor diferente, divergente, aberta/despachada de PV → não imprime', () => {
    expect(motivoReciboDoCupom([{ ...conf, valor_observado: '29.99' }])).toMatch(/não confere/);
    expect(motivoReciboDoCupom([{ ...conf, valor_observado: null }])).toMatch(/não confere/);
    expect(motivoReciboDoCupom([{ ...conf, estado: 'divergente' }])).toMatch(/diferentes/);
    expect(motivoReciboDoCupom([{ ...conf, estado: 'despachada' }])).toMatch(/ainda não foi confirmado/);
  });
  it('vale o recibo de MAIOR seq', () => {
    expect(motivoReciboDoCupom([conf, { ...conf, seq: 2, estado: 'divergente' }])).not.toBeNull();
    expect(motivoReciboDoCupom([{ ...conf, seq: 2 }, { ...conf, seq: 1, estado: 'divergente' }])).toBeNull();
  });
  it('OS a orçar despachada imprime como no legado', () => {
    expect(motivoReciboDoCupom([{ ...conf, sales_order_id: null, os_order_id: 'o1', estado: 'despachada', total_completo: false, total_enviado: null, valor_observado: null }])).toBeNull();
  });
});

describe('travasReciboDoCupom', () => {
  it('gate do front desligado (rollback do B4b) → nem consulta o banco (o legado não muda)', async () => {
    vi.resetModules();
    vi.doMock('@/lib/pedido/recibo-por-conta-gate', () => ({ reciboPorContaNoFront: () => false }));
    const mod = await import('../travaRecibo');
    const from = vi.fn();
    const travas = await mod.travasReciboDoCupom({ from } as unknown as SubmitClient, ['so1']);
    expect(travas.size).toBe(0);
    expect(from).not.toHaveBeenCalled();
  });

  it('gate ligado: trava o não confirmado; leitura que falha recusa todos', async () => {
    vi.resetModules();
    vi.doMock('@/lib/pedido/recibo-por-conta-gate', () => ({ reciboPorContaNoFront: () => true }));
    const mod = await import('../travaRecibo');
    const cliente = (pv: unknown[], erro: unknown = null) => ({
      from: () => ({ select: () => ({ in: (col: string) => Promise.resolve({ data: col === 'sales_order_id' ? pv : [], error: erro }) }) }),
    }) as unknown as SubmitClient;
    const t = await mod.travasReciboDoCupom(cliente([conf, { ...conf, sales_order_id: 'so2', estado: 'divergente' }]), ['so1', 'so2', 'so3']);
    expect([...t.keys()]).toEqual(['so2']);
    const f = await mod.travasReciboDoCupom(cliente([], { message: 'x' }), ['so1', 'so3']);
    expect([...f.values()]).toEqual([MOTIVO_RECIBO_NAO_LIDO, MOTIVO_RECIBO_NAO_LIDO]);

    // Lote grande vai em fatias de 50 ids; fatia que bate o teto de 1.000 linhas do PostgREST não foi lida por
    // inteiro → recusa todos (nunca "sem recibo" para o que ficou de fora).
    const fatias: number[] = [];
    const contando = (linhas: number) => ({
      from: () => ({ select: () => ({ in: (col: string, ids: string[]) => {
        if (col === 'sales_order_id') fatias.push(ids.length);
        return Promise.resolve({ data: col === 'sales_order_id' ? Array.from({ length: linhas }, () => conf) : [], error: null });
      } }) }),
    }) as unknown as SubmitClient;
    const ids = Array.from({ length: 120 }, (_, i) => `so${i}`);
    expect((await mod.travasReciboDoCupom(contando(1), ids)).size).toBe(0);
    expect(fatias).toEqual([50, 50, 20]);
    const teto = await mod.travasReciboDoCupom(contando(1000), ['so1', 'so2']);
    expect([...teto.values()]).toEqual([MOTIVO_RECIBO_NAO_LIDO, MOTIVO_RECIBO_NAO_LIDO]);
    vi.doUnmock('@/lib/pedido/recibo-por-conta-gate');
  });
});
