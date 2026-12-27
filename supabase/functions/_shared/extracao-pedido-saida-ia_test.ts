// Testa o CÓDIGO REAL de extracao-pedido-saida-ia.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/_shared/extracao-pedido-saida-ia_test.ts
//
// Foco: a quantidade string que FABRICA número ao somar (challenge do Codex); o
// tool_use múltiplo, que entregaria pedido parcial completo; e a FRONTEIRA DE
// SAÍDA — a IA não precifica: nenhum preço sai desta edge (montarRespostaAnalise
// + a canária `ia-nao-precifica-v1`, com controle de calibração).
import {
  apenasCampos,
  CAMPOS_SAIDA_PRODUTO,
  CAMPOS_SAIDA_SERVICO,
  CAMPOS_SAIDA_SUGESTAO,
  canariaSemPreco,
  documentoLegivel,
  extrairToolUseUnico,
  montarRespostaAnalise,
  MOTIVO_IDENTIFICADOR_INVALIDO,
  MOTIVO_QUANTIDADE_RECUSADA,
  numeroFinito,
  quantidadeFoiInferida,
  quantidadePedidaValida,
  type RespostaAnalise,
  sanitizarClienteIA,
  sanitizarItemIA,
  sanitizarListaIA,
  quantidadeEcoaProduto,
} from "./extracao-pedido-saida-ia.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(
      `${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`,
    );
  }
}

function assert(cond: boolean, msg: string) {
  if (!cond) throw new Error(msg);
}

// ─────────────────────────────── numeroFinito ───────────────────────────────

Deno.test("numeroFinito: aceita number finito e string numérica limpa", () => {
  assertEquals(numeroFinito(12.5), 12.5);
  assertEquals(numeroFinito("12.50"), 12.5);
  assertEquals(numeroFinito(" 7 "), 7);
  assertEquals(numeroFinito(0), 0);
  assertEquals(numeroFinito(-3), -3);
});

Deno.test("numeroFinito: valor AMBÍGUO não vira número (precisão > recall)", () => {
  // "12,50" é 12.5 ou 1250? Adivinhar aqui vira preço errado no pedido.
  for (const v of ["12,50", "R$ 12,50", "12.50.00", "doze", "", "  ", "1e3", "0x10"]) {
    assertEquals(numeroFinito(v), null, `entrada ${JSON.stringify(v)}`);
  }
});

Deno.test("numeroFinito: não-finito e não-escalar degradam para null", () => {
  for (const v of [NaN, Infinity, -Infinity, null, undefined, {}, [], true]) {
    assertEquals(numeroFinito(v), null, `entrada ${JSON.stringify(v)}`);
  }
});

// ────────────────────────────── quantidadePedidaValida ──────────────────────────────

Deno.test("quantidadePedidaValida: string vira number — fecha o 1 + \"2\" = \"12\"", () => {
  const q = quantidadePedidaValida("2");
  assertEquals(q, 2);
  assertEquals(typeof q, "number");
  assertEquals(1 + q, 3, "somar com item existente tem de dar 3, não \"12\"");
});

Deno.test("quantidadePedidaValida: inválida/ausente cai no default 1 do schema", () => {
  for (const v of [undefined, null, 0, -2, "abc", NaN, {}]) {
    assertEquals(quantidadePedidaValida(v), 1, `entrada ${JSON.stringify(v)}`);
  }
});

Deno.test("quantidadePedidaValida: fracionário é preservado (litro/kg são legítimos)", () => {
  assertEquals(quantidadePedidaValida(2.5), 2.5);
  assertEquals(quantidadePedidaValida("0.5"), 0.5);
});

// ─────────────────────────────── sanitizarItemIA ───────────────────────────────

Deno.test("sanitizarItemIA: quantity ausente vira 1 em vez de virar NaN no carrinho", () => {
  const item = sanitizarItemIA({ product_id: "p1" });
  assertEquals(item!.quantity, 1);
});

Deno.test("sanitizarItemIA: preserva os demais campos verbatim", () => {
  const item = sanitizarItemIA({
    product_id: "p1",
    codigo: "FL.6269.02",
    descricao: "Verniz PU",
    account: "oben",
    quantity: 2,
  });
  assertEquals(item!.codigo, "FL.6269.02");
  assertEquals(item!.descricao, "Verniz PU");
  assertEquals(item!.account, "oben");
});

Deno.test("sanitizarItemIA: omie_codigo_servico ilegível sai do item", () => {
  const item = sanitizarItemIA({ userToolId: "t1", omie_codigo_servico: "n/a" });
  assert(!("omie_codigo_servico" in item!), "código inválido não pode ir para o Omie");
});

Deno.test("sanitizarItemIA: não-objeto não vira item de pedido", () => {
  for (const v of ["texto", 42, null, undefined, ["a"]]) {
    assertEquals(sanitizarItemIA(v), null, `entrada ${JSON.stringify(v)}`);
  }
});

Deno.test("sanitizarListaIA: entrada não-array degrada para lista vazia", () => {
  assertEquals(sanitizarListaIA(null, []), []);
  assertEquals(sanitizarListaIA("x", []), []);
  assertEquals(sanitizarListaIA(undefined, []), []);
});

Deno.test("sanitizarListaIA: item inválido é descartado, os bons passam", () => {
  const out = sanitizarListaIA([
    { product_id: "p1", quantity: 1 },
    "lixo",
    { product_id: "p2", quantity: "3" },
  ], []);
  assertEquals(out.length, 2);
  assertEquals(out[1].quantity, 3);
});

Deno.test("#4413: quantidade PRESENTE e não positiva/ilegível sai em descartados; ausente segue o default 1 com selo", () => {
  const descartados: Array<{ descricao: string; motivo: string }> = [];
  const out = sanitizarListaIA([
    { userToolId: "t1", servico_descricao: "afiar serra", quantity: 0 },
    { product_id: "p1", descricao: "thinner", quantity: -2 },
    { product_id: "p2", codigo: "X1", quantity: "0" },
    { product_id: "p3", descricao: "lixa", quantity: "0,00" },
    { product_id: "p5", descricao: "disco", quantity: "-0,5" },
    { product_id: "p6", descricao: "massa", quantity: "doze" },
    { product_id: "p4" },
    { product_id: "p7", quantity: null },
    { product_id: "p8", quantity: "  " },
    { product_id: "p9", quantity: "2.5" },
    { product_id: "pA", descricao: "serra", quantity: " ", quantidade_explicita: true },
  ], descartados);
  assertEquals(out.map((i) => [i.product_id, i.quantity, i.quantidade_inferida]), [
    ["p4", 1, true], ["p7", 1, true], ["p8", 1, true], ["p9", 2.5, true],
  ]);
  assertEquals(descartados.map((d) => d.descricao), ["afiar serra", "thinner", "X1", "lixa", "disco", "massa", "serra"]);
  assertEquals(descartados.every((d) => d.motivo === MOTIVO_QUANTIDADE_RECUSADA), true);
});

Deno.test("#4413: identificador não-string descarta o item com motivo; texto não-string sai sem coerção", () => {
  const descartados: Array<{ descricao: string; motivo: string }> = [];
  const out = sanitizarListaIA([
    { type: "service", userToolId: 77, omie_codigo_servico: 900, descricao: "afiar" },
    { product_id: 7, descricao: "disco" },
    { type: 1, product_id: "p1", descricao: "lixa" },
    { product_id: "p2", codigo: 4403, account: 1, descricao: 12, reason: 2, notes: { x: 1 } },
  ], descartados);
  assertEquals(descartados.map((d) => [d.descricao, d.motivo]), [
    ["afiar", MOTIVO_IDENTIFICADOR_INVALIDO], ["disco", MOTIVO_IDENTIFICADOR_INVALIDO], ["lixa", MOTIVO_IDENTIFICADOR_INVALIDO],
  ]);
  assertEquals(out.length, 1);
  const item = out[0];
  assertEquals(["codigo", "account", "notes", "descricao"].some((k) => k in item), false);
  assertEquals(item.reason, "2"); // reason só agrupa/exibe: o número vira texto, não some
});

Deno.test("#4413: documentoLegivel — rótulo sai, CNPJ alfanumérico fica, o ambíguo é null", () => {
  assertEquals(documentoLegivel("CNPJ: 66.ABC.843/5356-90"), "66ABC843535690");
  assertEquals(documentoLegivel("66.ABC.843/5356-90"), "66ABC843535690");
  assertEquals(documentoLegivel("CPF 123.456.789-09"), "12345678909");
  assertEquals(documentoLegivel("11.444.777/0001-61"), "11444777000161");
  assertEquals(documentoLegivel("CPF/CNPJ: 11.444.777/0001-61"), "11444777000161"); // rótulo do cupom
  assertEquals(documentoLegivel("cpf / cnpj 123.456.789-09"), "12345678909");
  assertEquals(documentoLegivel("66ABC843535691"), null); // DV errado: não é CNPJ, e os dígitos não viram CPF
  assertEquals(documentoLegivel("CPF: 11444777000161"), null); // rótulo contradiz o tamanho
  assertEquals(documentoLegivel("123"), null); // sem rótulo, o tamanho ainda decide
  assertEquals(documentoLegivel("1234567890123"), null);
  assertEquals(documentoLegivel("CNPJ/CPF: 11.444.777/0001-61"), "11444777000161");
  assertEquals(documentoLegivel("CPF/CNPJ: 66..843/5356-90"), null); // máscara quebrada: os 11 dígitos não viram CPF
  assertEquals(documentoLegivel("66.843.535-690"), null); // separador fora da posição oficial
  assertEquals(documentoLegivel("114.447.770/0016-1"), null);
  assertEquals(documentoLegivel("CPF/CNPJ: N/A"), null);
  assertEquals(documentoLegivel(40188000100), null); // número perdeu o zero à esquerda
  assertEquals(documentoLegivel(""), null);
  assertEquals(documentoLegivel(null), null);
});

Deno.test("#4413: cliente com documento não-texto fica marcado como ilegível, sem coerção", () => {
  const c1 = sanitizarClienteIA({ nome_fantasia: "Lohan", cnpj_cpf: 40188000100 })!;
  assertEquals(["cnpj_cpf" in c1, c1.documento_ilegivel], [false, true]);
  const c2 = sanitizarClienteIA({ nome_fantasia: "Lohan", cnpj_cpf: { valor: "11.444.777/0001-61" } })!;
  assertEquals(["cnpj_cpf" in c2, c2.documento_ilegivel], [false, true]);
  const c4 = sanitizarClienteIA({ nome_fantasia: "Lohan", cnpj_cpf: "11444777000161", documento_ilegivel: true })!;
  assertEquals(c4.documento_ilegivel, undefined); // a marca é nossa, não da IA
  const c3 = sanitizarClienteIA({ nome_fantasia: "Lohan", cnpj_cpf: null })!;
  assertEquals(c3.documento_ilegivel, undefined);
});

// ───────────────────────────── extrairToolUseUnico ─────────────────────────────

Deno.test("extrairToolUseUnico: um bloco devolve o input", () => {
  const r = extrairToolUseUnico([
    { type: "text" },
    { type: "tool_use", input: { products: [] } },
  ]);
  assert(r.ok, "deveria aceitar um bloco");
  if (!r.ok) return;
  assertEquals(r.input, { products: [] });
});

Deno.test("extrairToolUseUnico: DOIS blocos são recusados, não silenciosamente cortados", () => {
  // Sem disable_parallel_tool_use o modelo pode emitir um bloco por grupo de
  // itens; pegar o primeiro entregaria pedido PARCIAL com cara de completo.
  const r = extrairToolUseUnico([
    { type: "tool_use", input: { products: [{ id: "a" }] } },
    { type: "tool_use", input: { products: [{ id: "b" }] } },
  ]);
  assert(!r.ok, "dois blocos têm de ser recusados");
  if (r.ok) return;
  assertEquals(r.motivo, "multiplo");
  assertEquals(r.quantidade, 2);
});

Deno.test("extrairToolUseUnico: nenhum bloco é 'ausente', distinto de 'multiplo'", () => {
  const r = extrairToolUseUnico([{ type: "text" }]);
  assert(!r.ok, "deveria recusar");
  if (r.ok) return;
  assertEquals(r.motivo, "ausente");
  assertEquals(r.quantidade, 0);
});

// ─────────────────── fronteira de SAÍDA: a IA não precifica ───────────────────

/** A forma VELHA do corpo de resposta: os arrays iam como estavam (spread), preço junto. */
function montarFormaVelha(entrada: Parameters<typeof montarRespostaAnalise>[0]): RespostaAnalise {
  return {
    products: entrada.products.map((p) => ({ ...p }) as Record<string, unknown>),
    services: entrada.services.map((p) => ({ ...p }) as Record<string, unknown>),
    suggestions: entrada.suggestions.map((p) => ({ ...p }) as Record<string, unknown>),
    descartados: [],
    customer: entrada.customer,
    imagens_rejeitadas: entrada.imagens_rejeitadas,
    message: entrada.message,
  };
}

const ENTRADA_COM_PRECO = {
  products: [
    // o que o LLM devolvia (ele via só a TABELA no prompt) + o que o resgate preenchia
    { product_id: "p1", codigo: "FL.1", descricao: "Verniz", quantity: 2, account: "oben", unit_price: 30.5, notes: "urgente" },
    // campo alucinado com nome de preço que nenhuma lista de bloqueio previa
    { product_id: "p2", quantity: 1, account: "colacor", preco: 12, valor: 7 },
  ],
  services: [{ userToolId: "t1", omie_codigo_servico: 900, servico_descricao: "Afiação", quantity: 1, unit_price: 50 }],
  suggestions: [
    { type: "product", product_id: "p3", descricao: "Thinner", reason: "histórico", quantity: 1, account: "oben", unit_price: 99 },
  ],
  customer: { nome_fantasia: "X" },
  imagens_rejeitadas: [],
  message: "ok",
};

Deno.test("montarRespostaAnalise: NENHUM preço sai — unit_price do LLM, `preco` alucinado, nem em serviço", () => {
  const out = montarRespostaAnalise(ENTRADA_COM_PRECO);
  for (const item of [...out.products, ...out.services, ...out.suggestions]) {
    const chavesDePreco = Object.keys(item).filter((k) => /pre[cç]o|price|valor/i.test(k));
    assertEquals(chavesDePreco, [], `item ${JSON.stringify(item)}`);
  }
});

Deno.test("montarRespostaAnalise: o item SAI com os campos do contrato (lista vazia seria o sempre-verde)", () => {
  const out = montarRespostaAnalise(ENTRADA_COM_PRECO);
  assertEquals(out.products, [
    { product_id: "p1", codigo: "FL.1", descricao: "Verniz", quantity: 2, account: "oben", notes: "urgente" },
    { product_id: "p2", quantity: 1, account: "colacor" },
  ]);
  assertEquals(out.services, [{ userToolId: "t1", omie_codigo_servico: 900, servico_descricao: "Afiação", quantity: 1 }]);
  assertEquals(out.suggestions, [
    { type: "product", product_id: "p3", descricao: "Thinner", quantity: 1, account: "oben", reason: "histórico" },
  ]);
  assertEquals(out.customer, { nome_fantasia: "X" });
  assertEquals(out.message, "ok");
});

Deno.test("montarRespostaAnalise: CONTROLE — a forma velha sobre a MESMA entrada deixaria o preço sair", () => {
  // Sem este controle, o teste acima passaria também com uma fixture SEM preço (não discriminaria).
  const velha = montarFormaVelha(ENTRADA_COM_PRECO);
  assertEquals(velha.products[0].unit_price, 30.5);
  assertEquals(velha.suggestions[0].unit_price, 99);
});

Deno.test("apenasCampos: campo ausente ou undefined NÃO vira chave (ausente ≠ preenchido)", () => {
  assertEquals(apenasCampos({ product_id: "p1", notes: undefined }, CAMPOS_SAIDA_PRODUTO), { product_id: "p1" });
});

Deno.test("listas de saída: nenhuma contém campo de preço (sabotar a lista tem de ficar vermelho aqui)", () => {
  for (const campo of [...CAMPOS_SAIDA_PRODUTO, ...CAMPOS_SAIDA_SERVICO, ...CAMPOS_SAIDA_SUGESTAO]) {
    assert(!/pre[cç]o|price|valor/i.test(campo), `lista de saída contém campo de preço: ${campo}`);
  }
});

Deno.test("canariaSemPreco: verde com a fronteira real — 0 preços e os 2 itens na saída", () => {
  // O envelope (`canary`, `contrato` literal) é do bloco da canária em index.ts — pinado pelo vitest.
  assertEquals(canariaSemPreco(), { precos_na_saida: 0, itens_na_saida: 2, ok: true });
});

Deno.test("canariaSemPreco: CONTROLE — com a forma velha a canária fica VERMELHA (os 3 preços da fixture saem)", () => {
  const r = canariaSemPreco(montarFormaVelha);
  assertEquals(r.ok, false);
  assertEquals(r.precos_na_saida, 3);
  assertEquals(r.itens_na_saida, 2);
});

Deno.test("canariaSemPreco: CONTROLE — fronteira que devolve listas VAZIAS também fica vermelha (sempre-verde)", () => {
  const vazia: typeof montarRespostaAnalise = (e) => ({ ...montarRespostaAnalise(e), products: [], suggestions: [] });
  const r = canariaSemPreco(vazia);
  assertEquals(r.precos_na_saida, 0);
  assertEquals(r.itens_na_saida, 0);
  assertEquals(r.ok, false);
});

// ─────────────────────── quantidade inferida (PR 3.1) ───────────────────────

Deno.test("quantidadeFoiInferida: só a quantidade válida E declarada explícita NÃO é inferida", () => {
  assertEquals(quantidadeFoiInferida({ quantity: 3, quantidade_explicita: true }), false);
});

Deno.test("quantidadeFoiInferida: fail-closed — sem o campo, campo falso ou quantidade inválida = inferida", () => {
  const casos: Record<string, unknown>[] = [
    { quantity: 3 },
    { quantity: 3, quantidade_explicita: false },
    { quantity: 3, quantidade_explicita: "true" },
    { quantidade_explicita: true },
    { quantity: 0, quantidade_explicita: true },
    { quantity: "doze", quantidade_explicita: true },
  ];
  for (const c of casos) {
    assertEquals(quantidadeFoiInferida(c), true, `entrada ${JSON.stringify(c)}`);
  }
});

Deno.test("sanitizarItemIA: quantidade ausente vira 1 COM a marca, e o insumo da IA não sai", () => {
  const item = sanitizarItemIA({ product_id: "p1", quantidade_explicita: true });
  assertEquals(item!.quantity, 1);
  assertEquals(item!.quantidade_inferida, true);
  assert(!("quantidade_explicita" in item!), "quantidade_explicita vazou para a saída");
});

Deno.test("sanitizarItemIA: quantidade dita pelo vendedor sai sem a marca", () => {
  const item = sanitizarItemIA({ product_id: "p1", quantity: "4", quantidade_explicita: true });
  assertEquals(item!.quantity, 4);
  assertEquals(item!.quantidade_inferida, false);
});

Deno.test("montarRespostaAnalise: a marca e os descartados ATRAVESSAM a lista fechada", () => {
  const out = montarRespostaAnalise({
    products: [{ product_id: "p1", quantity: 1, quantidade_inferida: true, account: "oben" }],
    services: [{ userToolId: "t1", omie_codigo_servico: 9, servico_descricao: "A", quantity: 1, quantidade_inferida: false }],
    suggestions: [{ type: "product", product_id: "p2", descricao: "X", reason: "r", quantity: 1, quantidade_inferida: true }],
    descartados: [{ descricao: "Serra 300", motivo: "ferramenta fora do cadastro", unit_price: 9 }],
    customer: null,
    imagens_rejeitadas: [],
    message: "ok",
  });
  assertEquals(out.products[0].quantidade_inferida, true);
  assertEquals(out.services[0].quantidade_inferida, false);
  assertEquals(out.suggestions[0].quantidade_inferida, true);
  assertEquals(out.descartados, [{ descricao: "Serra 300", motivo: "ferramenta fora do cadastro" }]);
});

Deno.test("Codex: cliente da IA saneado (texto não-string sai SEM coerção — #4413, Codex r3 do PR)", () => {
  assertEquals(sanitizarClienteIA({ nome_fantasia: 42, cidade: {}, codigo_cliente: "7" }), { codigo_cliente: 7 });
  assertEquals(sanitizarClienteIA("x"), null);
});

Deno.test("Codex r2 #9: quantidadeEcoaProduto lê '1.200,00' como 1200 (decimal pt-BR) e '1,200.00' (en)", () => {
  assertEquals(quantidadeEcoaProduto(1200, { codigo: "PRD1", descricao: "MANTA 1.200,00 MM" }), true);
  assertEquals(quantidadeEcoaProduto(1200, { codigo: "PRD1", descricao: "MANTA 1,200.00 MM" }), true);
  assertEquals(quantidadeEcoaProduto(2, { codigo: "PRD1", descricao: "MANTA 1.200,00 MM" }), false);
  // Codex r6 #3: dígito que não é ASCII depois do NFKC ("١٢٠") — na dúvida, conferir.
  assertEquals(quantidadeEcoaProduto(120, { codigo: "PRD03206", descricao: "FOLHA DE LIXA P\u0661\u0662\u0660" }), true);
  // Codex r5 #4: dígito de largura cheia e separador U+0085.
  assertEquals(quantidadeEcoaProduto(120, { codigo: "PRD03206", descricao: "LIXA P\uff11\uff12\uff10" }), true);
  assertEquals(quantidadeEcoaProduto(1200, { codigo: "PRD1", descricao: "LIXA GRÃO 1\u0085200" }), true);
  // Codex r4 #3: número vizinho não engole o grão.
  assertEquals(quantidadeEcoaProduto(1200, { codigo: "PRD1", descricao: "LIXA GRÃO 1.200 230 X 280 MM" }), true);
  // Codex r3 #7 / r4 #3: milhar com espaço, NBSP, espaço fino estreito e espaço fino.
  for (const sep of [" ", "\u00a0", "\u202f", "\u2009"]) {
    assertEquals(quantidadeEcoaProduto(1200, { codigo: "PRD1", descricao: `LIXA GRÃO 1${sep}200` }), true, JSON.stringify(sep));
  }
});

Deno.test("#4413 P0-3: quantidadeEcoaProduto lê CADA sequência de dígitos do código e da descrição", () => {
  assertEquals(quantidadeEcoaProduto(120, { codigo: "PRD03206", descricao: "FOLHA DE LIXA CA331 P120" }), true);
  assertEquals(quantidadeEcoaProduto(5, { codigo: "x", descricao: "VERNIZ FO5.6717" }), true, "'5.6717' esconde o 5");
  assertEquals(quantidadeEcoaProduto(3206, { codigo: "PRD03206", descricao: "lixa" }), true, "o código também conta");
  assertEquals(quantidadeEcoaProduto(2, { codigo: "PRD03206", descricao: "FOLHA DE LIXA CA331 P120" }), false);
  assertEquals(quantidadeEcoaProduto(120, null), false);
  assertEquals(quantidadeEcoaProduto(1200, { codigo: "PRD1", descricao: "FOLHA DE LIXA GRÃO 1.200" }), true, "separador de milhar");
  assertEquals(quantidadeEcoaProduto("120", { codigo: "P120", descricao: "" }), false, "quantidade não-número não ecoa");
});
