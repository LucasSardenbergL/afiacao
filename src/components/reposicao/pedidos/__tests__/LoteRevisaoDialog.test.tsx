import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const m = vi.hoisted(() => ({ lerLote: vi.fn(), aprovarLote: vi.fn(), master: true }));
vi.mock('../aprovar-lote', async (orig) => ({ ...(await orig<typeof import('../aprovar-lote')>()), lerLote: m.lerLote, aprovarLote: m.aprovarLote }));
vi.mock('@/integrations/supabase/client', () => {
  const c: Record<string, unknown> = {};
  for (const k of ['select', 'eq', 'insert', 'update', 'single', 'maybeSingle']) c[k] = () => c;
  c.then = (ok: (v: unknown) => void) => ok({ data: null, error: null });
  return { supabase: { from: () => c } };
});
vi.mock('@/contexts/AuthContext', () => {
  const user = { id: 'u', email: 'a@b.c' };
  return { useAuth: () => ({ user, isMaster: m.master }) };
});
vi.mock('sonner', () => ({ toast: { success: vi.fn(), warning: vi.fn(), error: vi.fn() } }));

import { toast } from 'sonner';
import { BarraLote } from '../BarraLote';
import { LoteRevisaoDialog } from '../LoteRevisaoDialog';
import type { PedidoRevisado } from '../aprovar-lote';
import type { PedidoSugerido } from '../types';

const pedido = (id: number, over = {}) => ({
  id, empresa: 'OBEN', fornecedor_nome: `Fornecedor ${id}`, grupo_codigo: null, status: 'pendente_aprovacao',
  condicao_pagamento_codigo: '030', condicao_pagamento_descricao: '30 dias', condicao_origem: 'padrao_fornecedor', ...over,
});
const item = (id: number, pedido_id: number, preco_unitario: number | null = 10) => ({
  id, pedido_id, sku_codigo_omie: `S${id}`, sku_descricao: `Item ${id}`, qtde_final: 2, preco_unitario, fator_embalagem_portal: null,
});
const leitura = {
  pedidos: [pedido(1), pedido(2, { condicao_origem: 'default_a_vista' }), pedido(3)],
  itens: [item(11, 1), item(12, 2), item(13, 3, null)],
  contatos: [{ fornecedor_nome: 'Fornecedor 1', canal_pedido: 'email', email_pedido: 'f@f.com', whatsapp_pedido: null }],
  condicoesAtivas: ['030'],
};
const onFechar = vi.fn();
const onConcluido = vi.fn();
const abrir = () =>
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <LoteRevisaoDialog marcados={new Map([1, 2, 3].map((n) => [n, `Fornecedor ${n}`]))} onFechar={onFechar} onConcluido={onConcluido} />
    </QueryClientProvider>,
  );
const linha = (id: number) => within(screen.getByTestId(`lote-pedido-${id}`));

beforeEach(() => {
  vi.clearAllMocks();
  m.master = true;
  m.lerLote.mockResolvedValue(leitura);
  m.aprovarLote.mockImplementation(async (ps: PedidoRevisado[], o: { onResultado: (r: unknown) => void }) => {
    const rs = ps.map((p, i) => ({ id: p.id, fornecedor: p.fornecedor, desfecho: i === 0 ? 'aprovado' : 'recusado', mensagem: i === 0 ? 'saiu' : 'os itens mudaram' }));
    rs.forEach(o.onResultado);
    return rs;
  });
});

describe('LoteRevisaoDialog', () => {
  it('destaca condição que ninguém escolheu e fornecedor sem contato; diz por que o sem preço fica fora', async () => {
    abrir();
    await screen.findByText('Aprovar e disparar 2');
    expect(linha(1).getByText('(padrão do fornecedor)')).toBeTruthy();
    expect(linha(1).getByText(/recebe e-mail/)).toBeTruthy();
    expect(linha(2).getByText(/ninguém escolheu/)).toBeTruthy();
    expect(linha(2).getByText(/avisa por fora/)).toBeTruthy();
    expect(linha(3).getByText(/Fica fora: 1 item sem preço/)).toBeTruthy();
    expect(screen.getByTestId('lote-totais').textContent).toMatch(/2 de 3 pedidos entram/);
  });

  it('clique duplo roda o lote uma vez, só com quem entra, e mostra o desfecho de cada um', async () => {
    abrir();
    const botao = await screen.findByText('Aprovar e disparar 2');
    fireEvent.click(botao);
    fireEvent.click(botao);
    await screen.findByText('Resultado do lote');
    expect(m.aprovarLote).toHaveBeenCalledTimes(1);
    expect(m.aprovarLote.mock.calls[0][0].map((p: PedidoRevisado) => p.id)).toEqual([1, 2]);
    expect(linha(1).getByText('Aprovado')).toBeTruthy();
    expect(linha(2).getByText('Não aprovado')).toBeTruthy();
    expect(linha(2).getByText(/os itens mudaram/)).toBeTruthy();
    expect(onConcluido).toHaveBeenCalled();
  });

  it('enquanto aprova não fecha; desmontar a tela manda parar', async () => {
    let continuar = () => true;
    m.aprovarLote.mockImplementation((_p: unknown, o: { continuar: () => boolean }) => {
      continuar = o.continuar;
      return new Promise(() => {});
    });
    const tela = abrir();
    fireEvent.click(await screen.findByText('Aprovar e disparar 2'));
    await waitFor(() => expect(m.aprovarLote).toHaveBeenCalled());
    fireEvent.keyDown(screen.getByRole('dialog'), { key: 'Escape' });
    expect(onFechar).not.toHaveBeenCalled();
    expect(continuar()).toBe(true);
    tela.unmount();
    expect(continuar()).toBe(false);
  });

  it('tela fechada no meio: o aviso diz quais pedidos conferir', async () => {
    let soltar: (v: unknown) => void = () => {};
    m.aprovarLote.mockImplementation(() => new Promise((r) => (soltar = r)));
    const tela = abrir();
    fireEvent.click(await screen.findByText('Aprovar e disparar 2'));
    await waitFor(() => expect(m.aprovarLote).toHaveBeenCalled());
    tela.unmount();
    soltar([{ id: 1, fornecedor: 'Fornecedor 1', desfecho: 'incerto', mensagem: '' }, { id: 2, fornecedor: 'Fornecedor 2', desfecho: 'nao_processado', mensagem: '' }]);
    await waitFor(() => expect(toast.warning).toHaveBeenCalled());
    expect(vi.mocked(toast.warning).mock.calls[0][0]).toMatch(/Fornecedor 1 #1 \(não confirmado\); Fornecedor 2 #2 \(não aprovado\)/);
  });

  it('leitura falha: avisa e não oferece aprovar', async () => {
    m.lerLote.mockRejectedValue(new Error('x'));
    abrir();
    expect((await screen.findByRole('alert')).textContent).toMatch(/Nada foi aprovado/);
    expect((screen.getByText('Aprovar e disparar 0') as HTMLButtonElement).disabled).toBe(true);
  });

  it('sem permissão de escrita nada é aprovado', async () => {
    m.master = false;
    abrir();
    fireEvent.click(await screen.findByText('Aprovar e disparar 2'));
    await screen.findByText('Resultado do lote');
    expect(m.aprovarLote).not.toHaveBeenCalled();
  });
});

describe('BarraLote', () => {
  const barra = (pedidos: unknown[], marcados: Map<number, string>) => {
    const f = { onMarcarTodos: vi.fn(), onLimpar: vi.fn(), onRevisar: vi.fn() };
    render(<BarraLote pedidos={pedidos as PedidoSugerido[]} marcados={marcados} {...f} />);
    return f;
  };
  it('avisa pelo nome quem saiu da lista e quem o guardrail deixa de fora', () => {
    barra([pedido(1), pedido(5, { status: 'bloqueado_guardrail' })], new Map([[1, 'Fornecedor 1'], [7, 'Sumido']]));
    expect(screen.getByRole('status').textContent).toMatch(/Sumido #7/);
    expect(screen.getByText(/1 pedido bloqueado por guardrail fica fora/)).toBeTruthy();
  });
  it('marcar todos: marca quando falta algum', () => {
    const falta = barra([pedido(1), pedido(2)], new Map([[1, 'a']]));
    fireEvent.click(screen.getByRole('checkbox'));
    expect(falta.onMarcarTodos).toHaveBeenCalled();
  });
  it('com todos marcados, o mesmo clique limpa', () => {
    const f = barra([pedido(1)], new Map([[1, 'a']]));
    fireEvent.click(screen.getByRole('checkbox'));
    expect(f.onLimpar).toHaveBeenCalled();
    expect(f.onMarcarTodos).not.toHaveBeenCalled();
  });
  it('sem pendente e sem marcado não aparece', () => {
    barra([pedido(1, { status: 'disparado' })], new Map());
    expect(screen.queryByTestId('barra-lote')).toBeNull();
  });
});
