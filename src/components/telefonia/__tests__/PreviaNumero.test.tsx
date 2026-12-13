import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';

const { consultar } = vi.hoisted(() => ({ consultar: vi.fn() }));
vi.mock('@/lib/call-session/resolve-customer', () => ({ consultarDonoDoTelefone: consultar }));

import { PreviaNumero } from '../PreviaNumero';

let qc: QueryClient;
function comQuery(ui: ReactNode) {
  return <QueryClientProvider client={qc}>{ui}</QueryClientProvider>;
}
const nomes = new Map([['c1', 'Marcenaria Silva']]);

beforeEach(() => {
  consultar.mockReset();
  qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
});

describe('PreviaNumero (E4, debounce)', () => {
  it('espera a digitação parar e mostra o nome do dono', async () => {
    consultar.mockResolvedValue({ ok: true, linha: { customer_user_id: 'c1', candidatos: 1, contato_nome: null, contato_cargo: null } });
    render(comQuery(<PreviaNumero numero="37999991234" nomePorId={nomes} />));
    expect(screen.getByText('Identificando…')).toBeInTheDocument();
    expect(consultar).not.toHaveBeenCalled(); // debounce: ainda não consultou
    expect(await screen.findByText('Marcenaria Silva', {}, { timeout: 2000 })).toBeInTheDocument();
    expect(consultar).toHaveBeenCalledWith('37999991234');
  });

  it('falha da consulta → "Não consegui identificar", nunca "desconhecido" (D9)', async () => {
    consultar.mockResolvedValue({ ok: false });
    render(comQuery(<PreviaNumero numero="37999991234" nomePorId={nomes} />));
    expect(await screen.findByText('Não consegui identificar o número', {}, { timeout: 2000 })).toBeInTheDocument();
  });

  it('digitação em rajada consulta só o último número', async () => {
    consultar.mockResolvedValue({ ok: true, linha: null });
    const { rerender } = render(comQuery(<PreviaNumero numero="3732214455" nomePorId={nomes} />));
    rerender(comQuery(<PreviaNumero numero="37999991234" nomePorId={nomes} />));
    expect(await screen.findByText('Número desconhecido', {}, { timeout: 2000 })).toBeInTheDocument();
    expect(consultar.mock.calls).toEqual([['37999991234']]);
  });
});
