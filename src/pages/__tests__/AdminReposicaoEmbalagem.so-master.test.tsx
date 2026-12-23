// "Atualizar do portal" chama a edge sayerlack-captura-precos, que o servidor reserva ao master.
// Funcionário continua usando a calculadora e vendo os preços; só não tem o botão que seria recusado.
import { describe, expect, it, vi, beforeEach } from 'vitest';
import { render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const auth = { isStaff: true, isMaster: true };
vi.mock('@/integrations/supabase/client', () => ({ supabase: {} }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
vi.mock('@/components/reposicao/embalagem/useMembrosRetrato', () => ({
  useMembrosRetrato: () => ({ data: { ativos: [], desativados: [] }, isError: false }),
}));
vi.mock('@/components/reposicao/embalagem/EmbalagensDesativadas', () => ({ EmbalagensDesativadas: () => null }));
vi.mock('@/components/reposicao/embalagem/PrecoEmbalagemDialog', () => ({ PrecoEmbalagemDialog: () => null }));
vi.mock('@/components/reposicao/embalagem/useEmbalagemConsulta', () => ({
  useEmbalagemConsulta: () => ({ grupos: [], limiar: 5, isLoading: false, isError: false }),
}));

import AdminReposicaoEmbalagem from '../AdminReposicaoEmbalagem';

const abrir = () =>
  render(<QueryClientProvider client={new QueryClient()}><AdminReposicaoEmbalagem /></QueryClientProvider>);

beforeEach(() => {
  auth.isStaff = true;
  auth.isMaster = true;
});

describe('Embalagem econômica — captura de preço no portal é do master', () => {
  it('master vê "Atualizar do portal"', () => {
    abrir();
    expect(screen.queryByRole('button', { name: /Atualizar do portal/ })).not.toBeNull();
  });

  it('funcionário vê a tela, sem "Atualizar do portal"', () => {
    auth.isMaster = false;
    abrir();
    expect(screen.getByRole('heading', { name: 'Embalagem econômica' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Atualizar do portal/ })).toBeNull();
  });
});
