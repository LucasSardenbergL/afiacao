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

Deno.test("recibo: itens, total = soma POR LINHA em centavos (leva 11), order_items e det do payload saem da RELEITURA", () => {
  const r = reciboDaReleitura({
    det: [item(11, 3, 0.335), item(12, 1, 10)],
    totalPedido: { valor_descontos: 0 },
    itensLocais: [],
  });
  if (!r.ok) throw new Error(r.motivo);
  // Por linha, como o write-back da edição e a RPC (leva 11): round(3 × 0,335) = 1,01 (1,005 half-up) + 10.
  igual(r.total, 11.01, "total por linha");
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

Deno.test("recibo: 3 linhas de 0,5 × 2,01 — total = Σ round(linha) = 3,03, não a soma crua 3,015 (leva 11, P2-4)", () => {
  const r = reciboDaReleitura({ det: [item(11, 0.5, 2.01), item(12, 0.5, 2.01), item(13, 0.5, 2.01)], totalPedido: null, itensLocais: [] });
  if (!r.ok) throw new Error(r.motivo);
  igual(r.total, 3.03, "por linha");
  igual(r.items.map((i) => i.valor_total), [1.01, 1.01, 1.01], "valor_total da linha em centavos");
});

// ── Leva 9 (N1): a liberação relê também o CABEÇALHO (condição de pagamento e observação) ──────────────────────
import { cabecalhoDaReleitura, payloadDaLiberacao } from "./recibo-da-releitura.ts";

const PADRAO = "Pedido de venda via App Oben\n\nRECIBO";

Deno.test("cabeçalho: parcela e observação saem da RELEITURA (aninhado ou no topo)", () => {
  const aninhado = cabecalhoDaReleitura({
    consulta: { pedido_venda_produto: { cabecalho: { codigo_parcela: "000" }, observacoes: { obs_venda: "entregar de manhã" } } },
    padroesDaConta: [PADRAO],
  });
  igual(aninhado, { ok: true, codigoParcela: "000", observacao: { lida: true, obsVenda: "entregar de manhã", notes: "entregar de manhã" } }, "aninhado");
  const topo = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "S41" }, observacoes: { obs_venda: "x" } }, padroesDaConta: [PADRAO] });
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
    const r = cabecalhoDaReleitura({ consulta: consulta as Parameters<typeof cabecalhoDaReleitura>[0]["consulta"], padroesDaConta: [PADRAO] });
    if (r.ok) throw new Error(`${ctx}: deveria recusar`);
    if (!motivo(r).includes("sem a condição de pagamento")) throw new Error(`${ctx}: motivo errado: ${motivo(r)}`);
  }
});

Deno.test("cabeçalho: observação = só o padrão da conta (ou vazia) → notes NULL; ausente → não lida", () => {
  const padrao = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" }, observacoes: { obs_venda: PADRAO } }, padroesDaConta: [PADRAO] });
  igual(padrao.ok && padrao.observacao, { lida: true, obsVenda: PADRAO, notes: null }, "padrão da conta");
  const vazia = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" }, observacoes: { obs_venda: "" } }, padroesDaConta: [PADRAO] });
  igual(vazia.ok && vazia.observacao, { lida: true, obsVenda: "", notes: null }, "vazia");
  // O Omie devolvendo o padrão com CRLF e espaços a mais continua sendo "sem nota" (revisão leva 9).
  const crlf = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" }, observacoes: { obs_venda: "  Pedido de venda via App Oben\r\n\r\nRECIBO  " } }, padroesDaConta: [PADRAO] });
  igual(crlf.ok && crlf.observacao.lida && crlf.observacao.notes, null, "padrão com CRLF");
  const ausente = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "001" } }, padroesDaConta: [PADRAO] });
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

// ── Leva 10: os padrões REAIS da conta (vigente + antigo) e a ligação edge ↔ RPC ──────────────────────────────────
import { argsDaLiberacao } from "./recibo-da-releitura.ts";
import { OBS_PREFIX, padroesDaConta } from "./observacao-padrao.ts";

const PADRAO_ANTIGO_OBEN = padroesDaConta("oben")[1];

Deno.test("padrões da Oben: o vigente e o antigo ('via App ColaCor'), nada mais; Colacor só o seu", () => {
  igual(padroesDaConta("oben").length, 2, "oben");
  igual(padroesDaConta("oben")[0], OBS_PREFIX.oben, "vigente primeiro");
  igual(PADRAO_ANTIGO_OBEN.startsWith("Pedido de venda via App ColaCor\n\nRECIBO DE ENTREGA"), true, "antigo");
  igual(PADRAO_ANTIGO_OBEN.slice(31), OBS_PREFIX.oben.slice(28), "antigo = vigente com a 1ª linha antiga");
  igual(padroesDaConta("colacor"), [OBS_PREFIX.colacor], "colacor");
});

Deno.test("cabeçalho com o padrão REAL da Oben: antigo → sem nota; padrão + anexo → só o anexo; Colacor não reconhece o da Oben", () => {
  const ler = (obs: string, conta: "oben" | "colacor" = "oben") => {
    const r = cabecalhoDaReleitura({ consulta: { cabecalho: { codigo_parcela: "A28" }, observacoes: { obs_venda: obs } }, padroesDaConta: padroesDaConta(conta) });
    if (!r.ok || !r.observacao.lida) throw new Error("devia ler");
    return r.observacao.notes;
  };
  igual(ler(OBS_PREFIX.oben), null, "vigente");
  igual(ler(PADRAO_ANTIGO_OBEN), null, "antigo (7 PVs de abril)");
  igual(ler(PADRAO_ANTIGO_OBEN.replace(/\n/g, "\r\n")), null, "antigo com CRLF");
  igual(ler(`${PADRAO_ANTIGO_OBEN}\nCor: DORATO - BS - Qtd: 1`), "Cor: DORATO - BS - Qtd: 1", "antigo + Cor anexada");
  igual(ler(`${OBS_PREFIX.oben}\nentregar sexta`), "entregar sexta", "vigente + nota do vendedor");
  igual(ler("entregar sexta"), "entregar sexta", "só a nota");
  igual(ler(`URGENTE\n${OBS_PREFIX.oben}`), "URGENTE", "nota ANTES do padrão (revisão do diff, P3)");
  igual(ler(`URGENTE\n${PADRAO_ANTIGO_OBEN}\nCor: X`), "URGENTE\nCor: X", "nota antes e Cor depois do padrão antigo");
  // Começar com o padrão SEM quebra de linha não é o padrão: o texto inteiro é a nota (não se corta palavra).
  igual(ler(`${OBS_PREFIX.colacor}X`, "colacor"), `${OBS_PREFIX.colacor}X`, "prefixo colado não é padrão");
  igual(ler(OBS_PREFIX.oben, "colacor"), OBS_PREFIX.oben, "padrão da Oben na Colacor é nota (conta certa importa)");
});

// Fixtures COMPARTILHADAS com db/test-pedido-edicao-cabecalho.sh (L1-L3), que executa a RPC real com elas. Mudou a
// ligação de propósito? Regenere com `REGRAVAR_FIXTURES=1 deno test …` e rode a prova PG17 — ela diz se a RPC concorda.
const ITENS_FIX = [
  { omie_codigo_produto: 11, quantity: 2, unit_price: 10, discount: 0 },
  { omie_codigo_produto: 12, quantity: 1, unit_price: 5.5, discount: 0 },
];
const ITEMS_FIX = [
  { omie_codigo_produto: 11, quantidade: 2, valor_unitario: 10, desconto: 0, valor_total: 20 },
  { omie_codigo_produto: 12, quantidade: 1, valor_unitario: 5.5, desconto: 0, valor_total: 5.5 },
];
const CENARIOS_FIX: Array<[string, string, string, Record<string, unknown> | undefined]> = [
  ["nota", "10000000-0000-0000-0000-0000000000e1", "20000000-0000-0000-0000-0000000000e1", { obs_venda: `${OBS_PREFIX.oben}\nentregar sexta` }],
  ["padrao-antigo", "10000000-0000-0000-0000-0000000000e2", "20000000-0000-0000-0000-0000000000e2", { obs_venda: PADRAO_ANTIGO_OBEN }],
  ["nao-lida", "10000000-0000-0000-0000-0000000000e3", "20000000-0000-0000-0000-0000000000e3", undefined],
];

// O CI roda sem --allow-env: sem a permissão, nunca regrava (lê e compara).
const regravar = (() => {
  try {
    return Deno.env.get("REGRAVAR_FIXTURES") === "1";
  } catch {
    return false;
  }
})();

Deno.test("argsDaLiberacao ≡ fixtures args-liberacao-*.json (a prova PG17 executa a RPC com elas)", () => {
  for (const [nome, soId, token, observacoes] of CENARIOS_FIX) {
    const cab = cabecalhoDaReleitura({
      consulta: { cabecalho: { codigo_parcela: "000" }, ...(observacoes ? { observacoes } : {}) },
      padroesDaConta: padroesDaConta("oben"),
    });
    if (!cab.ok) throw new Error(`${nome}: cabeçalho devia ler`);
    const args = argsDaLiberacao({
      salesOrderId: soId,
      token,
      ator: "00000000-0000-0000-0000-0000000000a1",
      recibo: { items: ITEMS_FIX, itens: ITENS_FIX, total: 25.5, det: [] },
      payloadAtual: { cabecalho: { codigo_cliente: 77 } },
      cabecalho: cab,
      lidoEm: "2026-12-01T12:00:00.000Z",
    });
    const caminho = new URL(`./fixtures/args-liberacao-${nome}.json`, import.meta.url);
    const texto = JSON.stringify(args, null, 2) + "\n";
    if (regravar) Deno.writeTextFileSync(caminho, texto);
    igual(texto, Deno.readTextFileSync(caminho), `fixture ${nome}`);
  }
});

Deno.test("recibo: fatia dos escritores — linha exata (R$ 2 mi e duplo arredondamento), nunca o double de q × p", () => {
  const r = reciboDaReleitura({
    det: [item(11, 1000.3, 2096.95), item(12, 1.0229, 1.080262)],
    totalPedido: { valor_descontos: 0 },
    itensLocais: [],
  });
  if (!r.ok) throw new Error(r.motivo);
  // 2.097.579,085 → ,09 (o `toFixed(9)` dava ,08) e 1,1049999998 → 1,10 (dava 1,11): o `valor_da_linha` do SQL.
  igual(r.items.map((i) => i.valor_total), [2097579.09, 1.1], "linhas");
  igual(r.total, 2097580.19, "total = soma das linhas");
});

Deno.test("recibo: linha fora do inteiro seguro RECUSA, nunca vira número", () => {
  recusa(reciboDaReleitura({ det: [item(11, 1e3, 1e15)], totalPedido: null, itensLocais: [] }), "o valor do item 1", "overflow");
});

Deno.test("recibo: soma fora do inteiro seguro RECUSA (Codex P2), mesmo com cada linha legível", () => {
  recusa(
    reciboDaReleitura({
      det: [item(11, 1, 45000000000000), item(12, 1, 45000000000000), item(13, 1, 999999999999.99)],
      totalPedido: null,
      itensLocais: [],
    }),
    "centavos seguros",
    "soma",
  );
});
