import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';
import { mesAtualSP } from '@/lib/prime/competencia';

/**
 * Guard da tela /prime (extrato do cliente) — money-path: falha de leitura não pode virar "você não é
 * assinante", mês sem lançamento não pode virar R$ 0 nem "0 dentes", a mensalidade é "contratada" e o
 * múltiplo não infla com afiação além da franquia. A query roda de verdade; só o `supabase` é mockado
 * (e o que ele recebeu é conferido).
 */

type Resposta = { data: unknown; error: unknown };
let respostas: Record<string, Resposta> = {};
let chamadas: Array<{ tabela: string; metodo: string; args: unknown[] }> = [];

function encadear(tabela: string) {
  const chain: Record<string, unknown> = {
    then: (ok: unknown, falha: unknown) =>
      Promise.resolve(respostas[tabela] ?? { data: [], error: null }).then(ok as never, falha as never),
  };
  for (const m of ['select', 'eq', 'order', 'limit']) {
    chain[m] = (...args: unknown[]) => {
      chamadas.push({ tabela, metodo: m, args });
      return chain;
    };
  }
  return chain;
}

vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: (tabela: string) => encadear(tabela) },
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
const CONTRATO = { id: 'a1', status: 'ativa', data_inicio: '2026-10-01', data_fim: null, suspensa_em: null };

function cenario(linhas: unknown[], contratos: unknown[] = [CONTRATO]) {
  respostas = {
    v_prime_extrato_mensal: { data: linhas, error: null },
    prime_assinaturas: { data: contratos, error: null },
  };
}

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
  respostas = {};
  chamadas = [];
});

describe('/prime — estados', () => {
  it('sem contrato: convite; as DUAS leituras filtram pelo id EFETIVO, com ordem e teto', async () => {
    cenario([], []);
    montar();
    await screen.findByText('Você ainda não é assinante Prime');
    expect(chamadas).toContainEqual({ tabela: 'v_prime_extrato_mensal', metodo: 'eq', args: ['customer_user_id', 'cliente-1'] });
    expect(chamadas).toContainEqual({ tabela: 'prime_assinaturas', metodo: 'eq', args: ['customer_user_id', 'cliente-1'] });
    expect(chamadas).toContainEqual({ tabela: 'v_prime_extrato_mensal', metodo: 'order', args: ['competencia', { ascending: false }] });
    expect(chamadas).toContainEqual({ tabela: 'v_prime_extrato_mensal', metodo: 'limit', args: [61] });
  });

  it('falha de leitura FALA — nunca vira "não é assinante"', async () => {
    respostas = {
      v_prime_extrato_mensal: { data: null, error: { message: 'boom', code: '500' } },
      prime_assinaturas: { data: [], error: null },
    };
    montar();
    expect(await screen.findByTestId('aviso-leitura-falhou')).toBeTruthy();
    expect(screen.queryByText('Você ainda não é assinante Prime')).toBeNull();
  });

  it('resposta sem `data` e sem erro também é falha, não convite', async () => {
    respostas = {
      v_prime_extrato_mensal: { data: null, error: null },
      prime_assinaturas: { data: [], error: null },
    };
    montar();
    expect(await screen.findByTestId('aviso-leitura-falhou')).toBeTruthy();
  });

  it('linha que a borda recusa (coluna NULL inesperada) é falha, não extrato parcial', async () => {
    cenario([{ ...BASE, franquia_total: null }]);
    montar();
    expect(await screen.findByTestId('aviso-leitura-falhou')).toBeTruthy();
  });

  it('contrato que começa no futuro: diz a data, nunca "não é assinante"', async () => {
    cenario([], [{ ...CONTRATO, data_inicio: '2099-03-01' }]);
    montar();
    expect((await screen.findByTestId('prime-sem-mes')).textContent).toBe(
      'Sua assinatura começa em 01/03/2099. O extrato aparece a partir desse mês.',
    );
    expect(screen.queryByText('Você ainda não é assinante Prime')).toBeNull();
  });

  it('mês sem lançamento: textos exatos, sem R$ 0, sem "0 dentes", sem múltiplo', async () => {
    cenario([BASE]);
    montar();
    expect((await screen.findByTestId('prime-monetizado')).textContent).toBe('Nenhum registrado');
    expect(screen.getByTestId('prime-dentes-usados').textContent).toBe('Nenhuma afiação registrada');
    expect(screen.getByTestId('prime-sem-lancamento').textContent).toBe('Nenhum uso registrado neste mês.');
    expect(screen.queryByTestId('prime-multiplo')).toBeNull();
    expect(document.body.textContent).not.toMatch(/R\$\s*0,00/);
    expect(document.body.textContent).not.toMatch(/\b0 dentes/);
  });

  it('só desconto: não diz "nenhum uso" ao lado de um valor', async () => {
    cenario([{ ...BASE, monetizado_total: 30, n_registros: 1 }]);
    montar();
    expect((await screen.findByTestId('prime-monetizado')).textContent).toMatch(/^R\$\s*30,00$/);
    expect(screen.queryByTestId('prime-sem-lancamento')).toBeNull();
    expect(screen.getByTestId('prime-dentes-usados').textContent).toBe('Nenhuma afiação registrada');
  });

  it('só coleta (lançamento sem valor em R$): não diz "nenhum uso registrado"', async () => {
    cenario([{ ...BASE, usos_operacionais: 1, n_registros: 1 }]);
    montar();
    expect((await screen.findByTestId('prime-usos-operacionais')).textContent).toBe(
      '1 benefício de serviço usado (coleta, prioridade ou atendimento técnico)',
    );
    expect(screen.queryByTestId('prime-sem-lancamento')).toBeNull();
    expect(screen.getByTestId('prime-monetizado').textContent).toBe('Nenhum registrado');
  });

  it('mês corrente com uso: "Este mês", múltiplo da mensalidade CONTRATADA, nunca "pagou"', async () => {
    cenario([
      { ...BASE, competencia: mesAtualSP(), monetizado_total: 238, dentes_usados: 120, dentes_restantes: 80, n_registros: 2 },
    ]);
    montar();
    expect((await screen.findByTestId('prime-multiplo')).textContent).toBe('Equivale a 2,0× a mensalidade contratada.');
    expect(screen.getByText(/^Este mês · /)).toBeTruthy();
    expect(screen.getByText('Mensalidade contratada')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/você pagou|\bpago\b|\bpagou\b/i);
  });

  it('com excedente: mostra os dentes faturados à parte e NÃO afirma múltiplo', async () => {
    cenario([
      { ...BASE, monetizado_total: 300, dentes_usados: 250, dentes_restantes: 0, dentes_excedentes: 50, n_registros: 3 },
    ]);
    montar();
    expect((await screen.findByTestId('prime-excedente')).textContent).toBe('50 dentes além da franquia (faturados à parte)');
    expect(screen.queryByTestId('prime-multiplo')).toBeNull();
  });

  it('suspensa: texto exato com o mês em que o extrato parou', async () => {
    cenario([{ ...BASE, status: 'suspensa', competencia: '2026-09-01' }], [{ ...CONTRATO, status: 'suspensa' }]);
    montar();
    expect((await screen.findByTestId('prime-congelado')).textContent).toBe(
      'Assinatura suspensa: o extrato vai até set/2026. Ao reativar, os meses da pausa voltam a aparecer no histórico.',
    );
    expect(screen.getByText(/^Último mês do extrato · /)).toBeTruthy();
  });

  it('mais de 60 linhas: avisa que há meses mais antigos', async () => {
    const linhas = Array.from({ length: 61 }, (_, i) => {
      const d = new Date(Date.UTC(2026, 11 - i, 1));
      return { ...BASE, competencia: d.toISOString().slice(0, 10) };
    });
    cenario(linhas);
    montar();
    expect(await screen.findByTestId('prime-truncado')).toBeTruthy();
  });
});
