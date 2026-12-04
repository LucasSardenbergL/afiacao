import { describe, it, expect, vi, beforeEach } from 'vitest';

vi.mock('../helpers', async (importOriginal) => ({
  precoServicoParaExibicao: (await importOriginal<typeof import('../helpers')>()).precoServicoParaExibicao,
  findParcelaDesc: vi.fn((codigo: string) => `desc:${codigo}`),
  getToolName: vi.fn(() => 'FerramentaMock'),
}));

import { buildPrintData } from '../buildPrintData';
import { subtotalDosProdutos } from '@/hooks/unifiedOrder/useCart';
import { DELIVERY_FEES } from '@/types';
import type { DeliveryOption } from '@/types';
import type {
  CompanyProfile,
  FormaPagamento,
  OmieCustomer,
  ProductCartItem,
  ServiceCartItem,
} from '@/hooks/unifiedOrder/types';

type Params = Parameters<typeof buildPrintData>[0];

const customer = {
  razao_social: 'ACME LTDA',
  cnpj_cpf: '12345678000199',
} as OmieCustomer;

function obenItem(over: Partial<ProductCartItem> = {}): ProductCartItem {
  return {
    type: 'product', account: 'oben', quantity: 2, unit_price: 10,
    tint_cor_id: 'cor-1', tint_nome_cor: 'Azul',
    product: { id: 'p1', codigo: 'C1', descricao: 'Lixa', unidade: 'UN', omie_codigo_produto: 'OBEN1' },
    ...over,
  } as unknown as ProductCartItem;
}
function colacorItem(): ProductCartItem {
  return {
    type: 'product', account: 'colacor', quantity: 1, unit_price: 50,
    product: { id: 'p2', codigo: 'C2', descricao: 'Disco', unidade: 'UN', omie_codigo_produto: 'COL1' },
  } as unknown as ProductCartItem;
}
function svcItem(): ServiceCartItem {
  return {
    type: 'service', quantity: 3,
    servico: { omie_codigo_servico: 999, descricao: 'Afiação' },
    userTool: {},
  } as unknown as ServiceCartItem;
}

function makeParams(over: Partial<Params> = {}): Params {
  return {
    customer,
    customerAddress: 'Rua X, 1',
    customerPhone: '11999999999',
    obenProductItems: [],
    colacorProductItems: [],
    serviceItems: [],
    obenSubtotal: 0,
    colacorSubtotal: 0,
    serviceSubtotal: 0,
    parcelaOben: '000',
    parcelaColacor: '000',
    formasPagamentoOben: [] as FormaPagamento[],
    formasPagamentoColacor: [] as FormaPagamento[],
    afiacaoMethod: 'a_vista',
    deliveryOption: 'balcao' as DeliveryOption,
    notes: '',
    results: [],
    companyProfiles: {} as Record<string, CompanyProfile>,
    getServicePrice: () => 25,
    contasConfirmadas: { oben: true, colacor: true, afiacao: true },
    ...over,
  };
}

beforeEach(() => vi.clearAllMocks());

describe('buildPrintData', () => {
  it('cliente MEI com o CPF na razão: os três blocos imprimem a razão mascarada, e a fiscal não aparece em lugar nenhum', () => {
    const mei = {
      razao_social: 'PEDRO ALVES COSTA 12345678901',
      razao_fiscal: 'PEDRO ALVES COSTA 12345678901',
      cnpj_cpf: '12345678000199',
    } as OmieCustomer;
    const blocos = buildPrintData(makeParams({
      customer: mei,
      obenProductItems: [obenItem()],
      colacorProductItems: [colacorItem()],
      serviceItems: [svcItem()],
    }));
    expect(blocos.map((b) => b.customerName)).toEqual([
      'PEDRO ALVES COSTA ***456789**',
      'PEDRO ALVES COSTA ***456789**',
      'PEDRO ALVES COSTA ***456789**',
    ]);
    expect(JSON.stringify(blocos)).not.toContain('12345678901');
  });

  it('carrinho vazio → array vazio', () => {
    expect(buildPrintData(makeParams())).toEqual([]);
  });

  it('só Oben → 1 bloco isOben, valorTotal = qtd × preço, tinta mapeada', () => {
    const [bloco, ...rest] = buildPrintData(makeParams({
      obenProductItems: [obenItem()],
      obenSubtotal: 20,
      results: ['PV Oben 12345'],
      notes: 'entregar amanhã',
    }));
    expect(rest).toHaveLength(0);
    expect(bloco.isOben).toBe(true);
    expect(bloco.orderNumber).toBe('12345');
    expect(bloco.subtotal).toBe(20);
    expect(bloco.total).toBe(20);
    expect(bloco.frete).toBe(0);
    expect(bloco.desconto).toBe(0);
    expect(bloco.observacoes).toBe('entregar amanhã');
    expect(bloco.condPagamento).toBe('desc:000'); // findParcelaDesc mockado
    expect(bloco.companyName).toBe('OBEN COMÉRCIO LTDA'); // fallback sem perfil
    expect(bloco.items).toHaveLength(1);
    expect(bloco.items[0]).toMatchObject({
      codigo: 'C1', descricao: 'Lixa', quantidade: 2, unidade: 'UN',
      valorUnitario: 10, valorTotal: 20, tintCorId: 'cor-1', tintNomeCor: 'Azul',
    });
  });

  it('só Colacor → 1 bloco não-Oben, orderNumber de "PV Colacor", sem campos de tinta', () => {
    const [bloco] = buildPrintData(makeParams({
      colacorProductItems: [colacorItem()],
      colacorSubtotal: 50,
      results: ['PV Colacor 67890'],
    }));
    expect(bloco.isOben).toBe(false);
    expect(bloco.orderNumber).toBe('67890');
    expect(bloco.total).toBe(50);
    expect(bloco.companyName).toBe('COLACOR COMERCIAL LTDA');
    expect(bloco.items[0]).toMatchObject({ codigo: 'C2', valorTotal: 50 });
    expect('tintCorId' in bloco.items[0]).toBe(false);
  });

  it('só Serviço → frete = DELIVERY_FEES[opção], total = subtotal + frete, preço via callback', () => {
    const opt: DeliveryOption = 'somente_entrega';
    const [bloco] = buildPrintData(makeParams({
      serviceItems: [svcItem()],
      serviceSubtotal: 75,
      results: ['OS 555'],
      deliveryOption: opt,
      getServicePrice: () => 25,
    }));
    expect(bloco.isOben).toBe(false);
    expect(bloco.orderNumber).toBe('555');
    expect(bloco.frete).toBe(DELIVERY_FEES[opt]);
    expect(bloco.total).toBe(75 + DELIVERY_FEES[opt]);
    expect(bloco.condPagamento).toBe('À Vista'); // afiacaoMethod a_vista
    expect(bloco.companyName).toBe('COLACOR S.C LTDA');
    expect(bloco.items[0]).toMatchObject({
      codigo: '999', descricao: 'Afiação', quantidade: 3, unidade: 'SV',
      valorUnitario: 25, valorTotal: 75,
    });
  });

  it('B4: serviço a orçar (preço null ou 0) sai "—" no cupom — valorUnitario/valorTotal null, nunca R$ 0,00', () => {
    for (const preco of [null, 0]) {
      const [bloco] = buildPrintData(makeParams({
        serviceItems: [svcItem()], serviceSubtotal: 0, results: ['OS 1'], getServicePrice: () => preco,
      }));
      expect(bloco.items[0].valorUnitario).toBeNull();
      expect(bloco.items[0].valorTotal).toBeNull();
    }
  });

  it('os três → 3 blocos na ordem Oben, Colacor, Serviço', () => {
    const blocos = buildPrintData(makeParams({
      obenProductItems: [obenItem()], obenSubtotal: 20,
      colacorProductItems: [colacorItem()], colacorSubtotal: 50,
      serviceItems: [svcItem()], serviceSubtotal: 75,
      results: ['PV Oben 1', 'PV Colacor 2', 'OS 3'],
    }));
    expect(blocos).toHaveLength(3);
    expect(blocos[0].isOben).toBe(true);
    expect(blocos[0].orderNumber).toBe('1');
    expect(blocos[1].orderNumber).toBe('2');
    expect(blocos[2].orderNumber).toBe('3');
  });

  it('perfis presentes sobrescrevem o fallback hardcoded', () => {
    const companyProfiles = {
      oben: { legal_name: 'OBEN CUSTOM', cnpj: '00.000.000/0001-00', phone: '(00) 0000', address: 'Rua Custom' },
    } as unknown as Record<string, CompanyProfile>;
    const [bloco] = buildPrintData(makeParams({
      obenProductItems: [obenItem()], obenSubtotal: 20,
      companyProfiles,
    }));
    expect(bloco.companyName).toBe('OBEN CUSTOM');
    expect(bloco.companyCnpj).toBe('00.000.000/0001-00');
    expect(bloco.companyPhone).toBe('(00) 0000');
    expect(bloco.companyAddress).toBe('Rua Custom');
  });

  it('results sem o prefixo correspondente → orderNumber vazio', () => {
    const [bloco] = buildPrintData(makeParams({
      obenProductItems: [obenItem()], obenSubtotal: 20,
      results: ['OS 999'], // nada de "PV Oben"
    }));
    expect(bloco.orderNumber).toBe('');
  });

  it('notes vazio → observacoes undefined; cnpj_cpf null → customerDocument vazio', () => {
    const [bloco] = buildPrintData(makeParams({
      customer: { razao_social: 'SEM DOC', cnpj_cpf: null } as unknown as OmieCustomer,
      obenProductItems: [obenItem()], obenSubtotal: 20,
      notes: '',
    }));
    expect(bloco.observacoes).toBeUndefined();
    expect(bloco.customerDocument).toBe('');
  });

  it('condPagamento de serviço faz passthrough quando não é a_vista', () => {
    const [bloco] = buildPrintData(makeParams({
      serviceItems: [svcItem()], serviceSubtotal: 75,
      afiacaoMethod: 'parcelado_3x',
    }));
    expect(bloco.condPagamento).toBe('parcelado_3x');
  });

  it('descricao de serviço cai pra getToolName quando servico.descricao ausente', () => {
    const semDesc = { type: 'service', quantity: 1, servico: { omie_codigo_servico: 7 }, userTool: {} } as unknown as ServiceCartItem;
    const [bloco] = buildPrintData(makeParams({
      serviceItems: [semDesc], serviceSubtotal: 10,
    }));
    expect(bloco.items[0].descricao).toBe('FerramentaMock');
    expect(bloco.items[0].codigo).toBe('7');
  });

  it('L2-b: envio parcial — só a conta CONFIRMADA ganha cupom; a pendente não imprime "(pendente ERP)" como PV', () => {
    const out = buildPrintData(makeParams({
      obenProductItems: [obenItem()],
      colacorProductItems: [colacorItem()],
      serviceItems: [svcItem()],
      results: ['PV Oben 123', 'PV Colacor (pendente ERP)', 'OS Afiação (pendente ERP)'],
      contasConfirmadas: { oben: true, colacor: false, afiacao: false },
    }));
    expect(out.map((d) => d.orderNumber)).toEqual(['123']);
    expect(out[0].isOben).toBe(true);
    expect(JSON.stringify(out)).not.toContain('pendente ERP');
  });

  it('L2-b: Oben pendente e Colacor confirmada → só a via da Colacor', () => {
    const out = buildPrintData(makeParams({
      obenProductItems: [obenItem()],
      colacorProductItems: [colacorItem()],
      results: ['PV Oben (bloqueado: crédito)', 'PV Colacor 456'],
      contasConfirmadas: { oben: false, colacor: true, afiacao: true },
    }));
    expect(out.map((d) => d.orderNumber)).toEqual(['456']);
    expect(out[0].isOben).toBe(false);
  });

  it('L2-b: controle — tudo confirmado imprime as três vias', () => {
    const out = buildPrintData(makeParams({
      obenProductItems: [obenItem()],
      colacorProductItems: [colacorItem()],
      serviceItems: [svcItem()],
      results: ['PV Oben 123', 'PV Colacor 456', 'OS 789'],
    }));
    expect(out.map((d) => d.orderNumber)).toEqual(['123', '456', '789']);
  });
});

describe('#4426 — 1ª via na régua da reimpressão: centavos por linha', () => {
  it('3 × 10,075 imprime R$ 30,23 (como a reimpressão em /sales); o total é o subtotal do carrinho, que soma as mesmas linhas', () => {
    const itens = [obenItem({ quantity: 3, unit_price: 10.075 }), obenItem({ quantity: 0.5, unit_price: 2.01 })];
    const [via] = buildPrintData(makeParams({ obenProductItems: itens, obenSubtotal: subtotalDosProdutos(itens) }));
    expect(via.items.map((i) => i.valorTotal)).toEqual([30.23, 1.01]);
    // Papel, tela e pedido gravado no MESMO número: as linhas impressas somam o total (Codex, 2ª rodada).
    expect(via.subtotal).toBe(31.24);
    expect(via.total).toBe(31.24);
  });
});
