// Testa a lógica PURA de omie-sync-metadados/ausentes.ts no runtime real (Deno).
// Roda com: deno test --no-remote supabase/functions/omie-sync-metadados/ausentes_test.ts
//
// A regra: ausência numa listagem COMPLETA só descobre candidato; inativa quem estiver ausente em
// DOIS runs completos consecutivos, abaixo do teto. Qualquer dúvida ⇒ zero inativados.
import {
  abrirVarredura,
  avaliarCompletudeCatalogo,
  conjuntoAnteriorValido,
  limiteAusentes,
  MAX_IDADE_ANTERIOR_MS,
  MIN_IDADE_ANTERIOR_MS,
  planejarInativacao,
} from "./ausentes.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

const AGORA = Date.parse("2026-10-12T08:31:00Z");
const ONTEM = "2026-10-11T08:31:00Z";
const completa = { completa: true as const };

// 100 ativos locais (1..100); listados = todos menos os ausentes indicados.
function cenario(ausentes: number[], extrasListados: number[] = []) {
  const ativos = Array.from({ length: 100 }, (_, i) => i + 1);
  const listados = new Set([...ativos.filter((c) => !ausentes.includes(c)), ...extrasListados]);
  return { ativos, listados };
}

Deno.test("completa + ausente nos DOIS runs ⇒ inativa só a interseção", () => {
  const { ativos, listados } = cenario([7, 8]);
  const plano = planejarInativacao({
    completude: completa,
    listados,
    ativosLocais: ativos,
    anterior: { codigos: [8, 9], run_at: ONTEM },
    agoraMs: AGORA,
  });
  assertEquals(plano.status, "complete");
  assertEquals(plano.ausentes, [7, 8]);
  assertEquals(plano.aInativar, [8]); // 7 é candidato novo; 9 reapareceu
  assertEquals(plano.conjuntoNovo, [7, 8]);
});

Deno.test("1º run (sem anterior) ⇒ só grava candidatos, não inativa", () => {
  const { ativos, listados } = cenario([7]);
  const plano = planejarInativacao({ completude: completa, listados, ativosLocais: ativos, anterior: null, agoraMs: AGORA });
  assertEquals(plano.aInativar, []);
  assertEquals(plano.conjuntoNovo, [7]);
});

Deno.test("listagem INCOMPLETA ⇒ zero inativados e invalida a confirmação seguinte", () => {
  const { ativos, listados } = cenario([7]);
  const plano = planejarInativacao({
    completude: { completa: false, motivo: "página 3 veio com 40 de 100 antes da última" },
    listados,
    ativosLocais: ativos,
    anterior: { codigos: [7], run_at: ONTEM },
    agoraMs: AGORA,
  });
  assertEquals(plano.status, "incompleta");
  assertEquals(plano.aInativar, []);
  assertEquals(plano.conjuntoNovo, null);
});

Deno.test("listagem vazia ⇒ zero inativados mesmo com completude afirmada", () => {
  const plano = planejarInativacao({
    completude: completa,
    listados: new Set(),
    ativosLocais: [1, 2, 3],
    anterior: { codigos: [1, 2, 3], run_at: ONTEM },
    agoraMs: AGORA,
  });
  assertEquals(plano.status, "incompleta");
  assertEquals(plano.aInativar, []);
});

Deno.test("teto: ausentes acima de max(10, 2%) ⇒ zero inativados e conjunto NÃO gravado", () => {
  const ausentes = Array.from({ length: 11 }, (_, i) => i + 1); // 100 ativos ⇒ teto 10
  const { ativos, listados } = cenario(ausentes);
  const plano = planejarInativacao({
    completude: completa,
    listados,
    ativosLocais: ativos,
    anterior: { codigos: ausentes, run_at: ONTEM },
    agoraMs: AGORA,
  });
  assertEquals(plano.status, "teto_excedido");
  assertEquals(plano.aInativar, []);
  assertEquals(plano.conjuntoNovo, null);
  assertEquals(plano.ausentes.length, 11);
});

Deno.test("teto: exatamente no limite ainda inativa (fronteira)", () => {
  const ausentes = Array.from({ length: 10 }, (_, i) => i + 1);
  const { ativos, listados } = cenario(ausentes);
  const plano = planejarInativacao({
    completude: completa,
    listados,
    ativosLocais: ativos,
    anterior: { codigos: ausentes, run_at: ONTEM },
    agoraMs: AGORA,
  });
  assertEquals(plano.status, "complete");
  assertEquals(plano.aInativar.length, 10);
});

Deno.test("limiteAusentes: piso 10 e 2% acima dele (contas reais)", () => {
  assertEquals(limiteAusentes(100), 10);
  assertEquals(limiteAusentes(992), 20); // oben
  assertEquals(limiteAusentes(2227), 45); // colacor
});

Deno.test("anterior VELHO (> 30h), RECENTE demais (< 6h), do futuro, ou malformado não confirma ninguém", () => {
  const velho = new Date(AGORA - MAX_IDADE_ANTERIOR_MS - 1).toISOString();
  const recente = new Date(AGORA - MIN_IDADE_ANTERIOR_MS + 1).toISOString();
  const futuro = new Date(AGORA + 60_000).toISOString();
  assertEquals(conjuntoAnteriorValido({ codigos: [7], run_at: recente }, AGORA).size, 0);
  assertEquals(conjuntoAnteriorValido({ codigos: [7], run_at: new Date(AGORA - MIN_IDADE_ANTERIOR_MS).toISOString() }, AGORA).size, 1);
  assertEquals(conjuntoAnteriorValido({ codigos: [7], run_at: new Date(AGORA - MAX_IDADE_ANTERIOR_MS).toISOString() }, AGORA).size, 1);
  assertEquals(conjuntoAnteriorValido({ codigos: [7], run_at: velho }, AGORA).size, 0);
  assertEquals(conjuntoAnteriorValido({ codigos: [7], run_at: futuro }, AGORA).size, 0);
  assertEquals(conjuntoAnteriorValido({ codigos: [7], run_at: null }, AGORA).size, 0);
  assertEquals(conjuntoAnteriorValido({ codigos: "7", run_at: ONTEM }, AGORA).size, 0);
  assertEquals(conjuntoAnteriorValido({ codigos: [7, "lixo"], run_at: ONTEM }, AGORA).size, 0);
  assertEquals(conjuntoAnteriorValido(null, AGORA).size, 0);
  assertEquals([...conjuntoAnteriorValido({ codigos: [7, "8"], run_at: ONTEM }, AGORA)], [7, 8]);
});

Deno.test("códigos locais inválidos não viram candidatos; bigint real (5185282119) é comparado certo", () => {
  const plano = planejarInativacao({
    completude: completa,
    listados: new Set([5187639001]),
    ativosLocais: [5185282119, null, "abc", 0, 5187639001],
    anterior: { codigos: [5185282119], run_at: ONTEM },
    agoraMs: AGORA,
  });
  assertEquals(plano.ausentes, [5185282119]);
  assertEquals(plano.aInativar, [5185282119]);
});

Deno.test("completude do catálogo: intermediária curta, última cheia, código inválido, truncada, sem declarado", () => {
  const base = { porPagina: 100, codigosInvalidos: 0 };
  const ok = avaliarCompletudeCatalogo({ ...base, tamanhos: [100, 100, 35], unicos: 235, totalDeclarado: 235 });
  assertEquals(ok.completa, true);

  const semDeclarado = avaliarCompletudeCatalogo({ ...base, tamanhos: [100, 35], unicos: 135, totalDeclarado: undefined });
  assertEquals(semDeclarado.completa, false);
  const buraco = avaliarCompletudeCatalogo({ ...base, tamanhos: [100, 40, 35], unicos: 175, totalDeclarado: 175 });
  assertEquals(buraco.completa, false);
  const ultimaCheia = avaliarCompletudeCatalogo({ ...base, tamanhos: [100, 100], unicos: 200, totalDeclarado: 200 });
  assertEquals(ultimaCheia.completa, false);
  // unicos == declarado de propósito: o guard de código inválido tem de morder SOZINHO (sem ele a
  // contagem fecharia e a linha local do item sem código pareceria ausente).
  const invalido = avaliarCompletudeCatalogo({ ...base, tamanhos: [100, 35], codigosInvalidos: 1, unicos: 135, totalDeclarado: 135 });
  assertEquals(invalido.completa, false);
  const truncada = avaliarCompletudeCatalogo({ ...base, tamanhos: [100, 35], unicos: 135, totalDeclarado: 4335 });
  assertEquals(truncada.completa, false);
  const nenhuma = avaliarCompletudeCatalogo({ ...base, tamanhos: [], unicos: 0, totalDeclarado: 10 });
  assertEquals(nenhuma.completa, false);
});

Deno.test("página REPETIDA (deslize) fecha a soma crua mas não os únicos ⇒ incompleta", () => {
  // 3 páginas lidas (100+100+35 itens crus = 235 = declarado), mas a 2ª repetiu 10 da 1ª:
  // 225 únicos — 10 produtos vivos foram omitidos e pareceriam ausentes.
  const r = avaliarCompletudeCatalogo({ tamanhos: [100, 100, 35], porPagina: 100, codigosInvalidos: 0, unicos: 225, totalDeclarado: 235 });
  assertEquals(r.completa, false);
});

// ─── Abertura da varredura: execução MORTA no meio (kill da plataforma, sem catch) ───────────────
// Simula a linha dedicada do banco e roda o ciclo real abrirVarredura → planejarInativacao → gravação.
const H = 60 * 60 * 1000;

function bancoEmMemoria(inicial: { codigos: number[] | null; run_at: string | null } | null) {
  const db = { linha: inicial };
  const io = {
    lerAnterior: () => Promise.resolve(db.linha),
    invalidar: () => {
      db.linha = { codigos: null, run_at: null };
      return Promise.resolve();
    },
  };
  const varrer = async (t: number, vistos: number[], morre = false): Promise<number[]> => {
    const anterior = await abrirVarredura(io);
    if (morre) return []; // kill: nem catch, nem gravação do conjunto novo
    const plano = planejarInativacao({
      completude: { completa: true },
      listados: new Set(vistos),
      ativosLocais: [1, 2, 3],
      anterior,
      agoraMs: t,
    });
    db.linha = { codigos: plano.conjuntoNovo, run_at: plano.conjuntoNovo ? new Date(t).toISOString() : null };
    return plano.aInativar;
  };
  return { db, varrer };
}

Deno.test("CONTROLE: ausente ontem e hoje, sem execução morta no meio ⇒ inativa", async () => {
  const { varrer } = bancoEmMemoria(null);
  const t0 = Date.parse("2026-12-24T08:45:00Z");
  assertEquals(await varrer(t0, [1, 2]), []);
  assertEquals(await varrer(t0 + 26 * H, [1, 2]), [3]);
});

Deno.test("ausente ontem, visto por execução MORTA hoje, ausente na 2ª tentativa ⇒ NÃO inativa", async () => {
  const { varrer } = bancoEmMemoria(null);
  const t0 = Date.parse("2026-12-24T08:45:00Z");
  assertEquals(await varrer(t0, [1, 2]), []);
  await varrer(t0 + 24 * H, [1, 2, 3], true);
  assertEquals(await varrer(t0 + 26 * H, [1, 2]), []);
  // E a regra não fica surda: a ausência seguinte, agora consecutiva, confirma.
  assertEquals(await varrer(t0 + 48 * H, [1, 2]), [3]);
});

Deno.test("abrirVarredura: devolve o conjunto lido ANTES de invalidar", async () => {
  const ordem: string[] = [];
  const conjunto = { codigos: [7], run_at: "2026-12-24T08:45:00Z" };
  const r = await abrirVarredura({
    lerAnterior: () => { ordem.push("ler"); return Promise.resolve(conjunto); },
    invalidar: () => { ordem.push("invalidar"); return Promise.resolve(); },
  });
  assertEquals(ordem, ["ler", "invalidar"]);
  assertEquals(r, conjunto);
});

Deno.test("abrirVarredura: falha ao invalidar PROPAGA (varrer sem invalidar reabre o buraco)", async () => {
  let mensagem = "não lançou";
  try {
    await abrirVarredura({
      lerAnterior: () => Promise.resolve(null),
      invalidar: () => Promise.reject(new Error("MARCA_INVALIDAR")),
    });
  } catch (e) {
    mensagem = (e as Error).message;
  }
  assertEquals(mensagem, "MARCA_INVALIDAR");
});

Deno.test("index.ts: a conta abre a varredura ANTES da 1ª chamada ao Omie e usa o conjunto capturado", () => {
  const fonte = Deno.readTextFileSync("supabase/functions/omie-sync-metadados/index.ts");
  const corpo = fonte.slice(fonte.indexOf("async function syncMetadadosAccount("), fonte.indexOf("Deno.serve("));
  const abre = corpo.indexOf("const conjuntoAnterior = await abrirVarreduraDaConta(");
  const omie = corpo.indexOf("await callOmie(");
  assertEquals(abre > 0 && omie > 0 && abre < omie, true);
  assertEquals(corpo.includes("listados, inicioVarredura, conjuntoAnterior)"), true);

  // O dublê acima não vê o payload real: a abertura tem de gravar o conjunto NULO, e a etapa final
  // não pode voltar a ler o conjunto do banco (leria o que a própria abertura invalidou).
  const abertura = fonte.slice(fonte.indexOf("function abrirVarreduraDaConta("), fonte.indexOf("async function inativarAusentes("));
  assertEquals(abertura.includes("metadata: { codigos: null, run_at: null,"), true);
  assertEquals(abertura.includes(".upsert("), true);
  const final = fonte.slice(fonte.indexOf("async function inativarAusentes("), fonte.indexOf("async function syncMetadadosAccount("));
  assertEquals(final.includes('.select("metadata")'), false);
});
