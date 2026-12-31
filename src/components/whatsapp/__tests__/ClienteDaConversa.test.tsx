import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

type Resposta = { data: unknown; error: { message: string; code?: string } | null };
const h = vi.hoisted(() => ({
  rpc: vi.fn(), abrir: vi.fn(), sucesso: vi.fn(), erro: vi.fn(), track: vi.fn(), lente: false,
}));
vi.mock('@/integrations/supabase/client', () => ({ supabase: { rpc: h.rpc } }));
vi.mock('sonner', () => ({ toast: { success: h.sucesso, error: h.erro } }));
vi.mock('@/lib/analytics', () => ({ track: h.track }));
vi.mock('@/contexts/ImpersonationContext', () => ({ useImpersonation: () => ({ isImpersonating: h.lente }) }));

import { ClienteDaConversa } from '../ClienteDaConversa';

const linha = (id: string, extra: object = {}) => ({
  cliente_id: id, atual: false, pode_escolher: true, nome: `Cliente ${id}`,
  documento_tipo: 'CNPJ', documento_final: '0195', ultima_compra: '2026-12-01', ...extra,
});
let lista: Resposta;
let vinculo: Resposta;
let outras: Resposta;

function montar(clienteId: string | null) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(<QueryClientProvider client={qc}><ClienteDaConversa conversaId="conv1" clienteId={clienteId} onAbrirConversa={h.abrir} /></QueryClientProvider>);
}
const chamadasDeVinculo = () => h.rpc.mock.calls.filter(([n]) => n === 'whatsapp_conversa_vincular');
const confirmar = () => screen.getByRole('button', { name: 'Confirmar cliente' });

beforeEach(() => {
  vi.clearAllMocks();
  h.lente = false;
  lista = { data: [linha('a'), linha('b', { documento_tipo: 'CPF', documento_final: '8901', ultima_compra: null })], error: null };
  vinculo = { data: 'vinculado', error: null };
  outras = { data: [], error: null };
  h.rpc.mockImplementation((nome: string) => {
    if (nome === 'whatsapp_conversa_vincular') return Promise.resolve(vinculo);
    const resposta = nome === 'get_whatsapp_conversa_linha' ? () => outras : () => lista;
    const q = { order: () => q, range: async () => resposta() };
    return q;
  });
});

describe('ClienteDaConversa', () => {
  it('sem cliente: avisa, lista os cadastros do número e só liga depois de escolher e confirmar', async () => {
    montar(null);
    expect(screen.getByText(/Sem cliente: a proposta não sai/)).toBeInTheDocument();
    expect(h.rpc).not.toHaveBeenCalled(); // a leitura é pesada: só com o diálogo aberto
    fireEvent.click(screen.getByRole('button', { name: 'Escolher cliente' }));
    const b = await screen.findByRole('radio', { name: /Cliente b/ });
    expect(b).toHaveTextContent('CPF final 8901 · sem compra registrada');
    expect(screen.getByRole('radio', { name: /Cliente a/ })).toHaveTextContent('CNPJ final 0195 · última compra 01/12/2026');
    expect(confirmar()).toBeDisabled();
    fireEvent.click(b);
    expect(chamadasDeVinculo()).toHaveLength(0);
    fireEvent.click(confirmar());
    await waitFor(() => expect(h.sucesso).toHaveBeenCalledWith('Cliente ligado à conversa.'));
    expect(chamadasDeVinculo()).toEqual([['whatsapp_conversa_vincular', { p_conversa: 'conv1', p_cliente: 'b', p_cliente_esperado: null, p_candidatos_vistos: ['a', 'b'] }]]);
  });

  it('troca: manda o cliente que a tela mostrava como esperado', async () => {
    lista = { data: [linha('a', { atual: true }), linha('b')], error: null };
    vinculo = { data: 'vinculado_com_aceite', error: null };
    montar('a');
    fireEvent.click(screen.getByRole('button', { name: 'Ver ou trocar cliente' }));
    fireEvent.click(await screen.findByRole('radio', { name: /Cliente b/ }));
    fireEvent.click(confirmar());
    await waitFor(() => expect(h.sucesso).toHaveBeenCalledWith(expect.stringContaining('aceite de ofertas')));
    expect(chamadasDeVinculo()[0][1]).toMatchObject({ p_cliente: 'b', p_cliente_esperado: 'a' });
  });

  it('cliente de outra carteira aparece sem nome e não se escolhe', async () => {
    lista = { data: [linha('a'), linha('z', { pode_escolher: false, nome: null, documento_tipo: null, documento_final: null })], error: null };
    montar(null);
    fireEvent.click(screen.getByRole('button', { name: 'Escolher cliente' }));
    const z = await screen.findByRole('radio', { name: /Cliente de outra carteira/ });
    expect(z).toBeDisabled();
    fireEvent.click(z);
    expect(confirmar()).toBeDisabled();
  });

  it('falha ao buscar não vira "nenhum cadastro"', async () => {
    lista = { data: null, error: { message: 'timeout' } };
    montar(null);
    fireEvent.click(screen.getByRole('button', { name: 'Escolher cliente' }));
    expect(await screen.findByRole('alert')).toHaveTextContent('Não consegui buscar os cadastros');
    expect(screen.queryByText(/Nenhum cadastro tem este número/)).toBeNull();
    expect(confirmar()).toBeDisabled();
  });

  it.each([
    ['WV001', 'Outra pessoa mudou'], ['WV002', 'pediu para parar'], ['WV003', 'não está mais no cadastro'],
    ['WV004', 'cadastro novo neste número'], ['WV005', 'cliente de outra carteira'],
    ['42501', 'fora da sua carteira'], ['XX000', 'Não consegui ligar o cliente: boom'],
  ])('recusa %s: explica, relê a lista e exige escolher de novo', async (code, texto) => {
    vinculo = { data: null, error: { message: 'boom', code } };
    montar(null);
    fireEvent.click(screen.getByRole('button', { name: 'Escolher cliente' }));
    fireEvent.click(await screen.findByRole('radio', { name: /Cliente a/ }));
    fireEvent.click(confirmar());
    await waitFor(() => expect(h.erro).toHaveBeenCalledWith(expect.stringContaining(texto)));
    expect(h.sucesso).not.toHaveBeenCalled();
    await waitFor(() => expect(h.rpc.mock.calls.filter(([n]) => n === 'get_whatsapp_conversa_candidatos')).toHaveLength(2));
    expect(await screen.findByRole('radio', { name: /Cliente a/ })).not.toBeChecked();
    expect(confirmar()).toBeDisabled();
  });

  it('na lente "Ver como" o botão fica desligado', () => {
    h.lente = true;
    montar(null);
    expect(screen.getByRole('button', { name: 'Escolher cliente' })).toBeDisabled();
  });
});

describe('outra conversa do mesmo celular', () => {
  const outra = (situacao: string) => ({ data: [{ conversa_id: 'conv2', situacao }], error: null });

  it('avisa e leva à outra conversa quando a vendedora pode corrigir', async () => {
    outras = outra('corrigir');
    montar('a');
    expect(await screen.findByText(/escolha o mesmo cliente nela/)).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Abrir a outra conversa' }));
    expect(h.abrir).toHaveBeenCalledWith('conv2');
    expect(h.track).toHaveBeenCalledWith('whatsapp.outra_conversa_aberta', { situacao: 'corrigir' });
  });

  it('cliente de outra carteira: manda para a gestão', async () => {
    outras = outra('gestao');
    montar('a');
    expect(await screen.findByText(/peça à gestão/)).toBeInTheDocument();
  });

  it('na lente "Ver como" avisa sem mandar corrigir', async () => {
    h.lente = true;
    outras = outra('corrigir');
    montar('a');
    expect(await screen.findByText(/o envio automático fica parado/)).toBeInTheDocument();
    expect(screen.queryByText(/escolha o mesmo cliente/)).toBeNull();
  });

  it('fixo parecido com o celular: não manda igualar os clientes', async () => {
    outras = outra('outro_numero');
    montar('a');
    expect(await screen.findByText(/conferir os telefones do cadastro/)).toBeInTheDocument();
    expect(screen.queryByText(/escolha o mesmo cliente/)).toBeNull();
  });

  it('quem pediu para parar: não manda corrigir', async () => {
    outras = outra('parou');
    montar('a');
    expect(await screen.findByText(/a pessoa pediu para parar/)).toBeInTheDocument();
    expect(screen.queryByText(/escolha o mesmo cliente/)).toBeNull();
  });

  it.each([
    ['função ainda ausente no banco', { data: null, error: { message: 'nao existe', code: 'PGRST202' } }],
    ['resposta sem lista', { data: null, error: null }],
    ['situação que a tela não conhece', { data: [{ conversa_id: 'conv2', situacao: 'nova' }], error: null }],
  ])('%s: diz que não conferiu, nunca silêncio', async (_, resposta) => {
    outras = resposta;
    montar('a');
    expect(await screen.findByText(/Não consegui conferir se este celular/)).toBeInTheDocument();
  });

  it('sem outra conversa: nenhum aviso', async () => {
    montar('a');
    await waitFor(() => expect(h.rpc).toHaveBeenCalledWith('get_whatsapp_conversa_linha', { p_conversa: 'conv1' }));
    expect(screen.queryByRole('status')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('conversa sem cliente nem pergunta: o aviso dela já existe', () => {
    montar(null);
    expect(h.rpc).not.toHaveBeenCalledWith('get_whatsapp_conversa_linha', expect.anything());
  });
});
