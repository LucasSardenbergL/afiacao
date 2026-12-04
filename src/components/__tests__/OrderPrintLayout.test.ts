/**
 * @vitest-environment jsdom
 *
 * `.ts` no ambiente jsdom pelo mesmo motivo de `sales/print/__tests__/buildPrintHtml.test.ts`:
 * `openPrintOrder` escreve o cupom numa janela nova, e o dublê de `window.open` captura o HTML.
 */
import { describe, it, expect, vi, afterEach } from 'vitest';
import { blocoCondicaoHtml, CNPJS_CLIENTES_COM_DESCONTO, mostraDescontoLegado, openPrintOrder, PRAZO_NAO_INFORMADO, PRAZO_NAO_LIDO, textoDocumentoDoCupom, textoPrazoDoCupom, textoVencimentosDoCupom, type PrintOrderData } from '../OrderPrintLayout';
import { formatPrecoOuAusente as fmt } from '@/lib/format';

afterEach(() => {
  vi.restoreAllMocks();
});

function imprimir(data: PrintOrderData): string {
  let html = '';
  vi.spyOn(window, 'open').mockReturnValue({
    document: { write: (h: string) => { html = h; }, close: () => {} },
  } as unknown as Window);
  openPrintOrder(data);
  return html;
}

// Pedido real oben 12183048572: 1 × 460,25 com R$ 23,01 e 2 × 584,50 com R$ 116,90 de desconto.
const semQuebra: PrintOrderData = {
  companyName: 'OBEN COMÉRCIO LTDA',
  companyCnpj: '51.027.034/0001-00',
  companyPhone: '(37) 9987-8190',
  companyAddress: 'Av. Primeiro de Junho, 70',
  orderNumber: '12780',
  date: '10/09/2026',
  customerName: 'Cliente',
  customerDocument: '',
  items: [
    { codigo: '-', descricao: 'BASE BRIL 20 FOSCO METALIZADA', quantidade: 1, unidade: 'UN', valorUnitario: 460.25, valorTotal: 460.25 },
    { codigo: '-', descricao: 'BASE BRIL 20 FOSCO BRANC', quantidade: 2, unidade: 'UN', valorUnitario: 584.5, valorTotal: 1169 },
  ],
  subtotal: 1629.25,
  desconto: 0,
  frete: 0,
  total: 1629.25,
};

const comQuebra: PrintOrderData = {
  ...semQuebra,
  items: [
    { ...semQuebra.items[0], descontoValor: 23.01, valorTotal: 437.24 },
    { ...semQuebra.items[1], descontoValor: 116.9, valorTotal: 1052.1 },
  ],
  subtotal: 1489.34,
  total: 1489.34,
  quebraDesconto: { subtotalBruto: 1629.25, descontoTotal: 139.91, itensApurados: 2 },
};

describe('openPrintOrder — desconto de item no cupom avulso', () => {
  it('com quebra: coluna Desconto, líquido por linha e Subtotal bruto − Desconto = TOTAL', () => {
    const html = imprimir(comQuebra);
    expect(html.match(/<th[ >]/g)).toHaveLength(8);
    expect(html).toContain('>Desconto</th>');
    expect(html).toContain(`>${fmt(23.01)}</td>`);
    expect(html).toContain(`>${fmt(437.24)}</td>`);
    expect(html).toContain(`>${fmt(116.9)}</td>`);
    expect(html).toContain(`>${fmt(1052.1)}</td>`);
    expect(html).toContain(`<span>Subtotal:</span><span>${fmt(1629.25)}</span>`);
    expect(html).toContain(`<span>Desconto:</span><span>- ${fmt(139.91)}</span>`);
    expect(html).toContain(`<span>TOTAL:</span><span>${fmt(1489.34)}</span>`);
  });

  it('linha não apurada sai "—" no desconto e no total da linha, e o rótulo diz quantos itens', () => {
    const html = imprimir({
      ...comQuebra,
      items: [{ ...comQuebra.items[0], descontoValor: null, valorTotal: null }, comQuebra.items[1]],
      quebraDesconto: { subtotalBruto: 1629.25, descontoTotal: 116.9, itensApurados: 1 },
      total: 1512.35,
    });
    expect(html).toContain('<span>Desconto (1 de 2 itens):</span>');
    expect(html.match(/>—<\/td>/g)).toHaveLength(2);
  });

  it('ajuste de arredondamento (follow-up 2 do #4426): sai entre o Desconto e o TOTAL, com sinal; zero não sai', () => {
    const html = imprimir({
      ...comQuebra,
      total: 1489.33,
      quebraDesconto: { subtotalBruto: 1629.25, descontoTotal: 139.91, itensApurados: 2, ajusteArredondamento: -0.01 },
    });
    expect(html).toContain(`<span>Ajuste de arredondamento:</span><span>- ${fmt(0.01)}</span>`);
    expect(html.indexOf('Ajuste de arredondamento')).toBeGreaterThan(html.indexOf('<span>Desconto:'));
    expect(html.indexOf('Ajuste de arredondamento')).toBeLessThan(html.indexOf('<span>TOTAL:'));
    expect(imprimir({ ...comQuebra, quebraDesconto: { ...comQuebra.quebraDesconto!, ajusteArredondamento: 0 } }))
      .not.toContain('Ajuste de arredondamento');
  });

  it('sem quebra: 7 colunas e só o TOTAL, como hoje', () => {
    const html = imprimir(semQuebra);
    expect(html.match(/<th[ >]/g)).toHaveLength(7);
    expect(html).not.toContain('>Desconto</th>');
    expect(html).not.toContain('<span>Subtotal:</span>');
    expect(html).toContain(`<span>TOTAL:</span><span>${fmt(1629.25)}</span>`);
  });

  it('com quebra, a linha LEGADA de desconto do cabeçalho não duplica o "Desconto"', () => {
    const html = imprimir({ ...comQuebra, desconto: 5, customerDocument: '03.422.099/0001-08' });
    expect(html.match(/<span>Desconto/g)).toHaveLength(1);
    expect(html.match(/<span>Subtotal:/g)).toHaveLength(1);
  });

  it('o aviso à equipe não vai para o papel', () => {
    const html = imprimir({ ...semQuebra, avisoDesconto: 'Pedido 12780: aviso interno' });
    expect(html).not.toContain('aviso interno');
  });
});

describe('openPrintOrder — B4: serviço a orçar no cupom (rodada 2)', () => {
  const base: PrintOrderData = { ...comQuebra, quebraDesconto: undefined };

  it('item sem preço unitário: rodapé diz SUBTOTAL CONHECIDO e quantos itens ficaram sem preço', () => {
    const html = imprimir({
      ...base,
      items: [{ ...base.items[0], valorUnitario: null, valorTotal: null }, base.items[1]],
      total: 50,
    });
    expect(html).toContain(`<span>SUBTOTAL CONHECIDO:</span><span>${fmt(50)}</span>`);
    expect(html).toContain('Total a definir: 1 item sem preço');
    expect(html).not.toContain('<span>TOTAL:</span>');
  });

  it('todos com preço: segue o TOTAL de sempre', () => {
    const html = imprimir({ ...base, total: 50 });
    expect(html).toContain(`<span>TOTAL:</span><span>${fmt(50)}</span>`);
    expect(html).not.toContain('SUBTOTAL CONHECIDO');
  });
});

describe('textoVencimentosDoCupom — vencimento não se inventa', () => {
  it('S41 (Oben = 28/42/56 dias) não vira "41 dias" nem data alguma', () => {
    const t = textoVencimentosDoCupom({ parcelaCode: 'S41', condPagamento: undefined });
    expect(t).toBe('A definir no faturamento — as datas e os valores de cada parcela saem na nota fiscal e nos boletos.');
    expect(t).not.toMatch(/\d{2}\/\d{2}\/\d{4}/);
    expect(t).not.toContain('41');
  });

  it('à vista ou sem condição: sem linha de vencimentos', () => {
    expect(textoVencimentosDoCupom({ parcelaCode: '000', condPagamento: undefined })).toBe('');
    expect(textoVencimentosDoCupom({ parcelaCode: undefined, condPagamento: '000' })).toBe('');
    expect(textoVencimentosDoCupom({ parcelaCode: 'A01', condPagamento: 'À vista' })).toBe('');
    expect(textoVencimentosDoCupom({ parcelaCode: 'A01', condPagamento: ' a vista ' })).toBe('');
  });

  it('P2-12 (leva 7): "À vista/30/60" é entrada + parcelas — o "a definir no faturamento" NÃO some', () => {
    expect(textoVencimentosDoCupom({ parcelaCode: 'X09', condPagamento: 'À vista/30/60' })).toContain('A definir no faturamento');
    expect(textoVencimentosDoCupom({ parcelaCode: 'X10', condPagamento: 'Entrada à vista + 30 dias' })).toContain('A definir no faturamento');
    expect(textoVencimentosDoCupom({ parcelaCode: undefined, condPagamento: undefined })).toBe('');
  });

  it('3 parcelas: nenhum valor por parcela é impresso (o rateio real é do PV, não divisão igual)', () => {
    const t = textoVencimentosDoCupom({ parcelaCode: 'T03', condPagamento: '30/60/90 dias' });
    expect(t).not.toMatch(/R\$/);
    expect(t).not.toContain('ª parcela');
  });
});

// L2-e (leva 3 /sales): o avulso e o lote mostravam a linha "Desconto" para CNPJs DIFERENTES — o
// avulso para as empresas do grupo (troca de CNPJs de 2026-04-09), o lote para os 3 clientes da
// regra original. Agora é uma lista só.
describe('linha legada de Desconto — uma regra para as duas vias', () => {
  const semQuebraComDesconto: PrintOrderData = { ...semQuebra, desconto: 12.5 };

  it('mostra para os 3 clientes da regra e para mais ninguém', () => {
    expect(CNPJS_CLIENTES_COM_DESCONTO).toEqual(['03.422.099/0001-08', '07.311.465/0001-02', '24.521.946/0001-61']);
    for (const doc of CNPJS_CLIENTES_COM_DESCONTO) {
      expect(mostraDescontoLegado({ ...semQuebraComDesconto, customerDocument: doc })).toBe(true);
    }
    for (const doc of ['15.422.799/0001-81', '51.027.034/0001-00', '55.555.305/0001-51', '', '11.111.111/0001-11']) {
      expect(mostraDescontoLegado({ ...semQuebraComDesconto, customerDocument: doc })).toBe(false);
    }
  });

  it('o cupom avulso imprime a linha só para cliente da regra', () => {
    for (const doc of ['03.422.099/0001-08', '51.027.034/0001-00']) {
      const avulso = imprimir({ ...semQuebraComDesconto, customerDocument: doc }).includes(`<span>Desconto:</span><span>- ${fmt(12.5)}</span>`);
      expect({ doc, avulso }).toEqual({ doc, avulso: doc === '03.422.099/0001-08' });
    }
  });
});

// Revisão /sales pós-leva 4, P2-3: o contato não se leu → o CNPJ não se sabe. Decidir por ele sumia com
// Subtotal/Desconto no cupom avulso e imprimia "N/A" no documento.
describe('P2-3 documento NÃO lido no cupom avulso', () => {
  const comDesconto: PrintOrderData = { ...semQuebra, desconto: 12.5, customerDocument: '', documentoNaoLido: true };

  it('a linha Desconto (e o Subtotal) NÃO somem', () => {
    expect(mostraDescontoLegado(comDesconto)).toBe(true);
    const h = imprimir(comDesconto);
    expect(h).toContain(`<span>Desconto:</span><span>- ${fmt(12.5)}</span>`);
    expect(h).toContain('<span>Subtotal:</span>');
  });

  it('o documento sai "—", nunca "N/A"', () => {
    const h = imprimir(comDesconto);
    expect(h).toContain('CPF/CNPJ: —');
    expect(h).not.toContain('N/A');
    expect(textoDocumentoDoCupom({ customerDocument: '', documentoNaoLido: true })).toBe('—');
  });

  it('controle: sem desconto de cabeçalho, não lido não inventa a linha', () => {
    expect(mostraDescontoLegado({ ...comDesconto, desconto: null })).toBe(false);
    expect(mostraDescontoLegado({ ...comDesconto, desconto: 0 })).toBe(false);
  });

  it('controle: documento LIDO e vazio segue "N/A"', () => {
    expect(textoDocumentoDoCupom({ customerDocument: '' })).toBe('N/A');
  });
});

// Leva 10 (/sales): sem código de condição, o "Prazo" diz QUAL ausência — o papel vazio é o de um pedido à vista.
describe('linha de Prazo do cupom (leva 10)', () => {
  it('"Prazo" diz QUAL ausência; "Vencimentos" some sem condição (e nunca vira o papel de à vista)', () => {
    expect(textoPrazoDoCupom({ condicaoAusente: 'nao_informada' })).toBe(PRAZO_NAO_INFORMADO);
    expect(textoPrazoDoCupom({ condicaoAusente: 'nao_lida' })).toBe(PRAZO_NAO_LIDO);
    expect(textoVencimentosDoCupom({ condicaoAusente: 'nao_lida', condPagamento: undefined, parcelaCode: undefined })).toBe('');
    expect(blocoCondicaoHtml({ condicaoAusente: 'nao_lida' }, '')).toContain(`<strong>Prazo:</strong> ${PRAZO_NAO_LIDO}`);
    expect(blocoCondicaoHtml({}, '')).toBe('');
  });

});
