import type { PrintOrderData } from '@/components/OrderPrintLayout';
import { DELIVERY_FEES } from '@/types';
import type {
  CompanyProfile,
  FormaPagamento,
  OmieCustomer,
  ProductCartItem,
  ServiceCartItem,
} from '@/hooks/unifiedOrder/types';
import type { DeliveryOption } from '@/types';
import { findParcelaDesc, getToolName, precoServicoParaExibicao } from './helpers';
// Impressão sai do app: razão de MEI sem o CPF do titular (M1, 2026-11-11). `razao_fiscal` nunca vem aqui.
import { razaoSemCpf } from '@/lib/omie/razao-exibicao';
import { receitaLiquidaItem } from '@/lib/pedido/desconto-item';
import { somaDasLinhasEmCentavos } from '@/lib/pedido/centavos';

/**
 * Total da 1ª via = soma das linhas JÁ arredondadas em centavos (#4426), como o cabeçalho que a ingestão grava — senão
 * as linhas impressas não somam o total do papel. Linha ilegível (NaN) → o subtotal do carrinho, como antes.
 */
function totalImpresso(itens: ReadonlyArray<{ quantity: number; unit_price: number }>, doCarrinho: number): number {
  const c = somaDasLinhasEmCentavos(itens, (it) => [it.quantity, it.unit_price] as const);
  return Number.isFinite(c) ? c / 100 : doCarrinho;
}
import type { ContasConfirmadas } from './contasConfirmadas';

interface BuildPrintDataParams {
  customer: OmieCustomer;
  customerAddress: string | undefined;
  customerPhone: string;
  obenProductItems: ProductCartItem[];
  colacorProductItems: ProductCartItem[];
  serviceItems: ServiceCartItem[];
  obenSubtotal: number;
  colacorSubtotal: number;
  serviceSubtotal: number;
  parcelaOben: string;
  parcelaColacor: string;
  formasPagamentoOben: FormaPagamento[];
  formasPagamentoColacor: FormaPagamento[];
  afiacaoMethod: string;
  deliveryOption: DeliveryOption;
  notes: string;
  results: string[];
  companyProfiles: Record<string, CompanyProfile>;
  getServicePrice: (item: ServiceCartItem) => number | null;
  /** L2-b: só a conta que o Omie confirmou ganha cupom — a pendente/bloqueada sairia com
   *  "(pendente ERP)" no lugar do PV, imprimindo como pedido o que o ERP não tem. */
  contasConfirmadas: ContasConfirmadas;
}

export function buildPrintData(params: BuildPrintDataParams): PrintOrderData[] {
  const {
    customer, customerAddress, customerPhone,
    obenProductItems, colacorProductItems, serviceItems,
    obenSubtotal, colacorSubtotal, serviceSubtotal,
    parcelaOben, parcelaColacor,
    formasPagamentoOben, formasPagamentoColacor,
    afiacaoMethod, deliveryOption, notes, results, companyProfiles,
    getServicePrice, contasConfirmadas,
  } = params;

  const dateShort = new Date().toLocaleDateString('pt-BR');
  const printDataList: PrintOrderData[] = [];

  if (contasConfirmadas.oben && obenProductItems.length > 0) {
    const obenOrderNum = results.find(r => r.startsWith('PV Oben'))?.replace('PV Oben ', '') || '';
    const obenProfile = companyProfiles.oben;
    printDataList.push({
      companyName: obenProfile?.legal_name || 'OBEN COMÉRCIO LTDA',
      companyCnpj: obenProfile?.cnpj || '51.027.034/0001-00',
      companyPhone: obenProfile?.phone || '(37) 9987-8190',
      companyAddress: obenProfile?.address || 'Av. Primeiro de Junho, 70 – Centro, Divinópolis/MG – CEP: 35.500-002',
      orderNumber: obenOrderNum,
      date: dateShort,
      customerName: razaoSemCpf(customer.razao_social),
      customerDocument: customer.cnpj_cpf || '',
      customerAddress,
      customerPhone,
      condPagamento: findParcelaDesc(parcelaOben, formasPagamentoOben),
      parcelaCode: parcelaOben,
      items: obenProductItems.map(c => ({
        codigo: c.product.codigo,
        descricao: c.product.descricao,
        quantidade: c.quantity,
        unidade: c.product.unidade,
        valorUnitario: c.unit_price,
        // Linha em centavos exatos por linha, a régua do cabeçalho e da reimpressão em /sales (#4426): o
        // `q × v` em double imprimia 3 × 10,075 = R$ 30,22 aqui e R$ 30,23 na reimpressão do mesmo pedido.
        valorTotal: receitaLiquidaItem(c.unit_price, c.quantity, 0),
        tintCorId: c.tint_cor_id,
        tintNomeCor: c.tint_nome_cor,
      })),
      subtotal: totalImpresso(obenProductItems, obenSubtotal),
      desconto: 0,
      frete: 0,
      total: totalImpresso(obenProductItems, obenSubtotal),
      observacoes: notes || undefined,
      isOben: true,
    });
  }

  if (contasConfirmadas.colacor && colacorProductItems.length > 0) {
    const colacorOrderNum = results.find(r => r.startsWith('PV Colacor'))?.replace('PV Colacor ', '') || '';
    const colacorProfile = companyProfiles.colacor;
    printDataList.push({
      companyName: colacorProfile?.legal_name || 'COLACOR COMERCIAL LTDA',
      companyCnpj: colacorProfile?.cnpj || '15.422.799/0001-81',
      companyPhone: colacorProfile?.phone || '(37) 3222-1035',
      companyAddress: colacorProfile?.address || 'Av. Primeiro de Junho, 48 – Centro, Divinópolis/MG – CEP: 35.500-002',
      orderNumber: colacorOrderNum,
      date: dateShort,
      customerName: razaoSemCpf(customer.razao_social),
      customerDocument: customer.cnpj_cpf || '',
      customerAddress,
      customerPhone,
      condPagamento: findParcelaDesc(parcelaColacor, formasPagamentoColacor),
      parcelaCode: parcelaColacor,
      items: colacorProductItems.map(c => ({
        codigo: c.product.codigo,
        descricao: c.product.descricao,
        quantidade: c.quantity,
        unidade: c.product.unidade,
        valorUnitario: c.unit_price,
        // Linha em centavos exatos por linha, a régua do cabeçalho e da reimpressão em /sales (#4426): o
        // `q × v` em double imprimia 3 × 10,075 = R$ 30,22 aqui e R$ 30,23 na reimpressão do mesmo pedido.
        valorTotal: receitaLiquidaItem(c.unit_price, c.quantity, 0),
      })),
      subtotal: totalImpresso(colacorProductItems, colacorSubtotal),
      desconto: 0,
      frete: 0,
      total: totalImpresso(colacorProductItems, colacorSubtotal),
      isOben: false,
    });
  }

  if (contasConfirmadas.afiacao && serviceItems.length > 0) {
    const afiacaoOrderNum = results.find(r => r.startsWith('OS'))?.replace('OS ', '') || '';
    const afiacaoProfile = companyProfiles.afiacao;
    printDataList.push({
      companyName: afiacaoProfile?.legal_name || 'COLACOR S.C LTDA',
      companyCnpj: afiacaoProfile?.cnpj || '55.555.305/0001-51',
      companyPhone: afiacaoProfile?.phone || '(37) 9987-8190',
      companyAddress: afiacaoProfile?.address || 'Av. Primeiro de Junho, 50 – Centro, Divinópolis/MG – CEP: 35.500-002',
      orderNumber: afiacaoOrderNum,
      date: dateShort,
      customerName: razaoSemCpf(customer.razao_social),
      customerDocument: customer.cnpj_cpf || '',
      customerAddress,
      customerPhone,
      condPagamento: afiacaoMethod === 'a_vista' ? 'À Vista' : afiacaoMethod,
      items: serviceItems.map(c => {
        // B4 (rodada 2): a orçar sai "—" no cupom (o layout já aceita null), nunca R$ 0,00.
        const price = precoServicoParaExibicao(getServicePrice(c));
        return {
          codigo: c.servico?.omie_codigo_servico?.toString() || '-',
          descricao: c.servico?.descricao || getToolName(c.userTool),
          quantidade: c.quantity,
          unidade: 'SV',
          valorUnitario: price,
          valorTotal: price === null ? null : price * c.quantity,
        };
      }),
      subtotal: serviceSubtotal,
      desconto: 0,
      frete: DELIVERY_FEES[deliveryOption],
      total: serviceSubtotal + DELIVERY_FEES[deliveryOption],
      isOben: false,
    });
  }

  return printDataList;
}
