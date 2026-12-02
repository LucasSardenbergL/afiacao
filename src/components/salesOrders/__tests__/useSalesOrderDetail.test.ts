// Revisão /sales: #39 (o detalhe NÃO lê o contato — ele aquece no hover e abre o painel, que não o mostra;
// o contato é leitura do cupom, só no clique), #22 (falha do contato é sinal, não "sem contato") e #40
// ("não existe" tipado, separado de "falhou").
import { describe, it, expect, vi, beforeEach } from 'vitest';

const estado = vi.hoisted(() => ({
  linha: null as Record<string, unknown> | null,
  contato: vi.fn(),
  rpc: { data: [] as unknown, error: null as unknown },
}));

vi.mock('@/integrations/supabase/client', () => {
  const builder = (tabela: string) => {
    const b = {
      select: () => b,
      eq: () => b,
      maybeSingle: async () => {
        if (tabela === 'sales_orders') return { data: estado.linha, error: null };
        if (tabela === 'profiles') return { data: { name: 'ACME' }, error: null };
        return { data: null, error: null };
      },
    };
    return b;
  };
  return {
    supabase: {
      from: (t: string) => builder(t),
      rpc: async () => estado.rpc,
    },
  };
});
vi.mock('@/lib/contato-cliente', () => ({
  lerContatoOperacional: estado.contato,
  lerPerfilContato: vi.fn(async () => null),
}));

import { fetchContatoDoPedido, fetchOrderDetail, PedidoNaoEncontrado } from '../useSalesOrderDetail';

const LINHA = {
  id: 'p1', customer_user_id: 'u1', items: [{ descricao: 'Verniz', quantidade: 1, valor_unitario: 10 }],
  subtotal: 10, discount: 0, total: 10, status: 'rascunho', notes: 'obs', account: 'oben',
  omie_pedido_id: null, omie_numero_pedido: null, created_at: '2026-11-20T10:00:00Z',
};

beforeEach(() => {
  estado.linha = { ...LINHA };
  estado.contato.mockReset();
  estado.rpc = { data: [], error: null };
});

describe('fetchOrderDetail', () => {
  it('#39: o detalhe NAO le o contato (a RPC que grava o ledger nao e chamada)', async () => {
    estado.contato.mockResolvedValue(new Map([['p1', { pedido_endereco: 'Rua A, 1', pedido_telefone: '4899', document: '123' }]]));
    const d = await fetchOrderDetail('sales', 'p1', 'ACME');
    expect(estado.contato).not.toHaveBeenCalled();
    expect(d.order.items).toHaveLength(1);
    expect(d.order.notes).toBe('obs');
    expect(d.order.customer_address ?? null).toBeNull();
    expect(d.order.customer_phone ?? null).toBeNull();
  });

  it('#40: pedido que não existe lança PedidoNaoEncontrado (não é falha de leitura)', async () => {
    estado.linha = null;
    await expect(fetchOrderDetail('sales', 'p1', 'ACME')).rejects.toBeInstanceOf(PedidoNaoEncontrado);
  });
});

describe('P2-2 payload staff (condição de pagamento do cupom)', () => {
  it('a RPC falhou: o detalhe sai MARCADO payloadIndisponivel (não some calado)', async () => {
    estado.rpc = { data: null, error: { message: 'boom', code: 'XX000' } };
    const d = await fetchOrderDetail('sales', 'p1', 'ACME');
    expect(d.payloadIndisponivel).toBe(true);
  });

  it('controle: a RPC devolveu a linha (payload NULL legítimo) — sem a marca', async () => {
    estado.rpc = { data: [{ id: 'p1', omie_payload: null }], error: null };
    const d = await fetchOrderDetail('sales', 'p1', 'ACME');
    expect(d.payloadIndisponivel).toBeUndefined();
  });

  it('P2 pós-leva 9: RPC sem erro mas sem a linha do pedido → MARCADO (leitura incompleta ≠ sem payload)', async () => {
    for (const data of [[], null, [{ id: 'outro', omie_payload: { cabecalho: { codigo_parcela: '028' } } }]]) {
      estado.rpc = { data, error: null };
      const d = await fetchOrderDetail('sales', 'p1', 'ACME');
      expect(d.payloadIndisponivel).toBe(true);
      expect(d.order.omie_payload).toBeUndefined();
    }
  });
});

describe('fetchContatoDoPedido', () => {
  it('#22: o contato do pedido comercial é lido UMA vez (endereço, telefone e documento juntos)', async () => {
    estado.contato.mockResolvedValue(new Map([['p1', {
      pedido_endereco: 'Rua A, 1', pedido_telefone: '4899', document: '123',
    }]]));
    const c = await fetchContatoDoPedido('sales', 'p1', 'u1', true);
    expect(estado.contato).toHaveBeenCalledTimes(1);
    expect(c).toEqual({ endereco: 'Rua A, 1', telefone: '4899', documento: '123' });
  });

  it('#22: a falha LANCA (a lente barra a RPC) — nunca vira contato vazio', async () => {
    estado.contato.mockRejectedValue(Object.assign(new Error('x'), { name: 'LensReadOnlyError' }));
    await expect(fetchContatoDoPedido('sales', 'p1', 'u1', true)).rejects.toThrow('x');
  });
});
