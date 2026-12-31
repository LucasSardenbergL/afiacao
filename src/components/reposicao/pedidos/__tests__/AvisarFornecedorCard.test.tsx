import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const { ler, marcar, erro } = vi.hoisted(() => ({ ler: vi.fn(), marcar: vi.fn(), erro: vi.fn() }));
vi.mock('../avisar-fornecedor', async (orig) => ({
  ...(await orig<typeof import('../avisar-fornecedor')>()),
  lerPedidosSemAviso: ler,
  marcarFornecedorAvisado: marcar,
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { email: 'm@exemplo.com' } }) }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: erro } }));

import { AvisarFornecedorCard } from '../AvisarFornecedorCard';

const p = {
  id: 7, fornecedor_nome: 'FORNECEDOR X', valor_total: 100, omie_pedido_compra_numero: '1335',
  condicao_pagamento_descricao: '28/42/56', aprovado_em: null, canal_usado: 'whatsapp', resposta_canal: null,
  pedido_compra_item: [],
};
const montar = (podeEscrever = true) =>
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <AvisarFornecedorCard podeEscrever={podeEscrever} />
    </QueryClientProvider>,
  );

describe('AvisarFornecedorCard', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('mostra o pedido e registra o aviso com quem avisou', async () => {
    ler.mockResolvedValue([p]);
    marcar.mockResolvedValue(undefined);
    montar();
    fireEvent.click(await screen.findByText('Já avisei'));
    await waitFor(() => expect(marcar).toHaveBeenCalledWith(7, 'm@exemplo.com'));
  });
  it('sem escrita: vê e copia, não registra', async () => {
    ler.mockResolvedValue([p]);
    montar(false);
    expect(await screen.findByText('Copiar mensagem')).toBeTruthy();
    expect(screen.queryByText('Já avisei')).toBeNull();
  });
  it('gravação recusada vira erro e o pedido continua na lista', async () => {
    ler.mockResolvedValue([p]);
    marcar.mockRejectedValue(new Error('nada foi gravado'));
    montar();
    fireEvent.click(await screen.findByText('Já avisei'));
    await waitFor(() => expect(erro).toHaveBeenCalledWith(expect.stringContaining('nada foi gravado')));
    expect(screen.getByText('FORNECEDOR X')).toBeTruthy();
  });
  it('falha de leitura não se passa por "nenhum pendente"', async () => {
    ler.mockRejectedValue(new Error('rede'));
    montar();
    expect(await screen.findByTestId('aviso-leitura-falhou')).toBeTruthy();
  });
});
