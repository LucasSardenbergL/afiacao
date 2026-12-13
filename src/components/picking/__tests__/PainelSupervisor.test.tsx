import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// Painel do supervisor v2: ausentes ≥2× recolhidas COM contagem (nunca somem), ausente 1× segue na
// operação, a leitura que falha avisa em vez de "Nada a separar", e o sensor de uso dispara.

type Resposta = { data: unknown; error: { message: string } | null; count?: number | null };
let falharEm: string | null = null;
let dados: Record<string, unknown[]> = {};

function builder(t: string) {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'order', 'limit', 'eq', 'in', 'lt', 'gte', 'range', 'maybeSingle']) q[m] = () => q;
  q.then = (cb: (r: Resposta) => unknown) =>
    Promise.resolve<Resposta>(
      t === falharEm ? { data: null, error: { message: 'permission denied' } } : { data: dados[t] ?? [], error: null, count: 0 },
    ).then(cb);
  return q;
}

const track = vi.fn();
vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: (t: string) => builder(t) } }));
vi.mock('@/lib/analytics', () => ({ track: (...a: unknown[]) => track(...a) }));

import { PainelSupervisor } from '../PainelSupervisor';

const tarefa = (id: string, status: string, ausente_rodadas = 0) => ({
  id, account: 'oben', omie_codigo_pedido: 1, numero_pedido: id, cliente_nome: `Cliente ${id}`, status,
  revisao: 1, estado_seq: 1, operador_id: null, atribuicao_id: null, motivo_bloqueio: null, ausente_rodadas,
  incluido_em: '2026-12-13T09:00:00Z', pega_em: null, atualizado_em: '2026-12-13T10:00:00Z', ausente_desde: null,
});

function montar(seletor = 'OBEN') {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <PainelSupervisor seletor={seletor} />
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  falharEm = null;
  dados = {};
  track.mockClear();
});

describe('PainelSupervisor', () => {
  it('ausentes ≥2× ficam recolhidas com contagem; ausente 1× segue visível', async () => {
    dados = { picking_tarefas: [tarefa('A1', 'aguardando'), tarefa('A2', 'aguardando', 1), tarefa('B1', 'aguardando', 2), tarefa('B2', 'aguardando', 3)] };
    montar();

    expect(await screen.findByText('A1')).toBeTruthy();
    expect(screen.getByText('A2')).toBeTruthy();
    expect(screen.queryByText('B1')).toBeNull();
    const alternar = screen.getByTestId('alternar-recolhidas');
    expect(alternar.textContent).toMatch(/\(2\)/);
    fireEvent.click(alternar);
    expect(screen.getByText('B1')).toBeTruthy();
    expect(screen.getByText('B2')).toBeTruthy();
  });

  it('ERRO na fila: avisa, não diz "Nada a separar"', async () => {
    falharEm = 'picking_tarefas';
    montar();

    expect(await screen.findByTestId('aviso-fila-supervisor')).toBeTruthy();
    expect(screen.queryByText('Nada a separar')).toBeNull();
  });

  it('dispara picking.supervisor_visto com a conta normalizada (OBEN → oben)', async () => {
    montar('OBEN');
    await screen.findByText('Nada a separar');
    expect(track).toHaveBeenCalledWith('picking.supervisor_visto', { conta: 'oben' });
  });
});
