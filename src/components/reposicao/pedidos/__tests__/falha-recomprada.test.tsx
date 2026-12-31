import { describe, it, expect, vi, beforeEach, type Mock } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

vi.mock('@/integrations/supabase/client', () => ({ supabase: { rpc: vi.fn(), from: vi.fn() } }));

import { supabase } from '@/integrations/supabase/client';
import { aprovadoSemDesfecho, lerRecompradas, textoRecomprado } from '../falha-recomprada';
import { acaoLinhaAtencao, interpretarRespostaDisparo, particionarAtencao } from '../shared';
import { rejeitarPedidos } from '../rejeitar-pedido';
import { PedidoRow } from '../PedidoRow';
import { AbaixoMinimoCard } from '../AbaixoMinimoCard';
import type { PedidoSugerido } from '../types';

const rpc = vi.mocked(supabase.rpc) as unknown as Mock<(...a: unknown[]) => unknown>;
const from = vi.mocked(supabase.from) as unknown as Mock<(...a: unknown[]) => unknown>;
const TRAVA = { pedido_id: 501, bloqueado: true, pedidos_novos: [777], skus: ['7614'] };
const LIVRE = { pedido_id: 501, bloqueado: false, pedidos_novos: [], skus: [] };
let recompra: { data: unknown; error: unknown };
let status: string;

beforeEach(() => {
  recompra = { data: [TRAVA], error: null };
  status = 'falha_envio';
  from.mockReset().mockImplementation(() => {
    const q: Record<string, unknown> = {};
    for (const m of ['select', 'order', 'range', 'eq']) q[m] = () => q;
    q.in = () => Promise.resolve({ data: [{ id: 501, status }], error: null });
    q.then = (ok: (r: unknown) => unknown) => Promise.resolve({ data: [], error: null }).then(ok);
    return q;
  });
  rpc.mockReset().mockImplementation((nome) => {
    if (nome === 'reposicao_falha_recomprada') {
      const pagina = { order: () => pagina, range: () => Promise.resolve(recompra) };
      return pagina;
    }
    if (nome === 'cancelar_pedido_sugerido') return Promise.resolve({ data: { status: 'ok' }, error: null });
    return Promise.resolve({ data: [], error: null });
  });
});

const ped = (p: Partial<PedidoSugerido> = {}) =>
  ({ id: 501, status: 'falha_envio', fornecedor_nome: 'FORN F', num_skus: 1, valor_total: 100, data_ciclo: '2026-12-01', ...p }) as unknown as PedidoSugerido;
const CLAIM = '2026-12-01T12:00:00Z';
const GATE = { resposta_canal: { gate: 'minimo_faturamento' } } as unknown as Partial<PedidoSugerido>;

describe('leitura da trava', () => {
  it('devolve só os travados', async () => {
    recompra.data = [TRAVA, { ...LIVRE, pedido_id: 502 }];
    expect(await lerRecompradas([501, 502])).toEqual({ 501: { pedidosNovos: [777], skus: ['7614'] } });
  });
  it('pedido ausente na resposta ou erro ⇒ lança, nunca "livre"', async () => {
    recompra = { data: [], error: null };
    await expect(lerRecompradas([501])).rejects.toThrow('não consegui conferir se o pedido #501');
    recompra = { data: null, error: new Error('rls') };
    await expect(lerRecompradas([501])).rejects.toMatchObject({
      message: expect.stringContaining('página 0 (0-999) falhou'),
      cause: expect.objectContaining({ message: 'rls' }),
    });
  });
  it('texto no singular e no plural', () => {
    expect(textoRecomprado({ pedidosNovos: [777] })).toBe('Já recomprado no pedido #777');
    expect(textoRecomprado({ pedidosNovos: [777, 778] })).toBe('Já recomprado nos pedidos #777, #778');
  });
});

describe('ação e resposta do disparo', () => {
  it('recomprado vence o disparo, o override do mínimo e a recusa definitiva', () => {
    const p = { status: 'falha_envio', status_envio_portal: 'nao_aplicavel' as const, resposta_canal: null };
    expect(acaoLinhaAtencao(p, true, true)).toBe('cancelar');
    expect(acaoLinhaAtencao({ ...p, resposta_canal: { gate: 'minimo_faturamento' } }, true, true)).toBe('cancelar');
    expect(acaoLinhaAtencao({ ...p, status_envio_portal: 'erro_nao_retentavel' }, true, true)).toBe('cancelar');
    expect(acaoLinhaAtencao(p, true, false)).toBe('disparar');
  });
  it('a recusa do servidor vira aviso com o pedido novo', () => {
    const r = interpretarRespostaDisparo({ disparados: 0, falhas: 0, recomprado_em_outro_pedido: 1, pedidos_novos: [777] }, 501);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('já recomprado no pedido #777');
  });
  it('com disparo sem desfecho, a linha confere no Omie em vez de cancelar', () => {
    const p = { status: 'falha_envio', status_envio_portal: 'nao_aplicavel' as const, resposta_canal: null, disparo_claim_em: CLAIM };
    expect(acaoLinhaAtencao(p, true, true)).toBe('conferir');
    expect(acaoLinhaAtencao({ ...p, status_envio_portal: 'erro_nao_retentavel' }, true, true)).toBe('conferir');
    expect(acaoLinhaAtencao(p, true, false)).toBe('disparar');
  });
  it('a conferência no Omie é aviso nos dois desfechos, e nenhum manda cancelar o que o banco recusa', () => {
    const base = { recompra_com_disparo_pendente: 1, pedidos_novos: [777] };
    const achou = interpretarRespostaDisparo({ ...base, disparados: 1 }, 501);
    expect(achou.tone).toBe('warning');
    expect(achou.message).toContain('registrado agora. Mas os itens também estão no pedido #777');
    const nao = interpretarRespostaDisparo({ ...base, disparados: 0, nao_disparados: 1 }, 501);
    expect(nao.tone).toBe('warning');
    expect(nao.message).toContain('procure AFI-501 no Omie');
    expect(nao.message).not.toMatch(/cancele/i);
  });
  it('v1.23: o Omie negou mas falta o prazo, ou a recompra sumiu: nenhum dos dois manda cancelar', () => {
    const prazo = interpretarRespostaDisparo({ recompra_com_disparo_pendente: 1, recompra_aguarda_prazo: 1, nao_disparados: 1 }, 501);
    expect(prazo).toMatchObject({ tone: 'info', message: expect.stringContaining('Confira de novo') });
    expect(prazo.message).toContain('ou o pedido mudou');
    const sumiu = interpretarRespostaDisparo({ consulta_sem_recompra: 1 }, 501);
    expect(sumiu).toMatchObject({ tone: 'info', message: expect.stringContaining('Nada foi enviado') });
  });
  it('v1.29: falha sem recompra, os quatro desfechos da conferência', () => {
    const lido = (r: Parameters<typeof interpretarRespostaDisparo>[0]) => interpretarRespostaDisparo(r, 501);
    expect(lido({ disparo_encerrado_sem_po: 1 })).toMatchObject({ tone: 'success', message: expect.stringContaining('Pode re-disparar') });
    expect(lido({ disparo_sem_desfecho: 1, nao_disparados: 1 })).toMatchObject({ tone: 'warning', message: expect.stringContaining('Procure AFI-501') });
    expect(lido({ disparo_sem_desfecho: 1, recompra_aguarda_prazo: 1, nao_disparados: 1 })).toMatchObject({ tone: 'info', message: expect.stringContaining('15 minutos') });
    expect(lido({ disparo_sem_desfecho: 1, recompra_liberacao_falhou: 1, nao_disparados: 1 })).toMatchObject({ tone: 'error', message: expect.stringContaining('liberar a compra') });
    expect(lido({ disparo_sem_desfecho: 1, disparados: 1 })).toMatchObject({ tone: 'success', message: expect.stringContaining('registrado no Omie') });
  });
  it('v1.24: erro ao liberar é erro, e não diz que o Omie deixou de responder', () => {
    const erro = interpretarRespostaDisparo({ recompra_com_disparo_pendente: 1, recompra_liberacao_falhou: 1, nao_disparados: 1 }, 501);
    expect(erro).toMatchObject({ tone: 'error', message: expect.stringContaining('deu erro ao liberar o cancelamento') });
    expect(erro.message).not.toMatch(/não confirmou|15 minutos/);
  });
});

describe('cancelar um pedido em falha', () => {
  const opts = { usuario: 'a@b.c', justificativa: 'x', via: 'falha_recomprada' as const };
  const cancelou = () => rpc.mock.calls.some(([n]) => n === 'cancelar_pedido_sugerido');
  it('cancela quando o banco confirma a recompra', async () => {
    expect((await rejeitarPedidos([ped()], opts)).rejeitados).toEqual([501]);
    expect(cancelou()).toBe(true);
  });
  it('não cancela se o banco não confirma, se a leitura falha ou se o status mudou', async () => {
    recompra = { data: [LIVRE], error: null };
    expect((await rejeitarPedidos([ped()], opts)).pulados).toHaveLength(1);
    recompra = { data: null, error: new Error('caiu') };
    expect((await rejeitarPedidos([ped()], opts)).falhas).toHaveLength(1);
    recompra = { data: [TRAVA], error: null };
    status = 'aprovado_aguardando_disparo';
    expect((await rejeitarPedidos([ped()], opts)).pulados).toHaveLength(1);
    expect(cancelou()).toBe(false);
  });
  it('a via individual segue recusando falha_envio', async () => {
    expect((await rejeitarPedidos([ped()], { ...opts, via: 'individual' })).pulados).toHaveLength(1);
    expect(cancelou()).toBe(false);
  });
});

describe('na tela', () => {
  const linha = (props: Partial<Parameters<typeof PedidoRow>[0]>) => {
    const onCancelar = vi.fn();
    render(
      <QueryClientProvider client={new QueryClient()}>
        <table><tbody>
          <PedidoRow p={ped()} onVerDetalhes={() => {}} onCancelar={onCancelar} onVerPortal={() => {}} onDisparar={() => {}}
            onDispararIgnorandoMinimo={() => {}} disparando={false} {...props} />
        </tbody></table>
      </QueryClientProvider>,
    );
    return onCancelar;
  };
  const R = { pedidosNovos: [777], skus: ['7614'] };

  it('recomprado: avisa, oferece Cancelar e esconde os dois disparos', () => {
    const onCancelar = linha({ recompra: R, p: ped(GATE) });
    expect(screen.getByText('Já recomprado no pedido #777')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /dispar/i })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar pedido' }));
    expect(onCancelar).toHaveBeenCalledTimes(1);
  });
  it('recomprado com disparo sem desfecho: Conferir no Omie, sem Cancelar nem Re-disparar', () => {
    const onDisparar = vi.fn();
    const onConferir = vi.fn();
    linha({ recompra: R, p: ped({ disparo_claim_em: CLAIM, status_envio_portal: 'erro_nao_retentavel' }), onDisparar, onConferir });
    expect(screen.queryByRole('button', { name: 'Cancelar pedido' })).toBeNull();
    expect(screen.queryByRole('button', { name: /dispar/i })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Conferir no Omie' }));
    expect(onConferir).toHaveBeenCalledTimes(1);
    expect(onDisparar).not.toHaveBeenCalled();
  });
  it('sem resposta do Omie e sem recompra: avisa e oferece Conferir e Re-disparar', () => {
    const onDisparar = vi.fn();
    const onConferir = vi.fn();
    linha({ p: ped({ disparo_claim_em: CLAIM }), onDisparar, onConferir });
    expect(screen.getByText('Sem resposta do Omie')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Conferir no Omie' }));
    expect(onConferir).toHaveBeenCalledTimes(1);
    expect(onDisparar).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: /Re-disparar/ }));
    expect(onDisparar).toHaveBeenCalledTimes(1);
  });
  it('barrado pelo mínimo mas com disparo sem resposta: fica na fila de atenção, não na lista recolhida', () => {
    const base = { status: 'falha_envio', status_envio_portal: null, resposta_canal: { gate: 'minimo_faturamento' } };
    const r = particionarAtencao([{ ...base, disparo_claim_em: CLAIM }, { ...base, disparo_claim_em: null }]);
    expect([r.vermelha.length, r.abaixoMinimo.length, r.vermelha[0].disparo_claim_em]).toEqual([1, 1, CLAIM]);
  });
  it('aprovado com disparo aberto há mais de 15 min é interrompido; há pouco, é run em andamento', () => {
    const agora = Date.parse('2026-12-30T12:00:00Z');
    const p = (min: number, status = 'aprovado_aguardando_disparo') => ({ status, disparo_claim_em: new Date(agora - min * 60_000).toISOString() });
    expect([p(16), p(14), p(16, 'disparado')].map((x) => aprovadoSemDesfecho(x, agora))).toEqual([true, false, false]);
    expect(aprovadoSemDesfecho({ status: 'aprovado_aguardando_disparo', disparo_claim_em: null }, agora)).toBe(false);
    // retomada agora há pouco de uma pendência antiga: vale a última tentativa
    expect(aprovadoSemDesfecho({ ...p(600), disparo_claim_ultimo_em: p(1).disparo_claim_em }, agora)).toBe(false);
  });
  it('com protocolo do portal: avisa, e a saída é só re-disparar', () => {
    linha({ p: ped({ disparo_claim_em: CLAIM, portal_protocolo: '123' }), onDisparar: vi.fn(), onConferir: vi.fn() });
    expect(screen.getByText('Sem resposta do Omie').closest('[title]')?.getAttribute('title')).toContain('O portal já tem este pedido');
    expect(screen.queryByRole('button', { name: 'Conferir no Omie' })).toBeNull();
    expect(screen.getByRole('button', { name: /Re-disparar/ })).toBeTruthy();
  });
  it('card do mínimo, com disparo sem desfecho: Conferir no lugar de Cancelar', () => {
    const onConferir = vi.fn();
    render(
      <AbaixoMinimoCard pedidos={[ped({ ...GATE, disparo_claim_em: CLAIM })]} podeOverride onDetalhes={() => {}} onOverride={() => {}}
        disparandoLinha={() => false} recompradas={{ 501: R }} onCancelar={() => {}} onConferir={onConferir} />,
    );
    fireEvent.click(screen.getByText(/Barrados pelo mínimo/));
    expect(screen.queryByRole('button', { name: 'Cancelar' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Conferir no Omie' }));
    expect(onConferir).toHaveBeenCalledTimes(1);
  });
  it('falha sem recompra: Re-disparar como sempre, sem Cancelar', () => {
    linha({});
    expect(screen.getByRole('button', { name: 'Re-disparar' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Cancelar pedido' })).toBeNull();
  });
  it('só leitura: avisa, sem Cancelar', () => {
    linha({ recompra: R, somenteLeitura: true });
    expect(screen.getByText('Já recomprado no pedido #777')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Cancelar pedido' })).toBeNull();
  });
  it('card do mínimo: o travado troca "Disparar mesmo assim" por Cancelar; o outro não muda', () => {
    const onCancelar = vi.fn();
    render(
      <AbaixoMinimoCard pedidos={[ped(GATE), ped({ ...GATE, id: 502 })]} podeOverride onDetalhes={() => {}} onOverride={() => {}}
        disparandoLinha={() => false} recompradas={{ 501: R }} onCancelar={onCancelar} />,
    );
    fireEvent.click(screen.getByText(/Barrados pelo mínimo/));
    expect(screen.getAllByRole('button', { name: /Disparar mesmo assim/ })).toHaveLength(1);
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar' }));
    expect(onCancelar.mock.calls[0][0].id).toBe(501);
  });
});
