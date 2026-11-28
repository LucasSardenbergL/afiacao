// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
import {
  CONTRATO_CMV_GERENCIAL,
  ContratoCmvGerencialInvalido,
  indisponivelPorFalha,
  interpretarCmvGerencial,
  motivoCmvGerencial,
} from "./cmv-gerencial.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

/** Exige a MARCA do ramo (classe + trecho do detalhe), não "lançou algo". */
function assertContrato(fn: () => unknown, detalhe: string) {
  try {
    fn();
  } catch (e) {
    if (!(e instanceof ContratoCmvGerencialInvalido)) throw new Error(`lançou outra coisa: ${String(e)}`);
    if (!e.message.includes(`(${detalhe})`)) throw new Error(`detalhe errado: ${e.message}`);
    return;
  }
  throw new Error(`não lançou (esperado contrato: ${detalhe})`);
}

const medido = {
  versao: CONTRATO_CMV_GERENCIAL, aplica: true, valor: 184013.87, motivo: null, cobertura: 1, margem_itens: 0.4994,
  data_cmc: "2026-09-15", incluido: { itens: 754, venda: 367589.99, cmv: 184013.87 },
};

Deno.test("mês medido: valor e margem dos itens do banco; baldes preservados", () => {
  const c = interpretarCmvGerencial(medido);
  assertEquals(c.valor, 184013.87);
  assertEquals(c.margem_itens, 0.4994);
  assertEquals((c.incluido as { itens: number }).itens, 754);
  assertEquals(motivoCmvGerencial(c), null);
});

Deno.test("ausente ≠ zero: sem snapshot ⇒ valor e margem NULL, com motivo", () => {
  const c = interpretarCmvGerencial({ ...medido, valor: null, motivo: "sem_snapshot_cmc", cobertura: 0, margem_itens: null });
  assertEquals(c.valor, null);
  assertEquals(c.margem_itens, null, "nunca 1 − 0");
  assertEquals(motivoCmvGerencial(c)?.includes("sem snapshot de CMC"), true);
});

Deno.test("cobertura insuficiente: motivo cita o percentual", () => {
  const c = interpretarCmvGerencial({ ...medido, valor: null, motivo: "cobertura_insuficiente", cobertura: 0.9254, margem_itens: null });
  assertEquals(motivoCmvGerencial(c), "CMV gerencial indisponível: só 92.5% da venda com CMC (mínimo 95%).");
});

Deno.test("colacor_sc: não se aplica ⇒ sem motivo de confiança", () => {
  const c = interpretarCmvGerencial({ versao: CONTRATO_CMV_GERENCIAL, aplica: false, valor: null, motivo: "nao_se_aplica" });
  assertEquals(c.aplica, false);
  assertEquals(motivoCmvGerencial(c), null);
});

Deno.test("contrato: resposta que não sei ler LANÇA (DRE não é gravada)", () => {
  assertContrato(() => interpretarCmvGerencial(null), "não é objeto");
  assertContrato(() => interpretarCmvGerencial([medido]), "não é objeto");
  assertContrato(() => interpretarCmvGerencial({ ...medido, versao: "cmv-gerencial-v2" }), "versão");
  assertContrato(() => interpretarCmvGerencial({ ...medido, aplica: "sim" }), "aplica");
  assertContrato(() => interpretarCmvGerencial({ ...medido, valor: "184013.87" }), "valor não numérico");
  assertContrato(() => interpretarCmvGerencial({ ...medido, valor: -1 }), "valor negativo");
  assertContrato(() => interpretarCmvGerencial({ ...medido, valor: null, motivo: "outro" }), "motivo desconhecido");
  assertContrato(() => interpretarCmvGerencial({ ...medido, valor: null, motivo: null }), "valor e motivo incoerentes");
  assertContrato(() => interpretarCmvGerencial({ ...medido, motivo: "sem_snapshot_cmc" }), "valor e motivo incoerentes");
  assertContrato(
    () => interpretarCmvGerencial({ versao: CONTRATO_CMV_GERENCIAL, aplica: false, valor: 10, motivo: null }),
    "valor sem aplicar",
  );
  assertContrato(() => interpretarCmvGerencial({ ...medido, valor: null, motivo: "sem_snapshot_cmc", margem_itens: 0.5 }), "margem sem valor");
});

Deno.test("sem venda valorada (itens a preço 0) é motivo do contrato, não incoerência", () => {
  const c = interpretarCmvGerencial({ ...medido, valor: null, motivo: "sem_venda_valorada", cobertura: null, margem_itens: null });
  assertEquals(motivoCmvGerencial(c), "CMV gerencial indisponível: itens do mês sem preço de venda.");
});

Deno.test("falha de leitura: indisponível com o código, nunca número", () => {
  const c = indisponivelPorFalha("PGRST202");
  assertEquals([c.valor, c.margem_itens, c.motivo], [null, null, "falha_leitura"]);
  assertEquals(motivoCmvGerencial(c), "CMV gerencial indisponível: leitura falhou (PGRST202) — recalcule.");
});
