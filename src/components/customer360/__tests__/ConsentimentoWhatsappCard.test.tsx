import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// O card afirma o que o banco tem (vigente / vazio / falha), registra e revoga SÓ pelas RPCs de staff,
// emite o sensor sem dado pessoal e fica inerte na lente "Ver como".
const h = vi.hoisted(() => ({
  linhas: { data: [] as unknown[] | null, error: null as unknown },
  rpc: { data: 'novo-id' as unknown, error: null as unknown },
  rpcCalls: [] as [string, Record<string, unknown>][],
  filtros: [] as [string, unknown][],
  lente: false,
  track: vi.fn(),
}));

vi.mock('@/integrations/supabase/client', () => {
  const cadeia = {
    select: () => cadeia,
    eq: (col: string, v: unknown) => { h.filtros.push([col, v]); return cadeia; },
    order: () => cadeia,
    limit: () => Promise.resolve(h.linhas),
  };
  return {
    supabase: {
      from: (t: string) => {
        if (t !== 'whatsapp_consentimentos') throw new Error(`tabela inesperada: ${t}`);
        return cadeia;
      },
      rpc: (fn: string, args: Record<string, unknown>) => { h.rpcCalls.push([fn, args]); return Promise.resolve(h.rpc); },
    },
  };
});
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: h.lente }) }));
vi.mock('@/lib/analytics', () => ({ track: h.track }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

import { ConsentimentoWhatsappCard } from '../ConsentimentoWhatsappCard';

const vigente = {
  id: 'cs-1', finalidade: 'status_pedido', telefone: '+5537999991234',
  evidencia: 'Ficha de cadastro assinada no balcão — ficha 12', aceito_em: '2026-12-01T15:00:00Z',
  origem: 'staff', created_at: '2026-12-01T15:00:00Z',
  revogado_em: null, revogacao_origem: null, revogacao_motivo: null,
};
const revogado = {
  ...vigente, id: 'cs-0', telefone: '+5537988880000', revogado_em: '2026-12-01T15:00:00Z',
  revogacao_origem: 'substituicao', revogacao_motivo: 'substituído por novo telefone',
};

const renderiza = (telefoneCadastro: string | null = '(37) 99999-1234') => {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(
    <QueryClientProvider client={qc}>
      <ConsentimentoWhatsappCard customerId="cli-1" telefoneCadastro={telefoneCadastro} />
    </QueryClientProvider>,
  );
};

beforeEach(() => {
  vi.clearAllMocks();
  h.linhas = { data: [], error: null };
  h.rpc = { data: 'novo-id', error: null };
  h.rpcCalls.length = 0;
  h.filtros.length = 0;
  h.lente = false;
});

describe('ConsentimentoWhatsappCard', () => {
  it('sem linha vigente afirma que nada sai pelo canal, e lê só o cliente da ficha', async () => {
    renderiza();
    expect(await screen.findByTestId('c360-consentimento-vazio')).toBeTruthy();
    expect(h.filtros).toContainEqual(['customer_user_id', 'cli-1']);
  });

  it('falha de leitura NÃO vira "sem consentimento" e trava o registrar', async () => {
    h.linhas = { data: null, error: { message: 'boom' } };
    renderiza();
    expect(await screen.findByTestId('c360-consentimento-falha')).toBeTruthy();
    expect(screen.queryByTestId('c360-consentimento-vazio')).toBeNull();
    expect((screen.getByRole('button', { name: /Registrar/ }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('mostra o vigente formatado e o histórico com o motivo da revogação', async () => {
    h.linhas = { data: [vigente, revogado], error: null };
    renderiza();
    const linha = await screen.findByTestId('c360-consentimento-vigente');
    expect(linha.textContent).toContain('(37) 99999-1234');
    expect(linha.textContent).toContain('Status do pedido');
    expect(screen.getByTestId('c360-consentimento-revogado').textContent).toContain('substituído por outro telefone');
  });

  it('registra pela RPC com evidência montada e emite o sensor sem telefone', async () => {
    renderiza();
    await screen.findByTestId('c360-consentimento-vazio');
    fireEvent.click(screen.getByRole('button', { name: /Registrar/ }));
    fireEvent.change(screen.getByLabelText('Referência verificável'), { target: { value: 'ficha 12 na loja' } });
    const salvar = screen.getAllByRole('button', { name: 'Registrar' }).at(-1) as HTMLButtonElement;
    expect(salvar.disabled).toBe(false);
    fireEvent.click(salvar);
    await waitFor(() => expect(h.rpcCalls.length).toBe(1));
    const [fn, args] = h.rpcCalls[0];
    expect(fn).toBe('whatsapp_consentimento_registrar');
    expect(args).toMatchObject({
      p_customer_user_id: 'cli-1', p_finalidade: 'status_pedido', p_telefone: '(37) 99999-1234',
      p_evidencia: 'Ficha de cadastro assinada no balcão — ficha 12 na loja',
    });
    expect(typeof args.p_aceito_em).toBe('string');
    await waitFor(() => expect(h.track).toHaveBeenCalledWith('whatsapp.consentimento_registrado', { finalidade: 'status_pedido', substituiu: false }));
    expect(JSON.stringify(h.track.mock.calls)).not.toContain('99999');
  });

  it('telefone inválido avisa e não deixa salvar', async () => {
    renderiza('(37) 89999-1234');
    await screen.findByTestId('c360-consentimento-vazio');
    fireEvent.click(screen.getByRole('button', { name: /Registrar/ }));
    fireEvent.change(screen.getByLabelText('Referência verificável'), { target: { value: 'ficha 12 na loja' } });
    expect(screen.getByTestId('cs-telefone-invalido')).toBeTruthy();
    expect((screen.getAllByRole('button', { name: 'Registrar' }).at(-1) as HTMLButtonElement).disabled).toBe(true);
  });

  it('revoga pela RPC exigindo motivo', async () => {
    h.linhas = { data: [vigente], error: null };
    h.rpc = { data: true, error: null };
    renderiza();
    fireEvent.click(await screen.findByRole('button', { name: 'Revogar' }));
    const confirmar = screen.getAllByRole('button', { name: 'Revogar' }).at(-1) as HTMLButtonElement;
    expect(confirmar.disabled).toBe(true);
    fireEvent.change(screen.getByLabelText('Motivo'), { target: { value: 'cliente pediu por telefone' } });
    fireEvent.click(confirmar);
    await waitFor(() => expect(h.rpcCalls).toContainEqual(['whatsapp_consentimento_revogar', { p_consentimento_id: 'cs-1', p_motivo: 'cliente pediu por telefone' }]));
    await waitFor(() => expect(h.track).toHaveBeenCalledWith('whatsapp.consentimento_revogado', { finalidade: 'status_pedido', ja_estava_revogado: false }));
  });

  it('na lente "Ver como" registrar e revogar ficam desabilitados', async () => {
    h.lente = true;
    h.linhas = { data: [vigente], error: null };
    renderiza();
    const revogar = await screen.findByRole('button', { name: 'Revogar' }) as HTMLButtonElement;
    expect(revogar.disabled).toBe(true);
    expect((screen.getByRole('button', { name: /Registrar/ }) as HTMLButtonElement).disabled).toBe(true);
  });
});
