// Transforma a resposta HTTP do Omie em payload, ou LANÇA. PURO (sem rede, sem banco): o `callOmie`
// só faz o fetch e delega para cá. Testes em resposta-omie_test.ts.
//
// POR QUE EXISTE (2026-12-27, alerta 914): a Colacor não teve pedido depois de 18/12. Quando o dia 18
// saiu da janela de 7 dias, o Omie passou a responder HTTP 500 com `Client-5113` "Não existem
// registros para a página [1]!" — o "lista vazia" do contrato dele — e a run gravava `error` a cada
// 2 h, até o alerta urgente. Janela sem pedido não é falha: não há o que reconciliar.
//
// A exceção é EXATA de propósito (parecer Codex, 2026-12-27): `ListarPedidos`, página 1, HTTP 500,
// código 5113 e a mensagem inteira, citando a página 1.
//   · Página > 1: a mesma fault na última página declarada fecharia `complete` com leitura truncada.
//   · Outro status/código, ou texto a mais (REDUNDANT, "aguarde"): é bloqueio, e a trava de cota
//     precisa ver o erro para registrar o prazo.
//   · `ListarPosEstoque`/`ListarProdutos`: lista vazia lá não é plausível e levaria a decisão sobre o
//     que FALTA (zerar estoque). Segue lançando.

const LISTA_VAZIA_NA_PAGINA_1 = /^(?:ERROR: )?N[ãa]o existem registros para a p[áa]gina \[1\]!?$/;

function ehJanelaSemPedido(call: string, pagina: unknown, status: number, corpo: string): boolean {
  if (call !== "ListarPedidos" || pagina !== 1 || status !== 500) return false;
  try {
    // O parse é obrigatório: no texto cru o acento vem escapado (`N\u00e3o`) e a mensagem não casa.
    const c = JSON.parse(corpo) as { faultstring?: unknown; faultcode?: unknown } | null;
    return c?.faultcode === "SOAP-ENV:Client-5113" && typeof c.faultstring === "string" &&
      LISTA_VAZIA_NA_PAGINA_1.test(c.faultstring.trim());
  } catch {
    return false; // HTML de gateway, texto solto: falha de transporte.
  }
}

// deno-lint-ignore no-explicit-any
export function lerRespostaOmie(account: string, call: string, pagina: unknown, status: number, corpo: string): any { // eslint-disable-line @typescript-eslint/no-explicit-any
  // Página VAZIA, não "acabou": quem decide o fim é `avaliarPagina`, no laço.
  if (ehJanelaSemPedido(call, pagina, status, corpo)) return {};
  // HTTP não-2xx LANÇA antes de o corpo virar payload. Sem isto, um 429/5xx cujo corpo parseia
  // SEM `faultstring` (o `{}` de proxy/gateway) devolvia um objeto sem total e sem lista — e os
  // três laços do index.ts leem isso como página vazia no fim declarado, isto é, EOF. Os guards
  // de _shared/omie-paginacao.ts não alcançam o que o wrapper já entregou como resposta boa:
  // a classe entra uma camada ACIMA da que eles fecham.
  if (status < 200 || status > 299) {
    throw new Error(`Omie (${account}) HTTP ${status}: ${corpo.slice(0, 300)}`);
  }
  const result = JSON.parse(corpo);
  if (result.faultstring) throw new Error(`Omie (${account}): ${result.faultstring}`);
  return result;
}
