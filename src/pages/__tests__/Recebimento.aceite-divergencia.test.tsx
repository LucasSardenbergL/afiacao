import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';

/** Aceite de divergência na tela: a página roda de verdade; só o `supabase` e o papel são mockados. */
const h = vi.hoisted(() => ({ isMaster: true, linhas: [] as unknown[], invoke: vi.fn(), sucesso: vi.fn(), track: vi.fn() }));

vi.mock('@/integrations/supabase/client', () => {
  const canal = { on: () => canal, subscribe: () => canal };
  const dados: Record<string, () => unknown[]> = {
    warehouses: () => [{ id: 'wh-1', code: 'OB', name: 'Oben', is_active: true }],
    nfe_recebimentos: () => h.linhas,
  };
  const de = (t: string) => {
    const r = () => Promise.resolve({ data: dados[t]?.() ?? [], error: null });
    const c: Record<string, unknown> = { range: r, maybeSingle: r, single: r, then: (a: never, b: never) => r().then(a, b) };
    for (const m of ['select', 'eq', 'neq', 'in', 'order', 'or', 'gte', 'lt', 'limit', 'is', 'not']) c[m] = () => c;
    return c;
  };
  return { supabase: {
    from: de, rpc: () => Promise.resolve({ data: null, error: null }), channel: () => canal, removeChannel: () => undefined,
    auth: { getSession: () => Promise.resolve({ data: { session: { access_token: 't' } } }) }, functions: { invoke: h.invoke },
  } };
});
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isMaster: h.isMaster }) }));
vi.mock('@/lib/analytics', () => ({ track: h.track }));
vi.mock('sonner', () => ({ toast: { success: h.sucesso, error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));

import Recebimento from '../Recebimento';

const IMP = 'a'.repeat(64);
const NOVA = 'b'.repeat(64);
const JUST = 'Conferido com o fornecedor: chegaram 2 baldes';
const nf = (status: string, extra: Record<string, unknown> = {}) => ({
  id: 'n1', numero_nfe: '000512', serie_nfe: '1', razao_social_emitente: 'Fornecedor', cnpj_emitente: '1', chave_acesso: '4'.repeat(44), data_emissao: '2026-12-10',
  valor_total: 10, status, omie_id_receb: 9, warehouse_id: 'wh-1', efetivacao_erro: null, divergencia_aceita_em: null, nfe_recebimento_itens: [], cte_associados: [], ...extra,
});
const oferta = (impressao: string, qtd: number, semDesfecho = false) => ({
  impressao, impressao_versao: 1, concluir_sem_desfecho: semDesfecho,
  itens: [{ nSequencia: 1,
    pedido: { nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: 'UN', unidade_nfe: 'L', quantidade_nfe: 54, codigo_local_estoque: 12 },
    lido: { nIdProduto: 501, nQtdeRecebida: qtd, cUnidadeEstoque: 'UN', cUnidadeNfe: 'L', nQtdeNFe: 54, codigoLocalEstoque: 12, cNaoGerarMovEstoque: 'N' } }],
});
const erroHttp = (corpo: unknown) => ({ data: null, error: { message: 'non-2xx', context: new Response(JSON.stringify(corpo), { status: 502 }) } });
const parcial = (semDesfecho = false) => erroHttp({ success: false, modo: 'efetivacao_parcial', divergencias: ['seq 1'], aceite: oferta(IMP, 2, semDesfecho) });

function montar() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } })}>
      <MemoryRouter><Recebimento /></MemoryRouter>
    </QueryClientProvider>,
  );
}
async function abrirDialogo() {
  montar();
  fireEvent.click(await screen.findByRole('button', { name: 'Reprocessar' }));
  await screen.findByRole('dialog');
}
const botao = () => screen.getByRole('button', { name: 'Aceitar divergência' }) as HTMLButtonElement;
const escrever = (t: string) => fireEvent.change(screen.getByLabelText('Justificativa'), { target: { value: t } });

beforeEach(() => {
  h.isMaster = true; h.linhas = [nf('efetivacao_parcial')];
  h.invoke.mockReset(); h.sucesso.mockReset(); h.track.mockReset();
});

describe('Recebimento — aceite de divergência', () => {
  it('master vê pedido × recebido, justifica e aceita exatamente o que viu', async () => {
    h.invoke.mockResolvedValueOnce(parcial());
    await abrirDialogo();
    expect(screen.getByTestId('item-aceite').textContent).toBe('13 UN2 UNquantidade recebida');
    expect(screen.queryByRole('alert')).toBeNull();
    expect(botao().disabled).toBe(true);
    escrever('   curta      ');
    expect(botao().disabled).toBe(true);
    escrever(JUST);
    h.invoke.mockResolvedValueOnce({ data: { success: true, modo: 'divergencia_aceita' }, error: null });
    fireEvent.click(botao());
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(h.invoke.mock.calls[1][1].body).toEqual({ nfe_recebimento_id: 'n1', acao: 'aceitar_divergencia', justificativa: JUST, impressao: IMP });
    expect(h.sucesso).toHaveBeenCalledWith('Divergência aceita e registrada.');
    expect(h.track).toHaveBeenCalledWith('recebimento.aceitar_divergencia', { resultado: 'divergencia_aceita' });
  });
  it('conclusão sem resposta → avisa para conferir se há uma só entrada', async () => {
    h.invoke.mockResolvedValueOnce(parcial(true));
    await abrirDialogo();
    expect(screen.getByRole('alert').textContent).toContain('uma só entrada');
  });
  it('quem não é master vê a comparação, sem poder aceitar', async () => {
    h.isMaster = false;
    h.invoke.mockResolvedValueOnce(parcial());
    await abrirDialogo();
    expect(screen.getByTestId('item-aceite')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Aceitar divergência' })).toBeNull();
    expect(screen.queryByLabelText('Justificativa')).toBeNull();
  });
  it('trégua do Omie não fecha o diálogo nem perde a justificativa', async () => {
    h.invoke.mockResolvedValueOnce(parcial());
    await abrirDialogo();
    escrever(JUST);
    h.invoke.mockResolvedValueOnce(erroHttp({ success: false, modo: 'throttle', erro: 'Omie em trégua' }));
    fireEvent.click(botao());
    expect((await screen.findByRole('status')).textContent).toBe('Omie em trégua');
    expect((screen.getByLabelText('Justificativa') as HTMLTextAreaElement).value).toBe(JUST);
    expect(h.sucesso).not.toHaveBeenCalled();
  });
  it('números mudaram → mostra os novos, exige nova justificativa, e o aceite é deles', async () => {
    h.invoke.mockResolvedValueOnce(parcial());
    await abrirDialogo();
    escrever(JUST);
    h.invoke.mockResolvedValueOnce(erroHttp({ success: false, modo: 'divergencia_mudou', erro: 'mudou', aceite: oferta(NOVA, 1) }));
    fireEvent.click(botao());
    await waitFor(() => expect(screen.getByTestId('item-aceite').textContent).toContain('1 UN'));
    expect((screen.getByLabelText('Justificativa') as HTMLTextAreaElement).value).toBe('');
    expect(botao().disabled).toBe(true);
    escrever(JUST);
    h.invoke.mockResolvedValueOnce({ data: { success: true, modo: 'reconciliado' }, error: null });
    fireEvent.click(botao());
    await waitFor(() => expect(h.sucesso).toHaveBeenCalledWith('O Omie agora bate com o pedido: NF-e reconciliada, sem aceite.'));
    expect(h.invoke.mock.calls[2][1].body.impressao).toBe(NOVA);
  });
  it('selo: efetivada com aceite ≠ efetivada', async () => {
    h.linhas = [nf('efetivado', { divergencia_aceita_em: '2026-12-22T12:00:00Z' }), { ...nf('efetivado'), id: 'n2' }];
    montar();
    expect(await screen.findByText('Efetivado com divergência')).toBeTruthy();
    expect(screen.getAllByText('Efetivado')).toHaveLength(1);
  });
  it.each([['objeto', { leitura_incompleta: true }], ['lista', [{ leitura_incompleta: true }]]])('selo: leitura incompleta diz que a conferência não foi completa (%s)', async (_n, registro) => {
    h.linhas = [nf('efetivado', { divergencia_aceita_em: '2026-12-24T12:00:00Z', nfe_divergencia_aceita: registro })];
    montar();
    expect(await screen.findByText('Efetivado sem conferência completa')).toBeTruthy();
  });
});

const daquiA = (min: number) => new Date(Date.now() + min * 60_000).toISOString();
describe('Recebimento — leitura incompleta', () => {
  const incompleta = (liberado_em: string | null) => {
    const o = oferta(IMP, 3);
    return erroHttp({ success: false, modo: 'efetivacao_parcial', divergencias: ['x'], aceite: {
      ...o, impressao_versao: 2, incompleta: { avisos: ['seq 1: local de estoque ausente'], liberado_em },
      itens: [{ ...o.itens[0], lido: { ...o.itens[0].lido, codigoLocalEstoque: null } }] } });
  };
  const aceitar = () => screen.getByRole('button', { name: 'Aceitar sem conferência completa' }) as HTMLButtonElement;
  it('mostra o que faltou, exige a ciência e a envia', async () => {
    h.invoke.mockResolvedValueOnce(incompleta(daquiA(-1)));
    await abrirDialogo();
    expect(screen.getByTestId('item-aceite').textContent).toContain('o Omie não informou o local de estoque');
    expect(screen.queryByTestId('espera-saida')).toBeNull();
    escrever(JUST);
    expect(aceitar().disabled).toBe(true);
    fireEvent.click(screen.getByRole('checkbox'));
    h.invoke.mockResolvedValueOnce({ data: { success: true, modo: 'divergencia_aceita' }, error: null });
    fireEvent.click(aceitar());
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(h.invoke.mock.calls[1][1].body).toEqual({ nfe_recebimento_id: 'n1', acao: 'aceitar_divergencia', justificativa: JUST, impressao: IMP, ciente_incompleta: true });
  });
  it('item que falta numa lista legível "não consta"; "ilegível" só quando nenhum item casa', async () => {
    const com = (itens: unknown[]) => erroHttp({ success: false, modo: 'efetivacao_parcial', aceite: { ...oferta(IMP, 3), incompleta: { avisos: [], liberado_em: null }, itens } });
    const [i1] = oferta(IMP, 3).itens;
    const semLido = { ...i1, nSequencia: 2, lido: null };
    h.invoke.mockResolvedValueOnce(com([{ ...i1, lido: { ...i1.lido, codigoLocalEstoque: null } }, semLido]));
    await abrirDialogo();
    expect(screen.getAllByTestId('item-aceite')[1].textContent).toContain('não consta no Omie');
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar' }));
    h.invoke.mockResolvedValueOnce(com([semLido]));
    fireEvent.click(await screen.findByRole('button', { name: 'Reprocessar' }));
    expect((await screen.findByTestId('item-aceite')).textContent).toContain('forma legível');
  });
  it('antes de 1 hora diz quando libera, sem travar o botão pelo relógio do aparelho', async () => {
    h.invoke.mockResolvedValueOnce(incompleta(daquiA(30)));
    await abrirDialogo();
    escrever(JUST);
    fireEvent.click(screen.getByRole('checkbox'));
    expect(aceitar().disabled).toBe(false);
    expect(screen.getByTestId('espera-saida').textContent).toContain('Libera em');
  });
});

describe('Recebimento — NF cancelada no Omie', () => {
  const cancelada = (e: Record<string, unknown> = {}) => erroHttp({ success: false, modo: 'cancelada', erro: 'NF cancelada no Omie — nada foi enviado',
    encerramento: { liberado_em: daquiA(-1), recebida_no_omie: false, concluir_enviado: false, ...e } });
  const encerrar = () => screen.getByRole('button', { name: 'Encerrar NF cancelada' }) as HTMLButtonElement;
  it('master justifica e encerra', async () => {
    h.invoke.mockResolvedValueOnce(cancelada());
    await abrirDialogo();
    expect(screen.queryByRole('alert')).toBeNull();
    expect(encerrar().disabled).toBe(true);
    escrever(JUST);
    h.invoke.mockResolvedValueOnce({ data: { success: true, modo: 'cancelada_encerrada' }, error: null });
    fireEvent.click(encerrar());
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(h.invoke.mock.calls[1][1].body).toEqual({ nfe_recebimento_id: 'n1', acao: 'encerrar_cancelada', justificativa: JUST });
    expect(h.sucesso).toHaveBeenCalledWith('NF-e cancelada encerrada: saiu do recebimento.');
    expect(h.track).toHaveBeenCalledWith('recebimento.encerrar_cancelada', { resultado: 'encerrada' });
  });
  it('já tinha sido recebida no Omie → manda conferir o estorno', async () => {
    h.invoke.mockResolvedValueOnce(cancelada({ recebida_no_omie: true }));
    await abrirDialogo();
    expect(screen.getByRole('alert').textContent).toContain('estornado');
  });
  it('antes de 1 hora avisa e deixa tentar: quem decide é o banco', async () => {
    h.invoke.mockResolvedValueOnce(cancelada({ liberado_em: daquiA(30) }));
    await abrirDialogo();
    escrever(JUST);
    expect(encerrar().disabled).toBe(false);
  });
  it('sem horário conhecido, a recusa do banco aparece e a justificativa fica', async () => {
    h.invoke.mockResolvedValueOnce(cancelada({ liberado_em: null }));
    await abrirDialogo();
    escrever(JUST);
    h.invoke.mockResolvedValueOnce(erroHttp({ success: false, modo: 'encerramento_recusado', erro: 'menos de 60 minutos', encerramento: { liberado_em: daquiA(20), recebida_no_omie: false, concluir_enviado: false } }));
    fireEvent.click(encerrar());
    expect((await screen.findByRole('status')).textContent).toBe('menos de 60 minutos');
    expect((screen.getByLabelText('Justificativa') as HTMLTextAreaElement).value).toBe(JUST);
    expect(encerrar().disabled).toBe(false);
    expect(h.sucesso).not.toHaveBeenCalled();
  });
  it('quem não é master é avisado, sem poder encerrar', async () => {
    h.isMaster = false;
    h.invoke.mockResolvedValueOnce(cancelada());
    await abrirDialogo();
    expect(screen.queryByRole('button', { name: 'Encerrar NF cancelada' })).toBeNull();
    expect(screen.queryByLabelText('Justificativa')).toBeNull();
  });
});
