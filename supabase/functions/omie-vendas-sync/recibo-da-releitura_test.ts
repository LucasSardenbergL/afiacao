// Testa o CÓDIGO REAL de recibo-da-releitura.ts no runtime real (Deno).
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-vendas-sync/recibo-da-releitura_test.ts
import { reciboDaReleitura } from "./recibo-da-releitura.ts";

function igual(veio: unknown, esperado: unknown, ctx: string) {
  const v = JSON.stringify(veio);
  const e = JSON.stringify(esperado);
  if (v !== e) throw new Error(`${ctx}: esperava ${e}, veio ${v}`);
}

/** Recusa com um trecho do motivo — nunca só "recusou". */
function recusa(r: ReturnType<typeof reciboDaReleitura>, trecho: string, ctx: string) {
  if (r.ok) throw new Error(`${ctx}: deveria recusar ("${trecho}")`);
  if (!r.motivo.includes(trecho)) throw new Error(`${ctx}: motivo sem "${trecho}": ${r.motivo}`);
}

const item = (sku: number, qtd: unknown, preco: unknown, extra: Record<string, unknown> = {}) => ({
  ide: { codigo_item: 900 + sku, codigo_item_integracao: sku },
  produto: { codigo_produto: sku, codigo: `C${sku}`, descricao: `Produto ${sku}`, unidade: "UN", quantidade: qtd, valor_unitario: preco, ...extra },
});

Deno.test("recibo: itens, total = soma CRUA (a régua da gravação), order_items e det do payload saem da RELEITURA", () => {
  const r = reciboDaReleitura({
    det: [item(11, 3, 0.335), item(12, 1, 10)],
    totalPedido: { valor_descontos: 0 },
    itensLocais: [],
  });
  if (!r.ok) throw new Error(r.motivo);
  // Soma crua, como o write-back da edição: a gravação exige |total − Σ qtd×preço| ≤ 0,01.
  igual(Math.abs(r.total - (3 * 0.335 + 10)) < 1e-9, true, "total cru");
  igual(r.items.map((i) => [i.omie_codigo_produto, i.quantidade, i.valor_unitario, i.desconto]),
    [[11, 3, 0.335, 0], [12, 1, 10, 0]], "items");
  igual(r.itens.map((i) => [i.omie_codigo_produto, i.quantity, i.unit_price, i.discount, i.omie_codigo_item]),
    [[11, 3, 0.335, 0, 911], [12, 1, 10, 0, 912]], "itens");
  igual(r.det[0], { ide: { codigo_item_integracao: 11 }, produto: { codigo_produto: 11, quantidade: 3, valor_unitario: 0.335 } }, "det");
});

Deno.test("recibo: ausente não é zero — sem quantidade, quantidade 0, sem preço ou sem produto RECUSA", () => {
  recusa(reciboDaReleitura({ det: [item(11, undefined, 10)], totalPedido: null, itensLocais: [] }), "quantidade positiva", "sem qtd");
  recusa(reciboDaReleitura({ det: [item(11, 0, 10)], totalPedido: null, itensLocais: [] }), "quantidade positiva", "qtd 0");
  recusa(reciboDaReleitura({ det: [item(11, -1, 10)], totalPedido: null, itensLocais: [] }), "quantidade positiva", "qtd negativa");
  recusa(reciboDaReleitura({ det: [item(11, 1, "")], totalPedido: null, itensLocais: [] }), "sem preço", "sem preço");
  recusa(reciboDaReleitura({ det: [{ produto: { quantidade: 1, valor_unitario: 1 } }], totalPedido: null, itensLocais: [] }), "código de produto", "sem sku");
  recusa(reciboDaReleitura({ det: [], totalPedido: null, itensLocais: [] }), "sem itens", "vazio");
});

Deno.test("recibo: preço 0 lido é dado (brinde), não ausência", () => {
  const r = reciboDaReleitura({ det: [item(11, 2, 0)], totalPedido: null, itensLocais: [] });
  if (!r.ok) throw new Error(r.motivo);
  igual(r.total, 0, "total 0 legítimo");
});

Deno.test("recibo: desconto no item ou na capa RECUSA (a gravação não aceita desconto)", () => {
  recusa(
    reciboDaReleitura({ det: [item(11, 1, 10, { tipo_desconto: "V", valor_desconto: 2 })], totalPedido: null, itensLocais: [] }),
    "desconto", "desconto no item",
  );
  recusa(
    reciboDaReleitura({ det: [item(11, 1, 10)], totalPedido: { valor_descontos: 3 }, itensLocais: [] }),
    "desconto", "desconto na capa",
  );
});

Deno.test("recibo: herda product_id e tint do recibo local só para SKU ÚNICO e com a mesma cor", () => {
  const r = reciboDaReleitura({
    det: [
      item(11, 1, 10, {}),
      item(12, 1, 10),
      item(12, 2, 10),
      { ...item(13, 1, 10), observacao: { obs_item: "Cor: Azul Mar" } },
    ],
    totalPedido: null,
    itensLocais: [
      { omie_codigo_produto: 11, product_id: "p-11", tint_cor_id: "cor-1", tint_nome_cor: "Branco Gelo", tint_formula_id: "f-1" },
      { omie_codigo_produto: 12, product_id: "p-12a" },
      { omie_codigo_produto: 12, product_id: "p-12b" },
      { omie_codigo_produto: 13, product_id: "p-13", tint_cor_id: "cor-3", tint_nome_cor: "Verde" },
    ],
  });
  if (!r.ok) throw new Error(r.motivo);
  igual([r.items[0].product_id, r.items[0].tint_cor_id, r.items[0].tint_nome_cor, r.items[0].tint_formula_id], ["p-11", "cor-1", "Branco Gelo", "f-1"], "sku único herda");
  igual([r.items[1].product_id ?? null, r.items[2].product_id ?? null], [null, null], "sku repetido no recibo NÃO herda (ambíguo)");
  igual(r.itens[1].product_id, null, "order_items sem product_id adivinhado");
  // A cor mudou no Omie: não herda a cor_id local; fica a cor lida.
  igual([r.items[3].tint_cor_id ?? null, r.items[3].tint_nome_cor], [null, "Azul Mar"], "cor trocada no Omie");
});

Deno.test("recibo: 3 linhas de 0,5 × 2,01 — o total não foge da soma crua (a gravação recusaria > 0,01)", () => {
  const r = reciboDaReleitura({ det: [item(11, 0.5, 2.01), item(12, 0.5, 2.01), item(13, 0.5, 2.01)], totalPedido: null, itensLocais: [] });
  if (!r.ok) throw new Error(r.motivo);
  const cru = r.itens.reduce((s, i) => s + (i.quantity as number) * (i.unit_price as number), 0);
  if (Math.abs(r.total - cru) > 0.01) throw new Error(`total ${r.total} foge da soma crua ${cru}`);
});

// ── Leva 9 (N1): a liberação relê também o CABEÇALHO (condição de pagamento e observação) ──────────────────────
import { cabecalhoDaReleitura, payloadDaLiberacao } from "./recibo-da-releitura.ts";

const PADRAO = "Pedido de venda via App Oben\n\nRECIBO";

Deno.test("cabeçalho: parcela e observação saem da RELEITURA (aninhado ou no topo)", () => {
  const aninhado = cabecalhoDaReleitura({
    consulta: { pedido_venda_produto: { cabecalho: { codigo_parcela: "000" }, observacoes: { obs_venda: "entregar de manhã" } } },
    padraoDaConta: PADRAO,
  });
  igual(aninhado, { ok: true, codigoParcela: "000", observacao: { lida: true, obsVenda: "entregar de manhã", notes: "entregar de manhã" } }, "aninhado");
  const topo = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "S41" }, observacoes: { obs_venda: "x" } }, padraoDaConta: PADRAO });
  igual(topo.ok && topo.codigoParcela, "S41", "topo");
});

Deno.test("cabeçalho: sem a condição de pagamento lida → RECUSA (nunca o prazo velho como se fosse lido)", () => {
  const motivo = (r: ReturnType<typeof cabecalhoDaReleitura>) => (r.ok ? "" : r.motivo);
  for (const [ctx, consulta] of [
    ["sem cabeçalho", { pedido_venda_produto: { observacoes: { obs_venda: "x" } } }],
    ["parcela vazia", { pedido_venda_produto: { cabecalho: { codigo_parcela: "  " } } }],
    ["parcela numérica (perde os zeros)", { pedido_venda_produto: { cabecalho: { codigo_parcela: 0 } } }],
    ["consulta nula", null],
  ] as const) {
    const r = cabecalhoDaReleitura({ consulta: consulta as Parameters<typeof cabecalhoDaReleitura>[0]["consulta"], padraoDaConta: PADRAO });
    if (r.ok) throw new Error(`${ctx}: deveria recusar`);
    if (!motivo(r).includes("sem a condição de pagamento")) throw new Error(`${ctx}: motivo errado: ${motivo(r)}`);
  }
});

Deno.test("cabeçalho: observação = só o padrão da conta (ou vazia) → notes NULL; ausente → não lida", () => {
  const padrao = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" }, observacoes: { obs_venda: PADRAO } }, padraoDaConta: PADRAO });
  igual(padrao.ok && padrao.observacao, { lida: true, obsVenda: PADRAO, notes: null }, "padrão da conta");
  const vazia = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" }, observacoes: { obs_venda: "" } }, padraoDaConta: PADRAO });
  igual(vazia.ok && vazia.observacao, { lida: true, obsVenda: "", notes: null }, "vazia");
  // O Omie devolvendo o padrão com CRLF e espaços a mais continua sendo "sem nota" (revisão leva 9).
  const crlf = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" }, observacoes: { obs_venda: "  Pedido de venda via App Oben\r\n\r\nRECIBO  " } }, padraoDaConta: PADRAO });
  igual(crlf.ok && crlf.observacao.lida && crlf.observacao.notes, null, "padrão com CRLF");
  const ausente = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" } }, padraoDaConta: PADRAO });
  igual(ausente.ok && ausente.observacao, { lida: false }, "ausente = não lida");
});

Deno.test("payload da liberação: det, parcela e observação RELIDOS; âncora do cliente e frete preservados", () => {
  const atual = {
    cabecalho: { codigo_cliente: 77, codigo_parcela: "030" },
    frete: { modalidade: "9" },
    observacoes: { obs_venda: "velha" },
    det: [{ velho: true }],
  };
  const det = [{ novo: true }];
  const lido = payloadDaLiberacao({ atual, det, cabecalho: { codigoParcela: "000", observacao: { lida: true, obsVenda: "nova", notes: "nova" } } });
  igual(lido, {
    cabecalho: { codigo_cliente: 77, codigo_parcela: "000" },
    frete: { modalidade: "9" },
    observacoes: { obs_venda: "nova" },
    det,
  }, "com observação lida");
  const semObs = payloadDaLiberacao({ atual, det, cabecalho: { codigoParcela: "000", observacao: { lida: false } } });
  igual((semObs.observacoes as Record<string, unknown>).obs_venda, "velha", "observação não lida fica a do app");
  igual(atual.cabecalho.codigo_parcela, "030", "não muta o atual");
  igual(payloadDaLiberacao({ atual: null, det, cabecalho: { codigoParcela: "001", observacao: { lida: false } } }).cabecalho, { codigo_parcela: "001" }, "payload ausente");
});
