// "A fábrica não recebeu": só o master vê, só no resultado incerto; sem justificativa não envia; só `ok` do banco é sucesso.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { PedidoSugerido } from '../types';

const auth = { isMaster: true, user: { id: 'u1' } };
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
const rpc = vi.fn();
const invoke = vi.fn();
vi.mock('@/integrations/supabase/client', () => ({
  supabase: { rpc: (...a: unknown[]) => rpc(...a), from: vi.fn(), functions: { invoke: (...a: unknown[]) => invoke(...a) }, storage: { from: vi.fn() } },
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() }));
vi.mock('sonner', () => ({ toast }));
vi.mock('../CancelarModal', () => ({ CancelarModal: () => null }));

import { PortalDrawer } from '../PortalDrawer';

const fechou = vi.fn();
function abrir(status_envio_portal: string) {
  const pedido = {
    id: 9, fornecedor_nome: 'RENNER SAYERLACK', status: 'falha_envio', status_envio_portal, portal_protocolo: null,
    portal_tentativas: 1, portal_screenshot_url: null, portal_resposta: null,
  } as unknown as PedidoSugerido;
  render(
    <QueryClientProvider client={new QueryClient()}>
      <PortalDrawer pedido={pedido} open onOpenChange={fechou} />
    </QueryClientProvider>,
  );
}
const abridor = () => screen.queryByRole('button', { name: 'A fábrica não recebeu' });
const confirmar = () => screen.getByRole('button', { name: 'Cancelar o pedido' });
function preencher(texto: string) {
  fireEvent.click(abridor()!);
  fireEvent.change(screen.getByLabelText('Como você conferiu'), { target: { value: texto } });
}

beforeEach(() => {
  auth.isMaster = true;
  rpc.mockReset();
  invoke.mockReset();
  fechou.mockReset();
  Object.values(toast).forEach((f) => f.mockReset());
});

describe('A fábrica não recebeu', () => {
  it.each([
    ['indeterminado_requer_conciliacao', true],
    ['aceito_portal_sem_protocolo', false],
    ['enviando_portal', false],
    ['sucesso_portal', false],
    ['erro_retentavel', false],
  ])('%s: botão visível = %s', (estado, visivel) => {
    abrir(estado);
    expect(abridor() !== null).toBe(visivel);
  });

  it('funcionário não vê o botão', () => {
    auth.isMaster = false;
    abrir('indeterminado_requer_conciliacao');
    expect(abridor()).toBeNull();
  });

  it('sem justificativa suficiente não confirma', () => {
    abrir('indeterminado_requer_conciliacao');
    preencher('  curto   ');
    expect((confirmar() as HTMLButtonElement).disabled).toBe(true);
  });

  it('ok do banco: avisa e fecha', async () => {
    rpc.mockResolvedValue({ data: { status: 'ok', pedido_id: 9 }, error: null });
    abrir('indeterminado_requer_conciliacao');
    preencher(' conferi a lista do portal ');
    fireEvent.click(confirmar());
    await waitFor(() => expect(fechou).toHaveBeenCalledWith(false));
    expect(rpc).toHaveBeenCalledWith('reposicao_portal_nao_recebeu', { p_pedido_id: 9, p_estado_visto: 'indeterminado_requer_conciliacao', p_justificativa: 'conferi a lista do portal' });
    expect(toast.success).toHaveBeenCalledTimes(1);
  });

  it.each([
    ['recusa do banco', { data: { error: 'espere 15 minutos' }, error: null }, 'espere 15 minutos'],
    ['resposta vazia', { data: null, error: null }, 'resposta sem confirmação'],
    ['erro de permissão', { data: null, error: new Error('Só o master') }, 'Só o master'],
  ])('%s: mostra o motivo e não fecha', async (_n, resposta, motivo) => {
    rpc.mockResolvedValue(resposta);
    abrir('indeterminado_requer_conciliacao');
    preencher('conferi a lista do portal');
    fireEvent.click(confirmar());
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith(expect.stringContaining(motivo)));
    expect(toast.success).not.toHaveBeenCalled();
    expect(fechou).not.toHaveBeenCalled();
  });
});

describe('Conciliar manualmente: recusa da edge', () => {
  it.each([
    ['409 com motivo', new Response(JSON.stringify({ error: 'Pedido 9 mudou de estado' }), { status: 409 }), 'Pedido 9 mudou de estado', true],
    ['sem corpo legível', undefined, 'sem resposta do servidor', false],
  ])('%s: mostra em português, relê a lista e só fecha se o pedido mudou', async (_n, context, texto, fecha) => {
    const relida = vi.spyOn(QueryClient.prototype, 'invalidateQueries');
    invoke.mockResolvedValue({ data: null, error: Object.assign(new Error('Edge Function returned a non-2xx status code'), { context }) });
    abrir('aceito_portal_sem_protocolo');
    fireEvent.click(screen.getByRole('button', { name: /Conciliar manualmente/ }));
    fireEvent.change(await screen.findByRole('textbox'), { target: { value: '123456' } });
    fireEvent.click(screen.getByRole('button', { name: /^(Confirmar|Conciliar)/ }));
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith(expect.stringContaining(texto)));
    expect(toast.error).not.toHaveBeenCalledWith(expect.stringContaining('non-2xx'));
    expect(relida).toHaveBeenCalled();
    expect(fechou.mock.calls.length > 0).toBe(fecha);
    relida.mockRestore();
  });
});
