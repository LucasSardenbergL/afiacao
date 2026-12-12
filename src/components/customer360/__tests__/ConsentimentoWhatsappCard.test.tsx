import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// O card afirma o que o banco tem (vigente / vazio / falha), registra e revoga SÓ pelas RPCs de staff,
// emite o sensor sem dado pessoal e fica inerte na lente "Ver como".
const h = vi.hoisted(() => ({
  linhas: { data: [] as unknown[] | null, error: null as unknown },
  hist: { data: [] as unknown[] | null, error: null as unknown },
  rpc: { data: 'novo-id' as unknown, error: null as unknown },
  rpcCalls: [] as [string, Record<string, unknown>][],
  filtros: [] as [string, unknown][],
  lente: false,
  track: vi.fn(),
}));

vi.mock('@/integrations/supabase/client', () => {
  // Vigentes (.is revogado_em null) e histórico (.not ... is null) são leituras separadas.
  const novaCadeia = () => {
    let tipo: 'vigentes' | 'historico' | null = null;
    const c = {
      select: () => c,
      eq: (col: string, v: unknown) => { h.filtros.push([col, v]); return c; },
      is: (col: string, v: unknown) => { h.filtros.push([`is:${col}`, v]); tipo = 'vigentes'; return c; },
      not: (col: string) => { h.filtros.push([`not:${col}`, null]); tipo = 'historico'; return c; },
      order: () => c,
      limit: () => c,
      then: (ok: (r: unknown) => unknown, ko?: (e: unknown) => unknown) => {
        if (!tipo) return Promise.reject(new Error('leitura sem separar vigentes/histórico')).then(ok, ko);
        return Promise.resolve(tipo === 'vigentes' ? h.linhas : h.hist).then(ok, ko);
      },
    };
    return c;
  };
  return {
    supabase: {
      from: (t: string) => {
        if (t !== 'whatsapp_consentimentos') throw new Error(`tabela inesperada: ${t}`);
        return novaCadeia();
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
  h.hist = { data: [], error: null };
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
    expect(h.filtros).toContainEqual(['is:revogado_em', null]);
  });

  it('falha de leitura NÃO vira "sem consentimento" e trava o registrar', async () => {
    h.linhas = { data: null, error: { message: 'boom' } };
    renderiza();
    expect(await screen.findByTestId('c360-consentimento-falha')).toBeTruthy();
    expect(screen.queryByTestId('c360-consentimento-vazio')).toBeNull();
    expect((screen.getByRole('button', { name: /Registrar/ }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('mostra o vigente formatado e o histórico com o motivo da revogação', async () => {
    h.linhas = { data: [vigente], error: null };
    h.hist = { data: [revogado], error: null };
    renderiza();
    const linha = await screen.findByTestId('c360-consentimento-vigente');
    expect(linha.textContent).toContain('(37) 99999-1234');
    expect(linha.textContent).toContain('Status do pedido');
    expect(screen.getByTestId('c360-consentimento-revogado').textContent).toContain('substituído por outro telefone');
  });

  it('registra pela RPC com evidência e o instante COMPROVADO, e emite o sensor sem dado do cliente', async () => {
    renderiza();
    await screen.findByTestId('c360-consentimento-vazio');
    fireEvent.click(screen.getByRole('button', { name: /Registrar/ }));
    fireEvent.change(screen.getByLabelText('Referência verificável'), { target: { value: 'ficha 12 na loja' } });
    const salvar = screen.getAllByRole('button', { name: 'Registrar' }).at(-1) as HTMLButtonElement;
    // sem data e hora do aceite não salva (nada de "agora" inventado)
    expect(salvar.disabled).toBe(true);
    fireEvent.change(screen.getByLabelText(/Data e hora do aceite/), { target: { value: '2026-12-01T09:00' } });
    expect(salvar.disabled).toBe(false);
    fireEvent.click(salvar);
    await waitFor(() => expect(h.rpcCalls.length).toBe(1));
    const [fn, args] = h.rpcCalls[0];
    expect(fn).toBe('whatsapp_consentimento_registrar');
    expect(args).toMatchObject({
      p_customer_user_id: 'cli-1', p_finalidade: 'status_pedido', p_telefone: '(37) 99999-1234',
      p_evidencia: 'Ficha de cadastro assinada no balcão — ficha 12 na loja',
    });
    expect(args.p_aceito_em).toBe('2026-12-01T12:00:00.000Z');
    await waitFor(() => expect(h.track).toHaveBeenCalledWith('whatsapp.consentimento_registrado', expect.objectContaining({
      finalidade: 'status_pedido', substituiu: false, $current_url: '/admin/customers/:customerId/360',
    })));
    const enviado = JSON.stringify(h.track.mock.calls);
    expect(enviado).not.toContain('99999');
    expect(enviado).not.toContain('cli-1');
  });

  it('telefone inválido avisa e não deixa salvar', async () => {
    renderiza('(37) 89999-1234');
    await screen.findByTestId('c360-consentimento-vazio');
    fireEvent.click(screen.getByRole('button', { name: /Registrar/ }));
    fireEvent.change(screen.getByLabelText('Referência verificável'), { target: { value: 'ficha 12 na loja' } });
    fireEvent.change(screen.getByLabelText(/Data e hora do aceite/), { target: { value: '2026-12-01T09:00' } });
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
    await waitFor(() => expect(h.track).toHaveBeenCalledWith('whatsapp.consentimento_revogado', expect.objectContaining({ finalidade: 'status_pedido', ja_estava_revogado: false })));
  });

  it('sem nada vigente, registra NOVO pedido de parada a partir do histórico', async () => {
    h.hist = { data: [revogado], error: null };
    h.rpc = { data: false, error: null };
    renderiza();
    fireEvent.click(await screen.findByRole('button', { name: 'Registrar pedido de parada' }));
    expect(screen.getByText('Registrar novo pedido de parada')).toBeTruthy();
    const confirmar = screen.getByRole('button', { name: 'Registrar pedido' }) as HTMLButtonElement;
    expect(confirmar.disabled).toBe(true);
    fireEvent.change(screen.getByLabelText('Motivo'), { target: { value: 'cliente pediu de novo' } });
    fireEvent.click(confirmar);
    await waitFor(() => expect(h.rpcCalls).toContainEqual(['whatsapp_consentimento_revogar', { p_consentimento_id: 'cs-0', p_motivo: 'cliente pediu de novo' }]));
    await waitFor(() => expect(h.track).toHaveBeenCalledWith('whatsapp.consentimento_revogado', expect.objectContaining({ ja_estava_revogado: true })));
  });

  it('pedido de parada SEM nenhum registro vai pela RPC por telefone e finalidade', async () => {
    h.rpc = { data: false, error: null };
    renderiza();
    fireEvent.click(await screen.findByRole('button', { name: 'Pedido de parada por telefone' }));
    const confirmar = screen.getByRole('button', { name: 'Registrar pedido' }) as HTMLButtonElement;
    expect(confirmar.disabled).toBe(true);
    fireEvent.change(screen.getByLabelText('Motivo do pedido'), { target: { value: 'cliente pediu no balcao' } });
    fireEvent.click(confirmar);
    await waitFor(() => expect(h.rpcCalls).toContainEqual(['whatsapp_consentimento_registrar_parada', {
      p_customer_user_id: 'cli-1', p_finalidade: 'ofertas', p_telefone: '(37) 99999-1234', p_motivo: 'cliente pediu no balcao',
    }]));
    await waitFor(() => expect(h.track).toHaveBeenCalledWith('whatsapp.consentimento_revogado', expect.objectContaining({ sem_registro: true })));
  });

  it('na lente "Ver como" registrar e revogar ficam desabilitados', async () => {
    h.lente = true;
    h.linhas = { data: [vigente], error: null };
    renderiza();
    const revogar = await screen.findByRole('button', { name: 'Revogar' }) as HTMLButtonElement;
    expect(revogar.disabled).toBe(true);
    expect((screen.getByRole('button', { name: /Registrar/ }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Pedido de parada por telefone' }) as HTMLButtonElement).disabled).toBe(true);
  });
});
