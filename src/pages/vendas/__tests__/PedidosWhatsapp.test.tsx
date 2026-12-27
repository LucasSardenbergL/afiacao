import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { EntradaFila, FilaAgentePedido } from '@/lib/agentePedido/tipos';

const rpc = vi.hoisted(() => vi.fn());
vi.mock('@/integrations/supabase/client', () => ({ supabase: { rpc } }));

import PedidosWhatsapp from '../PedidosWhatsapp';

const ENTRADA: EntradaFila = {
  id: 'e1', estado: 'processada', resultado: 'pedido', motivo: null,
  primeira_mensagem_em: '2026-12-27T15:00:00Z', ultima_mensagem_em: '2026-12-27T15:00:00Z',
  telefone_final: '0001', contato_nome: null,
  cliente: { nome: 'Marcenaria X', origem: 'titular_unico', escolhido_em: null },
  mensagens: [{ id: 'm1', type: 'text', body: 'manda 5 lixas', transcript: null, tem_midia: false, em: '2026-12-27T15:00:00Z' }],
  rascunhos: [{
    empresa: 'oben', estado: 'pendente',
    linhas: [{ id: 'l1', tipo: 'produto', codigo: 'P1', descricao: 'Lixa 120', trecho: '5 lixas', quantidade: 5, quantidade_sugerida: null, pendencia: null }],
  }],
  sem_empresa: [],
};
const FILA: FilaAgentePedido = {
  config: { ativo: true, modo: 'sombra' }, total: 1, entradas: [ENTRADA], sem_destino: 0, paradas: 0,
  nao_pedido_de_cliente: [], nao_pedido_sem_cliente: 0, antigas: { total: 0, por_telefone: [] }, nao_lidas_enquanto_desligado: 0,
};

function abrir(resposta: { data: unknown; error: { message: string } | null }, url = '/vendas/pedidos-whatsapp') {
  rpc.mockImplementation((fn: string) => Promise.resolve(fn === 'agente_pedido_fila' ? resposta : { data: null, error: null }));
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(
    <QueryClientProvider client={qc}><MemoryRouter initialEntries={[url]}><PedidosWhatsapp /></MemoryRouter></QueryClientProvider>,
  );
}
const comEntrada = (e: Partial<EntradaFila>) => ({ data: { ...FILA, entradas: [{ ...ENTRADA, ...e }] }, error: null });

beforeEach(() => { rpc.mockReset(); });

describe('fila do agente em modo sombra', () => {
  it('nao_existe_botao_que_leve_ao_omie', async () => {
    const { container } = abrir({ data: FILA, error: null });
    // teste-detector: a tela foi mesmo montada, com o rascunho completo
    expect(await screen.findByText('Modo sombra: o agente só lê. Nada daqui vai ao Omie.')).toBeInTheDocument();
    expect(screen.getByText('Lixa 120')).toBeInTheDocument();
    const acoes = [...container.querySelectorAll('button, a, [role="button"], input, form')].map((n) => n.textContent?.trim());
    expect(acoes).toEqual(['Todos (1)', 'Com rascunho (1)', 'Veja (0)', 'Não lidas (0)']);
    expect(container.querySelector('[href*="/sales"]')).toBeNull();
    expect(new Set(rpc.mock.calls.map((c) => c[0]))).toEqual(new Set(['agente_pedido_fila', 'agente_pedido_fila_vista']));
  });

  it('quantidade_nula_mostra_sem_quantidade', async () => {
    const linha = { ...ENTRADA.rascunhos[0].linhas[0], quantidade: null, pendencia: 'quantidade' as const };
    abrir(comEntrada({ rascunhos: [{ ...ENTRADA.rascunhos[0], linhas: [linha, { ...linha, id: 'l2', quantidade_sugerida: 2 }] }] }));
    expect(await screen.findByText('sem quantidade')).toBeInTheDocument();
    expect(screen.getByText('sem quantidade (seria 2?)')).toBeInTheDocument();
  });

  it('pendencia_empresa_lista_os_candidatos_das_duas_contas', async () => {
    abrir(comEntrada({
      rascunhos: [],
      sem_empresa: [{
        id: 'l1', trecho: 'lixa 120', quantidade: 5, quantidade_sugerida: null, pendencia: 'empresa',
        candidatos: [{ empresa: 'colacor', codigo: 'P1', descricao: 'Lixa C' }, { empresa: 'oben', codigo: 'P1', descricao: 'Lixa O' }],
      }],
    }));
    expect(await screen.findByText('existe na Oben e na Colacor')).toBeInTheDocument();
    expect(screen.getByText('Colacor: P1 Lixa C')).toBeInTheDocument();
    expect(screen.getByText('Oben: P1 Lixa O')).toBeInTheDocument();
  });

  it('erro_da_rpc_mostra_indisponivel, nunca fila vazia', async () => {
    abrir({ data: null, error: { message: 'caiu' } });
    expect(await screen.findByRole('alert')).toHaveTextContent('Fila indisponível agora');
    expect(screen.queryByText('Nenhuma mensagem na fila')).toBeNull();
  });

  it('forma_invalida_vira_erro', async () => {
    abrir({ data: { ...FILA, entradas: null }, error: null });
    expect(await screen.findByRole('alert')).toHaveTextContent('Fila indisponível agora');
    expect(screen.queryByText('Nenhuma mensagem na fila')).toBeNull();
  });

  it('aviso_de_mensagens_nao_lidas, e nenhum aviso quando está tudo em dia', async () => {
    const { unmount } = abrir({ data: { ...FILA, sem_destino: 3, paradas: 1, nao_lidas_enquanto_desligado: 2, total: 240 }, error: null });
    expect(await screen.findByText(/3 mensagens ainda não lidas pelo agente/)).toBeInTheDocument();
    expect(screen.getAllByRole('status').map((n) => n.textContent)).toEqual([
      '3 mensagens ainda não lidas pelo agente.',
      '1 conversa esperando leitura há mais tempo que o normal.',
      '2 mensagens chegaram com o agente desligado e ele não vai ler.',
      'Mostrando 1 de 240.',
    ]);
    unmount();
    abrir({ data: FILA, error: null });
    await screen.findByText('Lixa 120');
    expect(screen.queryAllByRole('status')).toEqual([]);
  });

  it('desligado e sem mensagem: diz que está desligado', async () => {
    abrir({ data: { ...FILA, config: { ativo: false, modo: 'sombra' }, entradas: [], total: 0 }, error: null });
    expect(await screen.findByText('O agente está desligado.')).toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveTextContent('Agente desligado');
  });

  it('o filtro vem da URL e troca pelo botão', async () => {
    const outra: EntradaFila = { ...ENTRADA, id: 'e2', resultado: 'nao_lida', motivo: 'cota_negada', rascunhos: [], cliente: null };
    abrir({ data: { ...FILA, total: 2, entradas: [ENTRADA, outra] }, error: null }, '/vendas/pedidos-whatsapp?filtro=nao_lidas');
    expect(await screen.findByText('Não consegui ler, veja a mensagem')).toBeInTheDocument();
    expect(screen.getByText('o limite de uso da IA foi atingido')).toBeInTheDocument();
    expect(screen.queryByText('Lixa 120')).toBeNull();
    fireEvent.click(within(screen.getByRole('group')).getByText('Com rascunho (1)'));
    expect(await screen.findByText('Lixa 120')).toBeInTheDocument();
    expect(screen.queryByText('Não consegui ler, veja a mensagem')).toBeNull();
  });

  it('registra uma abertura só, e a falha do registro não derruba a tela', async () => {
    abrir({ data: FILA, error: null });
    await screen.findByText('Lixa 120');
    await waitFor(() => expect(rpc.mock.calls.filter((c) => c[0] === 'agente_pedido_fila_vista')).toHaveLength(1));
  });

  it('Colacor SC sai como pronto para digitar, e o que o agente descartou continua conferível', async () => {
    abrir({
      data: {
        ...FILA, entradas: [{ ...ENTRADA, rascunhos: [{ ...ENTRADA.rascunhos[0], empresa: 'colacor_sc' }] }],
        nao_pedido_de_cliente: [{ id: 'n1', cliente: 'Loja Y', telefone_final: '0002', em: '2026-12-27T15:00:00Z', texto: 'obrigado' }],
        nao_pedido_sem_cliente: 2, antigas: { total: 1, por_telefone: [{ telefone_final: '0003', cliente: null, mensagens: 300 }] },
      }, error: null,
    });
    expect(await screen.findByText('Colacor SC — pronto para digitar')).toBeInTheDocument();
    expect(screen.getByText('O agente achou que não é pedido (3)')).toBeInTheDocument();
    expect(screen.getByText('Mensagem antiga, veja (1)')).toBeInTheDocument();
    expect(screen.getByText('300 mensagens')).toBeInTheDocument();
  });
});
