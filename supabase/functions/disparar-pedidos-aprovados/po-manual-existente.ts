// Trava de PO DUPLICADO no disparo de pedido do portal Sayerlack com protocolo em mãos.
//
// O caso (pedido #4955, 2026-12-07): o disparo falhou (produto desativado no Omie) e o comprador lançou o PO 1358
// À MÃO com o contrato = protocolo do portal. A tela seguia oferecendo "Re-disparar", e esse caminho manda o pedido
// inteiro para o `IncluirPedCompra` — que não sabe do PO manual (o código de integração dele não é `AFI-<id>`) e
// criaria uma SEGUNDA compra da mesma mercadoria. A importadora e a varredura já detectavam `po_manual_no_omie` e não
// re-disparavam; o botão manual não tinha a mesma guarda.
//
// Régua do contrato = a de `sayerlack_vincular_po_manual` (migration 20261111110000): o protocolo é um TOKEN EXATO
// do `numero_contrato_fornecedor` (split '/' + trim; o composto "a/b" vale para os dois), nunca substring; PO
// `CANCELADO` não conta; status ausente conta como vivo (ausente ≠ cancelado). O PO `AFI-<este id>` é do próprio
// pedido (tentativa anterior com a resposta perdida) — esse NÃO trava: o `IncluirPedCompra` cai no "já cadastrado"
// e reconcilia, que é a recuperação de sempre.
//
// Módulo PURO (sem Deno/IO): a edge faz a leitura do espelho e decide com ele; `po-manual-existente_test.ts` prova.

/** O recorte de `purchase_orders_tracking` que a decisão lê. */
export interface LinhaPoEspelho {
  numero_pedido: string | null;
  omie_codigo_pedido: number | string | null;
  omie_codigo_integracao: string | null;
  numero_contrato_fornecedor: string | null;
  status: string | null;
}

/** Protocolo que a edge aceita consultar: só dígitos (é o que o portal emite). Outro formato ⇒ não consulta. */
export function protocoloConsultavel(protocolo: string | null | undefined): string | null {
  const p = String(protocolo ?? "").trim();
  return /^[0-9]{1,15}$/.test(p) ? p : null;
}

/**
 * Os POs do espelho que JÁ são a compra deste protocolo e não são do próprio pedido.
 * Lista vazia = pode seguir para o `IncluirPedCompra`; qualquer item = NÃO criar (seria duplicata).
 */
export function posManuaisDoProtocolo(
  linhas: readonly LinhaPoEspelho[],
  protocolo: string,
  pedidoId: number,
): LinhaPoEspelho[] {
  const proto = protocolo.trim();
  if (!proto) return [];
  const proprio = `AFI-${pedidoId}`;
  return linhas.filter((t) => {
    if (String(t.status ?? "").trim().toUpperCase() === "CANCELADO") return false;
    if (String(t.omie_codigo_integracao ?? "").trim() === proprio) return false;
    return String(t.numero_contrato_fornecedor ?? "")
      .split("/")
      .some((tok) => tok.trim() === proto);
  });
}

/** Mensagem da recusa: diz o que existe e o que fazer, sem oferecer novo disparo nem afirmar a origem do PO
 *  (pode ser manual, de outro pedido do app ou de tentativa anterior — Codex P3). */
export function mensagemPoManual(protocolo: string, pos: readonly LinhaPoEspelho[]): string {
  const nums = pos.map((p) => p.numero_pedido ?? `código ${p.omie_codigo_pedido ?? "?"}`).join(", ");
  return `Já existe pedido de compra no Omie com o contrato ${protocolo} (PO ${nums}) que não é deste pedido. ` +
    `Nada foi enviado — um novo PO duplicaria a compra. Confira no Omie a quem esse PO pertence antes de qualquer ação.`;
}
