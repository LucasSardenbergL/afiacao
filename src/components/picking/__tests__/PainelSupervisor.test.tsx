import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

// Painel do supervisor v2: ausentes ≥2× recolhidas COM contagem (nunca somem), ausente 1× segue na
// operação, a leitura que falha avisa em vez de "Nada a separar", e o sensor de uso dispara.

type Resposta = { data: unknown; error: { message: string } | null; count?: number | null };
let falharEm: string | null = null;
let dados: Record<string, unknown[]> = {};

// Respeita `.eq`/`.in` nas colunas que a linha TEM: a fila (status abertos) e as interrompidas leem a
// mesma tabela, e o teste precisa provar que uma não vaza na outra.
function builder(t: string) {
  const q: Record<string, unknown> = {};
  const filtros: Array<(l: Record<string, unknown>) => boolean> = [];
  for (const m of ['select', 'order', 'limit', 'lt', 'gte', 'range', 'maybeSingle']) q[m] = () => q;
  q.eq = (c: string, v: unknown) => (filtros.push((l) => !(c in l) || l[c] === v), q);
  q.in = (c: string, vs: unknown[]) => (filtros.push((l) => !(c in l) || vs.includes(l[c])), q);
  q.then = (cb: (r: Resposta) => unknown) =>
    Promise.resolve<Resposta>(
      t === falharEm
        ? { data: null, error: { message: 'permission denied' } }
        : { data: ((dados[t] ?? []) as Record<string, unknown>[]).filter((l) => filtros.every((f) => f(l))), error: null, count: 0 },
    ).then(cb);
  return q;
}

const track = vi.fn();
vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: (t: string) => builder(t) } }));
vi.mock('@/lib/analytics', () => ({ track: (...a: unknown[]) => track(...a) }));

import { PainelSupervisor } from '../PainelSupervisor';

const tarefa = (id: string, status: string, ausente_rodadas = 0, account = 'oben') => ({
  id, account, omie_codigo_pedido: 1, numero_pedido: id, cliente_nome: `Cliente ${id}`, status,
  revisao: 1, estado_seq: 1, operador_id: null, atribuicao_id: null, motivo_bloqueio: null, ausente_rodadas,
  incluido_em: '2026-12-13T09:00:00Z', pega_em: null, atualizado_em: '2026-12-13T10:00:00Z', ausente_desde: null,
});

function montar(seletor = 'OBEN') {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter>
        <PainelSupervisor seletor={seletor} />
      </MemoryRouter>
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

  describe('interrompidas no Omie (L9)', () => {
    const evento = (tarefa_id: string, de_status: string, criado_em: string) => ({
      id: `ev-${tarefa_id}`, tarefa_id, account: 'oben', tipo: 'interrompida_externa', de_status, criado_em,
    });

    it('não entram na fila; ficam na vista própria com contagem por conta, "estava" e quando', async () => {
      dados = {
        picking_tarefas: [
          tarefa('A1', 'aguardando'),
          tarefa('I1', 'interrompida_externa'),
          tarefa('I2', 'interrompida_externa'),
          tarefa('C1', 'interrompida_externa', 0, 'colacor'),
        ],
        picking_eventos: [evento('I1', 'em_separacao', '2026-12-14T12:37:00Z'), evento('I2', 'aguardando', '2026-12-14T12:30:00Z')],
      };
      montar();

      expect(await screen.findByText('A1')).toBeTruthy();
      expect(screen.queryByText('I1')).toBeNull();
      const aba = screen.getByTestId('vista-interrompidas');
      await vi.waitFor(() => expect(aba.textContent).toContain('(2)'));
      fireEvent.click(aba);

      expect(await screen.findByTestId('tabela-interrompidas')).toBeTruthy();
      expect(screen.getByText('I1')).toBeTruthy();
      expect(screen.getByText('I2')).toBeTruthy();
      expect(screen.queryByText('C1')).toBeNull(); // outra conta: só na contagem
      expect(screen.queryByText('A1')).toBeNull();
      expect(screen.getByTestId('resumo-interrompidas').textContent).toContain('Oben: 2 · Colacor: 1');
      expect(screen.getByText('Em separação')).toBeTruthy();
      expect(screen.getByText(/Pode haver peça no volume/)).toBeTruthy();
      expect(screen.getByText(new Date('2026-12-14T12:37:00Z').toLocaleString('pt-BR'))).toBeTruthy();
      expect(track).toHaveBeenCalledWith('picking.interrompidas_vistas', { conta: 'oben' });
    });

    it('ERRO ao ler os eventos: avisa e a contagem fica "—", nunca "0"/"nenhuma"', async () => {
      dados = { picking_tarefas: [tarefa('I1', 'interrompida_externa')] };
      falharEm = 'picking_eventos';
      montar();

      const aba = await screen.findByTestId('vista-interrompidas');
      fireEvent.click(aba);
      expect(await screen.findByTestId('aviso-interrompidas')).toBeTruthy();
      expect(aba.textContent).toContain('(—)');
      expect(aba.textContent).not.toContain('(0)');
      expect(screen.queryByText('Nenhuma tarefa interrompida')).toBeNull();
    });

    it('sem interrompidas: contagem 0 lida e EmptyState', async () => {
      dados = { picking_tarefas: [tarefa('A1', 'aguardando')] };
      montar();

      const aba = await screen.findByTestId('vista-interrompidas');
      await vi.waitFor(() => expect(aba.textContent).toContain('(0)'));
      fireEvent.click(aba);
      expect(await screen.findByText('Nenhuma tarefa interrompida')).toBeTruthy();
    });
  });
});
