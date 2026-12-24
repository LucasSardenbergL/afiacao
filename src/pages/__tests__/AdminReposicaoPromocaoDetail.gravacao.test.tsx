import { describe, it, expect, vi, beforeAll, beforeEach } from 'vitest';
import { render, screen, waitFor, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter, Routes, Route } from 'react-router-dom';
import { toast } from 'sonner';

/**
 * A gravação de um item da campanha passa pela conferência de LINHA AFETADA: o PostgREST responde 204
 * sem erro a um PATCH que não casa nada (item excluído depois do carregamento), e a tela tratava isso
 * como sucesso — no vínculo manual, irmãos nasciam sobre um original inexistente. Aqui a edição inline
 * do desconto atravessa a página de verdade (só o `supabase` é mockado) até o toast de erro.
 */

const CAMPANHA = { id: 7, nome: 'Campanha Sayerlack Outubro', tipo_origem: 'fornecedor_impoe', estado: 'rascunho', empresa: 'OBEN' };
const ITEM = {
  id: 151, campanha_id: 7, sku_codigo_fornecedor: 'DR.4403', descricao_produto_fornecedor: 'THINNER - OFERTA',
  sku_codigo_omie: null, mapeamento_qualidade: 'nao_encontrado', mapeamento_candidatos: null, desconto_perc: 20,
  volume_minimo: null, confirmado: false, ativo: true, desconto_extra_perc: null, desconto_extra_observacoes: null,
  desconto_extra_negociado_por: null, desconto_extra_negociado_em: null, desconto_extra_email_referencia: null,
};

const { patches, extra } = vi.hoisted(() => ({ patches: [] as unknown[], extra: { campanha: {} as Record<string, unknown> } }));

function encadear(tabela: string) {
  const resposta = () =>
    Promise.resolve(
      tabela === 'promocao_campanha' ? { data: { ...CAMPANHA, ...extra.campanha }, error: null }
        : tabela === 'promocao_item' ? { data: [ITEM], error: null }
          : { data: [], error: null },
    );
  const chain = {
    select: () => chain,
    eq: () => chain,
    in: () => chain,
    order: () => resposta(),
    limit: () => resposta(),
    maybeSingle: () => resposta(),
    single: () => resposta(),
    then: (ok: unknown, falha: unknown) => resposta().then(ok as never, falha as never),
    // O PATCH que não casa linha: sem erro e sem dado (o 204 do PostgREST).
    update: (changes: unknown) => {
      patches.push(changes);
      const semLinha = () => Promise.resolve({ data: [], error: null });
      const filtro = {
        eq: () => filtro,
        select: () => semLinha(),
        then: (ok: unknown, falha: unknown) => Promise.resolve({ error: null }).then(ok as never, falha as never),
      };
      return filtro;
    },
  };
  return chain;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => encadear(t),
    rpc: () => Promise.resolve({ data: null, error: null }),
    storage: { from: () => ({ createSignedUrl: () => Promise.resolve({ data: null, error: null }) }) },
  },
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 'u1', email: 'lucas@colacor.com.br' }, isMaster: true, isStaff: true, loading: false }),
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

import AdminReposicaoPromocaoDetail from '../AdminReposicaoPromocaoDetail';

beforeAll(() => {
  Element.prototype.hasPointerCapture = vi.fn();
  Element.prototype.setPointerCapture = vi.fn();
  Element.prototype.releasePointerCapture = vi.fn();
  Element.prototype.scrollIntoView = vi.fn();
});

beforeEach(() => {
  patches.length = 0;
  extra.campanha = {};
  vi.mocked(toast.error).mockClear();
  vi.mocked(toast.success).mockClear();
});

describe('AdminReposicaoPromocaoDetail — gravação de item', () => {
  it('editar o desconto de um item que sumiu (PATCH sem linha) vira ERRO na tela, não sucesso silencioso', async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={['/promocao/7']}>
          <Routes>
            <Route path="/promocao/:id" element={<AdminReposicaoPromocaoDetail />} />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>,
    );
    fireEvent.mouseDown(await screen.findByRole('tab', { name: /Itens/ }), { button: 0 });
    const desconto = (await screen.findAllByRole('spinbutton'))[0];
    fireEvent.change(desconto, { target: { value: '33' } });
    fireEvent.blur(desconto);

    // 1º: o PATCH saiu (senão o vermelho abaixo seria por a edição nem ter chegado lá).
    await waitFor(() => expect(patches).toStrictEqual([{ desconto_perc: 33 }]));
    await waitFor(() => expect(toast.error).toHaveBeenCalled());
    expect(String(vi.mocked(toast.error).mock.calls[0][0])).toMatch(/nenhuma linha/);
  }, 20000);
});

/**
 * O motor tira a promoção da conta no dia seguinte a data_corte_pedido (issue 4758). Prorrogar só a data fim
 * deixava o corte antigo gravado, e nenhuma tela o editava: a campanha prorrogada morria calada.
 */
describe('AdminReposicaoPromocaoDetail — último dia para pedir', () => {
  const abrir = async (corte: string | null) => {
    extra.campanha = { data_inicio: '2027-01-02', data_fim: '2027-01-15', data_corte_pedido: corte, observacoes: null };
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
    const { container } = render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={['/promocao/7']}>
          <Routes><Route path="/promocao/:id" element={<AdminReposicaoPromocaoDetail />} /></Routes>
        </MemoryRouter>
      </QueryClientProvider>,
    );
    const campoCorte = (await screen.findByLabelText(/Último dia para pedir/)) as HTMLInputElement;
    await waitFor(() => expect(container.querySelectorAll<HTMLInputElement>('input[type="date"]')[1].value).toBe('2027-01-15'));
    return { campoCorte, fim: container.querySelectorAll<HTMLInputElement>('input[type="date"]')[1] };
  };
  const salvar = () => fireEvent.click(screen.getByRole('button', { name: /Salvar alterações/ }));

  it.each([
    ['igual à data fim: acompanha a prorrogação', '2027-01-15', '2027-01-31'],
    ['próprio, antes do fim: fica onde estava', '2027-01-10', '2027-01-10'],
    ['vazio: continua vazio', null, null],
  ])('corte %s', async (_, corte, esperado) => {
    const { fim } = await abrir(corte);
    fireEvent.change(fim, { target: { value: '' } }); // o input de data passa por vazio enquanto se digita
    fireEvent.change(fim, { target: { value: '2027-01-31' } });
    salvar();
    await waitFor(() => expect(patches).toHaveLength(1));
    expect(patches[0]).toMatchObject({ data_fim: '2027-01-31', data_corte_pedido: esperado });
  }, 20000);

  it('editado à mão deixa de acompanhar; apagado grava NULL', async () => {
    const { campoCorte, fim } = await abrir('2027-01-15');
    fireEvent.change(campoCorte, { target: { value: '2027-01-20' } });
    fireEvent.change(fim, { target: { value: '2027-01-31' } });
    salvar();
    await waitFor(() => expect(patches).toHaveLength(1));
    expect(patches[0]).toMatchObject({ data_corte_pedido: '2027-01-20' });
    fireEvent.change(campoCorte, { target: { value: '' } });
    salvar();
    await waitFor(() => expect(patches).toHaveLength(2));
    expect(patches[1]).toMatchObject({ data_corte_pedido: null });
  }, 20000);

  it('depois da data fim: recusa e não grava (a promoção já teria saído do preço)', async () => {
    const { campoCorte } = await abrir('2027-01-15');
    fireEvent.change(campoCorte, { target: { value: '2027-01-16' } });
    salvar();
    await new Promise((r) => setTimeout(r, 50));
    expect(patches).toHaveLength(0);
    fireEvent.change(campoCorte, { target: { value: '2027-01-14' } }); // controle: dentro do prazo grava
    salvar();
    await waitFor(() => expect(patches).toHaveLength(1));
    expect(patches[0]).toMatchObject({ data_corte_pedido: '2027-01-14' });
  }, 20000);

  it('antes da data início: recusa e não grava', async () => {
    const { campoCorte } = await abrir(null);
    fireEvent.change(campoCorte, { target: { value: '2027-01-01' } });
    salvar();
    await waitFor(() => expect(toast.error).toHaveBeenCalled());
    expect(String(vi.mocked(toast.error).mock.calls[0][0])).toMatch(/último dia para pedir/);
    expect(patches).toHaveLength(0);
  }, 20000);
});
