import { formatPrecoOuAusente, linhaDoAjuste, totalLinhaOuAusente } from '@/lib/format';
import { textoDaCor } from '@/lib/cor-tinta';

interface OrderItem {
  description: string;
  /** `null` = quantidade NÃO SABIDA: a linha sai sem "Nx" e sem total — nunca 1 inventado. */
  quantity: number | null;
  /** `null` = preco NAO SABIDO (o Omie nao informou). Vai "-" na mensagem, nunca R$ 0,00. */
  unitPrice: number | null;
  /**
   * Total da linha JÁ CALCULADO por quem chama — p.ex. o líquido do desconto de item. Ausente =
   * quantidade × preço, como sempre. `null` = não sabido: sai "—", nunca a conta bruta nem R$ 0,00.
   */
  lineTotal?: number | null;
  tintCorId?: string;
  tintNomeCor?: string;
  /** 2.2 · B3: a conta do item não confirmou no Omie — sai "Valor a confirmar", nunca o preço do carrinho. */
  valorAConfirmar?: boolean;
}

interface ShareOrderParams {
  /**
   * Nome curto da empresa do pedido ("Oben", "Colacor", "Colacor SC") para o cabeçalho, ou `null`
   * quando o envio junta mais de uma (cada número já diz a sua). Obrigatório: o cabeçalho era
   * "Pedido Colacor" fixo, inclusive para pedido da Oben (revisão /sales #24).
   */
  empresa: string | null;
  customerName: string;
  items: OrderItem[];
  total: number;
  orderNumbers?: string[];
  /** Date = formata data+hora no fuso local; string = já formatada pelo caller
   *  (ex.: formatarDataPedido, que omite a hora fabricada de pedido do sync). */
  date?: Date | string;
  /**
   * Quebra do desconto de item, JÁ CONFERIDA por quem chama (Subtotal − Desconto = Total, em
   * centavos): a mensagem ganha Subtotal e Desconto antes do Total, com os rótulos do cupom impresso.
   * Ausente = a mensagem de sempre. Este módulo não confere conta nenhuma — escreve a que recebeu.
   */
  quebraDesconto?: { subtotalBruto: number; descontoTotal: number; itensApurados: number; ajusteArredondamento?: number };
  /**
   * B4 (rodada 2): quantos itens não têm preço (serviço a orçar). > 0 = a linha do item sai
   * "A orçar" e o total vira "Subtotal conhecido" + "Total a definir" — nunca R$ 0,00 nem um
   * "Total" que é só parte do pedido. Ausente/0 = a mensagem de sempre.
   */
  itensAOrcar?: number;
  /** Leva 11 /sales (P2-3): pedido de venda rotula "Total dos produtos" (frete/ST/IPI do Omie ficam fora). */
  rotuloTotal?: 'produtos';
  /** Janela aberta no clique (`reservarJanela`) por quem esperou dados antes — sem ela, `window.open`. */
  janela?: Window | null;
}

export function shareOrderViaWhatsApp({
  empresa,
  customerName,
  items,
  total,
  orderNumbers = [],
  date = new Date(),
  quebraDesconto,
  itensAOrcar = 0,
  rotuloTotal,
  janela,
}: ShareOrderParams) {
  const itemsList = items
    .map(
      (item) => {
        // A cor que se sabe (o sync grava quase sempre só o nome) — a mesma régua do cupom.
        const cor = textoDaCor(item.tintCorId, item.tintNomeCor, item.description);
        const tintInfo = cor !== null ? ` (Cor: ${cor})` : '';
        // `quantity * unitPrice` com unitPrice null da 0 em JavaScript — a linha sairia como
        // "R$ 0,00" numa mensagem que vai PARA O CLIENTE, afirmando preco que ninguem apurou.
        // `lineTotal` null também não cai na conta bruta: é "não sei o líquido", e sai "—".
        // Quantidade não sabida: sem total (o helper leria a ausência como 1).
        const totalLinha =
          item.lineTotal !== undefined ? item.lineTotal : item.quantity === null ? null : totalLinhaOuAusente(item.quantity, item.unitPrice);
        const valor = item.valorAConfirmar === true && item.unitPrice === null
          ? 'Valor a confirmar'
          : itensAOrcar > 0 && item.unitPrice === null ? 'A orçar' : formatPrecoOuAusente(totalLinha);
        // Quantidade não sabida (afiação com `quantity` ausente): sem "1x" inventado.
        if (item.quantity === null) return `• ${item.description}${tintInfo} (qtd. não informada) - ${valor}`;
        return `• ${item.quantity}x ${item.description}${tintInfo} - ${valor}`;
      }
    )
    .join('\n');

  const orderInfo = orderNumbers.length > 0 ? `\nPedido(s): ${orderNumbers.join(' + ')}` : '';

  // Com item de desconto não apurado, o rótulo diz quantos entraram na soma — como no cupom.
  const descontoParcial = quebraDesconto && quebraDesconto.itensApurados < items.length
    ? ` (${quebraDesconto.itensApurados} de ${items.length} itens)`
    : '';
  const ajusteDesconto = linhaDoAjuste(quebraDesconto?.ajusteArredondamento);
  const descontoInfo = quebraDesconto
    ? `Subtotal: ${formatPrecoOuAusente(quebraDesconto.subtotalBruto)}\n` +
      `Desconto${descontoParcial}: - ${formatPrecoOuAusente(quebraDesconto.descontoTotal)}\n` +
      (ajusteDesconto ? `Ajuste de arredondamento: ${ajusteDesconto.sinal} ${formatPrecoOuAusente(ajusteDesconto.valor)}\n` : '')
    : '';

  const dateStr = typeof date === 'string'
    ? date
    : date.toLocaleDateString('pt-BR', {
        day: '2-digit',
        month: '2-digit',
        year: 'numeric',
        hour: '2-digit',
        minute: '2-digit',
      });

  // 2.2 · B3: total ilegível (NaN) sai "—", nunca "R$ NaN".
  const totalFmt = Number.isFinite(total) ? total.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' }) : '—';
  const comValorAConfirmar = items.some((i) => i.valorAConfirmar === true && i.unitPrice === null);
  const totalInfo = itensAOrcar > 0
    ? `*Subtotal conhecido: ${totalFmt}*\nTotal a definir: ${itensAOrcar} ${itensAOrcar === 1 ? 'item' : 'itens'} ${comValorAConfirmar ? 'com valor a confirmar' : 'a orçar'}`
    : `*${rotuloTotal === 'produtos' ? 'Total dos produtos' : 'Total'}: ${totalFmt}*`;

  const titulo = empresa ? `*Pedido ${empresa}*` : '*Pedido*';
  const msg = `${titulo}\n\nCliente: ${customerName}${orderInfo}\n\nItens:\n${itemsList}\n\n${descontoInfo}${totalInfo}\n\nData: ${dateStr}`;

  const whatsappUrl = `https://wa.me/?text=${encodeURIComponent(msg)}`;
  if (janela?.closed) throw new Error('janela do WhatsApp fechada antes de a mensagem ficar pronta');
  if (janela) {
    // Janela aberta no clique (revisão /sales #47): ela leva ao WhatsApp sem a referência à nossa aba.
    janela.opener = null;
    janela.location.href = whatsappUrl;
    return;
  }
  window.open(whatsappUrl, '_blank');
}
