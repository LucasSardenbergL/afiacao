// Compras é só-master para escrever — os dois diálogos que gravam direto:
//  - CancelarModal (RPC cancelar_pedido_sugerido): funcionário não confirma;
//  - AceitarPortal (RPC sayerlack_aceitar_portal + reler-e-disparar): funcionário vê só a explicação.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { PedidoSugerido } from '../types';

const auth: { isMaster?: boolean; isStaff: boolean; user: { id: string; email: string } } = {
  isMaster: true, isStaff: true, user: { id: 'u1', email: 'x@x.com' },
};
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));

const rpc = vi.fn();
const invoke = vi.fn();
function builder() {
  const b: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'order']) b[m] = () => b;
  b.maybeSingle = () => Promise.resolve({ data: { id: 77, diferencas: [], leitura: null, resolucao: null }, error: null });
  return b;
}
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: () => builder(),
    rpc: (...a: unknown[]) => rpc(...a),
    functions: { invoke: (...a: unknown[]) => invoke(...a) },
  },
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
const rejeitarPedidos = vi.fn();
vi.mock('../rejeitar-pedido', async (orig) => ({
  ...(await orig<typeof import('../rejeitar-pedido')>()),
  rejeitarPedidos: (...a: unknown[]) => rejeitarPedidos(...a),
}));

import { CancelarModal } from '../CancelarModal';
import { AceitarPortal } from '../AceitarPortal';
import { podeOferecerAceitar } from '../aceitar-portal';

function comQuery(ui: JSX.Element) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } });
  return render(<QueryClientProvider client={qc}>{ui}</QueryClientProvider>);
}

beforeEach(() => {
  auth.isMaster = true;
  rpc.mockReset();
  invoke.mockReset();
  rejeitarPedidos.mockReset().mockResolvedValue({ falhas: [], pulados: [] });
});

describe('CancelarModal', () => {
  const pedido = { id: 1, status: 'pendente_aprovacao', fornecedor_nome: 'ACME' } as unknown as PedidoSugerido;
  const abrir = () => comQuery(<CancelarModal pedido={pedido} open onOpenChange={() => {}} />);
  const justificar = () =>
    fireEvent.change(screen.getByPlaceholderText('Explique o motivo do cancelamento...'), { target: { value: 'duplicado no portal' } });

  it('master: com justificativa, "Confirmar cancelamento" habilita e chama o cancelamento', async () => {
    abrir();
    justificar();
    const botao = screen.getByRole('button', { name: /Confirmar cancelamento/ }) as HTMLButtonElement;
    expect(botao.disabled).toBe(false);
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
    fireEvent.click(botao);
    await vi.waitFor(() => expect(rejeitarPedidos).toHaveBeenCalledTimes(1));
  });

  it('funcionário: botão desabilitado mesmo com justificativa, com a explicação, e nada é chamado', () => {
    auth.isMaster = false;
    abrir();
    justificar();
    const botao = screen.getByRole('button', { name: /Confirmar cancelamento/ }) as HTMLButtonElement;
    expect(botao.disabled).toBe(true);
    fireEvent.click(botao);
    expect(rejeitarPedidos).not.toHaveBeenCalled();
    expect(screen.getByTestId('aviso-so-master').textContent).toContain('Só o master aprova e dispara compras');
  });
});

describe('AceitarPortal', () => {
  // Pedido com divergência aberta do portal — o caso em que "Aceitar" é oferecido.
  const pedido = {
    id: 5, empresa: 'OBEN', status: 'aprovado_aguardando_disparo', portal_protocolo: '2140603',
    portal_divergencia_aberta_id: 77, status_envio_portal: 'sucesso_portal', portal_situacao_codigo: '1', portal_situacao_protocolo: '2140603',
    omie_pedido_compra_id: null,
  } as unknown as PedidoSugerido;

  it('pré-condição do fixture: o pedido é um caso de "aceitar o portal"', () => {
    expect(podeOferecerAceitar(pedido)).toBe(true);
  });

  it('master: a seção de aceitar monta (sem a explicação de só-master)', async () => {
    const { container } = comQuery(<AceitarPortal pedido={pedido} />);
    await vi.waitFor(() => expect(container.textContent ?? '').not.toBe(''));
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
  });

  it('funcionário: só a explicação — nenhum botão de aceitar ou reler, nenhuma chamada', async () => {
    auth.isMaster = false;
    comQuery(<AceitarPortal pedido={pedido} />);
    expect(screen.getByTestId('aviso-so-master').textContent).toContain('Só o master aprova e dispara compras');
    expect(screen.queryAllByRole('button')).toHaveLength(0);
    expect(rpc).not.toHaveBeenCalled();
    expect(invoke).not.toHaveBeenCalled();
  });
});
