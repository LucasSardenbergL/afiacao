import { describe, it, expect } from 'vitest';
import { interpretarRespostaDisparo, mensagemOmieSemProva, conciliacaoOmieConfirmada } from '../shared';

describe('interpretarRespostaDisparo', () => {
  it('Omie direto (disparados>0) → success citando Omie', () => {
    const r = interpretarRespostaDisparo({ disparados: 1 }, 130);
    expect(r.tone).toBe('success');
    expect(r.message).toContain('#130');
    expect(r.message).toContain('Omie');
  });

  it('portal Sayerlack em background (aguardando_portal_sayerlack>0) → success, diz "iniciado" e NÃO "enviado"', () => {
    const r = interpretarRespostaDisparo({ aguardando_portal_sayerlack: 1 }, 159);
    expect(r.tone).toBe('success');
    expect(r.message).toContain('iniciado');
    // codex: no 202 ainda não é terminal — não afirmar "enviado"
    expect(r.message).not.toContain('enviado');
  });

  it('falhas>0 → error', () => {
    const r = interpretarRespostaDisparo({ falhas: 1 }, 7);
    expect(r.tone).toBe('error');
    expect(r.message).toContain('falha');
  });

  // #3169: a edge v1.7 recusa reenviar pedido com recusa definitiva do portal. Antes disso o toast
  // dizia "envio iniciado" sobre um pedido que nunca seria enviado.
  it('portal_recusa_definitiva>0 → warning, diz que nada foi enviado e aponta cancelar', () => {
    const r = interpretarRespostaDisparo({ portal_recusa_definitiva: 1 }, 3169);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('#3169');
    expect(r.message).toContain('Nada foi enviado');
    expect(r.message).toContain('cancele');
    expect(r.message).not.toContain('iniciado');
  });

  it('vazio/null → info "nada a disparar"', () => {
    expect(interpretarRespostaDisparo(null, 1).tone).toBe('info');
    expect(interpretarRespostaDisparo(undefined, 1).tone).toBe('info');
    expect(interpretarRespostaDisparo({}, 1).message).toContain('nada a disparar');
  });

  it('prioridade: disparados (Omie) ganha de aguardando/falhas', () => {
    const r = interpretarRespostaDisparo(
      { disparados: 1, aguardando_portal_sayerlack: 1, falhas: 1 },
      5,
    );
    expect(r.tone).toBe('success');
    expect(r.message).toContain('Omie');
  });

  it('aguardando ganha de falhas quando não houve disparo direto', () => {
    const r = interpretarRespostaDisparo({ aguardando_portal_sayerlack: 1, falhas: 1 }, 9);
    expect(r.tone).toBe('success');
    expect(r.message).toContain('iniciado');
  });

  it('portal fechado (fim de semana) → warning, nunca "disparado"', () => {
    const r = interpretarRespostaDisparo({ disparados: 0, portal_fechado: 1, falhas: 0 }, 7);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('fora do ar');
  });

  it('fim_de_semana → warning (não conta como disparado), mesmo somado em nao_disparados', () => {
    const r = interpretarRespostaDisparo({ disparados: 0, fim_de_semana: 1, nao_disparados: 1, falhas: 0 }, 7);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('não atende no fim de semana');
  });
});

// Revisão 2026-12-19 (Codex): a edge v1.18 passa a devolver os dois desfechos que antes só iam ao log.
describe('interpretarRespostaDisparo — desfechos da edge v1.18', () => {
  it('disparados_sem_registro>0 → error, aponta o código AFI (antes: info "nada a disparar")', () => {
    const r = interpretarRespostaDisparo({ disparados: 0, falhas: 0, disparados_sem_registro: 1 }, 42);
    expect(r.tone).toBe('error');
    expect(r.message).toContain('AFI-42');
    expect(r.message).toContain('não duplica');
  });

  it('sem_registro vence um disparados>0 no mesmo corpo', () => {
    const r = interpretarRespostaDisparo({ disparados: 1, disparados_sem_registro: 1 }, 42);
    expect(r.tone).toBe('error');
  });

  it('nao_disparados>0 → warning (o lote não conta como disparado)', () => {
    const r = interpretarRespostaDisparo({ disparados: 0, falhas: 0, nao_disparados: 1 }, 43);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('não foi disparado nesta tentativa');
  });

  it('nao_disparados: mostra o motivo que a edge mandou', () => {
    const r = interpretarRespostaDisparo({ nao_disparados: 1, motivos_nao_disparados: ['O portal não reservou este pedido.'] }, 43);
    expect(r).toEqual({ tone: 'warning', message: 'Pedido #43: não foi disparado nesta tentativa. O portal não reservou este pedido.' });
  });

  it.each([
    ['em envio ao portal', { aguardando_portal_sayerlack: 1 }],
    ['já registrada no Omie', { disparados: 1 }],
  ])('pedido dividido: a parte %s não esconde a que não saiu', (_n, saiu) => {
    const r = interpretarRespostaDisparo({ ...saiu, nao_disparados: 1, motivos_nao_disparados: ['Motivo X.'] }, 43);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('1 parte(s) enviada(s) ou em envio, 1 não disparada(s)');
    expect(r.message).toContain('Motivo X.');
  });

  it('resultado incerto no portal manda conciliar, não "nada a disparar"', () => {
    const r = interpretarRespostaDisparo({ portal_requer_conciliacao: 1 }, 43);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('concilie');
  });

  it('não disparado com falha junto é erro; recompra continua com a mensagem dela', () => {
    expect(interpretarRespostaDisparo({ nao_disparados: 1, falhas: 1 }, 43).tone).toBe('error');
    expect(interpretarRespostaDisparo({ nao_disparados: 1, recomprado_em_outro_pedido: 1, pedidos_novos: [777] }, 43).message).toContain('compraria em dobro');
  });

  it('bundle velho (sem os campos novos) mantém o comportamento anterior', () => {
    expect(interpretarRespostaDisparo({ disparados: 0, falhas: 0 }, 44).tone).toBe('info');
  });
});

describe('mensagemOmieSemProva', () => {
  it.each([
    ['sem_registro', 'AFI-9'],
    ['falha', 'pode ter sido criado'],
    ['nao_disparado', 'não saiu'],
    ['nada_disparado', 'não houve confirmação'],
    ['corpo_ilegivel', 'não houve confirmação'],
  ])('%s → mensagem específica', (desfecho, trecho) => {
    expect(mensagemOmieSemProva(9, desfecho, 200)).toContain(trecho);
  });

  it('sem desfecho (edge velha) → genérico com o HTTP', () => {
    expect(mensagemOmieSemProva(9, undefined, 502)).toContain('HTTP 502');
  });
});

describe('conciliacaoOmieConfirmada', () => {
  it('só confirma com ok:true E desfecho disparado (edge v1.1)', () => {
    expect(conciliacaoOmieConfirmada({ ok: true, desfecho: 'disparado' })).toBe(true);
  });
  type Omie = Parameters<typeof conciliacaoOmieConfirmada>[0];
  it.each<[Omie, string]>([
    [{ ok: true }, 'edge v1.0: ok:true sem desfecho (inclui falha/sem registro) — não prova'],
    [{ ok: true, desfecho: 'falha' }, 'desfecho ruim'],
    [{ ok: null, desfecho: 'nada_disparado' }, 'sem prova'],
    [undefined, 'sem omie'],
  ])('%j → false (%s)', (omie) => {
    expect(conciliacaoOmieConfirmada(omie)).toBe(false);
  });
});

describe('interpretarRespostaDisparo — PO manual no Omie (edge v1.19, #4955)', () => {
  it('po_manual_no_omie → warning que manda conferir, nunca "nada a disparar"', () => {
    const r = interpretarRespostaDisparo({ disparados: 0, falhas: 0, po_manual_no_omie: 1 }, 4955);
    expect(r.tone).toBe('warning');
    expect(r.message).toContain('não dispare de novo');
    expect(r.message).toContain('confira esse PO no Omie');
  });
});
