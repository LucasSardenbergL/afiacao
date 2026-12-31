import { describe, it, expect, vi, beforeAll, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { RowWithPrice } from '@/lib/reposicao/sku-param';

vi.mock('@/integrations/supabase/client', () => {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'gte', 'order']) q[m] = () => q;
  q.maybeSingle = () => Promise.resolve({ data: null, error: null });
  q.then = (ok: (r: unknown) => unknown) => Promise.resolve({ data: [], error: null }).then(ok);
  return { supabase: { from: () => q } };
});
vi.mock('@/components/reposicao/ConsolidarDemandaDialog', () => ({ ConsolidarDemandaDialog: () => null }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

import { toast } from 'sonner';
import { SkuDetailSheet } from '../SkuDetailSheet';

beforeAll(() => {
  globalThis.ResizeObserver ??= class {
    observe() {}
    unobserve() {}
    disconnect() {}
  } as unknown as typeof ResizeObserver;
});

const LIVRE = {
  empresa: 'OBEN', sku_codigo_omie: 123, sku_descricao: 'Item', classe_consolidada: 'AX',
  estoque_minimo: 1, ponto_pedido: 2, estoque_maximo: 4, minimo_forcado_manual: null,
  meta_manual_ponto_pedido: null, meta_manual_estoque_maximo: null, meta_manual_em: null, read_only: false,
} as unknown as RowWithPrice;
const FIXADO = {
  ...LIVRE, meta_manual_ponto_pedido: 2, meta_manual_estoque_maximo: 4, meta_manual_em: '2026-12-26T18:00:00Z',
} as RowWithPrice;

const onSave = vi.fn();
function abrir(sku: RowWithPrice) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <SkuDetailSheet sku={sku} onClose={() => {}} onSaveValues={onSave} isSaving={false} />
    </QueryClientProvider>,
  );
  fireEvent.click(screen.getByRole('button', { name: /Editar valores manualmente/ }));
}
const salvar = () => fireEvent.click(screen.getByRole('button', { name: /Salvar/ }));

describe('SkuDetailSheet: fixar meta', () => {
  beforeEach(() => vi.clearAllMocks());

  it('marcar Fixar grava a meta manual junto', () => {
    abrir(LIVRE);
    fireEvent.click(screen.getByRole('checkbox', { name: /Fixar ponto de pedido/ }));
    salvar();
    expect(onSave).toHaveBeenCalledWith(
      expect.objectContaining({ ponto_pedido: 2, meta_manual_ponto_pedido: 2, meta_manual_estoque_maximo: 4 }),
    );
  });

  it('item fixado abre marcado, e desmarcar grava NULL', () => {
    abrir(FIXADO);
    const caixa = screen.getByRole('checkbox', { name: /Fixar ponto de pedido/ });
    expect(caixa).toBeChecked();
    fireEvent.click(caixa);
    salvar();
    expect(onSave).toHaveBeenCalledWith(
      expect.objectContaining({ meta_manual_ponto_pedido: null, meta_manual_estoque_maximo: null }),
    );
  });

  it('campo apagado não vira zero: avisa e não salva', () => {
    abrir(FIXADO);
    fireEvent.change(screen.getByDisplayValue('4'), { target: { value: '' } });
    salvar();
    expect(onSave).not.toHaveBeenCalled();
    expect(toast.error).toHaveBeenCalledWith(expect.stringMatching(/Preencha/));
  });
});
