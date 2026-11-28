// Revisão /sales, leva 4 — achados da lista: #41 chip do cliente, #42 limpar com busca pendente, #46 Tab
// só na linha ativa, #50 busca por valor em BRL, #51 vocabulário de status, #52 "qtd." ≠ nº de itens.
import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent, act } from '@testing-library/react';
import { nomeDoClienteDoFiltro, rotuloQuantidade, statusDoPedido, statusLabels, type OrderFeedRow } from '../types';
import { dicaDoChipStatus, statusDoFiltro, termoBuscaFeed, valorBrlDaBusca } from '../feed';
import { BUSCA_DEBOUNCE_MS, SalesOrdersToolbar } from '../SalesOrdersToolbar';
import { SalesOrderCard } from '../SalesOrderCard';

vi.mock('@/lib/impersonation/useLenteAtiva', () => ({ useLenteAtiva: () => false }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));

const CLI_A = 'aaaaaaaa-0000-0000-0000-000000000001';
const CLI_B = 'bbbbbbbb-0000-0000-0000-000000000002';

describe('#41 nome do cliente do chip', () => {
  const linhas = [
    { customer_user_id: CLI_A, customer_name: 'ANTERIOR LTDA' },
    { customer_user_id: CLI_B, customer_name: 'Marcenaria &amp; Filhos' },
  ];
  it('usa a linha DESTE cliente (e decodifica o HTML)', () => {
    expect(nomeDoClienteDoFiltro(linhas, CLI_B, false)).toBe('Marcenaria & Filhos');
  });
  it('na transição (linhas do filtro anterior) nao mostra nome', () => {
    expect(nomeDoClienteDoFiltro(linhas, CLI_B, true)).toBeNull();
  });
  it('so linhas de outro cliente: nao inventa o nome dele', () => {
    expect(nomeDoClienteDoFiltro([linhas[0]], CLI_B, false)).toBeNull();
  });
  it('compara o id sem caixa', () => {
    expect(nomeDoClienteDoFiltro([{ customer_user_id: CLI_A.toUpperCase(), customer_name: 'X' }], CLI_A, false)).toBe('X');
  });
});

describe('#52 quantidade somada', () => {
  it('rotula como qtd., em pt-BR', () => {
    expect(rotuloQuantidade(12.5)).toBe('qtd. 12,5');
    expect(rotuloQuantidade('3')).toBe('qtd. 3');
  });
  it('zero, nulo e ilegivel nao aparecem (ausente != zero)', () => {
    expect(rotuloQuantidade(0)).toBeNull();
    expect(rotuloQuantidade(null)).toBeNull();
    expect(rotuloQuantidade('')).toBeNull();
    expect(rotuloQuantidade('abc')).toBeNull();
  });
});

describe('#50 valor em BRL na busca', () => {
  it.each([
    ['r$ 1.234,56', '1234,56'],
    ['1.234,56', '1234,56'],
    ['r$1234,5', '1234,5'],
    ['r$ 250', '250,'],
    ['r$ 1.234', '1234,'],
    ['250,50', '250,50'],
  ])('%s -> %s', (de, para) => {
    expect(valorBrlDaBusca(de)).toBe(para);
  });
  it.each(['1.234', 'marcenaria', '0012345', 'lixa 120'])('%s passa como veio', (t) => {
    expect(valorBrlDaBusca(t)).toBe(t);
  });
  it('o termo que vai ao servidor ja sai normalizado (caixa e NBSP)', () => {
    expect(termoBuscaFeed('R$ 1.234,56')).toBe('1234,56');
  });
});

describe('#51 vocabulario de status', () => {
  it('orcamento tem rotulo com acento (nao o fallback cru)', () => {
    expect(statusDoPedido('orcamento').label).toBe('Orçamento');
  });
  it('a dica do chip usa as palavras do card', () => {
    expect(dicaDoChipStatus('em_andamento')).toBe('Inclui: Enviado ao Omie, Em separação, afiação em curso');
    expect(dicaDoChipStatus('faturados')).toBe('Inclui: Faturado, Entregue');
    expect(dicaDoChipStatus('todos')).toContain('importados');
  });
  it('todo status de venda que um chip traz tem rotulo proprio', () => {
    for (const f of ['rascunhos', 'em_andamento', 'faturados', 'cancelados'] as const) {
      for (const s of statusDoFiltro(f)) {
        const ehVenda = ['rascunho', 'enviado', 'separacao', 'faturado', 'entregue', 'cancelado'].includes(s);
        if (ehVenda) expect(statusLabels[s], s).toBeDefined();
      }
    }
  });
});

describe('#42 limpar filtros com busca ainda no debounce', () => {
  const props = () => ({
    accountFilter: 'all' as const, setAccountFilter: vi.fn(), statusFilter: 'todos' as const, setStatusFilter: vi.fn(),
    periodo: 'tudo' as const, setPeriodo: vi.fn(), ordem: 'recentes' as const, setOrdem: vi.fn(), search: '', setSearch: vi.fn(),
  });
  it('a digitacao pendente NAO sobe depois da limpeza', () => {
    vi.useFakeTimers();
    try {
      const p = props();
      const { rerender } = render(<SalesOrdersToolbar {...p} limpeza={0} />);
      const campo = screen.getByRole('searchbox', { name: 'Buscar pedidos' }) as HTMLInputElement;
      fireEvent.change(campo, { target: { value: 'verniz' } });
      // "Limpar filtros" antes de o debounce vencer: o termo na URL já era '' (não muda).
      rerender(<SalesOrdersToolbar {...p} limpeza={1} />);
      act(() => { vi.advanceTimersByTime(BUSCA_DEBOUNCE_MS * 3); });
      expect(campo.value).toBe('');
      expect(p.setSearch).not.toHaveBeenCalledWith('verniz');
    } finally {
      vi.useRealTimers();
    }
  });
  it('controle: sem limpeza, a mesma digitacao sobe', () => {
    vi.useFakeTimers();
    try {
      const p = props();
      render(<SalesOrdersToolbar {...p} limpeza={0} />);
      fireEvent.change(screen.getByRole('searchbox', { name: 'Buscar pedidos' }), { target: { value: 'verniz' } });
      act(() => { vi.advanceTimersByTime(BUSCA_DEBOUNCE_MS * 3); });
      expect(p.setSearch).toHaveBeenCalledWith('verniz');
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('#46 Tab so nos controles da linha ativa', () => {
  const linha = {
    origin: 'sales', id: 'p1', created_at: '2026-11-20T10:00:00Z', account: 'oben', order_number: '0001234', omie_pedido_id: null,
    customer_user_id: CLI_A, customer_name: 'ACME', item_names: ['Verniz'], item_quantity: 2, status: 'rascunho', subtotal: 10, total: 10,
    origem_omie: false,
  } as unknown as OrderFeedRow;
  const montar = (focavel: boolean) => render(
    <div role="table">
      <SalesOrderCard order={linha} customerName="ACME" checked={false} onSelectChange={vi.fn()} onShare={vi.fn()}
        onPedirExclusao={vi.fn()} onNavigate={vi.fn()} onOpenDetail={vi.fn()} onPrint={vi.fn()} focavel={focavel} />
    </div>,
  );
  const controles = () => [
    screen.getByRole('checkbox'),
    screen.getByRole('button', { name: 'ACME' }),
    screen.getByRole('button', { name: /Mais ações/ }),
  ];
  it('linha inativa: nenhum controle interno no Tab', () => {
    montar(false);
    for (const c of controles()) expect(c.getAttribute('tabindex'), c.outerHTML.slice(0, 60)).toBe('-1');
  });
  it('linha ativa: os controles internos entram no Tab', () => {
    montar(true);
    for (const c of controles()) expect(c.getAttribute('tabindex')).not.toBe('-1');
  });
  it('#52: a linha mostra qtd., nao "N itens"', () => {
    montar(true);
    expect(screen.getByText('qtd. 2')).toBeTruthy();
    expect(screen.queryByText(/2 itens/)).toBeNull();
  });
});
