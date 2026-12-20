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

import { novaContagem, registrarContagem, ErroContagem, KIND_CONTAGEM_EVENTO } from '../recebimento-contagem';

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
    resposta = ok(v.eventId);
    await expect(registrarContagem(v)).resolves.toEqual({
      resultado: 'registrado', quantidadeConferida: 3, statusItem: 'em_conferencia', statusNf: 'em_conferencia',
    });
    expect(chamadas).toEqual([{ fn: 'registrar_contagem', args: {
      p_event_id: v.eventId, p_nfe_id: 'nfe-1', p_item_id: 'item-1', p_quantidade: 3, p_embalagens: null,
      p_unidades_por_embalagem: null, p_lote: 'L1', p_fabricacao: null, p_validade: '2027-01-01',
      p_metodo: 'manual', p_contado_em: v.contadoEm,
    } }]);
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
