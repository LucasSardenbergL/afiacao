import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

const { grupo, retrato } = vi.hoisted(() => ({
  grupo: { atual: {} as Record<string, unknown> },
  retrato: { atual: {} as Record<string, unknown> },
}));
vi.mock('@/integrations/supabase/client', () => ({ supabase: {} }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isStaff: false, isMaster: false }) }));
vi.mock('@/components/reposicao/embalagem/useMembrosRetrato', () => ({
  useMembrosRetrato: () => retrato.atual,
}));
vi.mock('@/components/reposicao/embalagem/MembroRetratoAcoes', () => ({ MembroRetratoAcoes: () => null }));
vi.mock('@/components/reposicao/embalagem/EmbalagensDesativadas', () => ({ EmbalagensDesativadas: () => null }));
vi.mock('@/components/reposicao/embalagem/PrecoEmbalagemDialog', () => ({ PrecoEmbalagemDialog: () => null }));
vi.mock('@/components/reposicao/embalagem/useEmbalagemConsulta', () => ({
  useEmbalagemConsulta: () => ({ grupos: [grupo.atual], limiar: 5, isLoading: false, isError: false }),
}));

import AdminReposicaoEmbalagem from '../AdminReposicaoEmbalagem';

const abrir = (qt: number, gl: number, extra: Record<string, unknown>, necessidade = '1') => {
  const m = (sku: string, fator: number, preco: number) =>
    ({ sku_codigo_omie: sku, fator_para_base: fator, preco, preco_status: 'ok', descricao: sku, capturado_em: null });
  grupo.atual = {
    grupo_id: 'g', unidade_base: 'QT', titulo: 'WP', membros: [m('Quartinho', 1, qt), m('Galao', 4, gl)],
    demanda_base: null, estoque_base: 0, custo_capital_anual: 0.2575, cm_disponivel: true, ...extra,
  };
  render(<QueryClientProvider client={new QueryClient()}><AdminReposicaoEmbalagem /></QueryClientProvider>);
  fireEvent.change(screen.getByLabelText(/Quanto preciso/), { target: { value: necessidade } });
};

const comInativas = (...skus: string[]) => {
  retrato.atual = {
    data: {
      ativos: ['Quartinho', 'Galao'].map((sku, id) => ({
        id, grupo_id: 'g', sku_codigo_omie: sku, descricao: sku, inativoNoOmie: skus.includes(sku), impedimento: null,
        diagnostico: { travado: false }, posicaoLida: true, pedidosRecentes: null,
      })),
      desativados: [],
    },
    isError: false, isLoading: false,
  };
};
beforeEach(() => { retrato.atual = { data: { ativos: [], desativados: [] }, isError: false, isLoading: false }; });

describe('Embalagem econômica — inativa no Omie não é indicada', () => {
  it('WP02 com 5 e galão inativo: 5 quartinhos, e diz quem saiu da conta', () => {
    comInativas('Galao');
    abrir(90.8587, 330.417, { demanda_base: 0.0137 }, '5');
    expect(screen.getByText('Compre 5× Quartinho')).toBeTruthy();
    expect(screen.getByText('Fora da conta, por estar inativa no Omie: Galao.')).toBeTruthy();
    expect(screen.queryByText(/× Galao/)).toBeNull();
  });
  it('as duas ativas: a mistura continua, sem aviso', () => {
    comInativas();
    abrir(90.8587, 330.417, { demanda_base: 0.0137 }, '5');
    expect(screen.getByText('Compre 1× Galao + 1× Quartinho')).toBeTruthy();
    expect(screen.queryByText(/Fora da conta/)).toBeNull();
  });
  it('todas inativas: não indica compra e diz por quê', () => {
    comInativas('Quartinho', 'Galao');
    abrir(90.8587, 330.417, {}, '5');
    expect(screen.getByText(/Todas as embalagens deste grupo estão inativas no Omie/)).toBeTruthy();
    expect(screen.queryByText(/^Compre /)).toBeNull();
  });
  it('situação no Omie ainda carregando: não mostra indicação', () => {
    retrato.atual = { data: undefined, isError: false, isLoading: true };
    expect(() => abrir(90.8587, 330.417, {}, '5')).toThrow(/Quanto preciso/);
    expect(screen.queryByText(/^Compre /)).toBeNull();
  });
  it('situação no Omie não lida: indica, mas avisa que pode incluir inativa', () => {
    retrato.atual = { data: undefined, isError: true, isLoading: false };
    abrir(90.8587, 330.417, { demanda_base: 0.0137 }, '5');
    expect(screen.getByText('Compre 1× Galao + 1× Quartinho')).toBeTruthy();
    expect(screen.getByText(/pode incluir embalagem inativa/)).toBeTruthy();
  });
});

describe('Embalagem econômica — o que a tela recomenda', () => {
  it('WP88 sem giro recente: 1 quartinho, e diz por quê', () => {
    abrir(566.0743, 2178.4411, {});
    expect(screen.getByText('Compre 1× Quartinho')).toBeTruthy();
    expect(screen.getByText(/Sem giro recente de venda/)).toBeTruthy();
    expect(screen.queryByText(/vantagem estimada/)).toBeNull();
  });
  it('sem custo de capital: não culpa o giro', () => {
    abrir(566.0743, 2178.4411, { demanda_base: 1, cm_disponivel: false, custo_capital_anual: 0 });
    expect(screen.getByText(/Custo de capital da empresa não cadastrado/)).toBeTruthy();
    expect(screen.queryByText(/Sem giro recente/)).toBeNull();
  });
  it.each([['litragem', /Litragem das embalagens/], ['calculo_parado', /cálculo diário pode ter parado/]])('motivo %s: não diz que falta venda', (motivo, texto) => {
    abrir(566.0743, 2178.4411, { sem_giro_motivo: motivo });
    expect(screen.getByText(texto)).toBeTruthy();
    expect(screen.queryByText(/Sem giro recente/)).toBeNull();
  });
  it('5 unidades de WP02: recomenda a mistura', () => {
    abrir(90.8587, 330.417, { demanda_base: 0.0137 }, '5');
    expect(screen.getByText('Compre 1× Galao + 1× Quartinho')).toBeTruthy();
    expect(screen.getByText(/custo R\$\s421,28/)).toBeTruthy();
  });
  it('o estoque atual entra no prazo da sobra', () => {
    abrir(81.7068, 306.4977, { demanda_base: 0.4, estoque_base: 2 }, '2');
    expect(screen.getByText('Compre 1× Galao')).toBeTruthy();
    expect(screen.getByText(/vantagem estimada de/)).toBeTruthy();
    expect(screen.getByText(/acaba em ~15d contando o estoque atual e esta compra/)).toBeTruthy();
  });
});
