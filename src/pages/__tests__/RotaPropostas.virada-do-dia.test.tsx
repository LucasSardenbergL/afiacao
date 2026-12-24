import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, fireEvent, render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

/**
 * Guard — a proposta montada na véspera não pode sair no dia da entrega dizendo "amanhã".
 *
 * O dia de trabalho era congelado no 1º render (`useMemo([])`) e o clique só conferia a idade da cotação
 * (10 min): cotada às 23h58 e enviada às 00h02, a mensagem dizia "amanhã (22/12)" no próprio dia 22.
 * O banco também recusa (migration 20261222180000); aqui a revisão velha nem chega a ser enviada.
 */

const VESPERA = new Date('2026-12-22T02:58:00Z'); // 21/12 23:58 em SP
const VIROU = new Date('2026-12-22T03:02:00Z'); // 22/12 00:02 em SP

const enviarProposta = vi.hoisted(() => vi.fn());
const diasPedidos = vi.hoisted(() => [] as string[]);
const warning = vi.hoisted(() => vi.fn());
const erro = vi.hoisted(() => vi.fn());

const envios = vi.hoisted(() => ({ data: [] as unknown[] | null, error: null as unknown }));

const agenda = vi.hoisted(() => ({ semEntregaAmanha: false }));
const feriado = vi.hoisted(() => ({ data: null as unknown, error: null as unknown }));

const CORPO = 'Olá, {{1}}! Entrega de {{2}}: {{3}}.';

function resposta(table: string): unknown {
  if (table === 'whatsapp_template_sends') return envios;
  if (table === 'sales_orders') {
    return {
      data: [
        { id: 'p1', account: 'oben', order_date_kpi: '2026-11-11', created_at: '2026-11-11T12:00:00Z', status: 'faturado' },
        { id: 'p2', account: 'oben', order_date_kpi: '2026-12-11', created_at: '2026-12-11T12:00:00Z', status: 'faturado' },
      ],
      error: null,
    };
  }
  if (table === 'order_items') {
    return {
      data: ['p1', 'p2'].map((pedido) => ({ omie_codigo_produto: 111, quantity: 2, unit_price: 10, sales_order_id: pedido })),
      error: null,
    };
  }
  if (table === 'omie_products') return { data: [{ omie_codigo_produto: 111, descricao: 'Lixa 120', ativo: true }], error: null };
  if (table === 'profiles') return { data: [{ user_id: 'c1', name: 'Cliente Um' }], error: null };
  return { data: [], error: null };
}

function unica(table: string): unknown {
  if (table === 'whatsapp_templates') return { data: { corpo_referencia: CORPO, ativo: true }, error: null };
  if (table === 'route_calendar_override') return feriado;
  if (table === 'profiles') return { data: { user_id: 'c1', name: 'Cliente Um' }, error: null };
  return { data: null, error: null };
}

function chain(table: string): unknown {
  const c: Record<string, unknown> = {};
  for (const m of ['select', 'eq', 'gte', 'lte', 'is', 'not', 'in', 'order', 'range', 'limit', 'like']) c[m] = () => c;
  c.maybeSingle = () => ({ then: (resolve: (v: unknown) => void) => resolve(unica(table)) });
  c.then = (resolve: (v: unknown) => void) => resolve(resposta(table));
  return c;
}

function rpc(nome: string, a: { p_objeto_ids?: string[] }) {
  if (nome === 'get_whatsapp_proposta_cotacao') {
    return Promise.resolve({
      data: [{ omie_codigo_produto: 111, product_id: 'prod-1', codigo: 'LX120', descricao: 'Lixa 120', unidade: 'UN', ativo: true,
        estoque: 100, preco: 10, fonte_preco: 'praticado' }],
      error: null,
    });
  }
  return Promise.resolve({
    data: (a.p_objeto_ids ?? []).map((id) => ({ objeto_id: id, customer_user_id: id, via_excecao: false, document: null,
      cnpj: null, phone: null, email: null, enderecos: [] })),
    error: null,
  });
}

vi.mock('@/integrations/supabase/client', () => ({ supabase: { from: (t: string) => chain(t), rpc } }));
vi.mock('@/services/whatsappProposta', () => ({
  enviarProposta, TEMPLATE_PROPOSTA: 'colacor_proposta_recompra', dedupeKeyProposta: (c: string, d: string) => `proposta:${c}:${d}`,
}));
vi.mock('@/queries/useRouteContactList', () => ({
  useRouteContactList: (dia: string) => {
    diasPedidos.push(dia);
    return {
      data: {
        whatsappQueue: [{ customerUserId: 'c1', name: 'Cliente Um', phone: '+5537999990000', cityKey: { city: 'Divinópolis' }, valorDaLigacao: 1000 }],
        callQueue: [], resolvidosQueue: [], excluidos: [], routeDate: null, cidades: [], dailyOnly: true, ...agenda,
      },
      isLoading: false,
    };
  },
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 'u1' } }) }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: false }) }));
vi.mock('@/lib/analytics', () => ({ track: vi.fn(), captureException: vi.fn() }));
vi.mock('sonner', () => ({ toast: { error: erro, success: vi.fn(), warning, message: vi.fn() } }));

import RotaPropostas from '../RotaPropostas';

const COTAR = { name: /Cotar & revisar envio/ };
const ENVIAR = { name: /Enviar via WhatsApp/ };

async function cotarNaVespera() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(<QueryClientProvider client={qc}><RotaPropostas /></QueryClientProvider>);
  fireEvent.click(screen.getByText('Cliente Um'));
  fireEvent.click(await screen.findByRole('button', COTAR));
  const botao = await screen.findByRole('button', ENVIAR);
  expect(screen.getByText(/Entrega de amanhã \(22\/12\)/)).toBeTruthy();
  return botao;
}

describe('RotaPropostas — a virada do dia invalida a proposta montada', () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(VESPERA);
    enviarProposta.mockReset().mockResolvedValue({ ok: true, conversationId: 'cv', jaEnviada: false, orcamentoId: 'o', orcamentoErro: null });
    warning.mockReset();
    erro.mockReset();
    Object.assign(envios, { data: [], error: null });
    diasPedidos.length = 0;
    agenda.semEntregaAmanha = false;
    Object.assign(feriado, { data: null, error: null });
  });
  afterEach(() => { vi.useRealTimers(); });

  it('controle: enviada ainda na véspera ⇒ sai com "amanhã (22/12)"', async () => {
    const botao = await cotarNaVespera();
    await act(async () => { fireEvent.click(botao); });
    expect(enviarProposta).toHaveBeenCalledTimes(1);
    expect(enviarProposta.mock.calls[0][0].prazo).toEqual({ iso: '2026-12-22', label: 'amanhã (22/12)' });
  });

  it.each([
    ['edge', 'o WhatsApp recusou', erro, 'Envio recusado: o WhatsApp recusou'],
    ['ja_enviada_sem_registro', 'a proposta já foi enviada', warning, 'a proposta já foi enviada'],
    ['incerto', 'a proposta pode ter saído', warning, 'Envio sem confirmação: a proposta pode ter saído'],
  ])('falha com motivo "%s" ⇒ o aviso só diz "recusado" quando é recusa', async (motivo, detalhe, canal, texto) => {
    enviarProposta.mockResolvedValue({ ok: false, motivo, detalhe });
    const botao = await cotarNaVespera();
    await act(async () => { fireEvent.click(botao); });
    expect(canal.mock.calls).toEqual([[texto]]);
    expect(erro.mock.calls.length + warning.mock.calls.length).toBe(1);
  });

  it('cliente que recebeu proposta de outra rota há 4 dias ⇒ a revisão avisa, e a vendedora ainda decide', async () => {
    envios.data = [{ dedupe_key: 'proposta:c1:2026-12-18', status: 'sent', retry_seguro: null, created_at: '2026-12-17T15:00:00Z', reservado_em: null }];
    const botao = await cotarNaVespera();
    expect(screen.getByText(/já recebeu uma proposta em 17\/12/)).toBeTruthy();
    expect((botao as HTMLButtonElement).disabled).toBe(false);
  });

  it('amanhã é feriado sem entrega ⇒ nem as diárias aparecem para proposta, e a tela diz por quê', () => {
    agenda.semEntregaAmanha = true;
    render(<QueryClientProvider client={new QueryClient()}><RotaPropostas /></QueryClientProvider>);
    expect(screen.queryByText('Cliente Um')).toBeNull();
    expect(screen.getByText(/Propostas pausadas: amanhã não há entrega/)).toBeTruthy();
    expect(screen.queryByText(/amanhã \(22\/12\)/)).toBeNull();
  });

  it('o dia sem entrega foi cadastrado com a tela já aberta ⇒ o clique não envia e diz por quê', async () => {
    const botao = await cotarNaVespera();
    feriado.data = { cancela_rota: true };
    await act(async () => { fireEvent.click(botao); });
    expect(enviarProposta).not.toHaveBeenCalled();
    expect(warning.mock.calls[0]?.[0]).toContain('Não há mais entrega amanhã (22/12)');
    expect(screen.queryByRole('button', ENVIAR)).toBeNull();
  });

  it('não conseguiu conferir o calendário ⇒ não envia', async () => {
    const botao = await cotarNaVespera();
    feriado.error = { message: 'timeout' };
    await act(async () => { fireEvent.click(botao); });
    expect(enviarProposta).not.toHaveBeenCalled();
    expect(erro.mock.calls[0]?.[0]).toContain('Envio não realizado');
  });

  it('envio incerto ⇒ aviso que fica na tela e botão bloqueado, mesmo depois de recotar', async () => {
    enviarProposta.mockResolvedValue({ ok: false, motivo: 'incerto', detalhe: 'a proposta pode ter saído' });
    const botao = await cotarNaVespera();
    await act(async () => { fireEvent.click(botao); });
    expect(screen.getByRole('status').textContent).toContain('a proposta pode ter saído');
    expect(screen.queryByRole('button', ENVIAR)).toBeNull();
    expect((screen.getByRole('button', { name: 'Sem confirmação' }) as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { fireEvent.click(screen.getByRole('button', COTAR)); });
    expect((screen.getByRole('button', { name: 'Sem confirmação' }) as HTMLButtonElement).disabled).toBe(true);
    expect(enviarProposta).toHaveBeenCalledTimes(1);
  });

  it.each([
    ['failed', false, true],
    ['failed', true, false],
    ['sent', false, false],
  ])('depois de recarregar: envio desta rota %s (retry_seguro %s) ⇒ bloqueado: %s', async (status, retry_seguro, bloqueado) => {
    envios.data = [{ dedupe_key: 'proposta:c1:2026-12-22', status, retry_seguro, created_at: '2026-12-22T02:00:00Z', reservado_em: null }] as never;
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(<QueryClientProvider client={qc}><RotaPropostas /></QueryClientProvider>);
    fireEvent.click(screen.getByText('Cliente Um'));
    fireEvent.click(await screen.findByRole('button', COTAR));
    await screen.findByText(/Entrega de amanhã \(22\/12\)/);
    expect(!!screen.queryByRole('button', { name: 'Sem confirmação' })).toBe(bloqueado);
    expect(!!screen.queryByRole('button', ENVIAR)).toBe(!bloqueado);
  });

  it('controle: sem proposta recente ⇒ nenhum aviso', async () => {
    await cotarNaVespera();
    expect(screen.queryByText(/proposta em \d/)).toBeNull();
  });

  it('não conseguiu ler os envios anteriores ⇒ não cota calado: diz que falhou', async () => {
    Object.assign(envios, { data: null, error: { message: 'timeout' } });
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(<QueryClientProvider client={qc}><RotaPropostas /></QueryClientProvider>);
    fireEvent.click(screen.getByText('Cliente Um'));
    const cotar = await screen.findByRole('button', COTAR);
    await act(async () => { fireEvent.click(cotar); });
    expect(erro.mock.calls[0]?.[0]).toContain('Recotação falhou');
    expect(screen.queryByRole('button', ENVIAR)).toBeNull();
  });

  it('clique depois da meia-noite, antes de a tela perceber ⇒ nada é enviado e a revisão some', async () => {
    const botao = await cotarNaVespera();
    vi.setSystemTime(VIROU); // 4 min: a trava dos 10 min NÃO pega
    await act(async () => { fireEvent.click(botao); });
    expect(enviarProposta).not.toHaveBeenCalled();
    expect(warning.mock.calls[0][0]).toContain('O dia virou desde a cotação');
    expect(screen.queryByRole('button', ENVIAR)).toBeNull();
  });

  it('recotar com a tela ainda no dia anterior ⇒ não monta revisão com o prazo de ontem; quando a tela percebe, cota', async () => {
    const botao = await cotarNaVespera();
    vi.setSystemTime(VIROU);
    await act(async () => { fireEvent.click(botao); });
    warning.mockReset();
    await act(async () => { fireEvent.click(screen.getByRole('button', COTAR)); });
    expect(warning.mock.calls[0][0]).toContain('esta tela ainda está no dia anterior');
    expect(screen.queryByRole('button', ENVIAR)).toBeNull();

    await act(async () => { window.dispatchEvent(new Event('focus')); });
    fireEvent.click(screen.getByText('Cliente Um')); // a linha remonta fechada no dia novo
    fireEvent.click(await screen.findByRole('button', COTAR));
    await screen.findByRole('button', ENVIAR);
    expect(screen.getByText(/Entrega de amanhã \(23\/12\)/)).toBeTruthy();
  });

  it('a aba volta a ficar visível no dia novo ⇒ pede a rota do dia novo e descarta a revisão', async () => {
    await cotarNaVespera();
    expect(new Set(diasPedidos)).toEqual(new Set(['2026-12-21']));
    vi.setSystemTime(VIROU);
    await act(async () => { document.dispatchEvent(new Event('visibilitychange')); });
    expect(diasPedidos.at(-1)).toBe('2026-12-22');
    expect(screen.queryByRole('button', ENVIAR)).toBeNull();
    expect(screen.getByText(/entrega amanhã \(23\/12\)/)).toBeTruthy();
  });
});
