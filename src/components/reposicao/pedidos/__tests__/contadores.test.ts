import { describe, it, expect } from 'vitest';
import { montarContadores, type EntradaContadores } from '../contadores';
import { normalizarPainel } from '../importar-portal';
import { painelV2 } from './painel-portal-fixture';

const ok = <T,>(valor: T) => ({ estado: 'ok' as const, valor });
const painel = (over: Record<string, unknown> = {}) => normalizarPainel(painelV2(over));
const base = (over: Partial<EntradaContadores> = {}): EntradaContadores => ({
  travados: ok([]), abaixoMinimo: [], portal: ok(painel()), poSumido: ok([]), ...over,
});

describe('montarContadores — "Tudo em dia" só com as três leituras feitas e zeradas', () => {
  it('tudo lido e zerado → Tudo em dia, sem contador', () => {
    const r = montarContadores(base());
    expect(r.tudoEmDia).toBe(true);
    expect(r.contadores).toEqual([]);
  });

  it('caso do Codex: fila de atenção vazia + pendência do portal → NÃO é Tudo em dia', () => {
    const r = montarContadores(base({
      portal: ok(painel({
        cancelado_com_po: [{ pedido_id: 9, protocolo: '7000006', omie_numero: '1291', situacao_em: '2026-11-09T15:30:00Z', incidente_id: 3 }],
        total_cancelado_com_po: 1, pendentes_unicos: 1,
      })),
    }));
    expect(r.tudoEmDia).toBe(false);
    expect(r.contadores).toEqual([{ chave: 'portal', n: 1, rotulo: '1 pendência do portal', tom: 'erro' }]);
  });

  it.each([
    ['travados', { travados: { estado: 'sem_leitura' as const } }],
    ['portal', { portal: { estado: 'sem_leitura' as const } }],
    ['po_sumido', { poSumido: { estado: 'sem_leitura' as const } }],
  ])('leitura falha em %s → contador "sem leitura" (n null) e nunca Tudo em dia', (chave, over) => {
    const r = montarContadores(base(over));
    expect(r.tudoEmDia).toBe(false);
    expect(r.contadores.find((c) => c.chave === chave)?.n).toBeNull();
  });

  it('carregando não afirma nada: nem contador, nem Tudo em dia', () => {
    const r = montarContadores(base({ portal: { estado: 'carregando' } }));
    expect(r.tudoEmDia).toBe(false);
    expect(r.contadores).toEqual([]);
  });

  it('portal sem prova de rodada (0 pendente) → aviso, não Tudo em dia', () => {
    const r = montarContadores(base({ portal: ok(painel({ rodada: { em_dia: false, ultima_efetiva: null, ultima: null } })) }));
    expect(r.tudoEmDia).toBe(false);
    expect(r.contadores[0]).toMatchObject({ chave: 'portal', n: null, tom: 'aviso' });
  });

  it('PO sumido negado (sem permissão) não conta nem bloqueia', () => {
    expect(montarContadores(base({ poSumido: { estado: 'negado' } })).tudoEmDia).toBe(true);
  });
});

describe('montarContadores — o mesmo pedido conta UMA vez', () => {
  it('pedido travado que também está no portal sai do contador do portal', () => {
    const r = montarContadores(base({
      travados: ok([3700]),
      portal: ok(painel({
        sem_po: [{ pedido_id: 3700, protocolo: '2141500', status: 'falha_envio', origem: 'app', desde: '2026-11-09T10:00:00Z' }],
        total_sem_po: 1,
        pendencias: [{ protocolo: '2140762', mensagem: 'x' }], total_pendencias: 1,
        pendentes_unicos: 2,
      })),
    }));
    expect(r.contadores.map((c) => [c.chave, c.n])).toEqual([['travados', 1], ['portal', 1]]);
  });

  it('pedido de compra sumido que já está em travados ou no portal não conta de novo', () => {
    const r = montarContadores(base({
      travados: ok([1]),
      portal: ok(painel({
        cancelado_com_po: [{ pedido_id: 2, protocolo: '7', omie_numero: '9', situacao_em: null }], total_cancelado_com_po: 1, pendentes_unicos: 1,
      })),
      poSumido: ok([1, 2, 3]),
    }));
    expect(r.contadores.find((c) => c.chave === 'po_sumido')?.n).toBe(1);
  });

  it('barrados pelo mínimo informam (neutro) sem bloquear o Tudo em dia', () => {
    const r = montarContadores(base({ abaixoMinimo: [5, 6] }));
    expect(r.tudoEmDia).toBe(true);
    expect(r.contadores).toEqual([{ chave: 'abaixo_minimo', n: 2, rotulo: '2 abaixo do mínimo', tom: 'neutro' }]);
  });
});
