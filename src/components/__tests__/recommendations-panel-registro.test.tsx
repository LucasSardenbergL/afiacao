/**
 * O registro de aceite/rejeição é medição: falhar não pode travar a venda, e também não pode
 * passar por sucesso. `functions.invoke` NÃO lança em erro HTTP — devolve `{ error }`.
 */
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';

const { invoke, toast } = vi.hoisted(() => ({
  invoke: vi.fn(),
  toast: { success: vi.fn(), info: vi.fn(), warning: vi.fn(), error: vi.fn() },
}));
vi.mock('@/integrations/supabase/client', () => ({ supabase: { functions: { invoke } } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' }, isAdmin: false }) }));
vi.mock('sonner', () => ({ toast }));
vi.mock('@/components/RecommendationCard', () => ({
  RecommendationCard: ({ item, onAdd, onReject }: {
    item: { product_id: string }; onAdd?: (i: unknown) => void; onReject?: (i: unknown) => void;
  }) => (
    <div>
      <button onClick={() => onAdd?.(item)}>adicionar</button>
      <button onClick={() => onReject?.(item)}>descartar</button>
    </div>
  ),
}));

import { RecommendationsPanel } from '@/components/RecommendationsPanel';

type Resposta = { data: unknown; error: Error | null };
function responder(registro: () => Promise<Resposta>) {
  invoke.mockImplementation((_nome: string, { body }: { body: { action: string } }) =>
    body.action === 'recommend'
      ? Promise.resolve({
          data: { success: true, data: { recommendations: [{ product_id: 'p1', descricao: 'Lixa' }], meta: null } },
          error: null,
        })
      : registro());
}
async function montar() {
  const onAddToCart = vi.fn();
  render(<RecommendationsPanel customerId="c1" onAddToCart={onAddToCart} />);
  await screen.findByText('adicionar');
  return onAddToCart;
}

describe('RecommendationsPanel: registro de aceite e rejeição', () => {
  beforeEach(() => vi.clearAllMocks());

  it('registro ok: adiciona e não avisa', async () => {
    responder(async () => ({ data: { success: true }, error: null }));
    const add = await montar();
    fireEvent.click(screen.getByText('adicionar'));
    await waitFor(() => expect(toast.success).toHaveBeenCalledTimes(1));
    expect(add).toHaveBeenCalledTimes(1);
    expect(invoke).toHaveBeenCalledWith('recommend', {
      body: expect.objectContaining({ action: 'log_accept', customer_id: 'c1', product_id: 'p1' }),
    });
    expect(toast.warning).not.toHaveBeenCalled();
  });

  it.each([
    ['erro HTTP', async () => ({ data: null, error: new Error('500') })],
    ['corpo com success:false', async () => ({ data: { success: false, error: 'x' }, error: null })],
    ['transporte que rejeita', async () => { throw new Error('rede'); }],
  ] as [string, () => Promise<Resposta>][])('aceite não registrado (%s): adiciona mesmo assim e avisa', async (_n, r) => {
    responder(r);
    const add = await montar();
    fireEvent.click(screen.getByText('adicionar'));
    await waitFor(() => expect(toast.warning).toHaveBeenCalledTimes(1));
    expect(add).toHaveBeenCalledTimes(1);
    expect(toast.success).toHaveBeenCalledTimes(1);
  });

  it('registro lento não segura o carrinho', async () => {
    responder(() => new Promise<Resposta>(() => {}));
    const add = await montar();
    fireEvent.click(screen.getByText('adicionar'));
    expect(add).toHaveBeenCalledTimes(1);
  });

  it('rejeição não registrada: não diz que descartou', async () => {
    responder(async () => ({ data: null, error: new Error('500') }));
    await montar();
    fireEvent.click(screen.getByText('descartar'));
    await waitFor(() => expect(toast.error).toHaveBeenCalledTimes(1));
    expect(toast.info).not.toHaveBeenCalled();
  });

  it('rejeição registrada: confirma o descarte', async () => {
    responder(async () => ({ data: { success: true }, error: null }));
    await montar();
    fireEvent.click(screen.getByText('descartar'));
    await waitFor(() => expect(toast.info).toHaveBeenCalledTimes(1));
    expect(toast.error).not.toHaveBeenCalled();
  });
});
