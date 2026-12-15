import { describe, it, expect } from 'vitest';
import {
  classificarFila,
  resumirFila,
  contarAbertasPorArmazem,
  STATUS_ABERTOS,
  STATUS_ABA_NFES,
  STATUS_ABA_CONFERENCIA,
  STATUS_ABA_HISTORICO,
  type LinhaFila,
} from './fila';

/**
 * Spec 2026-12-13 (Fase 0 · PR 0.3): havia TRÊS definições de "pendente" — o card contava
 * pendente+em_conferencia, o chip somava divergência e a aba NF-es listava também as falhas de
 * efetivação. Aqui os três números saem da MESMA classificação e batem numa fixture.
 */

const HOJE = '2026-12-13';

/** Fixture que cobre TODO status conhecido, inclusive os fora da fila. */
const FIXTURE: LinhaFila[] = [
  { status: 'pendente', data_emissao: '2026-12-10', valor_total: 100 },
  { status: 'pendente', data_emissao: '2026-12-12', valor_total: 50 },
  { status: 'em_conferencia', data_emissao: '2026-12-03', valor_total: 10 },
  { status: 'divergencia', data_emissao: '2026-11-13', valor_total: 200 },
  { status: 'falha_efetivacao', data_emissao: '2026-04-01', valor_total: 1000 },
  { status: 'efetivacao_parcial', data_emissao: '2026-12-13', valor_total: 5 },
  { status: 'efetivado', data_emissao: '2026-12-01', valor_total: 999 },
  { status: 'conferido', data_emissao: '2026-12-01', valor_total: 999 },
  { status: 'descartado', data_emissao: '2026-12-01', valor_total: 999 },
];

/** O que a ABA mostraria: o filtro `in('status', …)` aplicado à fixture. */
const naAba = (statuses: readonly string[]) => FIXTURE.filter((l) => statuses.includes(l.status)).length;

describe('classificarFila — uma classe por status', () => {
  it.each([
    ['pendente', 'pendente'],
    ['em_conferencia', 'pendente'],
    ['divergencia', 'divergencia'],
    ['falha_efetivacao', 'falha_efetivacao'],
    ['efetivacao_parcial', 'falha_efetivacao'],
    ['efetivado', 'concluida'],
    ['conferido', 'falha_efetivacao'],
    ['descartado', 'descartada'],
  ])('%s → %s', (status, classe) => {
    expect(classificarFila(status)).toBe(classe);
  });

  it('status desconhecido NÃO cai calado numa classe: é null', () => {
    expect(classificarFila('status_novo_do_omie')).toBeNull();
    expect(classificarFila('')).toBeNull();
  });
});

describe('card, chip e aba batem entre si', () => {
  const r = resumirFila(FIXTURE, HOJE);

  it('os cards são disjuntos e somam a fila aberta', () => {
    expect(r.pendentes).toBe(3);
    expect(r.divergencias).toBe(1);
    expect(r.falhas).toBe(3);
    expect(r.pendentes + r.divergencias + r.falhas).toBe(r.abertas);
    expect(r.abertas).toBe(7);
  });

  it('o chip de cada empresa = a fila aberta dos cards', () => {
    const porArmazem = contarAbertasPorArmazem(FIXTURE.map((l) => ({ ...l, warehouse_id: 'OB' })));
    expect(porArmazem.OB).toBe(r.abertas);
  });

  it('as abas NF-es + Em Conferência mostram exatamente a fila aberta', () => {
    expect(naAba(STATUS_ABA_NFES) + naAba(STATUS_ABA_CONFERENCIA)).toBe(r.abertas);
    expect(naAba(STATUS_ABERTOS)).toBe(r.abertas);
    // nenhum status aparece em duas abas
    const todos = [...STATUS_ABA_NFES, ...STATUS_ABA_CONFERENCIA, ...STATUS_ABA_HISTORICO];
    expect(new Set(todos).size).toBe(todos.length);
  });

  it('as falhas de efetivação estão na aba NF-es (precisam de ação)', () => {
    expect(STATUS_ABA_NFES).toEqual(expect.arrayContaining(['falha_efetivacao', 'efetivacao_parcial']));
  });
});

describe('aguardando fechamento — soma que não fabrica', () => {
  it('soma só a fila aberta', () => {
    expect(resumirFila(FIXTURE, HOJE).valor).toEqual({ total: 2364, nfsSemValor: 0 });
  });

  it('valor nulo não vira R$ 0 somado: conta à parte', () => {
    const r = resumirFila([{ status: 'pendente', data_emissao: HOJE, valor_total: null }], HOJE);
    expect(r.valor).toEqual({ total: 0, nfsSemValor: 1 });
  });
});

describe('idade da fila (dias desde a emissão)', () => {
  it('P50/P90 por posto mais próximo sobre a fila aberta', () => {
    // idades: 3, 1, 10, 30, 256, 0, 12 (conferido) → ordenadas 0,1,3,10,12,30,256
    const { idade } = resumirFila(FIXTURE, HOJE);
    expect(idade).toEqual({ p50: 10, p90: 256, semData: 0 });
  });

  it('sem nenhuma data: ausência (null), nunca 0 dias', () => {
    const r = resumirFila([{ status: 'pendente', data_emissao: null, valor_total: 1 }], HOJE);
    expect(r.idade).toBeNull();
  });

  it('fila vazia: sem idade (null), e as contagens são zero observado', () => {
    const r = resumirFila([], HOJE);
    expect(r.idade).toBeNull();
    expect(r.abertas).toBe(0);
  });

  it('linha sem data sai da conta mas fica contada', () => {
    const r = resumirFila(
      [
        { status: 'pendente', data_emissao: '2026-12-11', valor_total: 1 },
        { status: 'pendente', data_emissao: null, valor_total: 1 },
      ],
      HOJE,
    );
    expect(r.idade).toEqual({ p50: 2, p90: 2, semData: 1 });
  });

  it('aceita timestamp além de data pura', () => {
    const r = resumirFila([{ status: 'pendente', data_emissao: '2026-12-08T10:00:00-03:00', valor_total: 1 }], HOJE);
    expect(r.idade?.p50).toBe(5);
  });
});

describe('teto do PostgREST e status estranho', () => {
  it('página cheia no teto = truncado (piso, não total)', () => {
    const linhas = Array.from({ length: 3 }, () => ({ status: 'pendente', data_emissao: HOJE, valor_total: 1 }));
    expect(resumirFila(linhas, HOJE, 3).truncado).toBe(true);
    expect(resumirFila(linhas, HOJE, 4).truncado).toBe(false);
  });

  it('status desconhecido é contado à parte, não some', () => {
    const r = resumirFila([{ status: 'xyz', data_emissao: HOJE, valor_total: 1 }], HOJE);
    expect(r.naoClassificadas).toBe(1);
    expect(r.abertas).toBe(0);
  });
});
