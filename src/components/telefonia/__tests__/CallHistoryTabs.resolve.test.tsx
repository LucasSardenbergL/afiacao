import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import type { CallLogRow } from '@/types/call-log';

// PR 3.3: D5 (tentativas agrupadas), D7 (baixa POR ITEM, nunca na lente) e D8 (quem ligou, aba Time).
const { historicoMock, mutateMock, lente, vendedorasMock } = vi.hoisted(() => ({
  historicoMock: vi.fn(),
  mutateMock: vi.fn(),
  lente: { ativa: false },
  vendedorasMock: vi.fn(),
}));

vi.mock('@/hooks/useCallLog', async (orig) => {
  const real = await orig<typeof import('@/hooks/useCallLog')>();
  return {
    ...real,
    useCallLog: (...a: unknown[]) => historicoMock(...a),
    useAcknowledgeMissed: () => ({ mutate: mutateMock, isPending: false }),
  };
});
vi.mock('@/hooks/useCallLogNomes', () => ({ useCallLogNomes: () => new Map() }));
vi.mock('@/hooks/useCallLogVendedoras', () => ({ useCallLogVendedoras: (...a: unknown[]) => vendedorasMock(...a) }));
vi.mock('@/hooks/useInfiniteScroll', () => ({ useInfiniteScroll: () => vi.fn() }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: lente.ativa }) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' } }) }));
vi.mock('@/lib/call-log/sensor-historico', () => ({ registrarHistoricoServido: vi.fn(), registrarReligarClicado: vi.fn() }));
vi.mock('../AssociarClienteDialog', () => ({ AssociarClienteDialog: () => null }));
vi.mock('../CadastrarProspectDialog', () => ({ CadastrarProspectDialog: () => null }));

import { CallHistoryTabs } from '../CallHistoryTabs';

const base = {
  isPending: false, isError: false, isSuccess: true, isRefetchError: false,
  refetch: vi.fn(), fetchNextPage: vi.fn(), hasNextPage: false, isFetchingNextPage: false, isFetchNextPageError: false,
};
const perdida = (id: string, started_at: string, phone: string | null, extra: Partial<CallLogRow> = {}) => ({
  id, started_at, farmer_id: 'u1', direction: 'inbound', status: 'missed', acknowledged_at: null,
  phone_normalized: phone, phone_raw: phone, display_name: null, customer_user_id: null, recorded: false,
  duration_seconds: null, ...extra,
}) as unknown as CallLogRow;

function montar(linhas: CallLogRow[], tab: 'perdidas' | 'recentes' | 'time' = 'perdidas', onCallBack = vi.fn()) {
  historicoMock.mockReturnValue({ ...base, data: { pages: [linhas] } });
  render(
    <MemoryRouter>
      <CallHistoryTabs userId="u1" tab={tab} onTabChange={vi.fn()} onCallBack={onCallBack} isManager={tab === 'time'} />
    </MemoryRouter>,
  );
  return onCallBack;
}

beforeEach(() => {
  vi.clearAllMocks();
  lente.ativa = false;
  vendedorasMock.mockReturnValue({ nomes: new Map(), estado: 'carregando' });
});

describe('D7 — baixa de perdida por item', () => {
  it('abrir a aba Perdidas NÃO dá baixa em nada', () => {
    montar([perdida('c1', '2026-12-10T15:00:00', '5537999990001'), perdida('c2', '2026-12-10T14:00:00', '5537999990002')]);
    expect(mutateMock).not.toHaveBeenCalled();
  });

  it('"resolvida" dá baixa SÓ naquela perdida', () => {
    montar([perdida('c1', '2026-12-10T15:00:00', '5537999990001'), perdida('c2', '2026-12-10T14:00:00', '5537999990002')]);
    fireEvent.click(screen.getAllByRole('button', { name: 'resolvida' })[0]);
    expect(mutateMock).toHaveBeenCalledTimes(1);
    expect(mutateMock).toHaveBeenCalledWith(['c1']);
  });

  it('religar o topo do grupo dá baixa nas perdidas daquele número e liga', () => {
    const onCallBack = montar([
      perdida('c1', '2026-12-10T15:00:00', '5537999990001'),
      perdida('c2', '2026-12-10T14:00:00', '5537999990002'),
      perdida('c3', '2026-12-10T13:00:00', '5537999990001'),
    ]);
    const grupo = screen.getByTestId('grupo-tentativas');
    fireEvent.click(within(grupo).getByRole('button', { name: 'religar' }));
    expect(mutateMock).toHaveBeenCalledWith(['c1', 'c3']);
    expect(onCallBack).toHaveBeenCalledTimes(1);
  });

  it('perdida já lida e perdida de OUTRA vendedora não oferecem baixa', () => {
    montar([
      perdida('c1', '2026-12-10T15:00:00', '5537999990001', { acknowledged_at: '2026-12-10T16:00:00Z' }),
      perdida('c2', '2026-12-10T14:00:00', '5537999990002', { farmer_id: 'outra' }),
    ], 'time');
    expect(screen.queryByRole('button', { name: 'resolvida' })).toBeNull();
  });

  it('sob a lente "Ver como": sem "resolvida" e religar NÃO dá baixa', () => {
    lente.ativa = true;
    montar([perdida('c1', '2026-12-10T15:00:00', '5537999990001')]);
    expect(screen.queryByRole('button', { name: 'resolvida' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'religar' }));
    expect(mutateMock).not.toHaveBeenCalled();
  });
});

describe('D5 — tentativas agrupadas', () => {
  it('mesmo número no mesmo dia vira "2 tentativas", expansível; número diferente fica solto', () => {
    montar([
      perdida('c1', '2026-12-10T15:00:00', '5537999990001'),
      perdida('c2', '2026-12-10T14:00:00', '5537999990002'),
      perdida('c3', '2026-12-10T13:00:00', '5537999990001'),
    ]);
    const toggle = screen.getByRole('button', { name: /2 tentativas/ });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.getAllByRole('button', { name: 'religar' })).toHaveLength(2); // topo do grupo + c2
    fireEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getAllByRole('button', { name: 'religar' })).toHaveLength(3);
  });

  it('linhas sem número (expurgadas) nunca agrupam', () => {
    montar([perdida('c1', '2026-12-10T15:00:00', null), perdida('c2', '2026-12-10T14:00:00', null)]);
    expect(screen.queryByTestId('grupo-tentativas')).toBeNull();
    expect(screen.getAllByText('sem número')).toHaveLength(2);
  });
});

describe('D8 — aba Time mostra quem ligou', () => {
  it('nome da vendedora por farmer_id', () => {
    vendedorasMock.mockReturnValue({ nomes: new Map([['u1', 'Maria']]), estado: 'ok' });
    montar([perdida('c1', '2026-12-10T15:00:00', '5537999990001')], 'time');
    expect(screen.getByText(/por Maria/)).toBeTruthy();
    expect(vendedorasMock).toHaveBeenCalledWith(['u1'], true);
  });

  it('falha na leitura dos nomes não inventa nome nem mostra id cru', () => {
    vendedorasMock.mockReturnValue({ nomes: new Map(), estado: 'erro' });
    montar([perdida('c1', '2026-12-10T15:00:00', '5537999990001')], 'time');
    expect(screen.getByText(/vendedora não identificada/)).toBeTruthy();
    expect(screen.queryByText(/u1/)).toBeNull();
  });

  it('fora da aba Time não consulta nem mostra vendedora', () => {
    vendedorasMock.mockReturnValue({ nomes: new Map([['u1', 'Maria']]), estado: 'ok' });
    montar([perdida('c1', '2026-12-10T15:00:00', '5537999990001')], 'recentes');
    expect(screen.queryByText(/por Maria/)).toBeNull();
    expect(vendedorasMock).toHaveBeenCalledWith(['u1'], false);
  });
});
