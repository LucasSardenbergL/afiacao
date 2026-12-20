import { describe, it, expect, vi, beforeEach } from 'vitest';

const chamadas: Array<{ fn: string; args: Record<string, unknown> }> = [];
let resposta: { data: unknown; error: unknown } = { data: null, error: null };

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: (fn: string, args: Record<string, unknown>) => {
      chamadas.push({ fn, args });
      return Promise.resolve(resposta);
    },
  },
}));

const track = vi.fn();
vi.mock('@/lib/analytics', () => ({ track: (...a: unknown[]) => track(...a) }));
const avisos: string[] = [];
vi.mock('sonner', () => ({ toast: { warning: (m: string) => avisos.push(m) } }));
vi.mock('@/lib/logger', () => ({ logger: { warn: vi.fn() } }));

import {
  novaContagem, registrarContagem, registrarContagemDaFila, lerRecusasDeContagem, ErroContagem, KIND_CONTAGEM_EVENTO,
  anularEventoPendente, recusaSemGravacao, lerEstornoIncerto, marcarEstornoIncerto, limparEstornoIncerto,
  lerDecisoesEstorno, marcarDecisaoEstorno, limparDecisaoEstorno,
} from '../recebimento-contagem';

const campos = {
  nfeId: 'nfe-1', itemId: 'item-1', quantidade: 3, embalagens: null, unidadesPorEmbalagem: null,
  lote: ' L1 ', fabricacao: '', validade: '2027-01-01', metodo: 'manual' as const,
};
const ok = (eventId: string, extra: Record<string, unknown> = {}) => ({
  data: { resultado: 'registrado', event_id: eventId, quantidade_conferida: 3, status_item: 'em_conferencia', status_nf: 'em_conferencia', ...extra },
  error: null,
});

beforeEach(() => {
  chamadas.length = 0;
  resposta = { data: null, error: null };
});

describe('novaContagem — o evento nasce no toque', () => {
  it('gera eventId uuid, normaliza o lote e data vazia vira null', () => {
    const v = novaContagem(campos);
    expect(v.eventId).toMatch(/^[0-9a-f-]{36}$/);
    expect(v.lote).toBe('L1');
    expect(v.fabricacao).toBeNull();
    expect(v.validade).toBe('2027-01-01');
    expect(Number.isNaN(Date.parse(v.contadoEm))).toBe(false);
  });

  it('dois toques = dois eventos distintos (cada toque conta)', () => {
    expect(novaContagem(campos).eventId).not.toBe(novaContagem(campos).eventId);
  });

  it('sem lote, as datas não viajam (o banco recusaria validade sem lote)', () => {
    const v = novaContagem({ ...campos, lote: '  ', validade: '2027-01-01' });
    expect(v.lote).toBeNull();
    expect(v.validade).toBeNull();
  });

  it.each([
    [{ quantidade: 0 }, 'zero'],
    [{ quantidade: 1.5 }, 'inválido'],
    [{ embalagens: 2, unidadesPorEmbalagem: null }, 'pela metade'],
    [{ quantidade: 5, embalagens: 2, unidadesPorEmbalagem: 3 }, 'incoerente'],
  ])('recusa %o', (extra, msg) => {
    expect(() => novaContagem({ ...campos, ...extra })).toThrow(msg);
  });

  it('estorno (negativo) com embalagem confere o módulo', () => {
    expect(novaContagem({ ...campos, quantidade: -6, embalagens: 2, unidadesPorEmbalagem: 3 }).quantidade).toBe(-6);
  });
});

describe('registrarContagem — RPC idempotente', () => {
  it('chama registrar_contagem com o eventId e os 11 argumentos', async () => {
    const v = novaContagem(campos);
    resposta = ok(v.eventId, { eventos_item: 4 });
    await expect(registrarContagem(v)).resolves.toEqual({
      resultado: 'registrado', quantidadeConferida: 3, statusItem: 'em_conferencia', statusNf: 'em_conferencia', eventosItem: 4,
    });
    expect(chamadas).toEqual([{ fn: 'registrar_contagem', args: {
      p_event_id: v.eventId, p_nfe_id: 'nfe-1', p_item_id: 'item-1', p_quantidade: 3, p_embalagens: null,
      p_unidades_por_embalagem: null, p_lote: 'L1', p_fabricacao: null, p_validade: '2027-01-01',
      p_metodo: 'manual', p_contado_em: v.contadoEm, p_total_visto: null, p_saldo_visto: null, p_revisao_vista: null,
    } }]);
  });

  it('revisão ausente ou inválida vira null (ausente ≠ zero)', async () => {
    const v = novaContagem(campos);
    resposta = ok(v.eventId, { eventos_item: -1 });
    await expect(registrarContagem(v)).resolves.toMatchObject({ eventosItem: null });
    resposta = ok(v.eventId);
    await expect(registrarContagem(v)).resolves.toMatchObject({ eventosItem: null });
  });

  it('replay devolve "repetido" e o total do banco', async () => {
    const v = novaContagem(campos);
    resposta = ok(v.eventId, { resultado: 'repetido' });
    await expect(registrarContagem(v)).resolves.toMatchObject({ resultado: 'repetido', quantidadeConferida: 3 });
  });

  it.each([
    ['total ausente', { quantidade_conferida: null }],
    ['total negativo', { quantidade_conferida: -1 }],
    ['resultado desconhecido', { resultado: 'ok' }],
    ['outro event_id', { event_id: 'outro' }],
    ['status ausente', { status_item: '' }],
  ])('resposta fora do contrato LANÇA (%s) — nunca vira contado', async (_rotulo, extra) => {
    const v = novaContagem(campos);
    resposta = ok(v.eventId, extra);
    await expect(registrarContagem(v)).rejects.toThrow('fora do contrato');
  });

  it('SQLSTATE vira frase e fica preservada no erro (REC20 congelada)', async () => {
    const v = novaContagem(campos);
    resposta = { data: null, error: { code: 'REC20', message: 'conferencia congelada: a NF esta em "conferido"' } };
    const erro = await registrarContagem(v).catch((e: unknown) => e);
    expect(erro).toBeInstanceOf(ErroContagem);
    expect((erro as ErroContagem).code).toBe('REC20');
    expect((erro as ErroContagem).message).toContain('conferência congelada');
  });

  it('o kind da fila é o novo (o legado é outro)', () => {
    expect(KIND_CONTAGEM_EVENTO).toBe('recebimento.contagem-evento');
  });
});

describe('validação no toque (espelho dos CHECKs, antes da fila)', () => {
  it('lote com 101 caracteres é recusado no toque — não vira "salvo offline"', () => {
    expect(() => novaContagem({ ...campos, lote: 'x'.repeat(101) })).toThrow(/mais de 100 caracteres/);
    expect(novaContagem({ ...campos, lote: 'x'.repeat(100) }).lote).toHaveLength(100);
  });
  it('data inexistente é recusada no toque', () => {
    expect(() => novaContagem({ ...campos, validade: '2027-02-30' })).toThrow(/data de validade inválida/);
  });
});

describe('registrarContagemDaFila', () => {
  beforeEach(() => {
    localStorage.clear();
    track.mockClear();
    avisos.length = 0;
  });
  it('recusa DEFINITIVA (REC20): sai da fila com evidência, sem lançar', async () => {
    const v = novaContagem(campos);
    resposta = { data: null, error: { message: 'congelada', code: 'REC20' } };
    await expect(registrarContagemDaFila(v)).resolves.toBe('recusado');
    expect(lerRecusasDeContagem()).toEqual([expect.objectContaining({ code: 'REC20', evento: v })]);
    expect(track).toHaveBeenCalledWith('recebimento.contagem_offline_recusada', { codigo: 'REC20', registrado_local: true });
    expect(avisos[0]).toMatch(/reconte o item/);
  });
  it.each([['REC21'], ['55P03'], ['42501'], ['REC11'], ['']])('recusa transitória (%s) relança: fica na fila', async (code) => {
    resposta = { data: null, error: { message: 'falhou', code } };
    await expect(registrarContagemDaFila(novaContagem(campos))).rejects.toBeInstanceOf(ErroContagem);
    expect(lerRecusasDeContagem()).toEqual([]);
    expect(track).not.toHaveBeenCalled();
  });
  it('sucesso devolve registrado', async () => {
    const v = novaContagem(campos);
    resposta = ok(v.eventId);
    await expect(registrarContagemDaFila(v)).resolves.toBe('registrado');
  });
});

describe('recusa definitiva sem como guardar a evidência', () => {
  it('QuotaExceeded no registro local: relança e o evento FICA na fila', async () => {
    localStorage.clear();
    const set = vi.spyOn(localStorage, 'setItem').mockImplementation(() => {
      throw new DOMException('cheio', 'QuotaExceededError');
    });
    resposta = { data: null, error: { message: 'fora da NF', code: 'REC26' } };
    try {
      await expect(registrarContagemDaFila(novaContagem(campos))).rejects.toBeInstanceOf(ErroContagem);
    } finally {
      set.mockRestore();
    }
  });
});

describe('decisões de estorno aguardando ciência', () => {
  it('uma decisão sem ciência nunca é sobrescrita por outra; a ciência tira só a sua', () => {
    localStorage.clear();
    const a = { eventId: 'a', itemId: 'i', resultado: 'anulado' as const, quantidadeConferida: 5 };
    const b = { eventId: 'b', itemId: 'i', resultado: 'aplicado' as const, quantidadeConferida: 4 };
    expect(marcarDecisaoEstorno('nf', a)).toBe(true);
    expect(marcarDecisaoEstorno('nf', b)).toBe(true);
    expect(lerDecisoesEstorno('nf').map((d) => d.eventId)).toEqual(['a', 'b']);
    limparDecisaoEstorno('nf', 'a');
    expect(lerDecisoesEstorno('nf').map((d) => d.eventId)).toEqual(['b']);
    limparDecisaoEstorno('nf', 'b');
    expect(lerDecisoesEstorno('nf')).toEqual([]);
  });
});

describe('estorno incerto', () => {
  beforeEach(() => localStorage.clear());
  it('pendência por NF: grava, lê, e só limpa o MESMO evento', () => {
    const v = novaContagem({ ...campos, quantidade: -1, lote: null });
    expect(marcarEstornoIncerto(v)).toBe(true);
    expect(lerEstornoIncerto('nfe-1')).toEqual(v);
    expect(lerEstornoIncerto('outra-nf')).toBeNull();
    limparEstornoIncerto('nfe-1', 'outro-evento');
    expect(lerEstornoIncerto('nfe-1')).toEqual(v);
    limparEstornoIncerto('nfe-1', v.eventId);
    expect(lerEstornoIncerto('nfe-1')).toBeNull();
  });
  it('anularEventoPendente: aplicado/anulado do banco; erro e forma errada LANÇAM', async () => {
    const v = novaContagem({ ...campos, quantidade: -1, lote: null });
    resposta = { data: { resultado: 'anulado', event_id: v.eventId, quantidade_conferida: 5, status_item: 'conferido', status_nf: 'em_conferencia' }, error: null };
    await expect(anularEventoPendente(v)).resolves.toMatchObject({ resultado: 'anulado', quantidadeConferida: 5 });
    expect(chamadas.at(-1)).toEqual({ fn: 'anular_evento_pendente', args: { p_event_id: v.eventId, p_nfe_id: 'nfe-1', p_item_id: 'item-1' } });
    resposta = { data: null, error: { message: 'Failed to fetch', code: '' } };
    await expect(anularEventoPendente(v)).rejects.toThrow(/não consegui resolver/);
    resposta = { data: { resultado: 'anulado', event_id: 'outro', quantidade_conferida: 5, status_item: 'x', status_nf: 'y' }, error: null };
    await expect(anularEventoPendente(v)).rejects.toThrow(/resposta inesperada/);
  });
  it('recusaSemGravacao: só códigos levantados ANTES de gravar', () => {
    expect(recusaSemGravacao(new ErroContagem('x', 'REC30'))).toBe(true);
    expect(recusaSemGravacao(new ErroContagem('x', 'PGRST001'))).toBe(false);
    expect(recusaSemGravacao(new ErroContagem('x', ''))).toBe(false);
    expect(recusaSemGravacao(new Error('rede'))).toBe(false);
  });
});
