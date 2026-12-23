// Compras é só-master para escrever: na linha da fila, quem não escreve vê o pedido e "Detalhes",
// sem Aprovar / Disparar / Re-disparar / Disparar mesmo assim / Cancelar (o servidor recusaria).
import { describe, it, expect, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { PedidoRow } from '../PedidoRow';
import type { PedidoSugerido } from '../types';

function builder() {
  const q: Record<string, unknown> = {};
  for (const m of ['select', 'order', 'range', 'eq']) q[m] = () => q;
  q.then = (ok: (r: unknown) => unknown) => Promise.resolve({ data: [], error: null }).then(ok);
  return q;
}
vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: () => builder(), rpc: () => builder() },
}));

const ped = (partial: Partial<PedidoSugerido>) =>
  ({ id: 7, fornecedor_nome: 'ACME', num_skus: 2, valor_total: 100, ...partial }) as unknown as PedidoSugerido;

function renderRow(p: PedidoSugerido, somenteLeitura: boolean) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  render(
    <QueryClientProvider client={qc}>
      <table>
        <tbody>
          <PedidoRow
            p={p}
            onVerDetalhes={() => {}}
            onCancelar={() => {}}
            onVerPortal={() => {}}
            onDisparar={() => {}}
            onDispararIgnorandoMinimo={() => {}}
            disparando={false}
            somenteLeitura={somenteLeitura}
          />
        </tbody>
      </table>
    </QueryClientProvider>,
  );
}

const botao = (nome: string | RegExp) => screen.queryByRole('button', { name: nome });

describe('PedidoRow — funcionário vê, master age', () => {
  // [status, rótulo da ação, tem "Cancelar pedido"?] — falha_envio não é cancelável pela linha.
  const CASOS = [
    ['pendente_aprovacao', 'Aprovar', true],
    ['bloqueado_guardrail', 'Aprovar', true],
    ['aprovado_aguardando_disparo', 'Disparar', true],
    ['falha_envio', 'Re-disparar', false],
  ] as const;

  it.each(CASOS)('master em %s vê "%s"', (status, rotulo, cancelavel) => {
    renderRow(ped({ status }), false);
    expect(botao(rotulo)).not.toBeNull();
    if (cancelavel) expect(botao('Cancelar pedido')).not.toBeNull();
    expect(botao(/Detalhes/)).not.toBeNull();
  });

  it.each(CASOS)('funcionário em %s NÃO vê "%s" nem "Cancelar pedido", mas vê Detalhes', (status, rotulo) => {
    renderRow(ped({ status }), true);
    expect(botao(rotulo)).toBeNull();
    expect(botao('Cancelar pedido')).toBeNull();
    expect(botao(/Detalhes/)).not.toBeNull();
    expect(screen.getByText('ACME')).toBeTruthy();
  });

  it('controle: master preso no mínimo de faturamento vê "Disparar mesmo assim"', () => {
    renderRow(ped({ status: 'falha_envio', resposta_canal: { gate: 'minimo_faturamento' } as never }), false);
    expect(botao(/Disparar mesmo assim/)).not.toBeNull();
  });

  it('funcionário não vê "Disparar mesmo assim" mesmo com o callback de override presente', () => {
    renderRow(ped({ status: 'falha_envio', resposta_canal: { gate: 'minimo_faturamento' } as never }), true);
    expect(botao(/Disparar/)).toBeNull();
  });
});
