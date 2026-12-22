import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Onda 1 do Mercado — empresa e estado nos KPIs do topo.
 *
 * Antes: "Promoções vigentes" e "Aumentos 30 dias" não filtravam empresa (somavam OBEN+COLACOR), o de
 * aumentos contava rascunho/cancelado, e um seletor OBEN/COLACOR trocava só 2 dos 4 KPIs enquanto as
 * 4 abas (e o "Gerar ciclo") seguiam fixas em OBEN. O teste grava os filtros que CADA tabela recebeu.
 */

type Chamada = [metodo: string, ...args: unknown[]];
let chamadas: Record<string, Chamada[]> = {};

function builder(tabela: string) {
  const reg = (chamadas[tabela] ??= []);
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'order', 'limit', 'eq', 'in', 'gte', 'lte', 'gt']) {
    q[m] = (...args: unknown[]) => {
      reg.push([m, ...args]);
      return q;
    };
  }
  q.then = (ok: (r: unknown) => unknown) => Promise.resolve({ data: null, error: null, count: 0 }).then(ok);
  return q;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: (tabela: string) => builder(tabela) },
}));
vi.mock('../AdminReposicaoOportunidades', () => ({ default: () => null }));
vi.mock('../AdminReposicaoPromocoes', () => ({ default: () => null }));
vi.mock('../AdminReposicaoAumentos', () => ({ default: () => null }));
vi.mock('../AdminReposicaoNegociacaoParalela', () => ({ default: () => null }));

import AdminReposicaoMercado from '../AdminReposicaoMercado';

function renderPagina() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter>
        <AdminReposicaoMercado />
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

const temChamada = (tabela: string, ...esperado: unknown[]) =>
  (chamadas[tabela] ?? []).some((c) => JSON.stringify(c) === JSON.stringify(esperado));

beforeEach(() => {
  chamadas = {};
});

describe('AdminReposicaoMercado — KPIs recortados pela empresa do módulo', () => {
  it('os 4 KPIs filtram empresa = OBEN', async () => {
    renderPagina();
    for (const t of [
      'v_oportunidade_economica_hoje',
      'promocao_campanha',
      'fornecedor_aumento_anunciado',
      'v_sugestao_negociacao_ativa',
    ]) {
      await waitFor(() => expect(temChamada(t, 'eq', 'empresa', 'OBEN'), t).toBe(true));
    }
  });

  it('Aumentos 30 dias só conta estados ativo/vigente (o mesmo recorte do ciclo)', async () => {
    renderPagina();
    await waitFor(() =>
      expect(temChamada('fornecedor_aumento_anunciado', 'in', 'estado', ['ativo', 'vigente'])).toBe(true),
    );
  });

  it('não há seletor de empresa: a empresa aparece fixa', async () => {
    renderPagina();
    expect(screen.queryByRole('combobox')).toBeNull();
    expect(await screen.findByLabelText('Empresa: OBEN')).toBeTruthy();
  });

  it('Onda 2: clicar num KPI troca para a aba dele (sem sair da tela)', async () => {
    renderPagina();
    const aba = () => screen.getByRole('tab', { name: 'Aumentos' });
    expect(aba().getAttribute('aria-selected')).toBe('false');
    screen.getByTestId('kpi-link-aumentos-30d').click();
    await waitFor(() => expect(aba().getAttribute('aria-selected')).toBe('true'));
  });
});
