import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// Banco simulado que RESPEITA filtro, ordem e UPDATE: conta trocada, empresa na caixa errada ou `ascending` invertido
// têm de ficar vermelhos. Hook, diagnóstico e tela rodam de verdade.
type Linha = Record<string, unknown>;
let tabelas: Record<string, Linha[]> = {};
let falhaEm: string | null = null;
let rlsNegaUpdate = false;
let erroUpdate: { code: string; message: string } | null = null;

const campo = (l: Linha, c: string): unknown =>
  c.split('.').reduce<unknown>((o, k) => (o as Linha | undefined)?.[k], l);

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => {
      const filtros: ((l: Linha) => boolean)[] = [];
      let ordem: { c: string; asc: boolean } | null = null;
      let limite = Infinity;
      let valores: Linha | null = null;
      const q: Record<string, unknown> = {};
      const f = (nome: string, fn: (...a: never[]) => void) => { q[nome] = (...a: never[]) => { fn(...a); return q; }; };
      f('select', () => {});
      f('eq', (c: string, v: unknown) => filtros.push((l) => String(campo(l, c)) === String(v)));
      f('in', (c: string, vs: unknown[]) => filtros.push((l) => vs.map(String).includes(String(campo(l, c)))));
      f('gte', (c: string, v: string) => filtros.push((l) => String(campo(l, c)) >= v));
      f('like', (c: string, v: string) => filtros.push((l) => String(campo(l, c)).startsWith(v.replace('%', ''))));
      f('not', (c: string) => filtros.push((l) => campo(l, c) != null));
      f('order', (c: string, o: { ascending: boolean }) => { ordem = { c, asc: o.ascending }; });
      f('limit', (n: number) => { limite = n; });
      f('update', (v: Linha) => { valores = v; });
      q.then = (ok: (v: unknown) => void) => {
        if (falhaEm === t) return ok({ data: null, error: { message: 'permission denied' } });
        let r = (tabelas[t] ?? []).filter((l) => filtros.every((x) => x(l)));
        if (valores) {
          if (erroUpdate) return ok({ data: null, error: erroUpdate });
          if (rlsNegaUpdate) return ok({ data: [], error: null });
          r.forEach((l) => Object.assign(l, valores));
          return ok({ data: r.map((l) => ({ id: l.id })), error: null });
        }
        const o = ordem;
        if (o) r = [...r].sort((a, b) => (String(campo(a, o.c)) < String(campo(b, o.c)) ? -1 : 1) * (o.asc ? 1 : -1));
        return ok({ data: r.slice(0, limite), error: null });
      };
      return q;
    },
  },
}));
// Só o master grava (escrita-compras.ts); a recusa ao funcionário está em dados-so-master.test.tsx.
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isMaster: true }) }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn() }));
vi.mock('sonner', () => ({ toast }));

import { EmbalagensDesativadas } from '../EmbalagensDesativadas';
import { MembroRetratoAcoes } from '../MembroRetratoAcoes';
import { useMembrosRetrato } from '../useMembrosRetrato';
import { AvisoGrupoRetratoAntigo } from '../../pedidos/AvisoGrupoRetratoAntigo';

function Lista({ podeAgir = true }: { podeAgir?: boolean }) {
  const { data } = useMembrosRetrato('oben');
  if (!data) return null;
  return (
    <>
      <p>lido</p>
      {data.ativos.map((m) => <MembroRetratoAcoes key={m.id} empresa="oben" membro={m} podeAgir={podeAgir} />)}
      <EmbalagensDesativadas membros={data.desativados} podeAgir={podeAgir} />
    </>
  );
}
const montar = (ui: React.ReactElement) => render(
  <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
    <MemoryRouter>{ui}</MemoryRouter>
  </QueryClientProvider>,
);
const galao = () => tabelas.sku_embalagem_equivalencia.find((l) => l.sku_codigo_omie === '2')!;
const abrir = async () => fireEvent.click(await screen.findByRole('button', { name: 'Desativar no grupo' }));
const confirmar = () => fireEvent.click(screen.getByRole('button', { name: 'Desativar' }));

const AGORA = '2026-12-22T15:00:00Z';
const VELHO = '2026-11-22T15:00:00Z';
const HOJE = new Date().toISOString().slice(0, 10);
beforeEach(() => {
  vi.clearAllMocks();
  falhaEm = null; rlsNegaUpdate = false; erroUpdate = null;
  tabelas = {
    sku_embalagem_equivalencia: [
      { id: 6, empresa: 'oben', grupo_id: 'g1', sku_codigo_omie: '1', fator_para_base: 1, ativo: true, vigente_ate: null },
      { id: 7, empresa: 'oben', grupo_id: 'g1', sku_codigo_omie: '2', fator_para_base: 4, ativo: true, vigente_ate: null },
    ],
    sku_estoque_atual: ['1', '2'].map((s) => ({ empresa: 'OBEN', fonte_sync: 'ListarPosEstoque', sku_codigo_omie: s, estoque_fisico: 0, estoque_pendente_entrada: 0, ultima_sincronizacao: AGORA })),
    sku_status_omie: [{ empresa: 'OBEN', sku_codigo_omie: '1', ativo_no_omie: true }, { empresa: 'OBEN', sku_codigo_omie: '2', ativo_no_omie: false }],
    omie_products: [
      { account: 'oben', omie_codigo_produto: 1, descricao: 'QUART X', ativo: true },
      { account: 'oben', omie_codigo_produto: 2, descricao: 'GALAO X', ativo: false },
    ],
    sku_parametros: [{ empresa: 'OBEN', sku_codigo_omie: 1, habilitado_reposicao_automatica: true }, { empresa: 'OBEN', sku_codigo_omie: 2, habilitado_reposicao_automatica: false }],
    inventory_position: [
      { account: 'vendas', omie_codigo_produto: 2, saldo: 3.24, synced_at: '2026-10-06T12:00:00Z' },
      { account: 'oben', omie_codigo_produto: 2, saldo: 50, synced_at: '2026-09-01T12:00:00Z' }, // mais velha: não vale
      { account: 'colacor_vendas', omie_codigo_produto: 2, saldo: 99, synced_at: AGORA }, // outra empresa: não vale
    ],
    pedido_compra_item: [],
  };
});

describe('desativar embalagem travada', () => {
  it('confirma antes, mostra o número da posição mais recente e altera só aquele membro', async () => {
    montar(<Lista />);
    await abrir();
    expect(screen.getByText(/último número lido é 3,24\./)).toBeTruthy();
    expect(galao().ativo).toBe(true);
    confirmar();
    await waitFor(() => expect(toast.success).toHaveBeenCalled());
    expect(galao().ativo).toBe(false);
    expect(tabelas.sku_embalagem_equivalencia[0].ativo).toBe(true);
  });

  it('cancelar não altera nada', async () => {
    montar(<Lista />);
    await abrir();
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar' }));
    expect(galao().ativo).toBe(true);
  });

  it('nenhuma linha alterada é erro, não sucesso', async () => {
    rlsNegaUpdate = true;
    montar(<Lista />);
    await abrir(); confirmar();
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith('Não foi possível desativar', expect.objectContaining({ description: expect.stringContaining('Nada foi alterado') })));
    expect(toast.success).not.toHaveBeenCalled();
  });

  it('membro saudável não mostra nada; quem não é da equipe não vê o botão', async () => {
    tabelas.sku_status_omie[1].ativo_no_omie = true; tabelas.inventory_position = [];
    const a = montar(<Lista />);
    await screen.findByText('lido');
    expect(screen.queryByRole('button')).toBeNull();
    a.unmount();
    tabelas.sku_status_omie[1].ativo_no_omie = false;
    montar(<Lista podeAgir={false} />);
    expect(await screen.findByText('inativo no Omie')).toBeTruthy();
    expect(screen.queryByRole('button')).toBeNull();
  });
});

// Fora do grupo, um galão vivo e habilitado vira âncora própria e compra ALÉM do quartinho (revisão do #4751).
describe('compra em dobro: quem não pode sair do grupo', () => {
  it.each([
    ['ativo no Omie com retrato velho', () => { tabelas.sku_status_omie[1].ativo_no_omie = true; tabelas.omie_products[1].ativo = true; tabelas.sku_estoque_atual[1].ultima_sincronizacao = VELHO; }, /Ainda ativa no Omie/],
    ['inativo no status, ativo no catálogo', () => { tabelas.omie_products[1].ativo = true; }, /Ainda ativa no Omie/],
    ['catálogo não lido não libera', () => { tabelas.omie_products.pop(); }, /Ainda ativa no Omie/],
    ['habilitado na reposição', () => { tabelas.sku_parametros[1].habilitado_reposicao_automatica = true; }, /Ainda habilitada na reposição/],
    ['embalagem base', () => { tabelas.sku_status_omie = [{ empresa: 'OBEN', sku_codigo_omie: '1', ativo_no_omie: false }]; tabelas.inventory_position = []; }, /Embalagem base do grupo/],
  ])('%s: explica e não oferece o botão', async (_n, preparar, texto) => {
    preparar();
    montar(<Lista />);
    expect(await screen.findByText(texto)).toBeTruthy();
    expect(screen.queryByRole('button')).toBeNull();
  });

  it('voltou a valer no Omie com a tela aberta: a gravação relê e recusa', async () => {
    montar(<Lista />);
    await abrir();
    tabelas.sku_status_omie[1].ativo_no_omie = true;
    confirmar();
    await waitFor(() => expect(toast.error).toHaveBeenCalled());
    expect(galao().ativo).toBe(true);
  });
});

describe('o número da confirmação não esconde o que falta', () => {
  it('posição não lida (RLS devolve vazio): diz isso, em vez de afirmar zero', async () => {
    tabelas.inventory_position = [];
    montar(<Lista />);
    await abrir();
    expect(screen.getByText(/zero, sem contar a posição de estoque/)).toBeTruthy();
    expect(screen.getByText(/A posição de estoque não foi lida/)).toBeTruthy();
  });

  it('mostra o pedido real recente e ignora o cancelado, o antigo e o de outra empresa', async () => {
    const item = (qtde_final: number, p: Linha) => ({ sku_codigo_omie: '2', qtde_final, pedido_compra_sugerido: { empresa: 'OBEN', status: 'disparado', data_ciclo: HOJE, ...p } });
    tabelas.pedido_compra_item = [item(20, {}), item(5, {}), item(100, { status: 'cancelado' }), item(100, { data_ciclo: '2020-01-01' }), item(100, { empresa: 'COLACOR' })];
    montar(<Lista />);
    await abrir();
    expect(screen.getByText(/Há 25 embalagem/)).toBeTruthy();
  });
});

describe('caminho de volta', () => {
  it('a desativada fica listada e volta ao grupo', async () => {
    Object.assign(galao(), { ativo: false, vigente_ate: '2026-12-22' });
    montar(<Lista />);
    expect(await screen.findByText(/desde 22\/12\/2026/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Reativar' }));
    await waitFor(() => expect(toast.success).toHaveBeenCalledWith('Embalagem de volta ao grupo'));
    expect(galao()).toMatchObject({ ativo: true, vigente_ate: null });
  });

  it('já recolocada por outra linha: não lista a antiga, e o conflito do índice vira mensagem clara', async () => {
    tabelas.sku_embalagem_equivalencia.push({ ...galao(), id: 5, ativo: false });
    const a = montar(<Lista />);
    await screen.findByText('lido');
    expect(screen.queryByText('Desativadas no grupo')).toBeNull();
    a.unmount();
    tabelas.sku_embalagem_equivalencia = tabelas.sku_embalagem_equivalencia.filter((l) => l.id !== 7);
    erroUpdate = { code: '23505', message: 'duplicate key' };
    montar(<Lista />);
    fireEvent.click(await screen.findByRole('button', { name: 'Reativar' }));
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith('Não foi possível reativar', { description: 'Ela já está ativa em um grupo. Recarregue a página.' }));
  });
});

describe('aviso em Pedidos', () => {
  it('aponta a embalagem culpada, não a âncora, e leva à tela que resolve', async () => {
    montar(<AvisoGrupoRetratoAntigo empresa="OBEN" ancoras={['1']} />);
    expect((await screen.findByRole('listitem')).textContent).toMatch(/GALAO X.*posição de estoque parada desde 06\/10\/2026/);
    expect(screen.getByRole('link').getAttribute('href')).toBe('/admin/reposicao/embalagem');
  });

  it('sobrou só a base no grupo: manda corrigir no Omie, não para uma tela que não a mostra', async () => {
    Object.assign(galao(), { ativo: false });
    tabelas.sku_estoque_atual[0].ultima_sincronizacao = VELHO;
    montar(<AvisoGrupoRetratoAntigo empresa="OBEN" ancoras={['1']} />);
    expect((await screen.findByRole('listitem')).textContent).toMatch(/QUART X.*corrija o cadastro ou a quantidade no Omie/);
    expect(screen.queryByRole('link')).toBeNull();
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
