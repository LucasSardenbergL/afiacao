import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// O supabase é mockado por tabela; hook, diagnóstico e tela rodam de verdade.
type Filtro = [string, ...unknown[]];
let tabelas: Record<string, unknown[]> = {};
let falhaEm: string | null = null;
let linhasAlteradas: { id: number }[] = [];
let updates: { valores: Record<string, unknown>; filtros: Filtro[] }[] = [];

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => {
      const filtros: Filtro[] = [];
      let valores: Record<string, unknown> | null = null;
      const c: Record<string, unknown> = {};
      for (const m of ['select', 'eq', 'in', 'like', 'not', 'order', 'limit']) {
        c[m] = (...a: unknown[]) => { filtros.push([m, ...a]); return c; };
      }
      c.update = (v: Record<string, unknown>) => { valores = v; return c; };
      c.then = (ok: (v: unknown) => void) => {
        if (valores) { updates.push({ valores, filtros }); return ok({ data: linhasAlteradas, error: null }); }
        return ok(falhaEm === t ? { data: null, error: { message: 'permission denied' } } : { data: tabelas[t] ?? [], error: null });
      };
      return c;
    },
  },
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn() }));
vi.mock('sonner', () => ({ toast }));

import { MembroRetratoAcoes } from '../MembroRetratoAcoes';
import { useMembrosRetrato } from '../useMembrosRetrato';
import { AvisoGrupoRetratoAntigo } from '../../pedidos/AvisoGrupoRetratoAntigo';

function Lista({ podeAgir = true }: { podeAgir?: boolean }) {
  const { data } = useMembrosRetrato('oben');
  return <>{data && <p>lido</p>}{data?.map((m) => <MembroRetratoAcoes key={m.sku_codigo_omie} empresa="oben" membro={m} podeAgir={podeAgir} />)}</>;
}
const montar = (ui: React.ReactElement) => render(
  <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
    <MemoryRouter>{ui}</MemoryRouter>
  </QueryClientProvider>,
);

const AGORA = '2026-12-22T15:00:00Z';
beforeEach(() => {
  vi.clearAllMocks();
  falhaEm = null; updates = []; linhasAlteradas = [{ id: 7 }];
  tabelas = {
    sku_embalagem_equivalencia: [
      { grupo_id: 'g1', sku_codigo_omie: '1', fator_para_base: 1 },
      { grupo_id: 'g1', sku_codigo_omie: '2', fator_para_base: 4 },
    ],
    sku_estoque_atual: ['1', '2'].map((s) => ({ sku_codigo_omie: s, estoque_fisico: 0, estoque_pendente_entrada: 0, ultima_sincronizacao: AGORA })),
    sku_status_omie: [{ sku_codigo_omie: '1', ativo_no_omie: true }, { sku_codigo_omie: '2', ativo_no_omie: false }],
    omie_products: [{ omie_codigo_produto: 1, descricao: 'QUART X', ativo: true }, { omie_codigo_produto: 2, descricao: 'GALAO X', ativo: false }],
    inventory_position: [{ omie_codigo_produto: 2, saldo: 3.24, synced_at: '2026-10-06T12:00:00Z' }],
  };
});

describe('desativar embalagem travada', () => {
  it('confirma antes, mostra o número e altera só aquele membro', async () => {
    montar(<Lista />);
    fireEvent.click(await screen.findByRole('button', { name: 'Desativar no grupo' }));
    expect(screen.getByText(/último número lido é 3,24/)).toBeTruthy();
    expect(updates).toHaveLength(0);
    fireEvent.click(screen.getByRole('button', { name: 'Desativar' }));
    await waitFor(() => expect(toast.success).toHaveBeenCalled());
    expect(updates).toHaveLength(1);
    expect(updates[0].valores).toMatchObject({ ativo: false });
    expect(updates[0].filtros).toEqual(expect.arrayContaining([
      ['eq', 'empresa', 'oben'], ['eq', 'grupo_id', 'g1'], ['eq', 'sku_codigo_omie', '2'], ['eq', 'ativo', true],
    ]));
  });

  it('cancelar não altera nada', async () => {
    montar(<Lista />);
    fireEvent.click(await screen.findByRole('button', { name: 'Desativar no grupo' }));
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar' }));
    expect(updates).toHaveLength(0);
  });

  it('nenhuma linha alterada é erro, não sucesso', async () => {
    linhasAlteradas = [];
    montar(<Lista />);
    fireEvent.click(await screen.findByRole('button', { name: 'Desativar no grupo' }));
    fireEvent.click(screen.getByRole('button', { name: 'Desativar' }));
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith('Não foi possível desativar', expect.objectContaining({ description: expect.stringContaining('Nada foi alterado') })));
    expect(toast.success).not.toHaveBeenCalled();
  });

  it('a embalagem base nunca ganha o botão', async () => {
    tabelas.sku_status_omie = [{ sku_codigo_omie: '1', ativo_no_omie: false }];
    tabelas.inventory_position = [];
    montar(<Lista />);
    expect(await screen.findByText(/Embalagem base do grupo/)).toBeTruthy();
    expect(screen.queryByRole('button')).toBeNull();
  });

  it('membro saudável não mostra nada; quem não é da equipe não vê o botão', async () => {
    tabelas.sku_status_omie = []; tabelas.inventory_position = [];
    const a = montar(<Lista />);
    await screen.findByText('lido');
    expect(screen.queryByRole('button')).toBeNull();
    a.unmount();
    tabelas.sku_status_omie = [{ sku_codigo_omie: '2', ativo_no_omie: false }];
    montar(<Lista podeAgir={false} />);
    expect(await screen.findByText('inativo no Omie')).toBeTruthy();
    expect(screen.queryByRole('button')).toBeNull();
  });

  it('catálogo ainda ativo: avisa que o cadastro automático recoloca', async () => {
    tabelas.omie_products = [{ omie_codigo_produto: 2, descricao: 'GALAO X', ativo: true }];
    montar(<Lista />);
    fireEvent.click(await screen.findByRole('button', { name: 'Desativar no grupo' }));
    expect(screen.getByText(/pode colocá-la de volta/)).toBeTruthy();
  });
});

describe('aviso em Pedidos', () => {
  it('aponta a embalagem culpada, não a âncora, e leva à tela', async () => {
    montar(<AvisoGrupoRetratoAntigo empresa="OBEN" ancoras={['1']} />);
    expect((await screen.findByRole('listitem')).textContent).toMatch(/GALAO X.*posição de estoque parada desde 06\/10\/2026/);
    expect(screen.getByRole('link').getAttribute('href')).toBe('/admin/reposicao/embalagem');
  });

  it('leitura falhou: fala, em vez de dizer que não há culpada', async () => {
    falhaEm = 'inventory_position';
    montar(<AvisoGrupoRetratoAntigo empresa="OBEN" ancoras={['1']} />);
    expect(await screen.findByText(/Não foi possível ler qual embalagem/)).toBeTruthy();
    expect(screen.queryByText(/Nenhuma embalagem aparece/)).toBeNull();
  });

  it('sem grupo travado, não aparece', () => {
    expect(montar(<AvisoGrupoRetratoAntigo empresa="OBEN" ancoras={[]} />).container.textContent).toBe('');
  });
});
