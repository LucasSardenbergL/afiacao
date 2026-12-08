import { describe, expect, it } from 'vitest';

import { acaoDoPreparo, contaEnviada, estadoDaConta, lerRecibo, lerRespostaPreparo, tentativasAResolver } from '../estado';

const base = {
  id: 'r1', account: 'oben', estado: 'confirmada', erp_id: 9, erp_numero: '123',
  valor_observado: '30.01', total_enviado: 30.01, total_completo: true, confirmada_em: '2026-12-05T17:03:00Z',
};

describe('lerRespostaPreparo', () => {
  it('decisão desconhecida ou enviar sem recibo → null (o chamador recusa)', () => {
    expect(lerRespostaPreparo({ decisao: 'novidade' })).toBeNull();
    expect(lerRespostaPreparo({ decisao: 'enviar' })).toBeNull();
    expect(lerRespostaPreparo({ decisao: 'ja_enviado', recibo_id: '' })).toBeNull();
    expect(lerRespostaPreparo(null)).toBeNull();
  });
  it('lê decisão, motivo e recibo', () => {
    expect(lerRespostaPreparo({ decisao: 'indeterminado', motivo: 'contas_mudaram' })).toEqual({ decisao: 'indeterminado', motivo: 'contas_mudaram', reciboId: null, bloqueios: null });
  });
  it('B5: lê os bloqueios do contas_mudaram; um item ilegível anula a lista inteira (nunca resolve parte)', () => {
    const ok = lerRespostaPreparo({ decisao: 'indeterminado', motivo: 'contas_mudaram', bloqueios: [{ account: 'colacor', recibo_id: 'r9', estado: 'aberta' }] });
    expect(ok?.bloqueios).toEqual([{ account: 'colacor', reciboId: 'r9', estado: 'aberta' }]);
    const ruim = lerRespostaPreparo({ decisao: 'indeterminado', motivo: 'contas_mudaram', bloqueios: [{ account: 'colacor', recibo_id: 'r9', estado: 'aberta' }, { account: 'x', recibo_id: 'r8', estado: 'aberta' }] });
    expect(ruim?.bloqueios).toBeNull();
  });
});

describe('tentativasAResolver (B5 · P1-1)', () => {
  const ler = (d: unknown) => lerRespostaPreparo(d);
  it('resolver_antes → a tentativa da própria conta', () => {
    expect(tentativasAResolver(ler({ decisao: 'resolver_antes', recibo_id: 'r1' }))).toEqual(['r1']);
    expect(tentativasAResolver(ler({ decisao: 'resolver_antes' }))).toEqual([]);
  });
  it('contas_mudaram → as tentativas vivas não terminais das contas retiradas; com uma terminal, nenhuma', () => {
    const b = (estado: string) => ({ account: 'colacor', recibo_id: `r-${estado}`, estado });
    expect(tentativasAResolver(ler({ decisao: 'indeterminado', motivo: 'contas_mudaram', bloqueios: [b('aberta'), b('despachada')] }))).toEqual(['r-aberta', 'r-despachada']);
    expect(tentativasAResolver(ler({ decisao: 'indeterminado', motivo: 'contas_mudaram', bloqueios: [b('aberta'), b('confirmada')] }))).toEqual([]);
    expect(tentativasAResolver(ler({ decisao: 'indeterminado', motivo: 'contas_mudaram', bloqueios: [] }))).toEqual([]);
    expect(tentativasAResolver(ler({ decisao: 'indeterminado', motivo: 'contas_mudaram' }))).toEqual([]);
  });
  it('as outras decisões nunca pedem resolução', () => {
    for (const decisao of ['enviar', 'reenviar_mesma', 'ja_enviado', 'ja_enviado_diverge', 'ja_cancelado', 'conflito_cliente']) {
      expect(tentativasAResolver(ler({ decisao, recibo_id: 'r1' }))).toEqual([]);
    }
    expect(tentativasAResolver(ler({ decisao: 'indeterminado', motivo: 'vinculo_mudou', bloqueios: [{ account: 'oben', recibo_id: 'r', estado: 'aberta' }] }))).toEqual([]);
    expect(tentativasAResolver(null)).toEqual([]);
  });
});

describe('acaoDoPreparo', () => {
  it.each([
    ['enviar', 'enviar'], ['reenviar_mesma', 'enviar'], ['ja_enviado', 'ja_enviado'],
    ['ja_enviado_diverge', 'recusar'], ['resolver_antes', 'recusar'], ['ja_cancelado', 'recusar'], ['conflito_cliente', 'recusar'], ['indeterminado', 'recusar'],
  ] as const)('%s → %s', (decisao, tipo) => {
    expect(acaoDoPreparo('oben', { decisao, motivo: null, reciboId: 'r1', bloqueios: null }).tipo).toBe(tipo);
  });
  it('B1c: ja_cancelado é lido e recusa mandando fazer pedido novo (nunca enviar sobre a chave cancelada)', () => {
    const r = lerRespostaPreparo({ decisao: 'ja_cancelado', recibo_id: 'r1' });
    expect(r?.decisao).toBe('ja_cancelado');
    const a = acaoDoPreparo('oben', r);
    expect(a.tipo).toBe('recusar');
    expect(a.tipo === 'recusar' && a.mensagem).toContain('pedido novo');
  });
  it('B5 (revisão, P3-c): contas_mudaram — a mensagem diz o fato (cancelada ≠ no Omie; sem bloqueio = pedido já fechado)', () => {
    const msg = (bloqueios: unknown) => {
      const a = acaoDoPreparo('oben', lerRespostaPreparo({ decisao: 'indeterminado', motivo: 'contas_mudaram', bloqueios }));
      return a.tipo === 'recusar' ? a.mensagem : 'NAO_RECUSOU';
    };
    expect(msg([{ account: 'colacor', recibo_id: 'r9', estado: 'cancelado_no_erp' }])).toContain('cancelado no Omie');
    expect(msg([{ account: 'colacor', recibo_id: 'r9', estado: 'cancelado_no_erp' }])).not.toContain('já está no Omie');
    expect(msg([{ account: 'colacor', recibo_id: 'r9', estado: 'confirmada' }])).toContain('já está no Omie');
    expect(msg([])).toContain('concluído ou descartado');
    expect(msg([])).not.toContain('tentativa anterior');
    expect(msg([{ account: 'colacor', recibo_id: 'r9', estado: 'aberta' }])).toContain('ainda não foi resolvida');
  });
  it('resposta ilegível → recusar', () => {
    expect(acaoDoPreparo('colacor', null).tipo).toBe('recusar');
  });
});

describe('estadoDaConta', () => {
  it('confirmada com o valor do ERP = total congelado → confirmada com os centavos; "7.1200" ≡ 7,12', () => {
    expect(estadoDaConta('oben', lerRecibo(base))).toMatchObject({ situacao: 'confirmada', valorErpCentavos: 3001, numero: '123' });
    const r = lerRecibo({ ...base, valor_observado: '7.1200', total_enviado: 7.12 });
    expect(estadoDaConta('oben', r).valorErpCentavos).toBe(712);
    expect(contaEnviada(estadoDaConta('oben', r))).toBe(true);
  });
  it('confirmada sem valor conferido (ausente, outro valor, incompleta) → divergente, sem número de dinheiro', () => {
    for (const over of [{ valor_observado: null }, { valor_observado: '29.99' }, { total_completo: false }, { valor_observado: 'abc' }]) {
      const e = estadoDaConta('oben', lerRecibo({ ...base, ...over }));
      expect(e.situacao).toBe('divergente');
      expect(e.valorErpCentavos).toBeNull();
    }
  });
  it('B1c: cancelado_no_erp → cancelada (nunca pendente nem enviada), com o PV e "pedido novo" na mensagem', () => {
    const e = estadoDaConta('oben', lerRecibo({ ...base, estado: 'cancelado_no_erp' }));
    expect(e.situacao).toBe('cancelada');
    expect(e.valorErpCentavos).toBeNull();
    expect(e.mensagem).toContain('CANCELADO no Omie');
    expect(e.mensagem).toContain('pedido novo');
    expect(contaEnviada(e)).toBe(false);
  });
  it('divergente → divergente; OS despachada a orçar com documento → valor a confirmar; PV despachada → pendente', () => {
    expect(estadoDaConta('oben', lerRecibo({ ...base, estado: 'divergente' })).situacao).toBe('divergente');
    const os = lerRecibo({ ...base, account: 'afiacao', estado: 'despachada', total_completo: false, total_enviado: null, valor_observado: null });
    expect(estadoDaConta('afiacao', os).situacao).toBe('valor_a_confirmar');
    expect(contaEnviada(estadoDaConta('afiacao', os))).toBe(true);
    const pv = lerRecibo({ ...base, estado: 'despachada' });
    expect(estadoDaConta('oben', pv).situacao).toBe('pendente');
    expect(contaEnviada(estadoDaConta('oben', pv))).toBe(false);
  });
  it('OS despachada SEM documento, sem_efeito, aberta, releitura nula ou de outra conta → pendente', () => {
    const os = lerRecibo({ ...base, account: 'afiacao', estado: 'despachada', erp_id: null, total_completo: false });
    expect(estadoDaConta('afiacao', os).situacao).toBe('pendente');
    expect(estadoDaConta('oben', lerRecibo({ ...base, estado: 'sem_efeito' })).situacao).toBe('pendente');
    expect(estadoDaConta('oben', lerRecibo({ ...base, estado: 'aberta' })).situacao).toBe('pendente');
    expect(estadoDaConta('oben', null).situacao).toBe('pendente');
    expect(estadoDaConta('colacor', lerRecibo(base)).situacao).toBe('pendente');
  });
  it('lerRecibo recusa estado/conta desconhecidos', () => {
    expect(lerRecibo({ ...base, estado: 'novo' })).toBeNull();
    expect(lerRecibo({ ...base, account: 'colacor_sc' })).toBeNull();
  });
});
