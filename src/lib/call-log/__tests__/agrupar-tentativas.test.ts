import { describe, it, expect } from 'vitest';
import { agruparTentativas, marcarBorda, rotuloDoGrupo, chaveTentativa } from '../agrupar-tentativas';

// Horários locais (sem Z): o dia do agrupamento é o dia LOCAL, como o separador.
const l = (id: string, started_at: string, phone: string | null, farmer = 'f1', status = 'missed') =>
  ({ id, started_at, phone_normalized: phone, farmer_id: farmer, status });

describe('agruparTentativas (D5)', () => {
  it('junta o mesmo número no mesmo dia, na posição da tentativa mais recente', () => {
    const itens = agruparTentativas([
      l('a', '2026-12-10T15:00:00', '5511999990001'),
      l('b', '2026-12-10T14:00:00', '5511999990002'),
      l('c', '2026-12-10T13:00:00', '5511999990001'),
      l('d', '2026-12-10T12:00:00', '5511999990001'),
    ]);
    expect(itens.map((i) => i.tipo)).toEqual(['grupo', 'unica']);
    expect(itens[0].tipo === 'grupo' && itens[0].linhas.map((x) => x.id)).toEqual(['a', 'c', 'd']);
    expect(itens[1].tipo === 'unica' && itens[1].linha.id).toBe('b');
  });

  it('NUNCA junta números diferentes', () => {
    const itens = agruparTentativas([
      l('a', '2026-12-10T15:00:00', '5511999990001'),
      l('b', '2026-12-10T14:00:00', '5511999990002'),
    ]);
    expect(itens.every((i) => i.tipo === 'unica')).toBe(true);
  });

  it('NUNCA junta dias diferentes', () => {
    const itens = agruparTentativas([
      l('a', '2026-12-10T09:00:00', '5511999990001'),
      l('b', '2026-12-09T23:00:00', '5511999990001'),
    ]);
    expect(itens.every((i) => i.tipo === 'unica')).toBe(true);
  });

  it('NUNCA junta vendedoras diferentes (aba Time)', () => {
    const itens = agruparTentativas([
      l('a', '2026-12-10T15:00:00', '5511999990001', 'f1'),
      l('b', '2026-12-10T14:00:00', '5511999990001', 'f2'),
    ]);
    expect(itens.every((i) => i.tipo === 'unica')).toBe(true);
  });

  it('linha sem número (expurgada) nunca agrupa, nem com outra sem número', () => {
    const itens = agruparTentativas([
      l('a', '2026-12-10T15:00:00', null),
      l('b', '2026-12-10T14:00:00', null),
    ]);
    expect(itens.map((i) => i.chave)).toEqual(['a', 'b']);
    expect(chaveTentativa(l('x', '2026-12-10T15:00:00', null))).toBeNull();
  });

  it('cada linha aparece exatamente uma vez (sem duplicar contagem)', () => {
    const linhas = [
      l('a', '2026-12-10T15:00:00', '5511999990001'),
      l('b', '2026-12-10T14:00:00', null),
      l('c', '2026-12-10T13:00:00', '5511999990001'),
    ];
    const ids = agruparTentativas(linhas).flatMap((i) => (i.tipo === 'grupo' ? i.linhas : [i.linha]).map((x) => x.id));
    expect(ids.sort()).toEqual(['a', 'b', 'c']);
  });
});

describe('marcarBorda (paginação)', () => {
  const linhas = [
    l('a', '2026-12-10T15:00:00', '5511999990001'),
    l('b', '2026-12-10T14:00:00', '5511999990001'),
    l('c', '2026-12-09T13:00:00', '5511999990002'),
    l('d', '2026-12-09T12:00:00', '5511999990002'),
  ];
  it('com página pendente, só o grupo do último dia carregado fica "+"', () => {
    const itens = marcarBorda(agruparTentativas(linhas), linhas[3], true);
    expect(itens.map((i) => i.tipo === 'grupo' && i.podeContinuar)).toEqual([false, true]);
  });
  it('sem página pendente, nenhum grupo fica "+"', () => {
    const itens = marcarBorda(agruparTentativas(linhas), linhas[3], false);
    expect(itens.every((i) => i.tipo === 'grupo' && !i.podeContinuar)).toBe(true);
  });
});

describe('rotuloDoGrupo', () => {
  it('só perdidas = tentativas; com atendida = ligações; borda = "+"', () => {
    expect(rotuloDoGrupo([{ status: 'missed' }, { status: 'missed' }, { status: 'missed' }], false)).toBe('3 tentativas');
    expect(rotuloDoGrupo([{ status: 'missed' }, { status: 'ended' }], false)).toBe('2 ligações');
    expect(rotuloDoGrupo([{ status: 'missed' }, { status: 'missed' }], true)).toBe('2+ tentativas');
  });
});
