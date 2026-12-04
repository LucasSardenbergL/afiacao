// Desconto de ITEM no cupom impresso — decide se a quebra (coluna Desconto + "Subtotal bruto −
// Desconto = TOTAL") vai para o papel, a partir de `order_items.desconto_valor`.
//
// POR QUE EXISTE: o cupom monta as linhas do jsonb `sales_orders.items`, que é BRUTO — a chave legado
// `desconto` do jsonb é sempre 0 e não pode mudar sozinha, porque a trigger de coerência do agregado
// a compara com `order_items.discount`. Desde o #2469 o cabeçalho (`subtotal`/`total`) é LÍQUIDO:
// no pedido real oben 12183048572 as linhas somavam 1.629,25 sob um TOTAL de 1.489,34, sem nada no
// papel que explicasse os R$ 139,91. O desconto de cada linha só existe em order_items.
//
// A RÉGUA (decisões do founder, 2026-09-14):
//   1. A quebra só sai quando FECHA: Subtotal bruto − Desconto = TOTAL gravado, em CENTAVOS — a conta
//      que o cliente faz no papel. Não fechou (cabeçalho ainda bruto porque o deploy/reprocess do
//      #2469 não o alcançou, desconto sem par no jsonb, item sem preço) → o cupom sai COMO HOJE e a
//      equipe recebe um aviso. Nunca vai ao papel uma conta que não fecha.
//      Exceção derivada (follow-up 2 do #4426): com todas as linhas apuradas e as linhas do papel somando o TOTAL,
//      a diferença de arredondamento por linha sai como "Ajuste de arredondamento" (Bruto − Desconto + Ajuste = TOTAL).
//      A conferência é exata em centavos, não "½ centavo por linha": o cabeçalho soma as linhas JÁ
//      arredondadas em centavos (leva 11) e o bruto daqui também (por linha, decimal exato — #4426),
//      então Σ bruto − Σ desconto já cai no centavo do total; folga por linha aceitaria, num pedido de
//      40 linhas, um cabeçalho BRUTO com R$ 0,15 de desconto e imprimiria uma conta errada.
//   2. Sem desconto a explicar (nenhuma linha apurada, desconto zero, pedido sem order_items) → como
//      hoje, sem aviso. Zero apurado não muda o cupom de ninguém.
//   3. Linha não apurada (desconto_valor NULL) no meio de apuradas sai "—", nunca R$ 0,00.
//   4. Leitura de order_items que FALHOU → como hoje, COM aviso: "não consegui ler" não é "não há".
import { formatPrecoOuAusente } from '@/lib/format';
import { finitoNaoNegativo } from '@/lib/pedido/desconto-item';
import { centavosDaLinhaExata, centavosDoValor, reaisDosCentavos } from '@/lib/pedido/centavos';

/** Linha de `order_items` com o que o cupom precisa para casar com o jsonb e descontar. */
export interface LinhaDescontoItem {
  omie_codigo_produto: number | null;
  quantity: number | null;
  unit_price: number | null;
  /** R$ da LINHA inteira. `null` = não apurado — diferente de 0 ("o Omie informou que não há"). */
  desconto_valor: number | null;
}

/** O que se sabe do order_items de UM pedido na hora de imprimir. */
export type LeituraDescontosItens =
  | { estado: 'lida'; linhas: LinhaDescontoItem[] }
  /** a leitura não aconteceu (erro, sem rede, ainda carregando) — NÃO é "sem desconto" */
  | { estado: 'falhou' }
  /** pedido que não tem order_items por desenho (afiação, tabela `orders`) */
  | { estado: 'nao-se-aplica' };

type DescontoDoCupom =
  | {
      quebra: false;
      aviso: string | null;
      /**
       * Desconto APURADO nas linhas (R$) que não fecha com o total gravado — só quando há desconto a
       * explicar e a conta não fecha. O painel mostra a divergência (revisão /sales #23); o cupom, não.
       */
      divergencia?: { apurado: number; totalGravado: number | null };
    }
  | {
      quebra: true;
      /** desconto de cada item do jsonb, na MESMA ordem dos itens; `null` = não apurado ("—") */
      descontoPorItem: Array<number | null>;
      subtotalBruto: number;
      descontoTotal: number;
      itensApurados: number;
      /**
       * Ajuste de arredondamento (R$, com sinal) para que Subtotal bruto − Desconto + Ajuste = TOTAL. Quase sempre 0.
       * Não é folga: é exatamente a diferença entre arredondar cada linha líquida (round(q × u − d), o cabeçalho) e
       * arredondar bruto e desconto separados. Ex.: 0,5 × 20,25 = 10,125 com desconto 10,13 → a linha vale −0,01, não 0.
       */
      ajusteArredondamento: number;
    };


/** Item do jsonb `sales_orders.items` — só o que identifica a linha. */
interface ItemDoCupom {
  omie_codigo_produto?: unknown;
  quantidade?: unknown;
  valor_unitario?: unknown;
}

const AVISO_LEITURA_FALHOU =
  'não foi possível ler o desconto dos itens — o cupom saiu sem a coluna de desconto. Tente imprimir de novo.';

const centavos = (valor: number) => Math.round(valor * 100);

// Soma só o que conhece: a linha não apurada fica FORA da soma, nunca entra como 0.
const somarConhecidos = (valores: Array<number | null>) =>
  valores.reduce<number>((acc, v) => (v === null ? acc : acc + v), 0);

// Identidade da linha: (produto, quantidade, preço) — a mesma que a trigger de coerência do agregado
// usa para exigir que jsonb e order_items descrevam os mesmos itens. Sem os três, não há como casar.
function chaveDaLinha(produto: unknown, quantidade: unknown, preco: unknown): string | null {
  const p = finitoNaoNegativo(produto);
  const q = finitoNaoNegativo(quantidade);
  const u = finitoNaoNegativo(preco);
  return p === null || q === null || u === null ? null : `${p}|${q}|${u}`;
}

function casarDescontos(itens: ReadonlyArray<ItemDoCupom>, linhas: ReadonlyArray<LinhaDescontoItem>): Array<number | null> {
  const porChave = new Map<string, Array<number | null>>();
  for (const linha of linhas) {
    const chave = chaveDaLinha(linha.omie_codigo_produto, linha.quantity, linha.unit_price);
    if (chave === null) continue;
    const grupo = porChave.get(chave);
    const desconto = finitoNaoNegativo(linha.desconto_valor);
    if (grupo) grupo.push(desconto);
    else porChave.set(chave, [desconto]);
  }
  const consumidas = new Map<string, number>();
  return itens.map((item) => {
    const chave = chaveDaLinha(item.omie_codigo_produto, item.quantidade, item.valor_unitario);
    const grupo = chave === null ? undefined : porChave.get(chave);
    if (chave === null || !grupo) return null;
    // Linhas indistinguíveis (mesmo produto, quantidade e preço — p.ex. duas cores da mesma base)
    // com descontos DIFERENTES: não há como saber qual item do papel levou qual. Nenhum leva.
    if (grupo.some((d) => d !== grupo[0])) return null;
    const usadas = consumidas.get(chave) ?? 0;
    if (usadas >= grupo.length) return null;
    consumidas.set(chave, usadas + 1);
    return grupo[0];
  });
}

export function resolverDescontoCupom(
  itens: ReadonlyArray<ItemDoCupom>,
  leitura: LeituraDescontosItens,
  totalGravado: number | null | undefined,
): DescontoDoCupom {
  if (leitura.estado === 'nao-se-aplica') return { quebra: false, aviso: null };
  if (leitura.estado === 'falhou') return { quebra: false, aviso: AVISO_LEITURA_FALHOU };

  // O desconto que o pedido TEM, medido nas linhas — casem ou não com o papel. É contra ele que se
  // confere o que foi casado: desconto que não achou item não pode sumir em silêncio.
  const apurado = centavos(somarConhecidos(leitura.linhas.map((l) => finitoNaoNegativo(l.desconto_valor))));
  if (apurado === 0) return { quebra: false, aviso: null };

  const descontoPorItem = casarDescontos(itens, leitura.linhas);
  const desconto = centavos(somarConhecidos(descontoPorItem));
  // Bruto em centavos POR LINHA sobre o decimal exato — a régua do cabeçalho (`centavosDaLinhaExata`, #4426).
  // Era Σ(q × u) em double arredondado UMA vez: 0,5 × 2,01 somava 1.0049999… e a conta não batia com o total
  // gravado, que já soma linhas arredondadas. Linha ilegível (ausente, ou NaN fora do inteiro seguro) → null.
  const brutos = itens.map((item) => {
    const q = finitoNaoNegativo(item.quantidade);
    const u = finitoNaoNegativo(item.valor_unitario);
    if (q === null || u === null) return null;
    const c = centavosDaLinhaExata(q, u);
    return Number.isFinite(c) ? c : null;
  });
  const bruto = brutos.includes(null) ? null : somarConhecidos(brutos);
  const total = finitoNaoNegativo(totalGravado);

  // Com TODAS as linhas apuradas, o papel mostra o líquido de cada uma (round(q × u − d) por linha, `receitaLiquidaItem`)
  // — e essas linhas também têm de somar o TOTAL. Bruto − desconto sozinho não garante: com desconto que o Omie
  // arredondou acima da base (0,5 × 20,25 = 10,125 e desconto 10,13), a linha vale −0,01 e Σ linhas = 30,79, enquanto
  // 40,93 − 10,13 = 30,80 (Codex, #4426). Qualquer uma das duas contas sem fechar → sem quebra, com aviso: nunca vai ao
  // papel uma conta que não fecha, em nenhuma das duas leituras que o cliente pode fazer.
  //
  // Ajuste de arredondamento (follow-up 2 do #4426): quando as linhas do papel FECHAM com o total, mas bruto − desconto
  // não (o caso acima: 30,79 contra 30,80), a quebra sai com uma linha "Ajuste de arredondamento" de −0,01 em vez de
  // sumir. O ajuste é DERIVADO, nunca tolerância: total − (bruto − desconto), aceito só com as linhas do papel somando
  // o total no centavo — o que já o limita a ±1 centavo por linha com desconto (o que arredondar a linha move). Com
  // alguma linha não apurada o papel mostra "—" nela, não há linhas a somar, e vale só bruto − desconto = total.
  const somaDasLinhasLiquidas = (() => {
    if (descontoPorItem.includes(null)) return null;
    let soma = 0n; // BigInt: linha líquida negativa não "desfaz" uma soma que já perdeu centavo no double
    for (const [i, item] of itens.entries()) {
      const q = finitoNaoNegativo(item.quantidade);
      const u = finitoNaoNegativo(item.valor_unitario);
      const d = descontoPorItem[i];
      if (q === null || u === null || d === null) return Number.NaN;
      const c = centavosDaLinhaExata(q, u, d);
      if (!Number.isFinite(c)) return Number.NaN;
      soma += BigInt(c);
    }
    return soma > BigInt(Number.MAX_SAFE_INTEGER) || soma < -BigInt(Number.MAX_SAFE_INTEGER) ? Number.NaN : Number(soma);
  })();
  // A coluna Desconto imprime cada desconto arredondado ao centavo; o rodapé declara o total. Desconto subcentavo
  // (0,004 + 0,004) imprimia R$ 0,00 + R$ 0,00 sob um rodapé de R$ 0,01 (Codex, 2ª rodada do #4426). As parcelas
  // impressas têm de somar o desconto declarado.
  const descontoImpresso = descontoPorItem.reduce<number>((acc, d) => (d === null ? acc : acc + centavosDoValor(d)), 0);
  // O total em centavos pelo decimal EXATO (`centavosDoValor`), não `Math.round(total × 100)`: um cabeçalho bruto
  // legado de 1,005 dava 100 no double (= Σ linhas) mas o formatador imprime R$ 1,01 — o papel diria
  // 1,02 − 0,01 − 0,01 = 1,01, uma conta que não fecha (Codex, follow-ups do #4426, P1).
  const totalEmCentavos = total === null ? null : centavosDoValor(total);
  const ajuste = bruto === null || totalEmCentavos === null ? null : totalEmCentavos - (bruto - desconto);
  const contaFecha =
    somaDasLinhasLiquidas === null
      ? ajuste === 0
      : totalEmCentavos !== null &&
        somaDasLinhasLiquidas === totalEmCentavos;
  const fecha =
    desconto === apurado &&
    descontoImpresso === desconto &&
    bruto !== null &&
    contaFecha;
  // O rodapé imprime bruto, desconto e ajuste em REAIS: cada um tem de ler de volta os centavos conferidos. Perto do
  // inteiro seguro, c / 100 vira outro centavo (77.000.000.000.000,06 − 0,17 imprimia um TOTAL de final ,90 que não
  // fecha — Codex, 2ª rodada). Não preserva → sem quebra, com aviso.
  const rodape =
    bruto === null || ajuste === null
      ? null
      : { bruto: reaisDosCentavos(bruto), desconto: reaisDosCentavos(desconto), ajuste: reaisDosCentavos(ajuste) };
  const rodapePreserva =
    rodape !== null && Number.isFinite(rodape.bruto) && Number.isFinite(rodape.desconto) && Number.isFinite(rodape.ajuste);
  if (!fecha || !rodapePreserva || rodape === null) {
    return {
      quebra: false,
      divergencia: { apurado: apurado / 100, totalGravado: total },
      aviso:
        `o desconto apurado dos itens (${formatPrecoOuAusente(apurado / 100)}) não fecha com o total gravado ` +
        `(${formatPrecoOuAusente(total)}) — o cupom saiu sem a coluna de desconto.`,
    };
  }
  return {
    quebra: true,
    descontoPorItem,
    subtotalBruto: rodape.bruto,
    descontoTotal: rodape.desconto,
    itensApurados: descontoPorItem.filter((d) => d !== null).length,
    ajusteArredondamento: rodape.ajuste,
  };
}

/**
 * A leitura de UM pedido dentro de uma leitura em LOTE. Pedido que o lote não cobriu — lote ainda
 * carregando, que falhou, ou de outra janela — é `falhou`, nunca `lida` vazia: lista vazia afirmaria
 * "não há desconto" sobre um pedido que ninguém leu.
 */
export function leituraDoPedido(
  porPedido: Record<string, LinhaDescontoItem[]> | undefined,
  pedidoId: string,
): LeituraDescontosItens {
  if (!porPedido || !Object.prototype.hasOwnProperty.call(porPedido, pedidoId)) return { estado: 'falhou' };
  return { estado: 'lida', linhas: porPedido[pedidoId] };
}

const AVISOS_NA_DESCRICAO = 5;

/**
 * Texto do toast da EQUIPE quando um ou mais cupons saem sem a quebra de desconto; `null` quando
 * nenhum avisou. O aviso nunca vai ao papel — quem imprime o mostra na tela. Num lote grande, a
 * descrição mostra os primeiros e conta o resto, para o toast não cobrir a tela.
 */
export function mensagemAvisoDesconto(
  avisos: ReadonlyArray<string | null | undefined>,
): { titulo: string; descricao: string } | null {
  const presentes = avisos.filter((aviso): aviso is string => typeof aviso === 'string' && aviso !== '');
  if (presentes.length === 0) return null;
  const titulo =
    presentes.length === 1
      ? 'Cupom impresso sem a coluna de desconto'
      : `${presentes.length} cupons impressos sem a coluna de desconto`;
  const linhas = presentes.slice(0, AVISOS_NA_DESCRICAO);
  const excedente = presentes.length - linhas.length;
  if (excedente > 0) linhas.push(`… e mais ${excedente}`);
  return { titulo, descricao: linhas.join('\n') };
}
