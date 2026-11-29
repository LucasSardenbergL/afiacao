import { igual as igualMsg } from "../_shared/harness-handler_test.ts";
import {
  codigosPagtoParcial,
  type FotoTitulo,
  motivoPagtoParcial,
  resolverPagtoParcial,
  STATUS_PAGTO_PARCIAL,
  STATUS_RESOLVIDO,
} from "./pagto-parcial.ts";

const HOJE = "2026-11-28";
const igual = (recebido: unknown, esperado: unknown, msg = "valor") => igualMsg(recebido, esperado, msg);

type Cr = {
  id: string;
  status_titulo: string;
  saldo: number;
  valor_documento: number;
  valor_recebido: number;
  omie_codigo_lancamento: number | null;
};

const cr = (id: string, cod: number | null, status = STATUS_PAGTO_PARCIAL, vd = 1000): Cr => ({
  id, status_titulo: status, saldo: vd, valor_documento: vd, valor_recebido: 0, omie_codigo_lancamento: cod,
});
const foto = (cod: number, aberto: number | null, lido: string | null, mov = "2026-11-20", cat = "CONTA_A_RECEBER"): FotoTitulo => ({
  omie_codigo_lancamento: cod, categoria_descricao: cat, resumo_val_aberto: aberto, resumo_lido_em: lido, data_movimento: mov,
});

Deno.test("resolve pela foto LIDA POR ÚLTIMO, não pela da emissão (100% aberto)", () => {
  const { titulos, resumo } = resolverPagtoParcial(
    [cr("a", 1)],
    [
      foto(1, 1000, "2026-11-20T10:00:00+00", "2026-07-02"), // emissão: ainda 100% aberto
      foto(1, 234, "2026-11-27T09:00:00+00", "2026-10-29"), // depois da baixa parcial
    ],
    "CR", HOJE, "valor_recebido",
  );
  igual(titulos[0].status_titulo, STATUS_RESOLVIDO);
  igual(titulos[0].saldo, 234);
  igual(titulos[0].valor_recebido, 766);
  igual(resumo, { titulos: 1, resolvidos: 1, nao_resolvidos: 0, por_motivo: { sem_codigo: 0, sem_foto: 0, foto_velha: 0, aberto_fora_da_faixa: 0 } });
});

Deno.test("empate no resumo_lido_em: desempata pelo movimento mais recente", () => {
  const lido = "2026-11-27T09:00:00+00";
  const { titulos } = resolverPagtoParcial(
    [cr("a", 1)],
    [foto(1, 900, lido, "2026-08-01"), foto(1, 300, lido, "2026-11-01")],
    "CR", HOJE, "valor_recebido",
  );
  igual(titulos[0].saldo, 300);
});

Deno.test("sem foto → fica FORA (status intacto, saldo cheio NÃO entra) e é contado", () => {
  const { titulos, resumo } = resolverPagtoParcial([cr("a", 1)], [], "CR", HOJE, "valor_recebido");
  igual(titulos[0].status_titulo, STATUS_PAGTO_PARCIAL);
  igual(resumo.nao_resolvidos, 1);
  igual(resumo.por_motivo.sem_foto, 1);
});

Deno.test("foto da OUTRA ótica (CP com o mesmo código) não resolve um CR", () => {
  const { resumo } = resolverPagtoParcial(
    [cr("a", 1)], [foto(1, 100, "2026-11-27T09:00:00+00", "2026-11-20", "CONTA_A_PAGAR")], "CR", HOJE, "valor_recebido",
  );
  igual(resumo.por_motivo.sem_foto, 1);
});

Deno.test("foto sem aberto numérico ou sem lido_em é ignorada", () => {
  const { resumo } = resolverPagtoParcial(
    [cr("a", 1)], [foto(1, null, "2026-11-27T09:00:00+00"), foto(1, 100, null)], "CR", HOJE, "valor_recebido",
  );
  igual(resumo.por_motivo.sem_foto, 1);
});

Deno.test("foto mais velha que 7 dias não atesta o aberto de hoje", () => {
  const ok = resolverPagtoParcial([cr("a", 1)], [foto(1, 100, "2026-11-21T03:00:00+00")], "CR", HOJE, "valor_recebido");
  igual(ok.resumo.resolvidos, 1);
  // Dia de SP, não o dia UTC do texto: 21/11 02:00 UTC é 20/11 23:00 em SP → velha.
  const velha = resolverPagtoParcial([cr("a", 1)], [foto(1, 100, "2026-11-21T02:00:00+00")], "CR", HOJE, "valor_recebido");
  igual(velha.resumo.por_motivo.foto_velha, 1);
  igual(velha.titulos[0].status_titulo, STATUS_PAGTO_PARCIAL);
});

Deno.test("aberto fora de (0, valor_documento] fica fora", () => {
  const lido = "2026-11-27T09:00:00+00";
  for (const aberto of [0, -5, 1000.02, Number.NaN]) {
    const { resumo } = resolverPagtoParcial([cr("a", 1)], [foto(1, aberto, lido)], "CR", HOJE, "valor_recebido");
    igual(resumo.resolvidos, 0, `aberto=${aberto}`);
  }
  // NaN não é foto legível (sem_foto); os outros, fora da faixa.
  const r = resolverPagtoParcial([cr("a", 1)], [foto(1, 0, lido)], "CR", HOJE, "valor_recebido");
  igual(r.resumo.por_motivo.aberto_fora_da_faixa, 1);
  // Aberto = documento (ou a menos de 1 centavo) num 'PAGTO PARCIAL' é contradição: fora, nunca saldo cheio.
  for (const aberto of [1000, 999.995]) {
    const c = resolverPagtoParcial([cr("a", 1)], [foto(1, aberto, lido)], "CR", HOJE, "valor_recebido");
    igual(c.resumo.por_motivo.aberto_fora_da_faixa, 1, `contradição aberto=${aberto}`);
    igual(c.titulos[0].status_titulo, STATUS_PAGTO_PARCIAL, "status intacto");
  }
  const quase = resolverPagtoParcial([cr("a", 1)], [foto(1, 999.98, lido)], "CR", HOJE, "valor_recebido");
  igual(quase.resumo.resolvidos, 1, "999.98 é parcial");
});

Deno.test("sem código Omie → fora, motivo sem_codigo", () => {
  const { resumo } = resolverPagtoParcial([cr("a", null)], [], "CR", HOJE, "valor_recebido");
  igual(resumo.por_motivo.sem_codigo, 1);
});

Deno.test("título de outro status passa intocado e não conta", () => {
  const entrada = [cr("a", 1, "A VENCER")];
  const { titulos, resumo } = resolverPagtoParcial(entrada, [foto(1, 10, "2026-11-27T09:00:00+00")], "CR", HOJE, "valor_recebido");
  igual(titulos[0], entrada[0]);
  igual(resumo.titulos, 0);
});

Deno.test("CP usa valor_pago e a ótica CONTA_A_PAGAR; a entrada não é mutada", () => {
  const cp = { id: "p", status_titulo: STATUS_PAGTO_PARCIAL, saldo: 500, valor_documento: 500, valor_pago: 0, omie_codigo_lancamento: 9 };
  const { titulos } = resolverPagtoParcial([cp], [foto(9, 200, "2026-11-27T09:00:00+00", "2026-11-20", "CONTA_A_PAGAR")], "CP", HOJE, "valor_pago");
  igual(titulos[0].saldo, 200);
  igual(titulos[0].valor_pago, 300);
  igual(cp.saldo, 500);
  igual(cp.status_titulo, STATUS_PAGTO_PARCIAL);
});

Deno.test("codigosPagtoParcial: só os parciais, sem repetição e sem nulo", () => {
  igual(codigosPagtoParcial([cr("a", 1), cr("b", 1), cr("c", null), cr("d", 2, "A VENCER"), cr("e", 3)]).sort(), [1, 3]);
});

Deno.test("motivoPagtoParcial: null quando tudo resolveu; frase com a contagem quando não", () => {
  const zero = { titulos: 2, resolvidos: 2, nao_resolvidos: 0, por_motivo: { sem_codigo: 0, sem_foto: 0, foto_velha: 0, aberto_fora_da_faixa: 0 } };
  igual(motivoPagtoParcial("CR", zero), null);
  const m = motivoPagtoParcial("CP", { ...zero, resolvidos: 1, nao_resolvidos: 1, por_motivo: { ...zero.por_motivo, sem_foto: 1 } });
  igual(m, "1 de 2 título(s) a pagar com pagamento parcial sem valor aberto atestado pelo Omie ficaram FORA da projeção e da NCG.");
});

Deno.test("pago JÁ gravado pelo sync (omie-financeiro v1.24): saldo = aberto, sem descontar duas vezes", () => {
  // Como o banco serve depois do sync: recebido 766 e saldo GERADO 234. A A1 SUBSTITUI pelo aberto da foto.
  const doBanco: Cr = { ...cr("a", 1), valor_recebido: 766, saldo: 234 };
  const { titulos } = resolverPagtoParcial([doBanco], [foto(1, 234, "2026-11-27T09:00:00+00")], "CR", HOJE, "valor_recebido");
  igual(titulos[0].saldo, 234, "saldo");
  igual(titulos[0].valor_recebido, 766, "recebido");
});
