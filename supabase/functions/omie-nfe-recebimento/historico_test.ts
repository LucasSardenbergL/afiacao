import { validarEstado } from "./historico.ts";

const NFE = "nfe-1";
const nfe = (over: Record<string, unknown> = {}) => ({
  id: NFE, numero_nfe: "1", status: "conferido", omie_id_receb: 777, chave_acesso: "CH", efetivacao_tentativas: 0,
  alterar_recebimento_ok: false, alterar_etapa_ok: false, concluir_recebimento_ok: false, efetivacao_erro: null, armazem: "OB", confirmacao_intencao_id: null,
  ...over,
});
const linha = (i: number, over: Record<string, unknown> = {}) => ({
  id: `l-${i}`, operacao: "consulta_pendente", fase: "resultado", sucesso: true, detalhe: { execucao: "x" }, created_at: "2026-12-20T10:00:00Z",
  ...over,
});
const linhas = (n: number) => Array.from({ length: n }, (_, i) => linha(i));
const resp = (data: unknown) => ({ data, error: null });
const igual = (a: unknown, b: unknown, m: string) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${m}: ${JSON.stringify(a)} ≠ ${JSON.stringify(b)}`); };
const lancaCom = (f: () => unknown, marca: string) => {
  try { f(); } catch (e) { if (String(e).includes(marca)) return; throw new Error(`lançou outra coisa: ${e}`); }
  throw new Error(`não lançou (${marca})`);
};

Deno.test("1.5-C1: estado completo (total === linhas, abaixo do teto, ids distintos, NF tipada) é aceito na ordem", () => {
  for (const n of [0, 1, 999]) {
    const r = validarEstado(resp({ nfe: nfe(), historico: linhas(n), total: n }), NFE);
    igual(r.historico.map((x) => x.id), linhas(n).map((x) => x.id), `n=${n}`);
    igual(r.nfe.armazem, "OB", `n=${n}: a NF vem junto`);
  }
});

Deno.test("1.5-C1: resposta curta (500 de 502) → LANÇA 'histórico incompleto'", () => {
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: linhas(500), total: 502 }), NFE), "500 de 502 linhas");
});

Deno.test("1.5-C1: ids repetidos ou ausentes → LANÇA, mesmo com total batendo", () => {
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: [...linhas(3), linha(1)], total: 4 }), NFE), "id repetido");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: [linha(0), linha(1, { id: undefined })], total: 2 }), NFE), "linha sem id");
});

Deno.test("1.5-C1: sem prova de completude → LANÇA (total ausente/não inteiro, teto, erro, sem linhas)", () => {
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: linhas(3) }), NFE), "total ausente");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: linhas(3), total: "3" }), NFE), "total ausente");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: linhas(1000), total: 1000 }), NFE), "acima do teto");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: linhas(10), total: 10 }), NFE, 10), "acima do teto");
  lancaCom(() => validarEstado({ data: null, error: { message: "lock da NF não é desta execução" } }, NFE), "lock da NF não é desta execução");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: { x: 1 }, total: 1 }), NFE), "resposta sem linhas");
  lancaCom(() => validarEstado(resp([]), NFE), "resposta sem objeto");
});

Deno.test("1.5-C1: NF fora do contrato → LANÇA (outra NF, ausente, campo de tipo errado ou faltando)", () => {
  lancaCom(() => validarEstado(resp({ historico: [], total: 0 }), NFE), "resposta sem NF");
  lancaCom(() => validarEstado(resp({ nfe: nfe({ id: "outra" }), historico: [], total: 0 }), NFE), "não é a do pedido");
  lancaCom(() => validarEstado(resp({ nfe: nfe({ efetivacao_erro: 1 }), historico: [], total: 0 }), NFE), "efetivacao_erro fora do contrato");
  lancaCom(() => validarEstado(resp({ nfe: nfe({ concluir_recebimento_ok: "true" }), historico: [], total: 0 }), NFE), "concluir_recebimento_ok fora do contrato");
  lancaCom(() => validarEstado(resp({ nfe: nfe({ omie_id_receb: "777" }), historico: [], total: 0 }), NFE), "omie_id_receb fora do contrato");
  const semStatus = nfe();
  delete (semStatus as Record<string, unknown>).status;
  lancaCom(() => validarEstado(resp({ nfe: semStatus, historico: [], total: 0 }), NFE), "status fora do contrato");
});

Deno.test("1.5-C1: linha fora do contrato → LANÇA (operação, fase, sucesso, created_at)", () => {
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: [linha(0, { operacao: "consultar" })], total: 1 }), NFE), "operação fora do contrato");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: [linha(0, { fase: "x" })], total: 1 }), NFE), "fase fora do contrato");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: [linha(0, { sucesso: "t" })], total: 1 }), NFE), "sucesso fora do contrato");
  lancaCom(() => validarEstado(resp({ nfe: nfe(), historico: [linha(0, { created_at: null })], total: 1 }), NFE), "sem created_at");
});

Deno.test("1.5-C2b-i: `retomada_encerrada` (saída manual do dono) é linha do contrato — a edge precisa vê-la para parar de escrever", () => {
  const h = [linha(0, { operacao: "retomada_encerrada", detalhe: { justificativa: "conferido no Omie", por: "u" } }), linha(1)];
  const r = validarEstado(resp({ nfe: nfe(), historico: h, total: 2 }), NFE);
  igual(r.historico.map((x) => x.operacao), ["retomada_encerrada", "consulta_pendente"], "aceita e preserva a ordem");
});
