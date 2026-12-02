// Leva 10 (/sales): a régua única da condição de pagamento do cupom e as linhas que ela põe no papel.
import { describe, expect, it } from 'vitest';
import { codigoDaCondicao, condicaoDaLinha, prazoSemCodigo, resolverCondicaoDoCupom } from '../condicaoDoCupom';
import { blocoCondicaoHtml, PRAZO_NAO_INFORMADO, PRAZO_NAO_LIDO, textoPrazoDoCupom, textoVencimentosDoCupom } from '@/components/OrderPrintLayout';
import { buildPrintData } from '../buildPrintHtml';
import type { SalesOrderRow } from '../types';

const NAO_LIDA = { condicao_parcela_codigo: null, condicao_qtde_parcelas: null, condicao_lida_em: null };
const LIDA = (codigo: string | null, qtde: number | null = null) => ({ condicao_parcela_codigo: codigo, condicao_qtde_parcelas: qtde, condicao_lida_em: '2026-12-01T12:00:00Z' });

describe('resolverCondicaoDoCupom', () => {
  it('lida com código → o código (e a quantidade)', () => {
    expect(resolverCondicaoDoCupom({ origemOmie: true, status: 'faturado', condicao: LIDA('A28', 1), codigoDoPayload: undefined }))
      .toEqual({ tipo: 'codigo', codigo: 'A28', qtde: 1 });
  });

  it('lida SEM código → "não informada" (o Omie não tem), mesmo com payload do app — a lida (do gêmeo) vence', () => {
    expect(resolverCondicaoDoCupom({ origemOmie: false, status: 'enviado', condicao: LIDA(null), codigoDoPayload: '030' }))
      .toEqual({ tipo: 'nao_informada' });
  });

  it('importado NÃO lido → "não lida", nunca "não informada" nem "fora" (o payload NULL é a regra dele)', () => {
    for (const status of ['faturado', 'importado', 'separacao', 'pendente']) {
      expect(resolverCondicaoDoCupom({ origemOmie: true, status, condicao: NAO_LIDA, codigoDoPayload: undefined }))
        .toEqual({ tipo: 'nao_lida' });
    }
  });

  it('pedido do APP: código do payload; sem ele, venda → "não informada", orçamento/rascunho/pendente → "fora"', () => {
    expect(resolverCondicaoDoCupom({ origemOmie: false, status: 'enviado', condicao: NAO_LIDA, codigoDoPayload: ' 030 ' }))
      .toEqual({ tipo: 'codigo', codigo: '030', qtde: null });
    expect(resolverCondicaoDoCupom({ origemOmie: false, status: 'enviado', condicao: NAO_LIDA, codigoDoPayload: undefined }))
      .toEqual({ tipo: 'nao_informada' });
    for (const status of ['orcamento', 'rascunho', 'pendente', 'cancelado']) {
      expect(resolverCondicaoDoCupom({ origemOmie: false, status, condicao: NAO_LIDA, codigoDoPayload: undefined }))
        .toEqual({ tipo: 'fora' });
    }
  });

  it('código vazio/espaço ou de outro tipo não vira código', () => {
    expect(resolverCondicaoDoCupom({ origemOmie: true, status: 'faturado', condicao: LIDA('  '), codigoDoPayload: undefined }))
      .toEqual({ tipo: 'nao_informada' });
    expect(condicaoDaLinha({ condicao_parcela_codigo: 28, condicao_qtde_parcelas: '1', condicao_lida_em: 5 })).toEqual(NAO_LIDA);
  });

  it('helpers: código só no tipo código; ausência só nos dois tipos de ausência', () => {
    expect(codigoDaCondicao({ tipo: 'codigo', codigo: 'S41', qtde: 3 })).toBe('S41');
    expect(codigoDaCondicao({ tipo: 'nao_lida' })).toBeUndefined();
    expect(prazoSemCodigo({ tipo: 'nao_lida' })).toBe('nao_lida');
    expect(prazoSemCodigo({ tipo: 'fora' })).toBeUndefined();
    expect(prazoSemCodigo(undefined)).toBeUndefined();
  });
});

describe('linhas do cupom', () => {
  it('"Prazo" diz QUAL ausência; "Vencimentos" some sem condição (e nunca vira o papel de à vista)', () => {
    expect(textoPrazoDoCupom({ condicaoAusente: 'nao_informada' })).toBe(PRAZO_NAO_INFORMADO);
    expect(textoPrazoDoCupom({ condicaoAusente: 'nao_lida' })).toBe(PRAZO_NAO_LIDO);
    expect(textoVencimentosDoCupom({ condicaoAusente: 'nao_lida', condPagamento: undefined, parcelaCode: undefined })).toBe('');
    expect(blocoCondicaoHtml({ condicaoAusente: 'nao_lida' }, '')).toContain(`<strong>Prazo:</strong> ${PRAZO_NAO_LIDO}`);
    expect(blocoCondicaoHtml({}, '')).toBe('');
  });

  it('buildPrintData: condição do importado → Prazo (descrição ou código cru) e ausência no campo próprio', () => {
    const base: SalesOrderRow = {
      id: 'p1', customer_user_id: 'c1', items: [], subtotal: 10, total: 10, status: 'faturado',
      omie_numero_pedido: '1001', created_at: '2026-12-01T12:00:00Z', notes: null, account: 'oben',
    };
    const comCodigo = buildPrintData({ ...base, condicao_cupom: { tipo: 'codigo', codigo: 'T54', qtde: 1 } }, 'oben', undefined, { estado: 'falhou' });
    expect([comCodigo.condPagamento, comCodigo.parcelaCode, comCodigo.condicaoAusente]).toEqual(['T54', 'T54', undefined]);
    const comDescricao = buildPrintData({ ...base, cond_pagamento: '28 dias', condicao_cupom: { tipo: 'codigo', codigo: 'A28', qtde: 1 } }, 'oben', undefined, { estado: 'falhou' });
    expect(comDescricao.condPagamento).toBe('28 dias');
    const naoLida = buildPrintData({ ...base, condicao_cupom: { tipo: 'nao_lida' } }, 'oben', undefined, { estado: 'falhou' });
    expect([naoLida.condPagamento, naoLida.parcelaCode, naoLida.condicaoAusente]).toEqual([undefined, undefined, 'nao_lida']);
    // Sem a régua (afiação; cliente sem o canal staff): o payload, como sempre — nenhuma ausência inventada.
    const semRegua = buildPrintData({ ...base, omie_payload: { cabecalho: { codigo_parcela: '030' } } }, 'oben', undefined, { estado: 'falhou' });
    expect([semRegua.parcelaCode, semRegua.condicaoAusente, semRegua.condPagamento]).toEqual(['030', undefined, undefined]);
  });
});
