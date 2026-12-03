// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import { cicloDaInvocacao, elegivelParaAusencia, janelaAusencia, lerCicloIniciadoEm, podeMarcarAusencia } from "./ausencia-movimentos.ts";
import { chavesDoMovimentoOmie, hashLegadoMovimento } from "./chave-movimento.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

Deno.test("janela: fim é o dia (SP) do arranque do ciclo quando o pedido vai além", () => {
  // 29/11 02:00Z ainda é 28/11 em SP: linha datada de 29/11 pode ter caído em página já passada
  assertEquals(
    janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T02:00:00Z"), dataInicioIso: "2026-08-29", dataFimIso: "2026-11-29" }),
    { desde: "2026-08-29", ate: "2026-11-28" },
  );
});

Deno.test("janela: fim pedido mais curto que o arranque prevalece", () => {
  assertEquals(
    janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: "2024-01-01", dataFimIso: "2025-12-31" }),
    { desde: "2024-01-01", ate: "2025-12-31" },
  );
});

Deno.test("janela: sem ciclo conhecido, sem início ou janela vazia ⇒ null (não marca)", () => {
  assertEquals(janelaAusencia({ cicloIniciadoEm: null, dataInicioIso: "2026-09-01", dataFimIso: "2026-11-29" }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("x"), dataInicioIso: "2026-09-01", dataFimIso: null }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: null, dataFimIso: null }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: "29/11/2026", dataFimIso: null }), null);
  assertEquals(janelaAusencia({ cicloIniciadoEm: new Date("2026-11-29T15:00:00Z"), dataInicioIso: "2026-12-01", dataFimIso: null }), null);
});

Deno.test("cursor: ciclo ilegível vira null, nunca 'agora'", () => {
  assertEquals(lerCicloIniciadoEm(null), null);
  assertEquals(lerCicloIniciadoEm(""), null);
  assertEquals(lerCicloIniciadoEm(123), null);
  assertEquals(lerCicloIniciadoEm("lixo"), null);
  assertEquals(lerCicloIniciadoEm("2026-11-29T10:00:00+00:00")?.toISOString(), "2026-11-29T10:00:00.000Z");
});

const AGORA = new Date("2026-12-02T15:00:00Z");
const DO_CURSOR = new Date("2026-12-02T13:00:00Z");

Deno.test("P0 Codex: filtro_data_ate manual numa RETOMADA anula o ciclo (o null vai para o cursor)", () => {
  // v1.31: só o ciclo NOVO com filtro virava null; a retomada manual herdava o ciclo do cursor e o cron
  // seguinte fechava julgando X que a página manual tinha filtrado fora.
  assertEquals(cicloDaInvocacao({ retomada: true, janelaManual: true, cicloDoCursor: DO_CURSOR, agora: AGORA }), null);
  assertEquals(cicloDaInvocacao({ retomada: false, janelaManual: true, cicloDoCursor: null, agora: AGORA }), null);
});

Deno.test("ciclo: novo começa agora; retomada herda o cursor (null do cursor segue null)", () => {
  assertEquals(cicloDaInvocacao({ retomada: false, janelaManual: false, cicloDoCursor: DO_CURSOR, agora: AGORA }), AGORA);
  assertEquals(cicloDaInvocacao({ retomada: true, janelaManual: false, cicloDoCursor: DO_CURSOR, agora: AGORA }), DO_CURSOR);
  assertEquals(cicloDaInvocacao({ retomada: true, janelaManual: false, cicloDoCursor: null, agora: AGORA }), null);
});

Deno.test("P0 Codex: cursor NÃO gravado ⇒ não marca (senão a p1 relida fecha o MESMO ciclo de novo)", () => {
  assertEquals(podeMarcarAusencia({ complete: true, cursorGravado: false, ciclo: DO_CURSOR }), false);
  assertEquals(podeMarcarAusencia({ complete: true, cursorGravado: true, ciclo: DO_CURSOR }), true);
  assertEquals(podeMarcarAusencia({ complete: false, cursorGravado: true, ciclo: DO_CURSOR }), false);
  assertEquals(podeMarcarAusencia({ complete: true, cursorGravado: true, ciclo: null }), false);
});

// ─── v1.34: a foto sem nCodBaixa do título/previsão não concorre à ausência ───

/** A linha do título em aberto como o Omie a lista; só o status muda entre os ciclos. */
function fotoTitulo(cStatus: string, cGrupo = "CONTA_A_PAGAR") {
  return {
    detalhes: { nCodTitulo: 5147962911, cGrupo, cStatus, cNumParcela: "02/2026", dDtVenc: "30/08/2026", nValorTitulo: 3315.05 },
    resumo: { nValPago: 0, nValLiquido: 0 },
  };
}

Deno.test("v1.34 cenário: a virada de status (A VENCER → ATRASADO) muda o hash e a foto antiga fica FORA da eleição", () => {
  const antes = fotoTitulo("A VENCER");
  const depois = fotoTitulo("ATRASADO");
  const chaveAntes = hashLegadoMovimento("colacor", antes.detalhes, antes.resumo);
  const chaveDepois = hashLegadoMovimento("colacor", depois.detalhes, depois.resumo);
  // A raiz: o status entra no hash. Se isto deixar de valer, o filtro perde a razão de existir (revise-o).
  assertEquals(chaveAntes !== chaveDepois, true, "o status entra no hash legado");
  assertEquals(chavesDoMovimentoOmie("colacor", depois), [chaveDepois], "a foto não tem nCodBaixa: só o hash");
  assertEquals(elegivelParaAusencia({ chave: chaveAntes, ncodbaixa: null, grupo: "CONTA_A_PAGAR" }), false);
});

Deno.test("v1.34: as quatro óticas de foto sem nCodBaixa ficam fora", () => {
  for (const grupo of ["CONTA_A_RECEBER", "CONTA_A_PAGAR", "PREVISAO_PEDIDO_VENDA", "PREVISAO_ORDEM_SERVICO"]) {
    assertEquals(elegivelParaAusencia({ chave: "7287026321968106076", ncodbaixa: null, grupo }), false, grupo);
  }
});

Deno.test("v1.34: baixa com nCodBaixa segue elegível, inclusive numa ótica de título", () => {
  assertEquals(elegivelParaAusencia({ chave: "-51", ncodbaixa: "51", grupo: "CONTA_CORRENTE_REC" }), true);
  assertEquals(elegivelParaAusencia({ chave: "-51", ncodbaixa: "51", grupo: "CONTA_A_RECEBER" }), true);
  // Coluna e chave em desacordo (o CHECK impede, mas a seleção não confia): segue elegível.
  assertEquals(elegivelParaAusencia({ chave: "123", ncodbaixa: "51", grupo: "CONTA_A_RECEBER" }), true);
  assertEquals(elegivelParaAusencia({ chave: "-51", ncodbaixa: null, grupo: "CONTA_A_RECEBER" }), true);
});

Deno.test("v1.34: baixa bancária legada sem nCodBaixa segue elegível (a marca dela ainda tira caixa da DRE)", () => {
  assertEquals(elegivelParaAusencia({ chave: "4376837634115490136", ncodbaixa: null, grupo: "CONTA_CORRENTE_PAG" }), true);
  assertEquals(elegivelParaAusencia({ chave: "4376837634115490136", ncodbaixa: null, grupo: "CONTA_CORRENTE_REC" }), true);
});

Deno.test("v1.34: grupo nulo, desconhecido ou em outra caixa e chave ilegível seguem elegíveis (lista branca exata)", () => {
  assertEquals(elegivelParaAusencia({ chave: "1", ncodbaixa: null, grupo: null }), true);
  assertEquals(elegivelParaAusencia({ chave: "1", ncodbaixa: null, grupo: "conta_a_pagar" }), true);
  assertEquals(elegivelParaAusencia({ chave: "1", ncodbaixa: null, grupo: "CONTA_A_PAGAR " }), true);
  assertEquals(elegivelParaAusencia({ chave: "1", ncodbaixa: null, grupo: "PREVISAO_OUTRA" }), true);
  assertEquals(elegivelParaAusencia({ chave: null, ncodbaixa: null, grupo: "CONTA_A_PAGAR" }), true);
  assertEquals(elegivelParaAusencia({ chave: "", ncodbaixa: null, grupo: "CONTA_A_PAGAR" }), true);
  assertEquals(elegivelParaAusencia({ chave: "12a", ncodbaixa: null, grupo: "CONTA_A_PAGAR" }), true);
});
