// Testa o CÓDIGO REAL de resposta-omie.ts (o que o `callOmie` devolve ou lança).
// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/sync-reprocess/resposta-omie_test.ts
import { avaliarPagina, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";
import { removerComentarios } from "../_shared/limpeza-fonte.ts";
import { lerRespostaOmie } from "./resposta-omie.ts";

// Corpo literal gravado em sync_reprocess_log (colacor, 2026-12-26 04:40Z), com o acento escapado.
const REAL = '{"faultstring":"ERROR: N\\u00e3o existem registros para a p\\u00e1gina [1]!","faultcode":"SOAP-ENV:Client-5113"}';
const fault = (faultstring: string, faultcode = "SOAP-ENV:Client-5113") => JSON.stringify({ faultstring, faultcode });

function lanca(marca: string, call: string, pagina: unknown, status: number, corpo: string) {
  let r: unknown;
  try {
    r = lerRespostaOmie("colacor", call, pagina, status, corpo);
  } catch (e) {
    if (e instanceof Error && e.message.startsWith(marca)) return;
    throw e;
  }
  throw new Error(`deveria lançar "${marca}" (${call} p${pagina} ${status} ${corpo}), veio ${JSON.stringify(r)}`);
}

Deno.test("alerta 914: o corpo real vira página vazia e o laço a lê como fim", () => {
  const r = lerRespostaOmie("colacor", "ListarPedidos", 1, 500, REAL);
  const n = (r.pedido_venda_produto || []).length;
  const v = avaliarPagina(n, 1, proximoTotalPaginas(1, r.total_de_paginas, 500));
  if (v !== "fim") throw new Error(`esperava fim, veio ${v}`);
});

Deno.test("página > 1 segue lançando: na última declarada seria truncamento com 'complete'", () => {
  lanca("Omie (colacor) HTTP 500", "ListarPedidos", 2, 500, fault("ERROR: Não existem registros para a página [2]!"));
  lanca("Omie (colacor) HTTP 500", "ListarPedidos", 2, 500, REAL);
});

Deno.test("estoque e produtos com a MESMA fault seguem lançando", () => {
  lanca("Omie (colacor) HTTP 500", "ListarPosEstoque", 1, 500, REAL);
  lanca("Omie (colacor) HTTP 500", "ListarProdutos", 1, 500, REAL);
});

Deno.test("status, código, página citada ou texto diferentes do medido seguem lançando", () => {
  lanca("Omie (colacor) HTTP 429", "ListarPedidos", 1, 429, REAL);
  lanca("Omie (colacor) HTTP 425", "ListarPedidos", 1, 425, REAL);
  lanca("Omie (colacor): ERROR", "ListarPedidos", 1, 200, REAL);
  const h = "Omie (colacor) HTTP 500";
  lanca(h, "ListarPedidos", 1, 500, fault("ERROR: Não existem registros para a página [1]!", "SOAP-ENV:Server"));
  lanca(h, "ListarPedidos", 1, 500, fault("ERROR: Não existem registros para a página [7]!"));
  lanca(h, "ListarPedidos", 1, 500, fault("REDUNDANT: aguarde 60 segundos. Não existem registros para a página [1]!"));
  for (const corpo of ["{}", "null", "[]", "", "<html>502</html>", '{"faultcode":"SOAP-ENV:Client-5113"}']) {
    lanca(h, "ListarPedidos", 1, 500, corpo);
  }
});

Deno.test("resposta boa passa intacta", () => {
  const r = lerRespostaOmie("oben", "ListarPedidos", 1, 200, '{"total_de_paginas":3,"pedido_venda_produto":[{}]}');
  if (r.total_de_paginas !== 3 || r.pedido_venda_produto.length !== 1) throw new Error(JSON.stringify(r));
});

// Fiação: o corpo HTTP chega INTEIRO a lerRespostaOmie. Sem comentários (código comentado não conta) e
// com a sequência exata do fetch à delegação: um `if (!res.ok) throw` no meio ressuscitaria o alerta.
Deno.test("callOmie entrega a resposta do fetch direto a lerRespostaOmie", async () => {
  const fonte = removerComentarios(await Deno.readTextFile(new URL("./index.ts", import.meta.url)));
  const ini = fonte.indexOf("async function callOmie(");
  const fim = fonte.indexOf("async function loadReprocessConfig(");
  if (ini < 0 || fim < ini) throw new Error("callOmie não encontrada");
  const corpo = fonte.slice(ini, fim).replace(/\s+/g, " ");
  const esperado = "signal: sinalDaChamada(call), }); " +
    "return lerRespostaOmie(account, call, params.pagina, res.status, await res.text()); }, () => null); }";
  if (!corpo.includes(esperado)) throw new Error("há algo entre o fetch e lerRespostaOmie, ou a delegação sumiu");
});
