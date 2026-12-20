import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, waitFor, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';
import { TooltipProvider } from '@/components/ui/tooltip';

/**
 * PR 0.5 (Recebimento Fase 0): a aba NF-es mostra a ÚLTIMA EXECUÇÃO da sync (registro server-side —
 * o cron aparece como "automática"), a última NF-e importada e as estacionadas em
 * nfe_importacao_falhas; leitura que falha vira "—", nunca 0. E o clique em "Sincronizar Omie"
 * deixa o sensor `recebimento.sincronizar` com o resultado lido do corpo.
 */

const ARMAZENS = [{ id: 'id-ob', code: 'OB', name: 'Oben' }];

const estado = vi.hoisted(() => ({
  falharEstacionadas: false,
  semContagem: false,
  filtrosNot: [] as Array<{ tabela: string; args: unknown[] }>,
  invoke: vi.fn(),
  track: vi.fn(),
}));

function resposta(tabela: string): { data: unknown; error: unknown; count?: number | null } {
  if (tabela === 'warehouses') return { data: ARMAZENS, error: null };
  if (tabela === 'acoes_execucoes') {
    return {
      data: [{
        id: 'e1', acao: 'recebimento.sincronizar_omie', origem: 'automatica', status: 'sucesso',
        iniciado_em: new Date(Date.now() - 5 * 60_000).toISOString(),
        finalizado_em: new Date(Date.now() - 4 * 60_000).toISOString(),
        executado_por: null, executado_por_nome: null, detalhes: null,
      }],
      error: null,
    };
  }
  if (tabela === 'nfe_importacao_falhas') {
    if (estado.falharEstacionadas) return { data: null, error: { message: 'permission denied' } };
    return {
      data: [{ chave_acesso: '4'.repeat(44), erro: 'lote inválido: lote sem itens', tentativas: 3, ultima_em: '2026-10-20T12:50:00Z' }],
      error: null,
      count: estado.semContagem ? null : 2,
    };
  }
  return { data: [], error: null };
}

function builder(tabela: string) {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'in', 'neq', 'gte', 'order', 'range', 'limit', 'or']) q[m] = () => q;
  q.not = (...args: unknown[]) => { estado.filtrosNot.push({ tabela, args }); return q; };
  q.then = (ok: (r: unknown) => unknown, ko?: (e: unknown) => unknown) => Promise.resolve(resposta(tabela)).then(ok, ko);
  return q;
}

vi.mock('@/integrations/supabase/client', () => {
  const canal = { on: () => canal, subscribe: () => canal };
  return {
    supabase: {
      from: (t: string) => builder(t),
      channel: () => canal,
      removeChannel: () => undefined,
      functions: { invoke: estado.invoke },
      auth: { getSession: async () => ({ data: { session: null } }) },
    },
  };
});

vi.mock('@/lib/analytics', () => ({ track: estado.track }));

import Recebimento from '../Recebimento';

function renderLista(props: Parameters<typeof Recebimento>[0]) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <TooltipProvider>
        <MemoryRouter>
          <Recebimento {...props} />
        </MemoryRouter>
      </TooltipProvider>
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  estado.falharEstacionadas = false;
  estado.semContagem = false;
  estado.filtrosNot = [];
  estado.invoke.mockReset();
  estado.track.mockReset();
});

describe('Recebimento — saúde da importação (0.5)', () => {
  it('caption da sync lê o registro server-side: o cron aparece como automática', async () => {
    renderLista({ warehouseId: 'id-ob' });
    expect(await screen.findByText(/Última execução: .* · automática · ✓/)).toBeTruthy();
  });

  it('estacionadas: mostra o total exato da contagem', async () => {
    renderLista({ warehouseId: 'id-ob' });
    expect(await screen.findByText(/2 NF-e\(s\) estacionada\(s\)/)).toBeTruthy();
  });

  it('estacionadas: CT-e (modelo 57, frete) fica fora — a sync o pula de propósito, não é alarme', async () => {
    renderLista({ warehouseId: 'id-ob' });
    await screen.findByText(/2 NF-e\(s\) estacionada\(s\)/);
    const filtros = estado.filtrosNot.filter((f) => f.tabela === 'nfe_importacao_falhas');
    expect(filtros).toHaveLength(1);
    const [coluna, operador, padrao] = filtros[0].args as [string, string, string];
    expect([coluna, operador]).toEqual(['chave_acesso', 'like']);
    // Modelo = posições 21–22 da chave: 20 curingas de 1 caractere e então '57'.
    expect(padrao).toBe(`${'_'.repeat(20)}57%`);
  });

  it('estacionadas: leitura que falha vira "—", nunca 0', async () => {
    estado.falharEstacionadas = true;
    renderLista({ warehouseId: 'id-ob' });
    const alvo = await screen.findByTestId('saude-estacionadas');
    await waitFor(() => expect(alvo.textContent).toBe('Estacionadas: —'));
  });

  it('estacionadas: resposta SEM contagem é ausência ("—"), não 0', async () => {
    estado.semContagem = true;
    renderLista({ warehouseId: 'id-ob' });
    const alvo = await screen.findByTestId('saude-estacionadas');
    await waitFor(() => expect(alvo.textContent).toBe('Estacionadas: —'));
  });

  it('abas sem ações (mostrarAcoes=false): sem painel de saúde', async () => {
    renderLista({ warehouseId: 'id-ob', mostrarAcoes: false });
    await screen.findByText('Nenhuma NF-e neste armazém');
    expect(screen.queryByTestId('saude-recebimento')).toBeNull();
  });

  it('Sincronizar Omie: sensor com o resultado PARCIAL lido do corpo', async () => {
    estado.invoke.mockResolvedValue({ data: { success: false, errors: ['OB: página perdida'] }, error: null });
    renderLista({ warehouseId: 'id-ob' });
    fireEvent.click(await screen.findByRole('button', { name: /Sincronizar Omie/ }));
    await waitFor(() =>
      expect(estado.track).toHaveBeenCalledWith('recebimento.sincronizar', { resultado: 'parcial', erros: 1 }),
    );
  });
});
