import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/**
 * Guard da tela /prime (extrato do cliente) — money-path: falha de leitura não pode virar "você não é
 * assinante", mês sem lançamento não pode virar R$ 0 nem "0 dentes", e a mensalidade é "contratada".
 * A query roda de verdade; só o `supabase` é mockado (e o que ele recebeu no `.eq` é conferido).
 */

type Resposta = { data: unknown; error: unknown };
let resposta: Resposta = { data: [], error: null };
const filtros: Array<[string, unknown]> = [];

function encadear() {
  const chain: Record<string, unknown> = {
    then: (ok: unknown, falha: unknown) => Promise.resolve(resposta).then(ok as never, falha as never),
  };
  for (const m of ['select', 'order', 'limit']) chain[m] = () => chain;
  chain.eq = (col: string, val: unknown) => {
    filtros.push([col, val]);
    return chain;
  };
  return chain;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: () => encadear() },
}));
vi.mock('@/contexts/ImpersonationContext', () => ({
  useImpersonation: () => ({ isImpersonating: false, effectiveUserId: 'cliente-1' }),
}));
vi.mock('@/hooks/useDisplayAccess', () => ({
  useDisplayAccess: () => ({ displayIsStaff: false }),
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));

import Prime from '../Prime';

const BASE = {
  assinatura_id: 'a1',
  customer_user_id: 'cliente-1',
  status: 'ativa',
  competencia: '2026-11-01',
  mensalidade_contratada: 119,
  monetizado_total: null,
  dentes_usados: null,
  dentes_bonus: null,
  franquia_total: 200,
  dentes_restantes: 200,
  dentes_excedentes: 0,
  usos_operacionais: 0,
  n_registros: 0,
};

function montar() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <Prime />
      </MemoryRouter>
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  resposta = { data: [], error: null };
  filtros.length = 0;
});

describe('/prime — estados', () => {
  it('lê pelo id EFETIVO do cliente', async () => {
    montar();
    await screen.findByText('Você ainda não é assinante Prime');
    expect(filtros).toContainEqual(['customer_user_id', 'cliente-1']);
  });

  it('falha de leitura FALA — nunca vira "não é assinante"', async () => {
    resposta = { data: null, error: { message: 'boom', code: '500' } };
    montar();
    expect(await screen.findByTestId('aviso-leitura-falhou')).toBeTruthy();
    expect(screen.queryByText('Você ainda não é assinante Prime')).toBeNull();
  });

  it('linha que a borda recusa (coluna NULL inesperada) também é falha, não extrato parcial', async () => {
    resposta = { data: [{ ...BASE, franquia_total: null }], error: null };
    montar();
    expect(await screen.findByTestId('aviso-leitura-falhou')).toBeTruthy();
  });

  it('mês sem lançamento: "sem uso registrado", nunca R$ 0 nem 0 dentes nem múltiplo', async () => {
    resposta = { data: [BASE], error: null };
    montar();
    expect((await screen.findByTestId('prime-monetizado')).textContent).toBe('Sem uso registrado');
    expect(screen.getByTestId('prime-dentes-usados').textContent).toContain('Sem uso registrado');
    expect(screen.queryByTestId('prime-multiplo')).toBeNull();
    expect(screen.queryByText(/R\$\s*0,00/)).toBeNull();
  });

  it('mês com uso: valor de tabela, múltiplo da mensalidade CONTRATADA, nunca "pagou"', async () => {
    resposta = {
      data: [{ ...BASE, monetizado_total: 238, dentes_usados: 120, dentes_restantes: 80, n_registros: 2 }],
      error: null,
    };
    montar();
    expect((await screen.findByTestId('prime-multiplo')).textContent).toContain('2,0×');
    expect(screen.getByText('Mensalidade contratada')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/você pagou|pago/i);
  });

  it('suspensa: diz que a franquia e o extrato estão parados', async () => {
    resposta = { data: [{ ...BASE, status: 'suspensa' }], error: null };
    montar();
    expect((await screen.findByTestId('prime-congelado')).textContent).toContain('suspensa');
  });
});
