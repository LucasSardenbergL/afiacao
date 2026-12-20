import { describe, it, expect } from 'vitest';
import { calcularKpis, type LinhaKpi } from './kpis';

const INICIO = '2026-12-13T03:00:00.000Z';

function l(p: Partial<LinhaKpi>): LinhaKpi {
  return {
    direction: 'outbound',
    status: 'ended',
    duration_seconds: 60,
    resultado_comercial: null,
    started_at: '2026-12-14T12:00:00.000Z',
    ...p,
  };
}

describe('calcularKpis', () => {
  it('sem nenhuma linha: tudo sem dado (null), nunca zero', () => {
    const k = calcularKpis([], { inicioResultado: INICIO });
    expect(k).toEqual({ total: 0, atendidas: null, perdidas: null, naoAtendidas: null, duracaoMediaSeg: null, taxaResultado: null });
  });

  it('conta atendidas, perdidas (recebida missed) e não atendidas (feita sem sucesso)', () => {
    const k = calcularKpis([
      l({ status: 'ended' }),
      l({ direction: 'inbound', status: 'ended' }),
      l({ direction: 'inbound', status: 'missed' }),
      l({ status: 'missed' }),
      l({ status: 'busy' }),
      l({ status: 'rejected' }),
      l({ status: 'canceled' }),
      l({ status: 'failed' }),
      l({ status: 'ringing' }),
    ], { inicioResultado: INICIO });
    expect(k.atendidas).toBe(2);
    expect(k.perdidas).toBe(1);
    expect(k.naoAtendidas).toBe(4);
    expect(k.total).toBe(9);
  });

  it('duração 0 é ausência (default da coluna): fica fora da média', () => {
    const k = calcularKpis([l({ duration_seconds: 30 }), l({ duration_seconds: 90 }), l({ duration_seconds: 0 })], { inicioResultado: INICIO });
    expect(k.duracaoMediaSeg).toBe(60);
  });

  it('atendidas todas com duração 0: média sem dado', () => {
    const k = calcularKpis([l({ duration_seconds: 0 })], { inicioResultado: INICIO });
    expect(k.duracaoMediaSeg).toBeNull();
    expect(k.atendidas).toBe(1);
  });

  it('taxa de resultado: elegíveis com resultado / elegíveis', () => {
    const k = calcularKpis([
      l({ resultado_comercial: 'venda_realizada' }),
      l({ status: 'missed', resultado_comercial: 'nao_atendeu' }),
      l({ status: 'busy' }),
      l({}),
    ], { inicioResultado: INICIO });
    expect(k.taxaResultado).toBe(0.5);
  });

  it('recebida perdida e failed não são elegíveis (não mostram o card)', () => {
    const k = calcularKpis([
      l({ resultado_comercial: 'venda_realizada' }),
      l({ direction: 'inbound', status: 'missed' }),
      l({ status: 'failed' }),
    ], { inicioResultado: INICIO });
    expect(k.taxaResultado).toBe(1);
  });

  it('ligação anterior à publicação do resultado comercial não entra no denominador', () => {
    const k = calcularKpis([
      l({ resultado_comercial: 'reagendado' }),
      l({ started_at: '2026-12-10T12:00:00.000Z' }),
    ], { inicioResultado: INICIO });
    expect(k.taxaResultado).toBe(1);
  });

  it('nenhuma elegível: taxa sem dado, mesmo com perdidas', () => {
    const k = calcularKpis([l({ direction: 'inbound', status: 'missed' })], { inicioResultado: INICIO });
    expect(k.taxaResultado).toBeNull();
    expect(k.perdidas).toBe(1);
    expect(k.atendidas).toBe(0);
  });
});
