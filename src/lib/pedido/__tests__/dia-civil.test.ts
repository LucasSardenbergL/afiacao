import { describe, it, expect } from 'vitest';
import { dataDoSeletor, diaDoSeletor, janelaQueryDiaCivil, pedidoNoDiaCivil, horaExibicaoPedido } from '../dia-civil';

// Convenção dos cenários: todo instante é ABSOLUTO (ISO com Z) e o resultado esperado é o de SÃO PAULO —
// o mesmo em qualquer fuso do processo (a falsificação roda em SP, Tokyo, Los Angeles e UTC).
// - pedido do SYNC Omie: created_at data-pura = meia-noite (ou meio-dia) UTC exata;
// - pedido do WIZARD: created_at real; SP = UTC−3 (sem horário de verão desde 2019).

describe('janelaQueryDiaCivil', () => {
  it('cobre a união dos dois regimes: sync (dia UTC) e wizard (dia de SP)', () => {
    const { inicioIso, fimIso } = janelaQueryDiaCivil('2026-06-10');
    const dentro = (iso: string) => inicioIso <= iso && iso <= fimIso;
    expect(dentro('2026-06-10T00:00:00.000Z')).toBe(true); // sync de 10/06
    expect(dentro('2026-06-10T03:01:00.000Z')).toBe(true); // 00:01 de SP
    expect(dentro('2026-06-11T02:59:00.000Z')).toBe(true); // 23:59 de SP
  });

  it('é exatamente [00:00Z do dia, 23:59:59.999 de SP] — independe do fuso do navegador', () => {
    expect(janelaQueryDiaCivil('2026-06-10')).toEqual({
      inicioIso: '2026-06-10T00:00:00.000Z',
      fimIso: '2026-06-11T02:59:59.999Z',
    });
  });

  it('dia inválido lança (nunca janela fabricada)', () => {
    expect(() => janelaQueryDiaCivil('lixo')).toThrow(/dia inválido/);
  });
});

describe('pedidoNoDiaCivil', () => {
  it('P2-A: 22:30 de SP do dia 28 (01:30Z do dia 29) é do dia 28 — o mesmo dia que o cupom imprime', () => {
    const pedido = '2026-11-29T01:30:00.000Z';
    expect(pedidoNoDiaCivil(pedido, '2026-11-28')).toBe(true);
    expect(pedidoNoDiaCivil(pedido, '2026-11-29')).toBe(false);
  });

  it('P2-A: 00:30 de SP do dia 29 (03:30Z) é do dia 29, não do 28', () => {
    expect(pedidoNoDiaCivil('2026-11-29T03:30:00.000Z', '2026-11-29')).toBe(true);
    expect(pedidoNoDiaCivil('2026-11-29T03:30:00.000Z', '2026-11-28')).toBe(false);
  });

  it('data-pura do sync (00:00Z e 12:00Z) usa o dia UTC — não o dia anterior de SP', () => {
    expect(pedidoNoDiaCivil('2026-06-10T00:00:00.000Z', '2026-06-10')).toBe(true);
    expect(pedidoNoDiaCivil('2026-06-10T00:00:00.000Z', '2026-06-09')).toBe(false);
    expect(pedidoNoDiaCivil('2026-06-10T12:00:00.000Z', '2026-06-10')).toBe(true);
  });

  it('sem duplicação na borda: cada pedido pertence a exatamente 1 dia civil', () => {
    const pedidos = [
      '2026-06-10T00:00:00.000Z', // sync de 10/06
      '2026-06-11T00:00:00.000Z', // sync de 11/06 (entra na janela de query do dia 10)
      '2026-06-11T02:30:00.000Z', // wizard 23:30 de SP em 10/06
      '2026-06-11T03:05:00.000Z', // wizard 00:05 de SP em 11/06
    ];
    const dias = ['2026-06-09', '2026-06-10', '2026-06-11', '2026-06-12'];
    for (const createdAt of pedidos) {
      expect(dias.filter((d) => pedidoNoDiaCivil(createdAt, d)).length).toBe(1);
    }
  });

  it('created_at inválido → false (não polui nenhuma lista)', () => {
    expect(pedidoNoDiaCivil('lixo', '2026-06-10')).toBe(false);
    expect(pedidoNoDiaCivil('', '2026-06-10')).toBe(false);
  });
});

describe('horaExibicaoPedido', () => {
  it('data-pura do sync → "—" (não existe hora real; HH:mm fabricaria "21:00")', () => {
    expect(horaExibicaoPedido('2026-06-10T00:00:00.000Z')).toBe('—');
  });

  it('P2-A: timestamp real → HH:mm de SÃO PAULO, o mesmo do cupom', () => {
    expect(horaExibicaoPedido('2026-11-29T01:30:00.000Z')).toBe('22:30');
  });

  it('entrada inválida → "—"', () => {
    expect(horaExibicaoPedido('lixo')).toBe('—');
  });
});

describe('seletor de data', () => {
  it('diaDoSeletor ↔ dataDoSeletor: o dia clicado volta o mesmo, em qualquer fuso', () => {
    expect(diaDoSeletor(new Date(2026, 10, 28))).toBe('2026-11-28');
    expect(diaDoSeletor(dataDoSeletor('2026-11-28'))).toBe('2026-11-28');
    expect(diaDoSeletor(dataDoSeletor('2026-01-01'))).toBe('2026-01-01');
  });
});
