import { describe, it, expect, vi, beforeEach, type Mock } from 'vitest';

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { rpc: vi.fn(), functions: { invoke: vi.fn() } },
}));

vi.mock('@/lib/logger', () => ({
  logger: { error: vi.fn(), warn: vi.fn(), info: vi.fn() },
}));

import { supabase } from '@/integrations/supabase/client';
import { aprovarEDisparar, itensConferidos, mensagemRecusaAprovacao } from '../aprovar-disparar';

// Mock "achatado" de propósito: `vi.mocked(supabase.rpc)` carrega a união de TODAS as RPCs do types.ts, e a cada
// RPC nova ela cresce até o TS2589 ("excessively deep") — medido quando o types.ts ganhou as RPCs do e-mail ao CRS.
const mockedRpc = vi.mocked(supabase.rpc) as unknown as Mock<(...args: unknown[]) => unknown>;
const mockedInvoke = vi.mocked(supabase.functions.invoke);

const itensVistos = [
  { id: 1, sku_codigo_omie: '900001', qtde_final: '2', fator_embalagem_portal: null, preco_unitario: '10.123456789012345678' },
];
const params = { pedidoId: 130, empresa: 'OBEN', usuario: 'lucas@x.com', itensVistos, condicaoVista: { codigo: '030', origem: 'padrao_fornecedor' } };

beforeEach(() => {
  mockedRpc.mockReset();
  mockedInvoke.mockReset();
});

describe('aprovarEDisparar', () => {
  it('happy path: RPC ok → invoca a edge → retorna o resultado interpretado (Omie)', async () => {
    mockedRpc.mockResolvedValue({ data: { ok: true }, error: null } as never);
    mockedInvoke.mockResolvedValue({ data: { disparados: 1 }, error: null } as never);

    const r = await aprovarEDisparar(params);

    // chamou o RPC com os args canônicos
    expect(mockedRpc).toHaveBeenCalledWith('aprovar_pedido_com_condicao', {
      p_pedido_id: 130,
      p_usuario: 'lucas@x.com',
      p_itens_vistos: itensVistos,
      p_condicao_codigo: '030',
      p_condicao_origem: 'padrao_fornecedor',
    });
    // chamou a edge com empresa + pedido_id
    expect(mockedInvoke).toHaveBeenCalledWith('disparar-pedidos-aprovados', {
      body: { empresa: 'OBEN', pedido_id: 130 },
    });
    // resultado interpretado (disparados>0 = Omie direto)
    expect(r.ok).toBe(true);
    expect(r.tipo).toBe('success');
    expect(r.mensagem).toContain('#130');
    expect(r.mensagem).toContain('Omie');
  });

  it('ordem: RPC é chamado ANTES da edge', async () => {
    const order: string[] = [];
    mockedRpc.mockImplementation((() => {
      order.push('rpc');
      return Promise.resolve({ data: null, error: null });
    }) as never);
    mockedInvoke.mockImplementation((() => {
      order.push('edge');
      return Promise.resolve({ data: { disparados: 1 }, error: null });
    }) as never);

    await aprovarEDisparar(params);
    expect(order).toEqual(['rpc', 'edge']);
  });

  it('erro de transporte do RPC (PostgREST error) → curto-circuito: NÃO invoca a edge, retorna erro', async () => {
    mockedRpc.mockResolvedValue({ data: null, error: { message: 'rls negou' } } as never);

    const r = await aprovarEDisparar(params);

    expect(mockedInvoke).not.toHaveBeenCalled();
    expect(r.ok).toBe(false);
    expect(r.tipo).toBe('error');
    expect(r.mensagem).toContain('rls negou');
  });

  it('erro jsonb do RPC ({ error }) → curto-circuito: NÃO invoca a edge, retorna erro', async () => {
    mockedRpc.mockResolvedValue({ data: { error: 'pedido não está pendente' }, error: null } as never);

    const r = await aprovarEDisparar(params);

    expect(mockedInvoke).not.toHaveBeenCalled();
    expect(r.ok).toBe(false);
    expect(r.tipo).toBe('error');
    expect(r.mensagem).toContain('pedido não está pendente');
  });

  it('falha do disparo (edge error): best-effort — aprovado, mas avisa (warning), NÃO lança', async () => {
    mockedRpc.mockResolvedValue({ data: null, error: null } as never);
    mockedInvoke.mockResolvedValue({ data: null, error: { message: 'edge 500' } } as never);

    const r = await aprovarEDisparar(params);

    // a aprovação valeu (RPC ok); o envio que não saiu fica para o botão "Disparar"
    expect(r.ok).toBe(true);
    expect(r.tipo).toBe('warning');
    expect(r.mensagem.length).toBeGreaterThan(0);
  });

  it('falha SÍNCRONA do disparo (edge 200 com { disparados:0, falhas:1 }): aprovado, mas { ok:true, tipo:"error" }', async () => {
    // A edge respondeu 200 (sem error de transporte), mas o Omie rejeitou o disparo
    // (ex.: guard nValUnit<=0/nQtde<=0). O pedido aprovou; o disparo falhou de verdade.
    // O lote apura por `tipo` justamente p/ não contar isto como sucesso.
    mockedRpc.mockResolvedValue({ data: null, error: null } as never);
    mockedInvoke.mockResolvedValue({ data: { disparados: 0, falhas: 1 }, error: null } as never);

    const r = await aprovarEDisparar(params);

    expect(r.ok).toBe(true);
    expect(r.tipo).toBe('error');
    expect(r.mensagem).toContain('#130');
    expect(r.mensagem).toContain('falha');
  });

  it('disparo retorna portal Sayerlack em background → success "iniciado"', async () => {
    mockedRpc.mockResolvedValue({ data: null, error: null } as never);
    mockedInvoke.mockResolvedValue({ data: { aguardando_portal_sayerlack: 1 }, error: null } as never);

    const r = await aprovarEDisparar(params);
    expect(r.ok).toBe(true);
    expect(r.tipo).toBe('success');
    expect(r.mensagem).toContain('iniciado');
  });
});

describe('mensagemRecusaAprovacao', () => {
  it('pedido apagado pela regeração do motor → diz que regerou e que nada foi aprovado', () => {
    const m = mensagemRecusaAprovacao('pedido não encontrado');
    expect(m).toContain('o motor regerou a lista');
    expect(m).toContain('Nada foi aprovado');
  });

  it('pedido em outro estado → nomeia o estado', () => {
    expect(mensagemRecusaAprovacao('pedido já está no estado cancelado_humano')).toContain('"cancelado_humano"');
  });

  it('recusa desconhecida → preserva o texto do servidor', () => {
    expect(mensagemRecusaAprovacao('pedido não está pendente')).toBe('Aprovação recusada: pedido não está pendente');
  });

  it('via aprovarEDisparar: "pedido não encontrado" chega traduzido, sem disparar', async () => {
    mockedRpc.mockResolvedValue({ data: { error: 'pedido não encontrado' }, error: null } as never);
    const r = await aprovarEDisparar(params);
    expect(mockedInvoke).not.toHaveBeenCalled();
    expect(r.ok).toBe(false);
    expect(r.mensagem).toContain('o motor regerou a lista');
  });
});

describe('itensConferidos: o que a pessoa viu, para o servidor comparar', () => {
  const item = {
    id: 1, sku_codigo_omie: '900001', qtde_final: 2, preco_unitario: 10.123456789012346,
    qtde_final_txt: '2', preco_unitario_txt: '10.123456789012345678', fator_embalagem_portal_txt: '3.6',
  };
  it('manda o texto do banco, e não o número já arredondado', () => {
    expect(itensConferidos([item], [])).toEqual([
      { id: 1, sku_codigo_omie: '900001', qtde_final: '2', preco_unitario: '10.123456789012345678', fator_embalagem_portal: '3.6' },
    ]);
  });
  it('item sem preço vai como nulo, nunca zero', () => {
    expect(itensConferidos([{ ...item, preco_unitario: null, preco_unitario_txt: null }], [])[0].preco_unitario).toBeNull();
  });
  it('ajuste de quantidade troca só a quantidade', () => {
    const [v] = itensConferidos([item], [{ item_id: 1, qtde_esperada: 2, qtde_final: 5 }]);
    expect(v).toMatchObject({ qtde_final: '5', preco_unitario: '10.123456789012345678' });
  });
  it('ajuste de preço troca o preço', () => {
    const [v] = itensConferidos([item], [{ item_id: 1, qtde_esperada: 2, qtde_final: 2, preco_unitario: 12.5 }]);
    expect(v.preco_unitario).toBe('12.5');
  });
});
