/**
 * Plano 2026-12-13-telefonia-fase-5-discador, PR 5.4 (E6): resultado comercial em um toque no card da
 * ligação encerrada. Grava pela sessão REAL, recusa na lente, nunca finge sucesso.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

const { gravar, trackMock, toastMock, avisoMock, auth, lente } = vi.hoisted(() => ({
  gravar: vi.fn(),
  trackMock: vi.fn(),
  toastMock: { info: vi.fn(), error: vi.fn(), success: vi.fn() },
  avisoMock: vi.fn(),
  auth: { user: { id: 'vendedora-real' } as { id: string } | null },
  lente: { ativa: false },
}));

vi.mock('@/lib/call-log/record', () => ({ registrarResultadoComercial: gravar }));
vi.mock('@/lib/call-log/aviso-falha', () => ({ avisarFalhaRegistro: avisoMock }));
vi.mock('@/lib/analytics', () => ({ track: trackMock }));
vi.mock('sonner', () => ({ toast: toastMock }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: auth.user }) }));
vi.mock('@/lib/impersonation/lens-write-guard', () => ({ isLensActive: () => lente.ativa }));
// BotoesDesfecho importa o contexto da lente (só usado pelo componente do plano tático, não aqui).
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: false }) }));

import { ResultadoComercial } from '../ResultadoComercial';

function montar(sipCallId = 'sid-1') {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const invalidar = vi.spyOn(qc, 'invalidateQueries');
  const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
  render(<ResultadoComercial sipCallId={sipCallId} />, { wrapper });
  return { invalidar };
}

const botao = (rotulo: string) => screen.getByRole('button', { name: rotulo });

beforeEach(() => {
  vi.clearAllMocks();
  auth.user = { id: 'vendedora-real' };
  lente.ativa = false;
  gravar.mockResolvedValue({ ok: true });
});

describe('ResultadoComercial — um toque grava no call_log', () => {
  it('mostra os 5 desfechos do plano tático (vocabulário único com o CHECK do banco)', () => {
    montar();
    for (const r of ['Vendeu', 'Interesse futuro', 'Não vendeu', 'Não atendeu', 'Remarcou']) expect(botao(r)).toBeTruthy();
  });

  it('o toque grava pela sessão REAL e pelo sip_call_id; marca a escolhida; mede sem PII; atualiza o histórico', async () => {
    const { invalidar } = montar('sid-9');
    fireEvent.click(botao('Vendeu'));
    await waitFor(() => expect(botao('Vendeu').getAttribute('aria-pressed')).toBe('true'));
    expect(gravar).toHaveBeenCalledWith('vendedora-real', 'sid-9', 'venda_realizada');
    expect(trackMock).toHaveBeenCalledWith('telefonia.resultado_registrado', { resultado: 'venda_realizada' });
    expect(invalidar).toHaveBeenCalledWith({ queryKey: ['call_log'] });
    expect(botao('Remarcou').getAttribute('aria-pressed')).toBe('false');
  });

  it('troca a escolha: o segundo toque grava o novo valor e move a marca', async () => {
    montar();
    fireEvent.click(botao('Vendeu'));
    await waitFor(() => expect(botao('Vendeu').getAttribute('aria-pressed')).toBe('true'));
    fireEvent.click(botao('Remarcou'));
    await waitFor(() => expect(botao('Remarcou').getAttribute('aria-pressed')).toBe('true'));
    expect(gravar).toHaveBeenLastCalledWith('vendedora-real', 'sid-1', 'reagendado');
    expect(botao('Vendeu').getAttribute('aria-pressed')).toBe('false');
  });

  it('tocar de novo na escolhida desmarca (grava null — o par vai junto, na lib)', async () => {
    montar();
    fireEvent.click(botao('Vendeu'));
    await waitFor(() => expect(botao('Vendeu').getAttribute('aria-pressed')).toBe('true'));
    fireEvent.click(botao('Vendeu'));
    await waitFor(() => expect(botao('Vendeu').getAttribute('aria-pressed')).toBe('false'));
    expect(gravar).toHaveBeenLastCalledWith('vendedora-real', 'sid-1', null);
  });

  it('falha (0 linhas) → avisa por avisarFalhaRegistro, NÃO marca, NÃO mede sucesso, mostra o erro no card', async () => {
    gravar.mockResolvedValue({ ok: false, etapa: 'resultado', codigo: 'zero_linhas' });
    montar();
    fireEvent.click(botao('Vendeu'));
    await waitFor(() => expect(avisoMock).toHaveBeenCalledWith({ ok: false, etapa: 'resultado', codigo: 'zero_linhas' }));
    expect(botao('Vendeu').getAttribute('aria-pressed')).toBe('false');
    expect(trackMock).not.toHaveBeenCalledWith('telefonia.resultado_registrado', expect.anything());
    expect(screen.getByText(/não gravou/i)).toBeTruthy();
  });

  it('lente "Ver como" → recusa na fonte com o aviso de somente leitura, sem chamar a escrita', () => {
    lente.ativa = true;
    montar();
    fireEvent.click(botao('Vendeu'));
    expect(gravar).not.toHaveBeenCalled();
    expect(toastMock.info).toHaveBeenCalledWith(expect.stringMatching(/indispon.vel na lente \(somente leitura\)/));
  });

  it('sem sessão → não grava (nunca escreve como outra pessoa)', () => {
    auth.user = null;
    montar();
    fireEvent.click(botao('Vendeu'));
    expect(gravar).not.toHaveBeenCalled();
  });
});
