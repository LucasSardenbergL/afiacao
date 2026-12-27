import { describe, expect, it } from 'vitest';
import { faltaAvisar, mensagemParaFornecedor, type PedidoSemAviso } from '../avisar-fornecedor';
import { aceitaCondicaoPadrao, rotuloOrigemCondicao } from '../condicao-padrao';

const pedido = (over: Partial<PedidoSemAviso> = {}): PedidoSemAviso => ({
  id: 1,
  fornecedor_nome: 'FORNECEDOR X',
  valor_total: 100,
  omie_pedido_compra_numero: '1335',
  condicao_pagamento_descricao: '28/42/56',
  aprovado_em: null,
  canal_usado: 'whatsapp',
  resposta_canal: null,
  pedido_compra_item: [{ sku_codigo_omie: '9', sku_descricao: 'DISCO', qtde_final: 3.2, preco_unitario: 25 }],
  ...over,
});

describe('faltaAvisar', () => {
  it('sem contato: a edge gravou false', () => {
    expect(faltaAvisar(pedido({ resposta_canal: { fornecedor_notificado: false, notificacao_detalhe: 'contato ausente' } }))).toBe(true);
  });
  it('true SEM detalhe foi gravado antes de tentar: não é prova', () => {
    expect(faltaAvisar(pedido({ resposta_canal: { fornecedor_notificado: true } }))).toBe(true);
  });
  it('e-mail que saiu para o fornecedor: avisado', () => {
    expect(faltaAvisar(pedido({ resposta_canal: { fornecedor_notificado: true, notificacao_detalhe: 'email→x@y.com: [200] ok' } }))).toBe(false);
  });
  it.each(['whatsapp link→staff (55): [200]', 'portal_b2b→staff: [200] ok'])('mensagem à EQUIPE não avisa o fornecedor: %s', (d) => {
    expect(faltaAvisar(pedido({ resposta_canal: { fornecedor_notificado: true, notificacao_detalhe: d } }))).toBe(true);
  });
  it('Sayerlack reconciliada, com o canal do cadastro: não entra', () => {
    expect(faltaAvisar(pedido({ fornecedor_nome: 'RENNER SAYERLACK S/A', canal_usado: 'portal_b2b' }))).toBe(false);
  });
  it('portal: o fornecedor recebe pelo portal, mesmo com false', () => {
    expect(faltaAvisar(pedido({ canal_usado: 'portal_sayerlack', resposta_canal: { fornecedor_notificado: false } }))).toBe(false);
  });
  it('sem canal e sem resposta: falta avisar', () => {
    expect(faltaAvisar(pedido({ canal_usado: null }))).toBe(true);
  });
});

describe('mensagemParaFornecedor', () => {
  it('leva número, item, quantidade inteira, preço, total e pagamento', () => {
    const m = mensagemParaFornecedor(pedido());
    expect(m).toContain('pedido de compra 1335:');
    expect(m).toContain('- DISCO: 4 un.');
    expect(m).toContain('Pagamento: 28/42/56');
    expect(m).toMatch(/Total: R\$\s100,00/);
  });
  it('valor ausente é dito, nunca vira R$ 0', () => {
    const m = mensagemParaFornecedor(pedido({
      valor_total: null,
      condicao_pagamento_descricao: null,
      pedido_compra_item: [{ sku_codigo_omie: '9', sku_descricao: null, qtde_final: null, preco_unitario: null }],
    }));
    expect(m).toContain('- Item 9: quantidade a confirmar (preço a confirmar)');
    expect(m).toContain('Total: a confirmar');
    expect(m).toContain('Pagamento: a combinar');
    expect(m).not.toContain('R$');
  });
});

describe('condição padrão', () => {
  it('não se aplica à Sayerlack nem a pedido sem fornecedor', () => {
    expect(aceitaCondicaoPadrao('RENNER SAYERLACK S/A')).toBe(false);
    expect(aceitaCondicaoPadrao(null)).toBe(false);
    expect(aceitaCondicaoPadrao('FORNECEDOR X')).toBe(true);
  });
  it('origem conhecida ganha nome legível; desconhecida aparece crua', () => {
    expect(rotuloOrigemCondicao('default_a_vista')).toBe('não confirmada');
    expect(rotuloOrigemCondicao('ia_sugerida')).toBe('ia_sugerida');
  });
});
