// Pedido parado em "Enviando…": só depois do prazo, só o master, e o pedido vai para conferência, nunca para reenvio.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { PedidoSugerido } from '../types';
import { envioPreso } from '../shared';

const auth = { isMaster: true, user: { id: 'u1' } };
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
const invoke = vi.fn();
const single = vi.fn();
const update = vi.fn();
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: vi.fn(),
    from: () => ({ select: () => ({ eq: () => ({ single: () => single() }) }), update: (...a: unknown[]) => update(...a) }),
    functions: { invoke: (...a: unknown[]) => invoke(...a) },
    storage: { from: vi.fn() },
  },
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() }));
vi.mock('sonner', () => ({ toast }));
vi.mock('../CancelarModal', () => ({ CancelarModal: () => null }));

import { PortalDrawer } from '../PortalDrawer';

const ha = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const fechou = vi.fn();
function abrir(over: Partial<PedidoSugerido> = {}) {
  const pedido = {
    id: 9, fornecedor_nome: 'RENNER SAYERLACK', status: 'aprovado_aguardando_disparo', status_envio_portal: 'enviando_portal',
    portal_protocolo: null, portal_tentativas: 1, portal_screenshot_url: null, portal_resposta: null, atualizado_em: ha(20),
    ...over,
  } as unknown as PedidoSugerido;
  render(
    <QueryClientProvider client={new QueryClient()}>
      <PortalDrawer pedido={pedido} open onOpenChange={fechou} />
    </QueryClientProvider>,
  );
}
const botao = () => screen.queryByRole('button', { name: 'Liberar para conferência' });

beforeEach(() => {
  vi.clearAllMocks();
  auth.isMaster = true;
  invoke.mockResolvedValue({ data: { modo: 'watchdog', conciliacao: 1 }, error: null });
  single.mockResolvedValue({ data: { status_envio_portal: 'indeterminado_requer_conciliacao' }, error: null });
});

describe('envioPreso', () => {
  const agora = Date.parse('2026-12-31T12:00:00Z');
  it.each([
    ['enviando_portal', '2026-12-31T11:44:59Z', true],
    ['enviando_portal', '2026-12-31T11:45:00Z', false],
    ['enviando_portal', null, false],
    ['enviando_portal', 'lixo', false],
    ['pendente_envio_portal', '2026-12-30T00:00:00Z', false],
    ['indeterminado_requer_conciliacao', '2026-12-30T00:00:00Z', false],
  ] as const)('%s desde %s → %s', (status_envio_portal, atualizado_em, esperado) => {
    expect(envioPreso({ status_envio_portal, atualizado_em }, agora)).toBe(esperado);
  });
});

describe('Liberar para conferência', () => {
  it('robô ainda no prazo: não oferece', () => {
    abrir({ atualizado_em: ha(5) });
    expect(botao()).toBeNull();
  });

  it('funcionário vê o aviso, sem o botão', () => {
    auth.isMaster = false;
    abrir();
    expect(botao()).toBeNull();
    expect(screen.getByTestId('aviso-so-master')).toBeTruthy();
  });

  it('chama o watchdog com 15 minutos, sem gravar pela tela, e fecha', async () => {
    abrir();
    fireEvent.click(botao()!);
    await waitFor(() => expect(toast.success).toHaveBeenCalled());
    expect(invoke.mock.calls).toEqual([['enviar-pedido-portal-sayerlack', { body: { watchdog: true, minutos: 15 } }]]);
    expect(update).not.toHaveBeenCalled();
    expect(fechou).toHaveBeenCalledWith(false);
  });

  it('o servidor liberou outro pedido e este segue em envio: avisa e não fecha', async () => {
    single.mockResolvedValue({ data: { status_envio_portal: 'enviando_portal' }, error: null });
    abrir();
    fireEvent.click(botao()!);
    await waitFor(() => expect(toast.warning).toHaveBeenCalled());
    expect(toast.success).not.toHaveBeenCalled();
    expect(fechou).not.toHaveBeenCalled();
  });

  it('o envio terminou no meio: não diz que liberou', async () => {
    single.mockResolvedValue({ data: { status_envio_portal: 'sucesso_portal' }, error: null });
    abrir();
    fireEvent.click(botao()!);
    await waitFor(() => expect(toast.info).toHaveBeenCalled());
    expect(toast.success).not.toHaveBeenCalled();
  });

  it.each([
    ['a edge recusa', () => invoke.mockResolvedValue({ data: null, error: new Error('x') })],
    ['a varredura falha', () => invoke.mockResolvedValue({ data: { conciliacao: 0, erro: 'timeout' }, error: null })],
    ['a releitura falha', () => single.mockResolvedValue({ data: null, error: { message: 'x' } })],
  ])('%s: erro na tela, sem dizer que liberou', async (_n, prepara) => {
    prepara();
    abrir();
    fireEvent.click(botao()!);
    await waitFor(() => expect(toast.error).toHaveBeenCalled());
    expect(toast.success).not.toHaveBeenCalled();
    expect(fechou).not.toHaveBeenCalled();
  });
});
