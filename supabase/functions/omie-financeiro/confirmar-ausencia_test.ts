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

/** A linha do PRÓPRIO título (sem nCodBaixa, grupo do título): a âncora de valor compara o nValLiquido dela com
 * a soma do nValPago das baixas lidas. `nValLiquido` undefined = o Omie não mandou. */
function tituloLinha(titulo: number, nValLiquido: number | undefined, extraD: Record<string, unknown> = {}, extraR: Record<string, unknown> = {}): Mov {
  return {
    detalhes: { nCodTitulo: titulo, cGrupo: "CONTA_A_RECEBER", cStatus: "PAGTO PARCIAL", dDtVenc: "10/12/2026", nValorTitulo: 300, ...extraD },
    resumo: { nValPago: nValLiquido, nValLiquido, ...extraR },
  };
}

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

const cand = (m: Mov, marcada = false): Candidata => ({ chave: chaveDe(m), titulo: Number(m.detalhes?.nCodTitulo), marcada, grupo: String(m.detalhes?.cGrupo ?? "") });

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
  const { d } = deps(new Map([[9, [tituloLinha(9, 100), viva]]]));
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
  const { d } = deps(new Map([[42, [tituloLinha(42, 0), semId]]]));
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
  const r = await confirmarAusencias([{ chave: "123", titulo: null, marcada: false }, { chave: "-5", titulo: null, marcada: true }], d);
  assertEquals([r.confirmadas, r.sem_titulo, chamadas.length], [[], 2, 0]);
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
  const { d } = deps(new Map([[4, [tituloLinha(4, 100), baixa(4, undefined, "01/11/2026", { nCodBaixa: "abc" })]]]));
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

Deno.test("teto de títulos e prioridade: semente par começa pela 1ª falta; acima do teto não confere", async () => {
  const marcada = baixa(1, 101, "01/11/2026");
  const nova = baixa(2, 202, "01/11/2026");
  // título 2 segue no Omie com OUTRA baixa (a 202 foi estornada); duas leituras estáveis
  const { d, chamadas } = deps(new Map([[2, [tituloLinha(2, 100), baixa(2, 203, "02/11/2026")]]]));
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
  const { d } = deps(new Map([[900, [tituloLinha(900, 200), b100, b100]]]));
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
  const { d } = deps(new Map([[31, [tituloLinha(31, 0), semGrupo]]]));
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
  const { d } = deps(new Map([[42, [tituloLinha(42, 0), baixa(42, undefined, "15/11/2026", { cGrupo: "CONTA_A_RECEBER_X" })]]]));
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
  const { d } = deps(new Map([[77, [tituloLinha(77, 100), outra]]]));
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
  const { d } = deps(new Map([[20, [tituloLinha(20, 200), a, b]]]));
  assertEquals((await confirmarAusencias([cand(estornada)], d)).confirmadas, [chaveDe(estornada)]);
});

Deno.test("Codex 5ª rodada P0: dúvida que LANÇA (data numérica) não aborta nem impede limpar a marca da viva", async () => {
  const x = baixa(21, 2101, "01/11/2026");
  const { d, limpas } = deps(new Map([[21, [tituloLinha(21, 100), x]]]), {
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
  // 2 linhas por leitura (título + x): as 2 primeiras avaliações (1ª leitura) dão null, a 3ª (2ª leitura) dúvida.
  const { d } = deps(new Map([[22, [tituloLinha(22, 100), x]]]), { duvida: () => (n++ < 2 ? null : "dúvida tardia") });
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

Deno.test("Codex 7ª rodada P0 (com a âncora fechando): previsão sem id repetida com outra data é dúvida", async () => {
  // A âncora não vê linha de previsão: a guarda de identidade sem datas é que pega a repetição.
  const prev = (data: string) => baixa(20, undefined, data, { cGrupo: "PREVISAO_PEDIDO_VENDA" });
  const leitura = [tituloLinha(20, 100), baixa(20, 3001, "05/11/2026"), prev("01/11/2026"), prev("03/11/2026")];
  const { d } = deps(new Map(), {}, { sequencia: new Map([[20, [leitura, leitura]]]) });
  const r = await confirmarAusencias([cand(baixa(20, 2003, "02/11/2026"))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("7ª rodada (controle): duas baixas COM id que só diferem na data não são dúvida — a estornada confirma", async () => {
  const a = baixa(20, 3001, "01/11/2026");
  const b = baixa(20, 3002, "03/11/2026");
  const estornada = baixa(20, 2003, "02/11/2026");
  const { d } = deps(new Map([[20, [tituloLinha(20, 200), a, b]]]));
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
  const { d } = deps(new Map([[23, [tituloLinha(23, 100), x]]]), {
    semDatasDe: () => {
      throw new TypeError("campo ilegível");
    },
  });
  const r = await confirmarAusencias([cand(baixa(23, 2302, "01/11/2026"))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

// ─── Âncora de valor (8ª rodada Codex + revisão Fable): o título declara o quanto foi baixado ───
// Remendar a coerência da paginação não converge (cada rodada acha outra mutação). A âncora é independente
// dela: cada leitura tem de trazer EXATAMENTE UMA linha do título (sem nCodBaixa, CONTA_A_RECEBER/PAGAR) e o
// nValLiquido dela tem de fechar (±0,01) com a soma do nValPago das linhas COM nCodBaixa. Uma baixa viva que a
// paginação escondeu deixa o título declarando mais do que está visível ⇒ dúvida.

/** Omie paginado por roteiro: cada chamada devolve a próxima página, na ordem em que o código pede. */
function omieRoteiro(roteiro: PaginaRefoto<Mov>[]) {
  let i = 0;
  return (codigo: number) => lerTitulo<Mov>(codigo, { listarPagina: () => Promise.resolve(roteiro[i++] ?? null) });
}
const pg = (movs: Mov[], n: number, totP: number, totR: number): PaginaRefoto<Mov> => ({ movimentos: movs, nPagina: n, nTotPaginas: totP, nRegistros: movs.length, nTotRegistros: totR });
const T9 = 9000;
const t9 = (extraD: Record<string, unknown> = {}, extraR: Record<string, unknown> = {}) => tituloLinha(T9, 200, extraD, extraR);
const b9 = (id: number | undefined, extra: Record<string, unknown> = {}) => baixa(T9, id, "15/11/2026", extra);

async function comRoteiro(roteiro: PaginaRefoto<Mov>[], cands: Candidata[]) {
  const { d, limpas } = deps(new Map(), { lerTitulo: omieRoteiro(roteiro) });
  return { r: await confirmarAusencias(cands, d), limpas };
}

Deno.test("âncora (controle): leitura honesta título+51+52 ⇒ 51 viva, nada confirmado", async () => {
  const lt = [pg([t9()], 1, 2, 3), pg([b9(51), b9(52)], 2, 2, 3)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.vivas, r.titulos_duvidosos], [[], 1, 0]);
});

Deno.test("âncora (controle): estorno REAL — o líquido do título cai para o que restou ⇒ confirma a estornada", async () => {
  const lt = [pg([tituloLinha(T9, 100)], 1, 2, 2), pg([b9(52)], 2, 2, 2)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals(r.confirmadas, ["-51"]);
});

Deno.test("Fable P0-1: linha do título repetida com cStatus diferente ocupa o lugar da 51 nas duas leituras ⇒ dúvida", async () => {
  const lt = [pg([t9()], 1, 3, 3), pg([t9({ cStatus: "ATRASADO" })], 2, 3, 3), pg([b9(52)], 3, 3, 3)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Fable P0-1b: idem com o nValPago do resumo diferente ⇒ dúvida", async () => {
  const lt = [pg([t9()], 1, 3, 3), pg([t9({}, { nValPago: 300 })], 2, 3, 3), pg([b9(52)], 3, 3, 3)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Fable P0-2: a 52 COM id na p2 reaparece SEM id na p3, no grupo do título e com outro valor ⇒ dúvida", async () => {
  const b52 = b9(52, { cGrupo: "CONTA_A_RECEBER" });
  const b52semId: Mov = { ...b9(undefined, { cGrupo: "CONTA_A_RECEBER" }), resumo: { nValPago: 99 } };
  const lt = [pg([t9()], 1, 3, 3), pg([b52], 2, 3, 3), pg([b52semId], 3, 3, 3)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Fable P0-3: omissão COERENTE — só a linha do título, 1 página / 1 registro, duas vezes ⇒ dúvida", async () => {
  const lt = [pg([t9()], 1, 1, 1)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("âncora: omissão coerente de UMA de duas baixas (título declara 200, só a 52 visível) ⇒ dúvida", async () => {
  const lt = [pg([t9()], 1, 2, 2), pg([b9(52)], 2, 2, 2)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("âncora: sem linha do título (só baixas, ou título de PREVISAO) ⇒ dúvida", async () => {
  const { d } = deps(new Map([[T9, [b9(52)]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d)).titulos_duvidosos, 1);
  const prev: Mov = { detalhes: { nCodTitulo: T9, cGrupo: "PREVISAO_PEDIDO_VENDA", dDtPrevisao: "10/12/2026" }, resumo: { nValLiquido: 100 } };
  const { d: d2 } = deps(new Map([[T9, [prev, b9(52)]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d2)).confirmadas, []);
});

Deno.test("âncora: DUAS linhas de título distintas (CR e CP) na mesma leitura ⇒ dúvida", async () => {
  const cp = tituloLinha(T9, 100, { cGrupo: "CONTA_A_PAGAR" });
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 100), cp, b9(52)]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("âncora: nValLiquido do título ausente (o Omie não mandou) ⇒ dúvida, nunca zero", async () => {
  const { d } = deps(new Map([[T9, [tituloLinha(T9, undefined)]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
  const { d: d2 } = deps(new Map([[T9, [tituloLinha(T9, undefined, {}, { nValLiquido: "0" })]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d2)).confirmadas, [], "string não é número");
});

Deno.test("âncora: baixa com nValPago ausente não soma zero ⇒ dúvida", async () => {
  const semValor: Mov = { ...b9(52), resumo: {} };
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 0), semValor]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("âncora: usa o nValLiquido do título (juros/multa/desconto), não o nValPago (principal)", async () => {
  // Medido no espelho: título com juros declara nValPago = principal e nValLiquido = o que a baixa carrega.
  const t = tituloLinha(T9, 287.46, {}, { nValPago: 280, nJuros: 1.86, nMulta: 5.6 });
  const { d } = deps(new Map([[T9, [t, { ...b9(52), resumo: { nValPago: 287.46 } }]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d)).confirmadas, ["-51"]);
  const comDesconto = tituloLinha(T9, 155, {}, { nValPago: 156.5, nDesconto: 1.5 });
  const { d: d2 } = deps(new Map([[T9, [comDesconto, { ...b9(52), resumo: { nValPago: 155 } }]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d2)).confirmadas, ["-51"]);
});

Deno.test("âncora: igualdade EXATA em centavos (sem erro de ponto flutuante) — baixa viva de R$ 0,01 escondida não passa", async () => {
  const baixas = [{ ...b9(52), resumo: { nValPago: 0.1 } }, { ...b9(53), resumo: { nValPago: 0.2 } }];
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 0.3), ...baixas]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d)).confirmadas, ["-51"], "0,1 + 0,2 fecha com 0,3");
  const { d: d2 } = deps(new Map([[T9, [tituloLinha(T9, 0.31), ...baixas]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d2)).confirmadas, [], "0,30 vs 0,31 não fecha (Fable P2)");
  const { d: d3 } = deps(new Map([[T9, [tituloLinha(T9, 0.29), ...baixas]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d3)).confirmadas, [], "0,30 vs 0,29 não fecha (para baixo)");
});

Deno.test("âncora: a 2ª leitura declara outro líquido ⇒ não confirma (instável: o líquido entra no hash da linha)", async () => {
  const l1 = [pg([tituloLinha(T9, 100)], 1, 2, 2), pg([b9(52)], 2, 2, 2)];
  const l2 = [pg([tituloLinha(T9, 200)], 1, 2, 2), pg([b9(52)], 2, 2, 2)];
  const { r } = await comRoteiro([...l1, ...l2], [cand(b9(51))]);
  assertEquals(r.confirmadas, []);
});

// ─── P1 do Fable ───

Deno.test("Fable P1-a: leitura SEMPRE incoerente (Σ ≠ total) com a 51 marcada visível ⇒ marca limpa, nada confirmado", async () => {
  const lt = [pg([t9(), b9(51)], 1, 2, 4), pg([b9(52)], 2, 2, 4)];
  const { r, limpas } = await comRoteiro([...lt, ...lt], [{ chave: "-51", titulo: T9, marcada: true }, cand(b9(53))]);
  assertEquals([r.confirmadas, limpas], [[], ["-51"]]);
});

Deno.test("Fable P1-a: página com cabeçalho incoerente ainda prova vida (a marca é por empresa+chave: outro título também), nunca confirma", async () => {
  const p2ruim: PaginaRefoto<Mov> = { movimentos: [b9(51), baixa(4242, 4242, "15/11/2026")], nPagina: 2, nTotPaginas: 2, nRegistros: 3, nTotRegistros: 3 };
  const lt = [pg([t9()], 1, 2, 3), p2ruim];
  const { r, limpas } = await comRoteiro([...lt, ...lt], [{ chave: "-51", titulo: T9, marcada: true }, { chave: "-4242", titulo: T9, marcada: true }]);
  assertEquals([r.confirmadas, limpas.sort()], [[], ["-4242", "-51"]], "a baixa vista viva em qualquer resposta tem a marca limpa (Codex 10ª)");
});

Deno.test("Fable P1-a: lerTitulo devolve os parciais no ok:false (filtro ignorado, vazia, recusa)", async () => {
  const outro = baixa(1, 1, "15/11/2026");
  const roteiros: [PaginaRefoto<Mov>[], string][] = [
    [[pg([t9()], 1, 2, 2), pg([b9(51), outro], 2, 2, 2)], "filtro_ignorado"],
    [[pg([t9()], 1, 2, 2), pg([], 2, 2, 2)], "contagem_divergente"],
  ];
  for (const [rot, motivo] of roteiros) {
    const l = await omieRoteiro(rot)(T9);
    assertEquals(l.ok ? "ok" : [l.motivo, (l.parciais ?? []).map(chaveDe)], [motivo, motivo === "filtro_ignorado" ? [chaveDe(t9()), "-51", "-1"] : [chaveDe(t9())]]);
  }
  const recusa = await omieRoteiro([pg([t9(), b9(51)], 1, 2, 3)])(T9);
  assertEquals(recusa.ok ? "ok" : [recusa.motivo, (recusa.parciais ?? []).length], ["falhas", 2]);
});

Deno.test("Fable P1-b: título novo que TRAVA na frente — semente ímpar começa pelos só-marcados e limpa a viva", async () => {
  const travado = (codigo: number) => codigo === 111 ? lerTitulo<Mov>(codigo, { listarPagina: () => Promise.resolve({ movimentos: [] }) }) : omieRoteiro([pg([t9(), b9(51)], 1, 1, 2), pg([t9(), b9(51)], 1, 1, 2)])(codigo);
  const { d, limpas } = deps(new Map(), { lerTitulo: travado });
  const cands: Candidata[] = [{ chave: "-7", titulo: 111, marcada: false }, { chave: "-51", titulo: T9, marcada: true }];
  const r = await confirmarAusencias(cands, d, { semente: 12345 });
  assertEquals([limpas, r.interrompido], [["-51"], true]);
});

Deno.test("Fable P1-b: 40+ títulos novos não empurram os só-marcados para fora do teto (filas intercaladas)", async () => {
  const lidos: number[] = [];
  const { d } = deps(new Map(), {
    lerTitulo: (c) => {
      lidos.push(c);
      return Promise.resolve({ ok: false, motivo: "contagem_divergente", travou: false });
    },
  });
  const novos: Candidata[] = Array.from({ length: 50 }, (_, k) => ({ chave: `-${1000 + k}`, titulo: 1000 + k, marcada: false }));
  const marcados: Candidata[] = [{ chave: "-1", titulo: 1, marcada: true }, { chave: "-2", titulo: 2, marcada: true }];
  for (const semente of [0, 7]) {
    lidos.length = 0;
    await confirmarAusencias([...novos, ...marcados], d, { semente, maxTitulos: 40 });
    assertEquals([lidos.includes(1), lidos.includes(2), new Set(lidos).size], [true, true, 40], `semente ${semente}`);
  }
});

Deno.test("Fable (âncora) P1: a paridade da semente não amarra a fila — 1 novo que trava + 2 só-marcados vivos", async () => {
  const lidosOk = (codigo: number) => codigo === 111
    ? lerTitulo<Mov>(codigo, { listarPagina: () => Promise.resolve({ movimentos: [] }) })
    : Promise.resolve({ ok: true as const, movimentos: [tituloLinha(codigo, 100), baixa(codigo, codigo * 100 + 1, "15/11/2026")], paginaDe: [1, 2] });
  const cands: Candidata[] = [{ chave: "-7", titulo: 111, marcada: false }, { chave: "-1001", titulo: 10, marcada: true }, { chave: "-2001", titulo: 20, marcada: true }];
  const limpasEmAlgum = new Set<string>();
  for (let semente = 0; semente < 16; semente++) {
    const { d, limpas } = deps(new Map(), { lerTitulo: lidosOk });
    await confirmarAusencias(cands, d, { semente });
    for (const k of limpas) limpasEmAlgum.add(k);
  }
  assertEquals([...limpasEmAlgum].sort(), ["-1001", "-2001"]);
});

Deno.test("Fable (âncora) P1: budget de 1 título por ciclo, 2 novos + 2 só-marcados ⇒ todos são relidos em algum ciclo", async () => {
  const relidos = new Set<number>();
  const cands: Candidata[] = [[10, false], [20, false], [30, true], [40, true]].map(([t, m]) => ({ chave: `-${Number(t) * 100 + 1}`, titulo: Number(t), marcada: Boolean(m) }));
  for (let semente = 0; semente < 16; semente++) {
    let n = 0;
    const { d } = deps(new Map(), {
      deveParar: () => n++ >= 1,
      lerTitulo: (c) => {
        relidos.add(c);
        return Promise.resolve({ ok: false, motivo: "contagem_divergente", travou: false });
      },
    });
    await confirmarAusencias(cands, d, { semente });
  }
  assertEquals([...relidos].sort(), [10, 20, 30, 40]);
});

// ─── 9ª rodada Codex: a âncora sozinha não basta ───
const paga9 = (id: number, v: number): Mov => ({ ...b9(id), resumo: { nValPago: v } });
const pagina9 = (...linhas: Mov[]) => [pg(linhas, 1, 1, linhas.length)];

const casos9: [string, PaginaRefoto<Mov>[], Mov[]][] = [
  ["P0 páginas de duas versões (p2 antes do estorno da 50, p3 depois da inclusão da 52) escondem a 51", [pg([t9()], 1, 3, 3), pg([b9(50)], 2, 3, 3), pg([b9(52)], 3, 3, 3)], [b9(51)]],
  ["P0 previsão COM id paga a diferença da 51", pagina9(t9(), b9(52), b9(70, { cGrupo: "PREVISAO_PEDIDO_VENDA" })), [b9(51)]],
  ["P0 baixa da ótica bancária do OUTRO lado (CONTA_CORRENTE_PAG num CR) paga a diferença", pagina9(t9(), b9(52), b9(70, { cGrupo: "CONTA_CORRENTE_PAG" })), [b9(51)]],
  ["P0 a linha do título reaparece COM id e outro cStatus", pagina9(t9(), b9(52), { ...b9(70, { cGrupo: "CONTA_A_RECEBER", cStatus: "LIQUIDADO" }), resumo: { nValPago: 100 } }), [b9(51)]],
  // Um par +100/−100 ESCONDIDO é indetectável pela âncora: premissa de fonte (nenhum nValPago negativo no espelho,
  // ~69 mil baixas, 02/12). O que se impõe é a premissa no que é visto: negativo visível é dúvida.
  ["P0 nValPago negativo visível (um +100 e um −100 fecham com líquido 0)", pagina9(tituloLinha(T9, 100), b9(52), paga9(54, 100), paga9(53, -100)), [b9(51)]],
  ["P1 fração de centavo: o arredondamento por linha compensa a viva de 0,02", pagina9(tituloLinha(T9, 50.05), ...[60, 61, 62, 63, 64].map((id) => paga9(id, 10.006))), [paga9(51, 0.02)]],
];
for (const [nome, paginas, vivas] of casos9) {
  Deno.test("Codex 9ª rodada / " + nome, async () => {
    const { r } = await comRoteiro([...paginas, ...paginas], vivas.map((m) => cand(m)));
    assertEquals(r.confirmadas, []);
  });
}

Deno.test("Codex 9ª rodada (controle): título, e as baixas todas na p2 ⇒ a estornada confirma", async () => {
  const lt = [pg([tituloLinha(T9, 200)], 1, 2, 3), pg([b9(52), b9(53)], 2, 2, 3)];
  const { r } = await comRoteiro([...lt, ...lt], [cand(b9(51))]);
  assertEquals(r.confirmadas, ["-51"]);
});

Deno.test("Codex 9ª rodada (controle): CP com baixas CONTA_CORRENTE_PAG confirma a estornada", async () => {
  const cp = tituloLinha(T9, 100, { cGrupo: "CONTA_A_PAGAR" });
  const { d } = deps(new Map([[T9, [cp, b9(52, { cGrupo: "CONTA_CORRENTE_PAG" })]]]));
  assertEquals((await confirmarAusencias([cand(b9(51, { cGrupo: "CONTA_CORRENTE_PAG" }))], d)).confirmadas, ["-51"]);
});

Deno.test("Codex 9ª rodada P0: a 51 vista viva em OUTRO título do passe não é confirmada (vínculo defasado)", async () => {
  const y = baixa(10, 60, "15/11/2026");
  for (const semente of [0, 1]) {
    const { d } = deps(new Map([
      [T9, [tituloLinha(T9, 100), b9(52)]],
      [10, [tituloLinha(10, 200), baixa(10, 51, "15/11/2026"), y]],
    ]));
    assertEquals((await confirmarAusencias([cand(b9(51)), cand(y)], d, { semente })).confirmadas, [], `semente ${semente}`);
  }
});

Deno.test("Codex 9ª rodada P1: exceção na p2 preserva a prova de vida da p1", async () => {
  const { d, limpas } = deps(new Map(), {
    lerTitulo: (c) =>
      lerTitulo<Mov>(c, {
        listarPagina: (_c, p) => p === 1 ? Promise.resolve(pg([b9(51)], 1, 2, 2)) : Promise.reject(new Error("resposta sem array em movimentos")),
      }),
  });
  const r = await confirmarAusencias([cand(b9(51), true)], d);
  assertEquals([limpas, r.confirmadas, r.interrompido], [["-51"], [], true]);
});

Deno.test("âncora: DUAS linhas do título (mesmo grupo, cStatus diferente) com o resto fechando ⇒ dúvida", async () => {
  // Isola a regra "exatamente 1": o líquido (100) fecha com a 52 visível, mas a linha do título veio duas vezes.
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 100), tituloLinha(T9, 100, { cStatus: "ATRASADO" }), b9(52)]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("âncora: só uma PREVISÃO sem id, com líquido 0 e nenhuma baixa visível ⇒ dúvida (previsão não é a linha do título)", async () => {
  const prev: Mov = { detalhes: { nCodTitulo: T9, cGrupo: "PREVISAO_PEDIDO_VENDA", dDtPrevisao: "10/12/2026" }, resumo: { nValPago: 0, nValLiquido: 0 } };
  const { d } = deps(new Map([[T9, [prev]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Fable 2ª revisão P1: marcada vista viva em OUTRO título do passe tem a marca limpa (não só vetada)", async () => {
  const { d, limpas } = deps(new Map([
    [T9, [tituloLinha(T9, 100), b9(52)]],
    [10, [tituloLinha(10, 100), baixa(10, 51, "15/11/2026")]],
  ]));
  const r = await confirmarAusencias([cand(b9(51), true), cand(baixa(10, 60, "15/11/2026"))], d, { semente: 0 });
  assertEquals([r.confirmadas.includes("-51"), limpas], [false, ["-51"]]);
});

// ─── 10ª rodada Codex ───

Deno.test("Codex 10ª rodada P0: a 51 com nCodBaixa em TEXTO noutro título do passe veta e limpa", async () => {
  const { d, limpas } = deps(new Map([
    [T9, [tituloLinha(T9, 100), b9(52)]],
    [10, [tituloLinha(10, 200), baixa(10, undefined, "15/11/2026", { nCodBaixa: "51" }), baixa(10, 60, "15/11/2026")]],
  ]));
  for (const semente of [0, 1]) {
    const r = await confirmarAusencias([cand(b9(51), true), cand(baixa(10, 61, "15/11/2026"))], d, { semente });
    assertEquals(r.confirmadas.includes("-51"), false, `semente ${semente}`);
  }
  assertEquals(limpas.includes("-51"), true);
});

Deno.test("Codex 10ª rodada P0: a 51 numa linha SEM nCodTitulo (filtro_ignorado) noutro título veta", async () => {
  const semTitulo: Mov = { detalhes: { cGrupo: "CONTA_CORRENTE_REC", dDtPagamento: "15/11/2026", nCodBaixa: 51 }, resumo: { nValPago: 100 } };
  const { d } = deps(new Map([
    [T9, [tituloLinha(T9, 100), b9(52)]],
    [10, [tituloLinha(10, 200), semTitulo, baixa(10, 60, "15/11/2026")]],
  ]));
  for (const semente of [0, 1]) {
    assertEquals((await confirmarAusencias([cand(b9(51)), cand(baixa(10, 61, "15/11/2026"))], d, { semente })).confirmadas.includes("-51"), false);
  }
});

Deno.test("Codex 10ª rodada P0: foto completa de CP (mesmo código) não confirma ausência de uma baixa de CR", async () => {
  const cp = tituloLinha(T9, 100, { cGrupo: "CONTA_A_PAGAR" });
  const { d } = deps(new Map([[T9, [cp, b9(70, { cGrupo: "CONTA_CORRENTE_PAG" })]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.nao_conferidas], [[], 1]);
  const semGrupo: Candidata = { chave: "-51", titulo: T9, marcada: false };
  const { d: d2 } = deps(new Map([[T9, [tituloLinha(T9, 100), b9(52)]]]));
  assertEquals((await confirmarAusencias([semGrupo], d2)).confirmadas, [], "candidata sem ótica nunca confirma");
});

Deno.test("Codex 10ª rodada P0: baixa PAG com natureza R (o gravador grava como entrada) não fecha a âncora de CP", async () => {
  const cp = tituloLinha(T9, 100, { cGrupo: "CONTA_A_PAGAR" });
  const pag = (id: number, extra: Record<string, unknown> = {}) => b9(id, { cGrupo: "CONTA_CORRENTE_PAG", ...extra });
  const { d } = deps(new Map([[T9, [cp, pag(70, { cNatureza: "R" })]]]));
  assertEquals((await confirmarAusencias([cand(pag(51))], d)).confirmadas, []);
  const { d: d2 } = deps(new Map([[T9, [cp, pag(70, { cNatureza: "P" })]]]));
  assertEquals((await confirmarAusencias([cand(pag(51))], d2)).confirmadas, ["-51"], "controle: natureza P fecha");
});

Deno.test("Codex 10ª rodada P1: fração sub-centavo (99,999999999) não é arredondada para fechar", async () => {
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 100), paga9(52, 99.999999999)]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d)).confirmadas, []);
});

Deno.test("Fable P1-a: marca de HASH legado vista numa leitura incoerente é limpa (a prova parcial vale para chave sem id)", async () => {
  const legado = baixa(T9, undefined, "15/11/2026", { cGrupo: "CONTA_A_RECEBER", cStatus: "X" });
  const lt = [pg([t9(), legado], 1, 2, 5), pg([b9(52)], 2, 2, 5)];
  const { r, limpas } = await comRoteiro([...lt, ...lt], [{ ...cand(legado), marcada: true }]);
  assertEquals([r.confirmadas, limpas], [[], [chaveDe(legado)]]);
});

// ─── 3ª revisão Fable ───
Deno.test("Fable 3ª P0: quatro estados honestos A→B→C→D (reordenação + previsão que sai e volta) não confirmam a viva", async () => {
  const T = (liq: number) => tituloLinha(T9, liq);
  const B = (id: number) => b9(id);
  const P = (tag: string): Mov => ({ detalhes: { nCodTitulo: T9, cGrupo: "PREVISAO_PEDIDO_VENDA", cNumOS: tag, dDtPrevisao: "20/12/2026", nValorTitulo: 50 }, resumo: {} });
  const A = [[T(100), P("a")], [B(7), P("b")]];
  const Bst = [[B(7), T(200)], [B(8), P("b")]];
  const C = [[B(8), P("b")], [B(7), T(200)]];
  const D = [[B(7), P("b")], [T(100), P("a")]];
  const estados = [A, Bst, C, D];
  let k = 0;
  const listarPagina = (_c: number, pagina: number) => {
    const paginas = estados[Math.min(k++, estados.length - 1)];
    const p = paginas[pagina - 1] ?? [];
    return Promise.resolve({ movimentos: p, nPagina: pagina, nTotPaginas: paginas.length, nRegistros: p.length, nTotRegistros: paginas.flat().length });
  };
  const { d } = deps(new Map(), { lerTitulo: (c) => lerTitulo<Mov>(c, { listarPagina }) });
  assertEquals((await confirmarAusencias([cand(b9(7))], d)).confirmadas, []);
});

Deno.test("Fable 3ª: o mesmo multiconjunto em LAYOUTS diferentes nas duas leituras é instável", async () => {
  const l1 = [pg([tituloLinha(T9, 100)], 1, 2, 2), pg([b9(52)], 2, 2, 2)];
  const l2 = [pg([b9(52)], 1, 2, 2), pg([tituloLinha(T9, 100)], 2, 2, 2)];
  const { r } = await comRoteiro([...l1, ...l2], [cand(b9(51))]);
  assertEquals([r.confirmadas, r.titulos_instaveis], [[], 1]);
});

Deno.test("Fable 3ª: linha de previsão na leitura do título é dúvida, mesmo com a âncora fechando", async () => {
  const prev: Mov = { detalhes: { nCodTitulo: T9, cGrupo: "PREVISAO_ORDEM_SERVICO", dDtPrevisao: "20/12/2026" }, resumo: {} };
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 100), b9(52), prev]]]));
  const r = await confirmarAusencias([cand(b9(51))], d);
  assertEquals([r.confirmadas, r.titulos_duvidosos], [[], 1]);
});

Deno.test("Fable 3ª P2: só-marcados por HASH vão para o fim e não tomam as vagas dos novos", async () => {
  const lidos: number[] = [];
  const { d } = deps(new Map(), {
    lerTitulo: (c) => {
      lidos.push(c);
      return Promise.resolve({ ok: false, motivo: "contagem_divergente", travou: false });
    },
  });
  const novos: Candidata[] = Array.from({ length: 30 }, (_, k) => ({ chave: `-${2000 + k}`, titulo: 2000 + k, marcada: false }));
  const hash: Candidata[] = Array.from({ length: 20 }, (_, k) => ({ chave: `${900000 + k}`, titulo: 3000 + k, marcada: true }));
  for (const semente of [0, 1]) {
    lidos.length = 0;
    await confirmarAusencias([...hash, ...novos], d, { semente, maxTitulos: 40 });
    assertEquals(novos.every((c) => lidos.includes(c.titulo!)), true, `semente ${semente}`);
  }
});

// ─── 11ª rodada Codex ───
function previsao11(titulo: number, doc: string, dia = "12"): Mov {
  return { detalhes: { nCodTitulo: titulo, cGrupo: "PREVISAO_PEDIDO_VENDA", cNumTitulo: doc, dDtPrevisao: dia + "/11/2026" } };
}
function paginas11(estados: Mov[][][], versoes: number[]) {
  return versoes.map((versao, i) => {
    const estado = estados[versao];
    const pagina = i % estado.length + 1;
    return pg(estado[pagina - 1], pagina, estado.length, estado.flat().length);
  });
}

Deno.test("Codex 11ª P0: a página da âncora troca com a página bancária (4 estados) não confirma", async () => {
  const t = (v: number, dia: string) => tituloLinha(T9, v, { dDtVenc: dia + "/11/2026" });
  const x = (dia: string) => baixa(T9, 51, dia + "/11/2026");
  const y = baixa(T9, 52, "22/11/2026");
  const p = previsao11(T9, "P", "12"), q = previsao11(T9, "Q", "25");
  const estados = [
    [[t(100, "10"), p], [x("18"), q]],
    [[t(200, "11"), x("18")], [y, q]],
    [[y, q], [x("26"), t(200, "27")]],
    [[x("03"), previsao11(T9, "R", "07")], [t(100, "10"), p]],
  ];
  const { r } = await comRoteiro(paginas11(estados, [0, 1, 2, 3]), [cand(x("18"))]);
  assertEquals(r.confirmadas, []);
});

Deno.test("Codex 11ª P0: id \"51.0\" noutro título do passe veta a 51", async () => {
  const { d } = deps(new Map([
    [T9, [tituloLinha(T9, 100), b9(52)]],
    [10, [tituloLinha(10, 200), baixa(10, undefined, "15/11/2026", { nCodBaixa: "51.0" }), baixa(10, 60, "15/11/2026")]],
  ]));
  for (const semente of [0, 1]) {
    assertEquals((await confirmarAusencias([cand(b9(51)), cand(baixa(10, 61, "15/11/2026"))], d, { semente })).confirmadas.includes("-51"), false);
  }
});

Deno.test("Codex 11ª P1: valores na casa dos trilhões (meio centavo exato no double) são dúvida", async () => {
  const v = 3_000_000_000_000.125;
  const { d } = deps(new Map([[T9, [tituloLinha(T9, 6_000_000_000_000.26), paga9(52, v), paga9(53, v)]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d)).confirmadas, []);
  const { d: d2 } = deps(new Map([[T9, [tituloLinha(T9, 9_999_999_999.99), paga9(52, 9_999_999_999.99)]]]));
  assertEquals((await confirmarAusencias([cand(b9(51))], d2)).confirmadas, ["-51"], "controle: abaixo do teto fecha");
});
