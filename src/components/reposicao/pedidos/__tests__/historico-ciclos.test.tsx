import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { janelaHistorico } from '../shared';

// Builder encadeável que registra os filtros e devolve a página pedida por `.range()`.
type Chamada = { metodo: string; args: unknown[] };
const chamadas: Chamada[] = [];
let linhas: Array<Record<string, unknown>> = [];

vi.mock('@/integrations/supabase/client', () => {
  const builder: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'gte', 'lte', 'order']) {
    builder[m] = (...args: unknown[]) => {
      chamadas.push({ metodo: m, args });
      return builder;
    };
  }
  builder.range = (de: number, ate: number) => {
    chamadas.push({ metodo: 'range', args: [de, ate] });
    return Promise.resolve({ data: linhas.slice(de, ate + 1), error: null });
  };
  // Sem `.range()` (leitura single-shot): resolve como o PostgREST — cortando em 1.000, calado.
  builder.then = (ok: (v: unknown) => unknown) => ok({ data: linhas.slice(0, 1000), error: null });
  return { supabase: { from: () => builder } };
});

import { CiclosAnteriores } from '../CiclosAnteriores';

function renderizar(data: string) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(
    <QueryClientProvider client={qc}>
      <CiclosAnteriores data={data} onChange={() => {}} />
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  chamadas.length = 0;
  linhas = [];
});

describe('janelaHistorico', () => {
  it('a janela TERMINA na data escolhida e começa 30 dias antes', () => {
    expect(janelaHistorico('2026-11-15')).toEqual({ desde: '2026-10-16', ate: '2026-11-15' });
  });
  it('data vazia ou inválida cai para hoje (o input date pode ficar vazio)', () => {
    const hoje = new Date('2026-12-20T12:00:00');
    expect(janelaHistorico('', hoje)).toEqual({ desde: '2026-11-20', ate: '2026-12-20' });
    expect(janelaHistorico('2026-13-45', hoje)).toEqual({ desde: '2026-11-20', ate: '2026-12-20' });
  });
});

describe('CiclosAnteriores — o filtro de data chega na consulta', () => {
  it('consulta a janela da data escolhida, não os 30 dias a partir de hoje', async () => {
    renderizar('2026-11-15');
    await waitFor(() => expect(chamadas.some((c) => c.metodo === 'order')).toBe(true));
    expect(chamadas).toContainEqual({ metodo: 'gte', args: ['data_ciclo', '2026-10-16'] });
    expect(chamadas).toContainEqual({ metodo: 'lte', args: ['data_ciclo', '2026-11-15'] });
  });

  it('agrega TODAS as páginas acima de 1.000 linhas (o corte do PostgREST é calado)', async () => {
    linhas = Array.from({ length: 1500 }, (_, i) => ({
      id: i + 1,
      data_ciclo: '2026-11-10',
      fornecedor_nome: 'Sayerlack',
      status: 'disparado',
      valor_total: 1,
    }));
    renderizar('2026-11-15');
    // 1.500 pedidos no dia: com a leitura single-shot apareceriam só 1.000.
    expect((await screen.findAllByText('1500')).length).toBeGreaterThan(0);
    expect(chamadas.filter((c) => c.metodo === 'range').map((c) => c.args)).toEqual([
      [0, 999],
      [1000, 1999],
    ]);
  });
});
