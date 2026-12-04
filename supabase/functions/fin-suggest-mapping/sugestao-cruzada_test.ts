// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/fin-suggest-mapping/
// Assert local: `test:edges` roda com `--no-remote`.
function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}
import { decidirSugestaoCruzada, mapeamentosComMesmaDescricao, normalizarDescricao } from "./sugestao-cruzada.ts";

const desc: Record<string, string> = {
  "colacor|2.01.99": "Compra de Ativo Imobilizado",
  "colacor_sc|2.01.99": "Compra de Material Uso e Consumo",
  "colacor|2.03.05": "13 Salário",
  "colacor|1.01.01": "Venda de Mercadorias Fabricadas",
};
const de = (c: string, k: string) => desc[`${c}|${k}`];

Deno.test("normalizar: caixa, acento, pontuação e espaço", () => {
  assertEquals(normalizarDescricao("  13º  Salário "), "13 salario");
  assertEquals(normalizarDescricao("13 Salario"), "13 salario");
  assertEquals(normalizarDescricao(""), null);
  assertEquals(normalizarDescricao(null), null);
  assertEquals(normalizarDescricao("—"), null);
});

Deno.test("mesmo código com descrição DIFERENTE não sugere (2.01.99 colacor ≠ oben)", () => {
  const r = mapeamentosComMesmaDescricao(
    "Compra de Material de Uso e Consumo",
    [{ company: "colacor", dre_linha: "nao_resultado" }, { company: "colacor_sc", dre_linha: "despesas_administrativas" }],
    "2.01.99",
    de,
  );
  // "Material Uso e Consumo" (sem "de") também é outra string: precisão > recall.
  assertEquals(r, []);
});

Deno.test("descrição igual a menos de forma sugere", () => {
  const r = mapeamentosComMesmaDescricao("13º salario", [{ company: "colacor", dre_linha: "despesas_administrativas" }], "2.03.05", de);
  assertEquals(r, [{ company: "colacor", dre_linha: "despesas_administrativas" }]);
});

Deno.test("plural não é forma: Mercadoria ≠ Mercadorias", () => {
  const r = mapeamentosComMesmaDescricao("Venda de Mercadoria Fabricadas", [{ company: "colacor", dre_linha: "receita_bruta" }], "1.01.01", de);
  assertEquals(r, []);
});

Deno.test("descrição ausente (fonte ou alvo) ⇒ nada", () => {
  assertEquals(mapeamentosComMesmaDescricao(null, [{ company: "colacor", dre_linha: "cmv" }], "2.03.05", de), []);
  assertEquals(mapeamentosComMesmaDescricao("Qualquer", [{ company: "oben", dre_linha: "cmv" }], "9.99", de), []);
});

Deno.test("fontes com mesma descrição mas linhas DIFERENTES ⇒ sem sugestão (nada de sorteio)", () => {
  const d2 = (c: string, _k: string) => (c === "colacor" || c === "oben" ? "Outros" : undefined);
  assertEquals(
    decidirSugestaoCruzada("Outros", [{ company: "colacor", dre_linha: "despesas_administrativas" }, { company: "oben", dre_linha: "outras_despesas" }], "2.99", d2, () => true),
    null,
  );
  assertEquals(
    decidirSugestaoCruzada("Outros", [{ company: "colacor", dre_linha: "outras_despesas" }, { company: "oben", dre_linha: "outras_despesas" }], "2.99", d2, () => true),
    { company: "colacor", dre_linha: "outras_despesas" },
  );
});

Deno.test("divergência com fonte NÃO sugerível ainda conta (filtro só depois do desempate)", () => {
  const d2 = (c: string, _k: string) => (c === "colacor" || c === "colacor_sc" ? "Outros" : undefined);
  const naoFora = (l: string) => l !== "fora_dre" && l !== "nao_resultado";
  assertEquals(
    decidirSugestaoCruzada("Outros", [{ company: "colacor_sc", dre_linha: "despesas_administrativas" }, { company: "colacor", dre_linha: "fora_dre" }], "2.99", d2, naoFora),
    null,
  );
  assertEquals(decidirSugestaoCruzada("Outros", [{ company: "colacor", dre_linha: "fora_dre" }], "2.99", d2, naoFora), null);
});

// ── v1.4: parecer Codex do #4299 ─────────────────────────────────────────────
import { CONFIANCA_CRUZADA, sugerivelPara } from "./sugestao-cruzada.ts";
import { sugerirPorPalavraChave } from "./palavras-chave.ts";

Deno.test("v1.4: sugestão cruzada nunca é 'alta' (o lote do front grava toda 'alta')", () => {
  assertEquals(CONFIANCA_CRUZADA, "media");
});

Deno.test("v1.4: sinal (+)/(−) distingue naturezas; controle: forma ainda casa", () => {
  const ganho = normalizarDescricao("Variação cambial (+)");
  const perda = normalizarDescricao("Variação cambial (−)");
  if (ganho === perda) throw new Error(`MARCA_SINAL_APAGADO ${ganho}`);
  const semSinal = normalizarDescricao("Variação cambial");
  if (ganho === semSinal || perda === semSinal) throw new Error(`MARCA_SINAL_VIROU_NADA ${ganho}|${perda}`);
  assertEquals(normalizarDescricao("Variação cambial (-)"), perda, "hífen ASCII = sinal de menos");
  assertEquals(normalizarDescricao("variacao  cambial ( + )"), ganho, "controle: espaço/caixa/acento");
  assertEquals(normalizarDescricao("Pró-labore"), "pro labore", "hífen no meio da palavra não é sinal");
});

Deno.test("v1.4: regime — Presumido nunca vai para o Simples; ded_icms vale nos dois; das nos dois", () => {
  for (const l of ["ded_pis", "ded_cofins", "ded_iss", "ded_ipi", "irpj", "csll"]) {
    assertEquals(sugerivelPara(l, "colacor_sc"), false, `${l} na SC`);
    assertEquals(sugerivelPara(l, "colacor"), true, `${l} na colacor`);
  }
  assertEquals(sugerivelPara("ded_icms", "colacor_sc"), true, "ICMS fora do DAS na SC");
  assertEquals(sugerivelPara("ded_icms", "oben"), true);
  assertEquals(sugerivelPara("das", "colacor_sc"), true);
  assertEquals(sugerivelPara("das", "oben"), true, "DAS histórico do Presumido (a tela oferece)");
  assertEquals(sugerivelPara("nao_resultado", "colacor_sc"), false);
  assertEquals(sugerivelPara("fora_dre", "oben"), false);
  assertEquals(sugerivelPara("despesas_administrativas", "colacor_sc"), true);
});

Deno.test("v1.4: palavra-chave só casa com limite de palavra", () => {
  const linha = (n: string) => sugerirPorPalavraChave(n)?.linha ?? null; // sem regime ⇒ legado
  // falsos positivos medidos
  assertEquals(linha("Comissões sobre vendas"), null, "iss dentro de Comissões");
  assertEquals(linha("Entrada de Aplicação"), null, "resgate não é receita");
  assertEquals(linha("Pisos e revestimentos"), null, "pis dentro de Pisos");
  assertEquals(linha("Desencargo"), null, "radical no MEIO da palavra (limite à esquerda)");
  assertEquals(linha("Despesas com ISS"), "impostos", "controle do limite à esquerda");
  // controles: a regra ainda pega o que deve
  assertEquals(linha("ISS retido"), "impostos");
  assertEquals(linha("ISSQN retido"), "impostos");
  assertEquals(linha("ICMS-ST"), "impostos", "sem regime (_default): só o legado");
  assertEquals(linha("Sala\u0301rios".normalize("NFD")), "despesas_administrativas", "acento decomposto (NFD)");
  assertEquals(linha("Peda\u0301gio"), "despesas_comerciais", "acento decomposto (NFD)");
  assertEquals(linha("PIS"), "impostos");
  assertEquals(linha("COFINS s/ faturamento"), "impostos");
  assertEquals(linha("Simples Nacional - DAS"), "impostos");
  assertEquals(linha("INSS"), "despesas_administrativas");
  assertEquals(linha("Honorários advocatícios"), "despesas_administrativas");
  assertEquals(linha("Salários"), "despesas_administrativas");
  assertEquals(linha("Encargos sociais"), "despesas_administrativas");
  assertEquals(linha("Fretes sobre vendas"), "despesas_comerciais");
  assertEquals(linha("Pedágio"), "despesas_comerciais");
  assertEquals(linha("Tarifa bancária"), "despesas_financeiras");
  assertEquals(linha("IOF"), "despesas_financeiras");
  assertEquals(linha("Rendimentos de aplicações"), "receitas_financeiras");
  assertEquals(linha("Custo das mercadorias vendidas"), "cmv");
  assertEquals(linha("Matéria-prima"), "cmv");
  assertEquals(linha("Material de limpeza"), null);
});

Deno.test("v1.4: o handler entrega a cruzada com CONFIANCA_CRUZADA e nenhum ramo devolve 'alta'", async () => {
  const fonte = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
  if (!fonte.includes("confianca: CONFIANCA_CRUZADA")) throw new Error("MARCA_CRUZADA_SEM_CONSTANTE");
  if (/confianca:\s*['"]alta['"]/.test(fonte)) throw new Error("MARCA_ALTA_NO_HANDLER");
});

Deno.test("v1.4: tributo por regime — Presumido ganha a linha específica; Simples, DAS; guia unificada é DAS", () => {
  const sc = (n: string) => sugerirPorPalavraChave(n, "simples")?.linha ?? null;
  const pr = (n: string) => sugerirPorPalavraChave(n, "presumido")?.linha ?? null;
  assertEquals(sc("ICMS Diferença de alíquota"), "ded_icms", "DIFAL na SC não pode virar DAS");
  assertEquals(pr("ICMS-ST"), "ded_icms");
  assertEquals(pr("ISSQN sobre serviços"), "ded_iss", "Presumido: impostos viraria ICMS");
  assertEquals(sc("ISSQN sobre serviços"), "impostos", "Simples: ISS está no DAS");
  assertEquals(pr("PIS"), "ded_pis");
  assertEquals(pr("COFINS"), "ded_cofins");
  assertEquals(pr("IRPJ trimestral"), "irpj");
  assertEquals(pr("CSLL"), "csll");
  assertEquals(sc("IRPJ"), "impostos");
  assertEquals(sc("DAS do Simples Nacional (ICMS incluso)"), "das", "guia unificada não é ICMS");
  assertEquals(sc("DAS"), "das");
  assertEquals(pr("DAS parcelamento"), "das", "DAS histórico do Presumido");
  assertEquals(pr("Comissões sobre vendas"), null);
  assertEquals(sc("Simples nacional"), "das", "frase em qualquer caixa");
  assertEquals(sc("Custo das mercadorias vendidas"), "cmv", "preposição 'das' não é a guia");
  assertEquals(pr("Devolução das vendas"), null);
});
