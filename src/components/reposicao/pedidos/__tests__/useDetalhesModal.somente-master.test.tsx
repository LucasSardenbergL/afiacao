// Compras é só-master para escrever: o detalhe do pedido vira leitura para o funcionário.
// O gate é UM ponto (useDetalhesModal → podeEditar*/somenteLeitura); a DetalhesModal e a ItensTable
// já escondem Salvar ajustes / Aprovar e disparar / remover / condição de pagamento a partir dele.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { ReactNode } from 'react';
import type { PedidoSugerido } from '../types';

const auth: { isMaster?: boolean; user: { id: string; email: string } } = {
  isMaster: true,
  user: { id: 'u1', email: 'x@x.com' },
};
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: vi.fn(), rpc: vi.fn(), functions: { invoke: vi.fn() } },
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/logger', () => ({ logger: { error: vi.fn(), warn: vi.fn(), info: vi.fn() } }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('../aprovar-disparar', async (original) => ({ ...(await original<typeof import('../aprovar-disparar')>()), aprovarEDisparar: vi.fn() }));
// Painéis vizinhos com leituras próprias — fora do que este teste prova.
vi.mock('../PortalStatusPanel', () => ({ PortalStatusPanel: () => null }));
vi.mock('../HistoricoAcoesPanel', () => ({ HistoricoAcoesPanel: () => null }));

import { supabase } from '@/integrations/supabase/client';
import { useDetalhesModal } from '../useDetalhesModal';
import { DetalhesModal } from '../DetalhesModal';

const tabelas: Record<string, unknown[]> = {
  omie_condicao_pagamento_catalogo: [{ codigo: '001', descricao: 'À vista', num_parcelas: 1, dias_parcelas: '0' }],
  pedido_compra_item: [{
    id: 501, pedido_id: 1, sku_codigo_omie: '123', sku_descricao: 'TINTA XYZ',
    qtde_final: 10, qtde_sugerida: 10, valor_linha: 100, preco_unitario: 10, fator_embalagem_portal: null,
  }],
};
function builder(table: string) {
  const b: Record<string, unknown> = {};
  for (const m of ['select', 'update', 'eq', 'is', 'in', 'order']) b[m] = () => b;
  b.then = (res: (v: unknown) => unknown, rej?: (e: unknown) => unknown) =>
    Promise.resolve({ data: tabelas[table] ?? [], error: null }).then(res, rej);
  return b;
}

const pedidoEm = (status: string) =>
  ({
    id: 1, empresa: 'OBEN', fornecedor_nome: 'ACME', grupo_codigo: null, data_ciclo: '2026-09-05',
    horario_corte_planejado: null, valor_total: 100, num_skus: 1, status, mensagem_bloqueio: null,
    condicao_pagamento_codigo: '001', condicao_pagamento_descricao: 'À vista', num_parcelas: 1, dias_parcelas: '0',
    status_envio_portal: null, portal_protocolo: null, resposta_canal: null,
  }) as unknown as PedidoSugerido;

function wrapper({ children }: { children: ReactNode }) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}
const montar = (status: string) =>
  renderHook(() => useDetalhesModal({ pedido: pedidoEm(status), open: true, onOpenChange: vi.fn(), onApproved: vi.fn() }), { wrapper });

beforeEach(() => {
  auth.isMaster = true;
  vi.mocked(supabase.from).mockReset().mockImplementation(builder as never);
});

describe('useDetalhesModal — gate único de escrita', () => {
  it('master em pendente_aprovacao: edita itens, condição e preço', () => {
    const { result } = montar('pendente_aprovacao');
    expect(result.current.somenteLeitura).toBe(false);
    expect(result.current.podeEditar).toBe(true);
    expect(result.current.podeEditarCondicao).toBe(true);
    expect(result.current.podeEditarPreco).toBe(true);
  });

  it.each(['pendente_aprovacao', 'bloqueado_guardrail', 'aprovado_aguardando_disparo', 'falha_envio'])(
    'funcionário em %s: nada editável',
    (status) => {
      auth.isMaster = false;
      const { result } = montar(status);
      expect(result.current.somenteLeitura).toBe(true);
      expect(result.current.podeEditar).toBe(false);
      expect(result.current.podeEditarCondicao).toBe(false);
      expect(result.current.podeEditarPreco).toBe(false);
    },
  );

  it('controle: master em falha_envio ainda edita condição e preço (regra de status preservada)', () => {
    const { result } = montar('falha_envio');
    expect(result.current.podeEditar).toBe(false);
    expect(result.current.podeEditarCondicao).toBe(true);
    expect(result.current.podeEditarPreco).toBe(true);
  });
});

describe('DetalhesModal — funcionário vê o pedido, sem as ações', () => {
  const abrir = () =>
    render(<DetalhesModal pedido={pedidoEm('pendente_aprovacao')} open onOpenChange={() => {}} onApproved={() => {}} />, { wrapper });

  it('master: "Salvar ajustes" e "Aprovar e disparar agora" presentes, sem aviso', async () => {
    abrir();
    expect(await screen.findByText('TINTA XYZ')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Salvar ajustes/ })).not.toBeNull();
    expect(screen.queryByRole('button', { name: /Aprovar e disparar agora/ })).not.toBeNull();
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
  });

  it('funcionário: vê os itens; sem Salvar ajustes, sem Aprovar e disparar, sem remover; com a explicação', async () => {
    auth.isMaster = false;
    abrir();
    expect(await screen.findByText('TINTA XYZ')).toBeTruthy();
    await waitFor(() => expect(screen.getByTestId('aviso-so-master')).toBeTruthy());
    expect(screen.queryByRole('button', { name: /Salvar ajustes/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Aprovar e disparar agora/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Remover/ })).toBeNull();
    expect(screen.queryByRole('spinbutton')).toBeNull();
    expect(screen.getByTestId('aviso-so-master').textContent).toContain('Só o master aprova e dispara compras');
    expect(screen.queryByRole('button', { name: 'Fechar' })).not.toBeNull();
  });
});
