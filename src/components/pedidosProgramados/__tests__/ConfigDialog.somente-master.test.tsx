import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';

const auth = { isMaster: true };
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));

const salvar = vi.fn();
vi.mock('@/hooks/usePedidosProgramados', () => ({
  usePedidosProgramadosConfig: () => ({
    data: [
      {
        account: 'oben',
        codigo_cliente_omie: 4242,
        customer_user_id: null,
        obs_venda: 'obs da venda',
        dados_adicionais_nf: 'dados nf',
        codigo_parcela: '030',
      },
    ],
  }),
  usePedidosProgramadosMutations: () => ({ salvarConfig: { mutate: salvar, isPending: false } }),
}));

import { PedidosProgramadosConfigDialog } from '../ConfigDialog';

function abrir() {
  render(
    <PedidosProgramadosConfigDialog>
      <button type="button">Config</button>
    </PedidosProgramadosConfigDialog>,
  );
  fireEvent.click(screen.getByRole('button', { name: 'Config' }));
}

describe('Config de pedidos programados — só o master altera o destino', () => {
  beforeEach(() => {
    salvar.mockReset();
    auth.isMaster = true;
  });

  it('master: campos editáveis, botão Salvar grava', () => {
    abrir();
    const cliente = screen.getByLabelText('Código do cliente no Omie') as HTMLInputElement;
    expect(cliente.value).toBe('4242');
    expect(cliente.disabled).toBe(false);
    expect(screen.queryByTestId('config-so-master')).toBeNull();

    fireEvent.change(cliente, { target: { value: '777' } });
    fireEvent.click(screen.getByRole('button', { name: 'Salvar' }));
    expect(salvar).toHaveBeenCalledTimes(1);
    expect(salvar.mock.calls[0][0]).toMatchObject({ account: 'oben', codigo_cliente_omie: 777 });
  });

  it('funcionário: vê a config em leitura, sem Salvar, com a frase', () => {
    auth.isMaster = false;
    abrir();
    const cliente = screen.getByLabelText('Código do cliente no Omie') as HTMLInputElement;
    // continua VENDO o valor
    expect(cliente.value).toBe('4242');
    expect(cliente.disabled).toBe(true);
    expect((screen.getByLabelText('Código da parcela (Omie, opcional)') as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByLabelText('Observações do pedido (NÃO sai na NF)') as HTMLTextAreaElement).disabled).toBe(true);
    expect((screen.getByLabelText(/Dados Adicionais da NF/) as HTMLTextAreaElement).disabled).toBe(true);

    expect(screen.queryByRole('button', { name: 'Salvar' })).toBeNull();
    expect(screen.getByTestId('config-so-master').textContent).toContain('Só o master altera esta configuração');
    expect(salvar).not.toHaveBeenCalled();
  });

  it('role ainda desconhecida (isMaster ausente) = leitura (fail-closed)', () => {
    (auth as { isMaster?: boolean }).isMaster = undefined;
    abrir();
    expect(screen.queryByRole('button', { name: 'Salvar' })).toBeNull();
  });
});
