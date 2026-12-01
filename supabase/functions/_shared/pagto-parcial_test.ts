// O pago atestado que o SYNC grava na origem (omie-financeiro v1.24). A regra de resolução é a da A1
// (fin-cashflow-engine/pagto-parcial_test.ts cobre o lado da A1); aqui: o que vai para a COLUNA.
import { igual as igualMsg } from "./harness-handler_test.ts";
import {
  aplicarPagoAtestado,
  codigosComFotoVencendo,
  codigosPagtoParcialSync,
  type FotoTitulo,
  novoResumoPagtoParcial,
  somarResumoPagtoParcial,
  STATUS_PAGTO_PARCIAL,
} from "./pagto-parcial.ts";

const HOJE = "2026-11-28";
const igual = (recebido: unknown, esperado: unknown, msg = "valor") => igualMsg(recebido, esperado, msg);

type LinhaCp = {
  status_titulo: string;
  valor_documento: number;
  valor_pago: number | null;
  omie_codigo_lancamento: number | string;
};
const cp = (cod: number | string, status = STATUS_PAGTO_PARCIAL, vd = 1000): LinhaCp => ({
  status_titulo: status, valor_documento: vd, valor_pago: 0, omie_codigo_lancamento: cod,
});
const foto = (cod: number, aberto: number | null, lido: string | null, cat = "CONTA_A_PAGAR"): FotoTitulo => ({
  omie_codigo_lancamento: cod, categoria_descricao: cat, resumo_val_aberto: aberto, resumo_lido_em: lido, data_movimento: "2026-11-20",
});
const LIDO_OK = "2026-11-27T09:00:00+00";

Deno.test("sync: resolvido grava pago = documento − aberto e MANTÉM o status 'PAGTO PARCIAL'", () => {
  const { rows, resumo } = aplicarPagoAtestado([cp(1)], [foto(1, 234, LIDO_OK)], "CP", HOJE, "valor_pago");
  igual(rows[0].valor_pago, 766, "pago");
  // A trava de crédito segura o valor como desconhecido PELO STATUS — o sync não pode trocá-lo.
  igual(rows[0].status_titulo, STATUS_PAGTO_PARCIAL, "status");
  igual(resumo.resolvidos, 1, "resolvidos");
});

Deno.test("sync: pago em centavos (sem resíduo de ponto flutuante no numeric)", () => {
  const { rows } = aplicarPagoAtestado([cp(1, STATUS_PAGTO_PARCIAL, 100.1)], [foto(1, 33.37, LIDO_OK)], "CP", HOJE, "valor_pago");
  igual(rows[0].valor_pago, 66.73, "pago arredondado");
});

Deno.test("sync: não resolvido grava NULL (indeterminado), nunca 0 — e conta o motivo", () => {
  const { rows, resumo } = aplicarPagoAtestado(
    [cp(1), cp(2), cp(3), cp(4)],
    [
      // 1: sem foto
      foto(2, 300, "2026-11-01T09:00:00+00"), // velha
      foto(3, 1000, LIDO_OK), // aberto = documento: contradição
      foto(4, 0, LIDO_OK), // aberto 0 num PAGTO PARCIAL
    ],
    "CP", HOJE, "valor_pago",
  );
  igual(rows.map((r) => r.valor_pago), [null, null, null, null], "pagos");
  igual(resumo, {
    titulos: 4, resolvidos: 0, nao_resolvidos: 4,
    por_motivo: { sem_codigo: 0, sem_foto: 1, foto_velha: 1, aberto_fora_da_faixa: 2 },
  }, "resumo");
});

Deno.test("sync: borda dos 7 dias é o dia de SP da leitura (pares de 1 s na meia-noite de SP)", () => {
  // HOJE 28/11 → limite 21/11. 21/11 00:00:00 SP = 03:00:00Z; 1 s antes ainda é 20/11 em SP.
  const antes = aplicarPagoAtestado([cp(1)], [foto(1, 234, "2026-11-21T02:59:59+00")], "CP", HOJE, "valor_pago");
  const depois = aplicarPagoAtestado([cp(1)], [foto(1, 234, "2026-11-21T03:00:00+00")], "CP", HOJE, "valor_pago");
  igual(antes.rows[0].valor_pago, null, "20/11 23:59:59 SP é velha");
  igual(depois.rows[0].valor_pago, 766, "21/11 00:00:00 SP vale");
});

Deno.test("sync: outros status passam INTACTOS (o pago 0 do liquidado não é deste módulo)", () => {
  const pago = cp(1, "PAGO");
  const aberto = cp(2, "A VENCER");
  const { rows, resumo } = aplicarPagoAtestado([pago, aberto], [foto(1, 234, LIDO_OK), foto(2, 234, LIDO_OK)], "CP", HOJE, "valor_pago");
  igual(rows[0], pago, "PAGO intacto");
  igual(rows[1], aberto, "A VENCER intacto");
  igual(resumo.titulos, 0, "nada contado");
});

Deno.test("sync: código do Omie em texto casa com a foto numérica; foto da outra ótica não resolve", () => {
  const ok = aplicarPagoAtestado([cp("1")], [foto(1, 234, LIDO_OK)], "CP", HOJE, "valor_pago");
  igual(ok.rows[0].valor_pago, 766, "código texto");
  const outraOtica = aplicarPagoAtestado([cp(1)], [foto(1, 234, LIDO_OK, "CONTA_A_RECEBER")], "CP", HOJE, "valor_pago");
  igual(outraOtica.rows[0].valor_pago, null, "foto de CR não atesta CP");
});

Deno.test("sync: CR grava em valor_recebido", () => {
  const linha = { status_titulo: STATUS_PAGTO_PARCIAL, valor_documento: 500, valor_recebido: 0 as number | null, omie_codigo_lancamento: 9 };
  const { rows } = aplicarPagoAtestado([linha], [foto(9, 125, LIDO_OK, "CONTA_A_RECEBER")], "CR", HOJE, "valor_recebido");
  igual(rows[0].valor_recebido, 375, "recebido");
});

Deno.test("sync: não muta a entrada", () => {
  const linha = cp(1);
  aplicarPagoAtestado([linha], [foto(1, 234, LIDO_OK)], "CP", HOJE, "valor_pago");
  igual(linha.valor_pago, 0, "entrada intacta");
});

Deno.test("codigosPagtoParcialSync: só PAGTO PARCIAL, sem repetição, código texto convertido", () => {
  igual(codigosPagtoParcialSync([cp(1), cp("1"), cp(2, "PAGO"), cp("x"), cp(3)]), [1, 3], "códigos");
});

Deno.test("somarResumoPagtoParcial acumula as páginas", () => {
  const acc = novoResumoPagtoParcial();
  somarResumoPagtoParcial(acc, aplicarPagoAtestado([cp(1)], [foto(1, 234, LIDO_OK)], "CP", HOJE, "valor_pago").resumo);
  somarResumoPagtoParcial(acc, aplicarPagoAtestado([cp(2)], [], "CP", HOJE, "valor_pago").resumo);
  igual(acc, {
    titulos: 2, resolvidos: 1, nao_resolvidos: 1,
    por_motivo: { sem_codigo: 0, sem_foto: 1, foto_velha: 0, aberto_fora_da_faixa: 0 },
  }, "acumulado");
});

// A ligação no index.ts (o PR #4349 deixou a dele sem teste): nas DUAS funções de sync, a linha gravada é a
// que passou pelo atestado, e o atestado vem ANTES do upsert. Texto, porque o sync real chama o Omie.
Deno.test("index.ts: syncContasPagar e syncContasReceber gravam a linha atestada", async () => {
  const fonte = await Deno.readTextFile(new URL("../omie-financeiro/index.ts", import.meta.url));
  for (const [fn, prox, tipo] of [
    ["async function syncContasPagar(", "async function syncContasReceber(", '"CP", "valor_pago"'],
    ["async function syncContasReceber(", "// ═══════════════ CONTAS A RECEBER INCREMENTAL", '"CR", "valor_recebido"'],
  ] as const) {
    const ini = fonte.indexOf(fn);
    const fim = fonte.indexOf(prox, ini + 1);
    if (ini < 0 || fim < 0) throw new Error(`${fn}: corpo não encontrado — renomeado? (cegueira)`);
    const corpo = fonte.slice(ini, fim);
    const chamada = corpo.indexOf(`const atestado = await atestarPagoDaPagina(db, company, `);
    const usa = corpo.indexOf("const validRows = atestado.rows;");
    const upsert = corpo.indexOf(".upsert(validRows");
    igual(chamada >= 0 && corpo.includes(tipo), true, `${fn} chama o atestado com ${tipo}`);
    igual(usa > chamada && chamada >= 0, true, `${fn} grava atestado.rows`);
    igual(upsert > usa && usa >= 0, true, `${fn} atesta ANTES do upsert`);
    igual(corpo.includes("pagto_parcial: pagtoParcial"), true, `${fn} devolve o resumo para o fin_sync_log`);
  }
});

// ── Re-foto (v1.25): quem o passe dirigido relê ──────────────────────────────────────────────────────
// HOJE = 28/11 (SP); aposDias = 2 → limite 26/11: foto lida em dia SP < 26/11 é relida.

Deno.test("refoto: foto de 2 dias fica (borda inclusiva); de 3 dias é relida", () => {
  const fotos = [
    foto(1, 100, "2026-11-26T12:00:00+00"), // 26/11 SP — no limite, fica
    foto(2, 100, "2026-11-25T12:00:00+00"), // 25/11 SP — relida
  ];
  igual(codigosComFotoVencendo([1, 2], fotos, "CP", HOJE, 2), [2], "só a de 3 dias");
});

Deno.test("refoto: a borda é o dia de SP da leitura, não o dia UTC do texto", () => {
  // 26/11 02:00Z = 25/11 23:00 SP → abaixo do limite 26/11 → relida
  igual(codigosComFotoVencendo([7], [foto(7, 100, "2026-11-26T02:00:00+00")], "CP", HOJE, 2), [7], "dia SP");
});

Deno.test("refoto: vale a foto VIGENTE (a lida por último), não uma antiga do mesmo título", () => {
  const fotos = [foto(3, 900, "2026-10-01T12:00:00+00"), foto(3, 100, "2026-11-28T09:00:00+00")];
  igual(codigosComFotoVencendo([3], fotos, "CP", HOJE, 2), [], "a vigente é de hoje");
});

Deno.test("refoto: sem foto, foto ilegível ou só de outra categoria → relido (nunca presume fresco)", () => {
  const fotos = [
    foto(5, 100, "lixo"),
    foto(6, 100, "2026-11-28T09:00:00+00", "CONTA_A_RECEBER"), // categoria do CR; pedido é CP
  ];
  igual(codigosComFotoVencendo([4, 5, 6], fotos, "CP", HOJE, 2), [4, 5, 6], "todos relidos");
});

Deno.test("refoto: sem repetição e sem mutar a entrada", () => {
  const cods = [2, 2];
  igual(codigosComFotoVencendo(cods, [], "CP", HOJE, 2), [2], "uma vez");
  igual(cods, [2, 2], "entrada intacta");
});

Deno.test("refoto: aposDias tem de ficar abaixo da validade da foto (7)", () => {
  let msg = "";
  try { codigosComFotoVencendo([1], [], "CP", HOJE, 7); } catch (e) { msg = (e as Error).message; }
  igual(msg.startsWith("aposDias fora de [0, 7)"), true, `marca do ramo: ${msg}`);
});
