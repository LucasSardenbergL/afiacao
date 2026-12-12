import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import type { CallLogRow } from '@/types/call-log';

const { historicoMock, sensorMock, refetchMock } = vi.hoisted(() => ({
  historicoMock: vi.fn(),
  sensorMock: vi.fn(),
  refetchMock: vi.fn(),
}));

vi.mock('@/hooks/useCallLog', async (orig) => {
  const real = await orig<typeof import('@/hooks/useCallLog')>();
  return { ...real, useCallLog: (...a: unknown[]) => historicoMock(...a), useAcknowledgeMissed: () => ({ mutate: vi.fn() }) };
});
vi.mock('@/hooks/useCallLogNomes', () => ({ useCallLogNomes: () => new Map() }));
vi.mock('@/hooks/useCallLogVendedoras', () => ({ useCallLogVendedoras: () => ({ nomes: new Map(), estado: 'carregando' }) }));
vi.mock('@/hooks/useInfiniteScroll', () => ({ useInfiniteScroll: () => vi.fn() }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: false }) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' } }) }));
vi.mock('@/lib/call-log/sensor-historico', () => ({ registrarHistoricoServido: (...a: unknown[]) => sensorMock(...a) }));
vi.mock('../AssociarClienteDialog', () => ({ AssociarClienteDialog: () => null }));
vi.mock('../CadastrarProspectDialog', () => ({ CadastrarProspectDialog: () => null }));
vi.mock('../CallHistoryRow', () => ({ CallHistoryRow: ({ row }: { row: CallLogRow }) => <div data-testid="linha">{row.id}</div> }));

import { CallHistoryTabs } from '../CallHistoryTabs';

const base = {
  data: undefined, isPending: false, isError: false, isSuccess: false, isRefetchError: false,
  refetch: refetchMock, fetchNextPage: vi.fn(), hasNextPage: false, isFetchingNextPage: false, isFetchNextPageError: false,
};
const linha = (id: string, started_at: string) => ({ id, started_at, farmer_id: 'u1' }) as CallLogRow;

function montar() {
  return render(
    <CallHistoryTabs userId="u1" tab="recentes" onTabChange={vi.fn()} onCallBack={vi.fn()} isManager={false} />,
  );
}

beforeEach(() => { vi.clearAllMocks(); });

describe('CallHistoryTabs — erro de leitura visível (D9)', () => {
  it('erro na 1ª página mostra o erro com "Tentar de novo", nunca "Sem chamadas"', () => {
    historicoMock.mockReturnValue({ ...base, isError: true });
    montar();
    expect(screen.getByText('Não foi possível carregar as chamadas')).toBeTruthy();
    expect(screen.queryByText('Sem chamadas')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Tentar de novo' }));
    expect(refetchMock).toHaveBeenCalledTimes(1);
    expect(sensorMock).not.toHaveBeenCalled();
  });

  it('vazio de verdade (sucesso sem linhas) é "Sem chamadas"', () => {
    historicoMock.mockReturnValue({ ...base, isSuccess: true, data: { pages: [[]] } });
    montar();
    expect(screen.getByText('Sem chamadas')).toBeTruthy();
  });

  it('erro ao carregar MAIS mantém as linhas e oferece tentar de novo', () => {
    historicoMock.mockReturnValue({
      ...base, isSuccess: true, isFetchNextPageError: true, hasNextPage: true,
      data: { pages: [[linha('a', new Date().toISOString())]] },
    });
    montar();
    expect(screen.getAllByTestId('linha')).toHaveLength(1);
    expect(screen.getByText('Falha ao carregar mais chamadas.')).toBeTruthy();
  });
});

describe('CallHistoryTabs — lista, separador e sensor', () => {
  it('o sensor conta as candidatas a prospect (próprias, com número, sem cliente nem prospect) — 3.5', () => {
    const agoraIso = new Date().toISOString();
    historicoMock.mockReturnValue({
      ...base, isSuccess: true,
      data: { pages: [[
        { ...linha('a', agoraIso), phone_normalized: '37999878190' },
        { ...linha('b', agoraIso), phone_normalized: '37999878191', prospect_id: 'p1' },
        { ...linha('c', agoraIso), phone_normalized: '37999878192', farmer_id: 'outra' },
      ] as CallLogRow[]] },
    });
    montar();
    expect(sensorMock).toHaveBeenCalledWith('recentes', 3, false, 1);
  });

  it('agrupa por dia com separador e emite o sensor com a contagem da 1ª página', () => {
    const hoje = new Date();
    const ontem = new Date(hoje.getTime() - 24 * 3600_000);
    historicoMock.mockReturnValue({
      ...base, isSuccess: true, hasNextPage: true,
      data: { pages: [[linha('a', hoje.toISOString()), linha('b', ontem.toISOString())], [linha('c', ontem.toISOString())]] },
    });
    montar();
    expect(screen.getByRole('heading', { name: 'Hoje' })).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Ontem' })).toBeTruthy();
    expect(screen.getAllByTestId('linha').map((n) => n.textContent)).toEqual(['a', 'b', 'c']);
    // 4º argumento (3.5): candidatas a "cadastrar prospect" — estas linhas não têm número.
    expect(sensorMock).toHaveBeenCalledWith('recentes', 2, false, 0);
  });

  it('busca curta pede mais dígitos', () => {
    historicoMock.mockReturnValue({ ...base, isSuccess: true, data: { pages: [[]] } });
    montar();
    fireEvent.change(screen.getByLabelText('Buscar chamadas por número'), { target: { value: '12' } });
    expect(screen.getByText(/ao menos 3 dígitos/)).toBeTruthy();
  });
});
