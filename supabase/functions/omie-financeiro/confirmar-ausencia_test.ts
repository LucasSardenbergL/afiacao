// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
//
// Cenários P0 da revisão Codex de 02/12 (codex-parecer-ausencia-02-12.md): em cada um a varredura paginada
// NÃO VIU uma baixa X que continua viva no Omie, e até a v1.31 X ganhava a falta (a RPC marcava toda linha da
// janela com updated_at anterior ao ciclo). Na v1.32 X só é marcada se a releitura do SEU título a confirmar
// ausente. Os testes usam a chave REAL (chavesDoMovimentoOmie) e a releitura REAL (lerTitulo) sobre um Omie
// simulado por título.
import { type Candidata, confirmarAusencias, type DepsConfirmacao, duvidaDoMovimento } from "./confirmar-ausencia.ts";
import { chavesDoMovimentoOmie, hashLegadoMovimento, identidadeSemDatas } from "./chave-movimento.ts";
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

/** Data resolvível como o gravador (resolveMovementDate: o 1º campo preenchido, interpretado dd/mm/aaaa). */
function dataResolvivel(m: Mov): boolean {
  const d = m.detalhes ?? {};
  const v = d.dDtPagamento || d.dDtRegistro || d.dDtPrevisao || d.dDtVenc || d.dDtEmissao;
  return typeof v === "string" && /^\d{2}\/\d{2}\/\d{4}$/.test(v);
}

type OpcoesOmie = { falhar?: Set<number>; incoerente?: Set<number>; sequencia?: Map<number, Mov[][]> };

/** Omie simulado: o que ele TEM por título, devolvido pela régua estrita (1 página por título). `sequencia`:
 * o título devolve uma lista diferente a cada leitura (o Omie mudando entre as releituras). */
function omiePorTitulo(base: Map<number, Mov[]>, opcoes: OpcoesOmie = {}) {
  const chamadas: number[] = [];
  const leiturasPorTitulo = new Map<number, number>();
  const listarPagina = (codigo: number, pagina: number): Promise<PaginaRefoto<Mov> | null | typeof SEM_TEMPO> => {
    chamadas.push(codigo);
    if (opcoes.falhar?.has(codigo)) return Promise.resolve(null);
    const n = leiturasPorTitulo.get(codigo) ?? 0;
    leiturasPorTitulo.set(codigo, n + 1);
    const seq = opcoes.sequencia?.get(codigo);
    const movs = seq ? seq[Math.min(n, seq.length - 1)] : base.get(codigo) ?? [];
    if (movs.length === 0) return Promise.resolve({ movimentos: [], nPagina: 1, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0 });
    const declarados = opcoes.incoerente?.has(codigo) ? movs.length + 1 : movs.length;
    return Promise.resolve({ movimentos: movs, nPagina: pagina, nTotPaginas: 1, nRegistros: movs.length, nTotRegistros: declarados });
  };
  return { chamadas, lerTitulo: (codigo: number) => lerTitulo<Mov>(codigo, { listarPagina }) };
}

function deps(base: Map<number, Mov[]>, extra: Partial<DepsConfirmacao<Mov>> = {}, opcoes: OpcoesOmie = {}) {
  const omie = omiePorTitulo(base, opcoes);
  const limpas: string[] = [];
  const d: DepsConfirmacao<Mov> = {
    lerTitulo: omie.lerTitulo,
    chavesDe: (m) => chavesDoMovimentoOmie(CO, m),
    semDatasDe: (m) => identidadeSemDatas(CO, m),
    duvida: (m) => duvidaDoMovimento(m, dataResolvivel(m)),
    limparMarcas: (chaves) => {
      limpas.push(...chaves);
      return Promise.resolve(chaves.length);
    },
    deveParar: () => false,
    ...extra,
  };
  return { d, limpas, chamadas: omie.chamadas };
}

const cand = (m: Mov, marcada = false): Candidata => ({ chave: chaveDe(m), titulo: Number(m.detalhes?.nCodTitulo), marcada });

// ─── Cenários do Codex: X vivo no Omie, invisível para a varredura ⇒ NÃO confirma ───

Deno.test("P0 data alterada: nCodBaixa 42 vai de 15/11 para 20/08 (fora da janela) ⇒ viva, não confirma", async () => {
  const noEspelho = baixa(7, 42, "15/11/2026");
  const noOmie = baixa(7, 42, "20/08/2026");
  const { d } = deps(new Map([[7, [noOmie]]]));
  const r = await confirmarAusencias([cand(noEspelho)], d);
  assertEquals(r.confirmadas, [], "a baixa viva não pode ser confirmada ausente");
  assertEquals(r.vivas, 1);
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
  const { d, limpas } = deps(new Map([[66, [x]]]));
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals([r.confirmadas, r.so_hash], [[], 1], "hash sem marca: nunca confirma (nem relê)");
  const r2 = await confirmarAusencias([cand(x, true)], d);
  assertEquals([r2.confirmadas, r2.vivas, limpas], [[], 1, [chaveDe(x)]], "hash marcado: relido, provado vivo, marca limpa");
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

Deno.test("Codex 2ª rodada P0: zero explícito na p1 (até contraditório) NÃO confirma — degradado ≠ excluído", async () => {
  const x = baixa(3, 303, "01/11/2026");
  const { d } = deps(new Map());
  const r = await confirmarAusencias([cand(x)], d);
  assertEquals([r.confirmadas, r.titulos_sem_movimento, r.nao_conferidas], [[], 1, 1]);
  const contraditorio: DepsConfirmacao<Mov> = {
    ...d,
    lerTitulo: (codigo) => lerTitulo<Mov>(codigo, {
      listarPagina: () => Promise.resolve({ movimentos: [], nPagina: 2, nTotPaginas: 0, nRegistros: 1, nTotRegistros: 0 }),
    }),
  };
  assertEquals((await confirmarAusencias([cand(x)], contraditorio)).confirmadas, []);
});

Deno.test("Codex 2ª rodada P0: baixa 51 muda de página DURANTE a releitura (1ª leitura sem ela) ⇒ instável, não confirma", async () => {
  const b51 = baixa(500, 51, "01/11/2026");
  const b52 = baixa(500, 52, "02/11/2026");
  const b1 = baixa(500, 1, "03/11/2026");
  // 1ª leitura: o estorno da 1 e a inclusão da 52 empurraram a 51 para a página já lida — contagens coerentes.
  const { d } = deps(new Map(), {}, { sequencia: new Map([[500, [[b52, b1], [b51, b52]]]]) });
  const r = await confirmarAusencias([cand(b51)], d);
  assertEquals([r.confirmadas, r.titulos_instaveis], [[], 1]);
});

Deno.test("Codex 2ª rodada P0: a ótica bancária volta SEM nCodBaixa (vira hash) ⇒ título duvidoso, não confirma -42", async () => {
  const comId = baixa(42, 42, "15/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const semId = baixa(42, undefined, "15/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const { d } = deps(new Map([[42, [semId]]]));
  const r = await confirmarAusencias([cand(comId)], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Codex 2ª rodada P0: legado pelo hash cuja data crua vira ilegível (hash muda, gravador descarta) ⇒ não confirma", async () => {
  const antes = baixa(77, undefined, "15/11/2026");
  const depois = baixa(77, undefined, "lixo");
  const legado: Candidata = { chave: hashLegadoMovimento(CO, antes.detalhes!, antes.resumo!), titulo: 77, marcada: true };
  const { d } = deps(new Map([[77, [depois]]]));
  const r = await confirmarAusencias([legado], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Codex 2ª rodada P1: marcada pela v1 e provada VIVA (mesmo com data ilegível) ⇒ a marca é limpa", async () => {
  const x = baixa(8, 42, "lixo", { dDtRegistro: "01/09/2026" });
  const { d, limpas } = deps(new Map([[8, [x]]]));
  const r = await confirmarAusencias([cand(x, true)], d);
  assertEquals([r.confirmadas, limpas, r.marcas_limpas], [[], [chaveDe(x)], 1]);
});

Deno.test("dúvida: bancária COM nCodBaixa e título (CONTA_A_RECEBER) sem id não são dúvida", () => {
  assertEquals(duvidaDoMovimento(baixa(1, 9, "01/11/2026", { cGrupo: "CONTA_CORRENTE_PAG" }), true), null);
  assertEquals(duvidaDoMovimento(baixa(1, undefined, "01/11/2026", { cGrupo: "CONTA_A_RECEBER" }), true), null);
  assertEquals(duvidaDoMovimento(baixa(1, 9, "01/11/2026"), false) !== null, true);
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
  // título 2 segue no Omie com OUTRA baixa (a 202 foi estornada); duas leituras estáveis
  const { d, chamadas } = deps(new Map([[2, [baixa(2, 203, "02/11/2026")]]]));
  const r = await confirmarAusencias([cand(marcada, true), cand(nova)], d, { maxTitulos: 1, semente: 0 });
  assertEquals(chamadas, [2, 2], "o título com candidata nova vai primeiro (lido duas vezes)");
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

// ─── 3ª rodada Codex ───

Deno.test("Codex 3ª rodada P0: a mesma baixa repetida em duas páginas esconde a 101 nas DUAS leituras ⇒ não confirma", async () => {
  const b100 = baixa(900, 100, "01/11/2026");
  const b101 = baixa(900, 101, "01/11/2026");
  // contagens coerentes (2 = 2), conjuntos iguais nas duas leituras, mas a 100 veio duas vezes no lugar da 101
  const { d } = deps(new Map([[900, [b100, b100]]]));
  const r = await confirmarAusencias([cand(b101)], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Codex 3ª rodada P0: dúvida só na 1ª leitura (42 bancária sem id) também bloqueia", async () => {
  const b42 = baixa(42, 42, "15/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const b43 = baixa(42, 43, "15/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const semId = baixa(42, undefined, "15/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  // hash de b43 = hash de semId (nCodBaixa não entra no hash): os dois conjuntos são {-43, hash}
  const { d } = deps(new Map(), {}, { sequencia: new Map([[42, [[b43, semId], [b43]]]]) });
  const r = await confirmarAusencias([cand(b42)], d);
  assertEquals(r.confirmadas, []);
});

Deno.test("Codex 3ª rodada P0: movimento SEM grupo e SEM id é dúvida (lista branca), não confirma", async () => {
  const x = baixa(31, 31, "15/11/2026");
  const semGrupo: Mov = { detalhes: { nCodTitulo: 31, dDtPagamento: "15/11/2026" }, resumo: {} };
  const { d } = deps(new Map([[31, [semGrupo]]]));
  assertEquals((await confirmarAusencias([cand(x)], d)).confirmadas, []);
});

Deno.test("Codex 3ª rodada P1: X marcada aparece nas duas leituras mas a vizinha diverge ⇒ marca de X limpa mesmo assim", async () => {
  const x = baixa(5, 55, "01/11/2026");
  const { d, limpas } = deps(new Map(), {}, { sequencia: new Map([[5, [[x, baixa(5, 56, "01/11/2026")], [x, baixa(5, 57, "01/11/2026")]]]]) });
  const r = await confirmarAusencias([cand(x, true)], d);
  assertEquals([r.confirmadas, limpas, r.titulos_instaveis], [[], [chaveDe(x)], 1]);
});

Deno.test("Codex 3ª rodada P1: 2ª leitura recusada não descarta a prova de vida da 1ª", async () => {
  const x = baixa(6, 66, "01/11/2026");
  let n = 0;
  const { d, limpas } = deps(new Map([[6, [x]]]));
  const recusaNa2a: DepsConfirmacao<Mov> = { ...d, lerTitulo: (c) => (n++ === 0 ? d.lerTitulo(c) : Promise.resolve({ ok: false, motivo: "falhas", travou: true })) };
  const r = await confirmarAusencias([cand(x, true)], recusaNa2a);
  assertEquals([r.confirmadas, limpas], [[], [chaveDe(x)]]);
});

// ─── 4ª rodada Codex ───

Deno.test("Codex 4ª rodada P0: grupo PARECIDO com o da lista branca (CONTA_A_RECEBER_X) sem id é dúvida", async () => {
  const x = baixa(42, 42, "15/11/2026");
  const { d } = deps(new Map([[42, [baixa(42, undefined, "15/11/2026", { cGrupo: "CONTA_A_RECEBER_X" })]]]));
  assertEquals((await confirmarAusencias([cand(x)], d)).confirmadas, []);
});

Deno.test("Codex 4ª rodada P0: mesma linha sem id e depois com id 100 (mesmo hash) no lugar da 101 ⇒ repetida, não confirma", async () => {
  const b101 = baixa(910, 101, "01/11/2026", { cGrupo: "CONTA_A_RECEBER" });
  const semId = baixa(910, undefined, "01/11/2026", { cGrupo: "CONTA_A_RECEBER" });
  const com100 = baixa(910, 100, "01/11/2026", { cGrupo: "CONTA_A_RECEBER" });
  const { d } = deps(new Map([[910, [semId, com100]]]));
  assertEquals((await confirmarAusencias([cand(b101)], d)).confirmadas, []);
});

Deno.test("Codex 4ª rodada P0: candidata pelo HASH nunca confirma, mesmo com o título relido sem ela", async () => {
  const legado = baixa(77, undefined, "15/11/2026", { cGrupo: "CONTA_A_RECEBER" });
  const outra = baixa(77, 7701, "15/11/2026");
  const { d } = deps(new Map([[77, [outra]]]));
  const r = await confirmarAusencias([{ ...cand(legado), marcada: true }, cand(baixa(77, 7702, "16/11/2026"))], d);
  assertEquals([r.confirmadas, r.so_hash], [[chaveDe(baixa(77, 7702, "16/11/2026"))], 1]);
});

Deno.test("Codex 4ª rodada P1: id ilegível na linha seguinte não apaga a prova de vida da anterior", async () => {
  const x = baixa(12, 1212, "01/11/2026");
  const { d, limpas } = deps(new Map([[12, [x, baixa(12, undefined, "01/11/2026", { nCodBaixa: "abc" })]]]));
  const r = await confirmarAusencias([cand(x, true)], d);
  assertEquals([r.confirmadas, limpas], [[], [chaveDe(x)]]);
});

// ─── 5ª rodada Codex ───

Deno.test("Codex 5ª rodada P0: duas baixas vivas com ids distintos e o MESMO hash não bloqueiam marcar a 3ª estornada", async () => {
  const a = baixa(20, 2001, "01/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const b = baixa(20, 2002, "01/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const estornada = baixa(20, 2003, "01/11/2026", { cGrupo: "CONTA_CORRENTE_REC" });
  const { d } = deps(new Map([[20, [a, b]]]));
  assertEquals((await confirmarAusencias([cand(estornada)], d)).confirmadas, [chaveDe(estornada)]);
});

Deno.test("Codex 5ª rodada P0: dúvida que LANÇA (data numérica) não aborta nem impede limpar a marca da viva", async () => {
  const x = baixa(21, 2101, "01/11/2026");
  const { d, limpas } = deps(new Map([[21, [x]]]), {
    duvida: () => {
      throw new TypeError("dDtPagamento numérico");
    },
  });
  const r = await confirmarAusencias([cand(x, true), cand(baixa(21, 2102, "02/11/2026"))], d);
  assertEquals([r.confirmadas, limpas, r.titulos_duvidosos], [[], [chaveDe(x)], 1]);
});

Deno.test("Codex 6ª rodada P0: mesma união de chaves com primárias trocadas entre as leituras é instável, não confirma", async () => {
  // A linha sem id muda de data no meio da paginação e é devolvida duas vezes, escondendo a baixa 2003 (viva).
  // O hash de 01/11 é legado na 1ª leitura (das baixas com id) e primário na 2ª (da linha sem id); o de 03/11, o
  // inverso. A união das chaves é a mesma nas duas leituras; o par (primária, legado) de cada linha, não.
  const g = { cGrupo: "CONTA_A_RECEBER" };
  const l1 = [baixa(20, 2001, "03/11/2026", g), baixa(20, 2002, "03/11/2026", g), baixa(20, undefined, "01/11/2026", g), baixa(20, undefined, "02/11/2026", g)];
  const l2 = [baixa(20, 2001, "01/11/2026", g), baixa(20, 2002, "01/11/2026", g), baixa(20, undefined, "02/11/2026", g), baixa(20, undefined, "03/11/2026", g)];
  const viva = baixa(20, 2003, "02/11/2026", g);
  const { d } = deps(new Map(), {}, { sequencia: new Map([[20, [l1, l2]]]) });
  const r = await confirmarAusencias([cand(viva)], d);
  assertEquals([r.confirmadas, r.titulos_instaveis], [[], 1]);
});

Deno.test("dúvida que só aparece na 2ª leitura (avaliação não determinística) também bloqueia o título", async () => {
  const x = baixa(22, 2201, "01/11/2026");
  let n = 0;
  const { d } = deps(new Map([[22, [x]]]), { duvida: () => (n++ === 0 ? null : "dúvida tardia") });
  const r = await confirmarAusencias([cand(baixa(22, 2202, "01/11/2026"))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Codex 7ª rodada P0: linha sem id repetida com outra data, IGUAL nas duas leituras, é dúvida (pode esconder baixa viva)", async () => {
  // A linha do título T muda de 01/11 para 03/11 entre as páginas e volta antes da 2ª releitura: as duas leituras
  // devolvem T duas vezes e as assinaturas batem, mas a baixa 2003 (viva) ficou fora das duas.
  const g = { cGrupo: "CONTA_A_RECEBER" };
  const leitura = [baixa(20, 3001, "05/11/2026"), baixa(20, undefined, "01/11/2026", g), baixa(20, undefined, "03/11/2026", g)];
  const viva = baixa(20, 2003, "02/11/2026");
  const { d } = deps(new Map(), {}, { sequencia: new Map([[20, [leitura, leitura]]]) });
  const r = await confirmarAusencias([cand(viva)], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("7ª rodada (controle): duas baixas COM id que só diferem na data não são dúvida — a estornada confirma", async () => {
  const a = baixa(20, 3001, "01/11/2026");
  const b = baixa(20, 3002, "03/11/2026");
  const estornada = baixa(20, 2003, "02/11/2026");
  const { d } = deps(new Map([[20, [a, b]]]));
  assertEquals((await confirmarAusencias([cand(estornada)], d)).confirmadas, [chaveDe(estornada)]);
});

Deno.test("identidadeSemDatas ignora só as cinco datas", () => {
  const a = baixa(20, undefined, "01/11/2026", { dDtVenc: "10/11/2026" });
  const b = baixa(20, undefined, "03/11/2026", { dDtVenc: "11/11/2026" });
  const c = baixa(20, undefined, "01/11/2026", { cNumParcela: "2" });
  assertEquals([identidadeSemDatas(CO, a) === identidadeSemDatas(CO, b), identidadeSemDatas(CO, a) === identidadeSemDatas(CO, c)], [true, false]);
});

Deno.test("identidade sem datas que LANÇA é dúvida, não confirma", async () => {
  const x = baixa(23, 2301, "01/11/2026");
  const { d } = deps(new Map([[23, [x]]]), {
    semDatasDe: () => {
      throw new TypeError("campo ilegível");
    },
  });
  const r = await confirmarAusencias([cand(baixa(23, 2302, "01/11/2026"))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});
