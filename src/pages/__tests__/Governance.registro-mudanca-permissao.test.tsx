import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * Guard — mudar permissão sem conseguir REGISTRAR a mudança não pode sair como sucesso limpo.
 *
 * As duas telas faziam `await supabase.from('permission_change_log').insert(...)` sem ler o `error`:
 * o supabase-js não lança, então o papel mudava, o histórico ficava sem a linha e o toast dizia
 * "atualizado". Quem é super_admin comercial sem ser master cai exatamente aí: a policy de
 * `commercial_roles` aceita, a de `permission_change_log` recusa.
 *
 * As PÁGINAS rodam de verdade; só o supabase, a identidade e o toast são mockados.
 */
type Erro = { message: string } | null;
const estado = vi.hoisted(() => ({
  user: { id: 'autor-1' } as { id: string } | null,
  overrides: [] as unknown[],
  erroPermissao: null as { message: string } | null,
  linhasAlteradas: [{ id: 'ov-1' }] as unknown[],
  erroRegistro: null as { message: string } | null,
  registroLanca: false,
  escritas: [] as { tabela: string; op: string; valor: Record<string, unknown> }[],
}));
const toast = vi.hoisted(() => ({ success: vi.fn(), warning: vi.fn(), error: vi.fn() }));

vi.mock('sonner', () => ({ toast }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: estado.user, isAdmin: true }) }));
vi.mock('@/hooks/useCommercialRole', () => ({ useCommercialRole: () => ({ isSuperAdmin: true }) }));
vi.mock('@/hooks/useAuthzContract', () => ({ useAuthzContract: () => ({ matrizAtiva: true, loading: false }) }));
vi.mock('@/components/governanca/RadarEmailSemanalCard', () => ({ RadarEmailSemanalCard: () => null }));
vi.mock('@/components/governanca/DesligarFuncionarioDialog', () => ({ DesligarFuncionarioDialog: () => null }));

vi.mock('@/integrations/supabase/client', () => {
  const leitura = (tabela: string): unknown[] => {
    if (tabela === 'v_perfil_equipe') return [{ user_id: 'alvo-1', name: 'Fulano Teste', email: null }];
    if (tabela === 'permission_overrides') return estado.overrides;
    return [];
  };
  const from = (tabela: string) => {
    let resposta: { data: unknown; error: Erro } = { data: leitura(tabela), error: null };
    let lanca = false;
    const escrever = (op: string) => (valor: Record<string, unknown>) => {
      estado.escritas.push({ tabela, op, valor });
      const registro = tabela === 'permission_change_log';
      const error = registro ? estado.erroRegistro : estado.erroPermissao;
      lanca = registro && estado.registroLanca;
      resposta = { data: error ? null : estado.linhasAlteradas, error };
      return q;
    };
    const q: Record<string, unknown> = {
      insert: escrever('insert'),
      update: escrever('update'),
      upsert: escrever('upsert'),
      then: (ok: (v: unknown) => unknown, falha: (e: unknown) => unknown) =>
        (lanca ? Promise.reject(new Error('rede caiu')) : Promise.resolve(resposta)).then(ok, falha),
    };
    for (const m of ['select', 'eq', 'order', 'limit', 'in']) q[m] = () => q;
    return q;
  };
  return { supabase: { from } };
});

import GovernanceUsers from '../GovernanceUsers';
import GovernancePermissions from '../GovernancePermissions';

function renderizar(pagina: React.ReactElement) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(<QueryClientProvider client={qc}>{pagina}</QueryClientProvider>);
}

async function mudarPapel() {
  renderizar(<GovernanceUsers />);
  await screen.findByText('Fulano Teste');
  fireEvent.keyDown(screen.getByRole('combobox'), { key: 'Enter' });
  fireEvent.keyDown(await screen.findByRole('option', { name: 'Operacional' }), { key: 'Enter' });
}

async function ligarPermissao() {
  renderizar(<GovernancePermissions />);
  await screen.findAllByText('Fulano Teste');
  fireEvent.click(screen.getAllByRole('switch')[0]);
}

const TELAS = [
  { nome: 'GovernanceUsers', acionar: mudarPapel, tabela: 'commercial_roles', tipo: 'commercial_role_change' },
  { nome: 'GovernancePermissions', acionar: ligarPermissao, tabela: 'permission_overrides', tipo: 'permission_override' },
];

beforeEach(() => {
  Element.prototype.scrollIntoView = vi.fn();
  Element.prototype.hasPointerCapture = vi.fn(() => false);
  vi.clearAllMocks();
  vi.spyOn(console, 'error').mockImplementation(() => {});
  Object.assign(estado, {
    user: { id: 'autor-1' }, overrides: [], erroPermissao: null, linhasAlteradas: [{ id: 'ov-1' }],
    erroRegistro: null, registroLanca: false, escritas: [],
  });
});

describe.each(TELAS)('$nome — registro da mudança de permissão', ({ acionar, tabela, tipo }) => {
  it('CONTROLE: mudou e registrou → sucesso, sem aviso', async () => {
    await acionar();
    await waitFor(() => expect(toast.success).toHaveBeenCalledTimes(1));
    expect(toast.warning).not.toHaveBeenCalled();
    expect(toast.error).not.toHaveBeenCalled();
    expect(estado.escritas.map((e) => e.tabela)).toEqual([tabela, 'permission_change_log']);
    expect(estado.escritas[1].valor).toMatchObject({
      target_user_id: 'alvo-1', changed_by: 'autor-1', change_type: tipo,
    });
  });

  it('mudou mas o banco recusou o registro → avisa, não diz sucesso', async () => {
    estado.erroRegistro = { message: 'row-level security' };
    await acionar();
    await waitFor(() => expect(toast.warning).toHaveBeenCalledTimes(1));
    expect(toast.warning.mock.calls[0][0]).toMatch(/registro da mudança falhou/);
    expect(toast.success).not.toHaveBeenCalled();
    expect(toast.error).not.toHaveBeenCalled();
  });

  it('mudou mas o registro lançou → avisa, não diz que a mudança falhou', async () => {
    estado.registroLanca = true;
    await acionar();
    await waitFor(() => expect(toast.warning).toHaveBeenCalledTimes(1));
    expect(toast.success).not.toHaveBeenCalled();
    expect(toast.error).not.toHaveBeenCalled();
  });

  it('a mudança falhou → erro, e nada entra no histórico', async () => {
    estado.erroPermissao = { message: 'negado' };
    await acionar();
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith('Erro: negado'));
    expect(estado.escritas.map((e) => e.tabela)).toEqual([tabela]);
  });

  it('sem autor identificado → não muda nada', async () => {
    estado.user = null;
    await acionar();
    await waitFor(() => expect(toast.error).toHaveBeenCalledTimes(1));
    expect(estado.escritas).toEqual([]);
  });
});

describe('GovernancePermissions — UPDATE que não alcança linha', () => {
  it('a RLS filtra sem erro: 0 linhas → erro, e nada entra no histórico', async () => {
    estado.overrides = [{ id: 'ov-1', user_id: 'alvo-1', permission_key: 'view_margin_potential', granted: false }];
    estado.linhasAlteradas = [];
    await ligarPermissao();
    await waitFor(() => expect(toast.error).toHaveBeenCalledTimes(1));
    expect(toast.success).not.toHaveBeenCalled();
    expect(estado.escritas.map((e) => `${e.op}:${e.tabela}`)).toEqual(['update:permission_overrides']);
  });
});
