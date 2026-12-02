// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
//
// Cenários P0 da revisão Codex de 02/12 (codex-parecer-ausencia-02-12.md): em cada um a varredura paginada
// NÃO VIU uma baixa X que continua viva no Omie, e até a v1.31 X ganhava a falta (a RPC marcava toda linha da
// janela com updated_at anterior ao ciclo). Na v1.32 X só é marcada se a releitura do SEU título a confirmar
// ausente. Os testes usam a chave REAL (chavesDoMovimentoOmie) e a releitura REAL (lerTitulo) sobre um Omie
// simulado por título.
import { type Candidata, confirmarAusencias, type DepsConfirmacao } from "./confirmar-ausencia.ts";
import { chavesDoMovimentoOmie, hashLegadoMovimento } from "./chave-movimento.ts";
import { lerTitulo, type PaginaRefoto, SEM_TEMPO } from "./refoto-pagto-parcial.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

type Mov = { detalhes?: Record<string, unknown> | null; resumo?: Record<string, unknown> | null };
const CO = "oben";

function baixa(titulo: number, nCodBaixa: number | undefined, dDtPagamento: string, extra: Record<string, unknown> = {}): Mov {
  return {
    detalhes: { nCodTitulo: titulo, cGrupo: "CONTA_CORRENTE_REC", dDtPagamento, nValorTitulo: 100, ...(nCodBaixa === undefined ? {} : { nCodBaixa }), ...extra },
    resumo: { nValPago: 100 },
  };
}
const chaveDe = (m: Mov) => chavesDoMovimentoOmie(CO, m)[0];

/** Omie simulado: o que ele TEM por título, devolvido pela régua estrita (1 página por título). */
function omiePorTitulo(base: Map<number, Mov[]>, opcoes: { falhar?: Set<number>; incoerente?: Set<number> } = {}) {
  const chamadas: number[] = [];
  const listarPagina = (codigo: number, pagina: number): Promise<PaginaRefoto<Mov> | null | typeof SEM_TEMPO> => {
    chamadas.push(codigo);
    if (opcoes.falhar?.has(codigo)) return Promise.resolve(null);
    const movs = base.get(codigo) ?? [];
    if (movs.length === 0) return Promise.resolve({ movimentos: [], nPagina: 1, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0 });
    const declarados = opcoes.incoerente?.has(codigo) ? movs.length + 1 : movs.length;
    return Promise.resolve({ movimentos: movs, nPagina: pagina, nTotPaginas: 1, nRegistros: movs.length, nTotRegistros: declarados });
  };
  return { chamadas, lerTitulo: (codigo: number) => lerTitulo<Mov>(codigo, { listarPagina }) };
}

function deps(base: Map<number, Mov[]>, extra: Partial<DepsConfirmacao<Mov>> = {}, opcoes = {}) {
  const omie = omiePorTitulo(base, opcoes);
  const gravados: Mov[] = [];
  const d: DepsConfirmacao<Mov> = {
    lerTitulo: omie.lerTitulo,
    chavesDe: (m) => chavesDoMovimentoOmie(CO, m),
    gravar: (_c, movs) => {
      gravados.push(...movs);
      return Promise.resolve();
    },
    deveParar: () => false,
    ...extra,
  };
  return { d, gravados, chamadas: omie.chamadas };
}

const cand = (m: Mov, marcada = false): Candidata => ({ chave: chaveDe(m), titulo: Number(m.detalhes?.nCodTitulo), marcada });

// ─── Cenários do Codex: X vivo no Omie, invisível para a varredura ⇒ NÃO confirma ───

Deno.test("P0 data alterada: nCodBaixa 42 vai de 15/11 para 20/08 (fora da janela) ⇒ viva, regravada com a data nova", async () => {
  const noEspelho = baixa(7, 42, "15/11/2026");
  const noOmie = baixa(7, 42, "20/08/2026");
  const { d, gravados } = deps(new Map([[7, [noOmie]]]));
  const r = await confirmarAusencias([cand(noEspelho)], d);
  assertEquals(r.confirmadas, [], "a baixa viva não pode ser confirmada ausente");
  assertEquals(r.vivas, 1);
  assertEquals(gravados.map((m) => m.detalhes?.dDtPagamento), ["20/08/2026"], "a releitura regrava a data certa");
});

Deno.test("P0 página saltada (chamadas 1,2,1,4): X na p3 nunca pedida, mas viva no título ⇒ não confirma", async () => {
  const x = baixa(201, 9201, "01/11/2026");
  const { d } = deps(new Map([[201, [x, baixa(201, 9202, "02/11/2026")]]]));
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals(r.confirmadas, []);
  assertEquals(r.vivas, 1);
});

Deno.test("P0 deslocamento entre páginas: X empurrada para a página já lida ⇒ releitura por título acha", async () => {
  const x = baixa(100, 5100, "10/10/2026");
  const { d } = deps(new Map([[100, [x]]]));
  assertEquals((await confirmarAusencias([cand(x)], d)).confirmadas, []);
});

Deno.test("P0 filtro_data_ate manual numa retomada (fim 31/10 descartou X de 15/11) ⇒ não confirma", async () => {
  const x = baixa(55, 7055, "15/11/2026");
  const { d } = deps(new Map([[55, [x]]]));
  assertEquals((await confirmarAusencias([cand(x)], d)).confirmadas, []);
});

Deno.test("P0 desde que recua (31/05 → 03/03; 01/06 → 01/03): X de 01/03 filtrada antes ⇒ não confirma", async () => {
  const x = baixa(31, 3031, "01/03/2027");
  const { d } = deps(new Map([[31, [x]]]));
  assertEquals((await confirmarAusencias([cand(x)], d)).confirmadas, []);
});

Deno.test("P1 virada de meia-noite: X do dia novo filtrada pela 1ª invocação ⇒ não confirma", async () => {
  const x = baixa(24, 2024, "03/12/2026");
  const { d } = deps(new Map([[24, [x]]]));
  assertEquals((await confirmarAusencias([cand(x)], d)).confirmadas, []);
});

Deno.test("P0 degradado: última página [] / página repetida na varredura — o título relido tem X ⇒ não confirma", async () => {
  const x = baixa(88, 8088, "05/11/2026");
  const { d } = deps(new Map([[88, [x]]]));
  assertEquals((await confirmarAusencias([cand(x), cand(x, true)], d)).confirmadas, []);
});

Deno.test("P0 degradado: dDtPagamento ilegível com dDtRegistro válido — chave SEM nCodBaixa (hash) ainda bate", async () => {
  // Sem nCodBaixa a chave é o hash dos campos CRUS: não depende de a data se resolver.
  const x = baixa(66, undefined, "lixo", { dDtRegistro: "01/09/2026" });
  const { d } = deps(new Map([[66, [x]]]));
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals(r.confirmadas, []);
  assertEquals(r.vivas, 1);
});

Deno.test("legado: candidata gravada pelo hash, o Omie agora manda a mesma baixa COM nCodBaixa ⇒ viva", async () => {
  const semId = baixa(12, undefined, "01/10/2026");
  const comId = baixa(12, 1212, "01/10/2026");
  // Mesmos campos do hash (nCodBaixa não entra no hash): o legado bate pelo hash.
  const legado: Candidata = { chave: hashLegadoMovimento(CO, semId.detalhes!, semId.resumo!), titulo: 12, marcada: true };
  const { d } = deps(new Map([[12, [comId]]]));
  assertEquals((await confirmarAusencias([legado], d)).confirmadas, []);
});

// ─── O que DEVE confirmar (o mecanismo continua servindo) ───

Deno.test("baixa estornada: o título segue no Omie sem ela ⇒ confirma só ela", async () => {
  const viva = baixa(9, 901, "01/11/2026");
  const estornada = baixa(9, 902, "02/11/2026");
  const { d } = deps(new Map([[9, [viva]]]));
  const r = await confirmarAusencias([cand(viva), cand(estornada)], d);
  assertEquals(r.confirmadas, [chaveDe(estornada)]);
  assertEquals(r.vivas, 1);
});

Deno.test("título excluído (zero EXPLÍCITO na p1) ⇒ suas candidatas confirmam, contadas em titulos_sumidos", async () => {
  const x = baixa(3, 303, "01/11/2026");
  const { d } = deps(new Map());
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals(r.confirmadas, [chaveDe(x)]);
  assertEquals(r.titulos_sumidos, 1);
});

// ─── Fail-closed: dúvida não confirma ───

Deno.test("sem título ⇒ nunca confirma (não há releitura dirigida)", async () => {
  const { d, chamadas } = deps(new Map());
  const r = await confirmarAusencias([{ chave: "123", titulo: null, marcada: false }], d);
  assertEquals([r.confirmadas, r.sem_titulo, chamadas.length], [[], 1, 0]);
});

Deno.test("releitura incoerente (Σ ≠ total declarado) ⇒ não confirma; recusa do Omie encerra o passe", async () => {
  const a = baixa(1, 11, "01/11/2026");
  const b = baixa(2, 22, "01/11/2026");
  const c = baixa(3, 33, "01/11/2026");
  const { d } = deps(new Map([[1, [baixa(1, 99, "01/11/2026")]], [2, []]]), {}, { incoerente: new Set([1]), falhar: new Set([2]) });
  const r = await confirmarAusencias([cand(a), cand(b), cand(c)], d, { semente: 0 });
  assertEquals(r.confirmadas, [], "incoerente e recusado não confirmam; o 3º nem é lido");
  assertEquals([r.nao_conferidas, r.interrompido], [3, true]);
});

Deno.test("chave ilegível no título relido (nCodBaixa inválido) ⇒ título inteiro não confirma", async () => {
  const x = baixa(4, 404, "01/11/2026");
  const { d } = deps(new Map([[4, [baixa(4, undefined, "01/11/2026", { nCodBaixa: "abc" })]]]));
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals([r.confirmadas, r.nao_conferidas], [[], 1]);
});

Deno.test("gravação falha ⇒ não confirma e encerra", async () => {
  const x = baixa(5, 505, "01/11/2026");
  const y = baixa(6, 606, "01/11/2026");
  // Título 5 tem movimento (vai gravar e a gravação cai); o 6 nem é lido.
  const { d } = deps(new Map([[5, [baixa(5, 999, "01/11/2026")]], [6, []]]), { gravar: () => Promise.reject(new Error("upsert caiu")) });
  const r = await confirmarAusencias([cand(x), cand(y)], d, { semente: 0 });
  assertEquals([r.confirmadas, r.interrompido, r.nao_conferidas], [[], true, 2]);
});

Deno.test("budget: deveParar e SEM_TEMPO ⇒ o resto não é conferido (nem confirmado)", async () => {
  const x = baixa(7, 707, "01/11/2026");
  const { d } = deps(new Map(), { deveParar: () => true });
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals([r.confirmadas, r.nao_conferidas], [[], 1]);
  const semTempo: DepsConfirmacao<Mov> = { ...d, deveParar: () => false, lerTitulo: () => Promise.resolve({ ok: false, motivo: SEM_TEMPO }) };
  const r2 = await confirmarAusencias([cand(x)], semTempo);
  assertEquals([r2.confirmadas, r2.nao_conferidas], [[], 1]);
});

Deno.test("teto de títulos e prioridade: 1ª falta antes das já marcadas; acima do teto não confere", async () => {
  const marcada = baixa(1, 101, "01/11/2026");
  const nova = baixa(2, 202, "01/11/2026");
  const { d, chamadas } = deps(new Map());
  const r = await confirmarAusencias([cand(marcada, true), cand(nova)], d, { maxTitulos: 1, semente: 0 });
  assertEquals(chamadas, [2], "o título com candidata nova vai primeiro");
  assertEquals([r.confirmadas, r.nao_conferidas], [[chaveDe(nova)], 1]);
});

Deno.test("hash legado: movido VERBATIM do index.ts (golden calculado com o código antigo)", () => {
  assertEquals(
    hashLegadoMovimento("oben", { nCodTitulo: 7, nCodCC: 11, cGrupo: "CONTA_A_RECEBER", cStatus: "PAGO", dDtPagamento: "15/11/2026", nValorTitulo: 100.5, nCodBaixa: 42 }, { nValPago: 100.5 }),
    "5452421622521944375",
  );
  assertEquals(hashLegadoMovimento("oben", { nCodTitulo: 7, dDtPagamento: "lixo", dDtRegistro: "01/09/2026" }, {}), "7349259400677191872");
  assertEquals(chavesDoMovimentoOmie("oben", { detalhes: { nCodTitulo: 7, nCodBaixa: 42 } })[0], "-42");
});
