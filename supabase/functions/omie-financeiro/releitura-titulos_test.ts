// Roda com: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-financeiro/
//
// A action `reler_titulos` delega o veredito à confirmação de produção (confirmarAusencias) e acrescenta só o
// índice de vida do passe inteiro + a captura sem efeito. Os testes usam a chave REAL (chavesDoMovimentoOmie), a
// leitura REAL (lerTitulo) e a dúvida REAL (duvidaDoMovimento) sobre um Omie simulado por título.
import { duvidaDoMovimento } from "./confirmar-ausencia.ts";
import { chavesDoMovimentoOmie, identidadeSemDatas } from "./chave-movimento.ts";
import { lerTitulo, type PaginaRefoto, SEM_TEMPO } from "./refoto-pagto-parcial.ts";
import {
  type DepsReleitura,
  type ItemReleitura,
  RELEITURA_MAX_ITENS,
  RELEITURA_MAX_TITULOS,
  relerTitulos,
  validarPedidoReleitura,
} from "./releitura-titulos.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(`${msg ?? "assertEquals"}\n  esperado: ${JSON.stringify(b)}\n  recebido: ${JSON.stringify(a)}`);
  }
}

type Mov = { detalhes?: Record<string, unknown> | null; resumo?: Record<string, unknown> | null };
const CO = "oben";
const REC = "CONTA_CORRENTE_REC";

function baixa(titulo: number, nCodBaixa: number, valor = 100): Mov {
  return {
    detalhes: { nCodTitulo: titulo, cGrupo: REC, dDtPagamento: "01/11/2026", nValorTitulo: 300, nCodBaixa },
    resumo: { nValPago: valor },
  };
}
/** A linha do PRÓPRIO título: a âncora compara o nValLiquido com Σ nValPago das baixas. */
function tituloLinha(titulo: number, nValLiquido: number): Mov {
  return {
    detalhes: { nCodTitulo: titulo, cGrupo: "CONTA_A_RECEBER", cStatus: "PAGTO PARCIAL", dDtVenc: "10/12/2026", nValorTitulo: 300 },
    resumo: { nValPago: nValLiquido, nValLiquido },
  };
}
const item = (titulo: number, nCodBaixa: number, grupo = REC): ItemReleitura => ({ titulo, chave: String(-nCodBaixa), grupo });
// O corpo leva o título como TEXTO (número JSON chega arredondado do parser).
const T = (n: number) => String(n);

/** Omie simulado: `seq` por título = a lista devolvida a cada leitura (repete a última). 1 página por leitura. */
function omie(seq: Map<number, Array<Mov[] | "null" | "sem_tempo">>) {
  const chamadas: number[] = [];
  const n = new Map<number, number>();
  const listarPagina = (codigo: number, pagina: number): Promise<PaginaRefoto<Mov> | null | typeof SEM_TEMPO> => {
    chamadas.push(codigo);
    const k = n.get(codigo) ?? 0;
    n.set(codigo, k + 1);
    const lista = seq.get(codigo) ?? [[]];
    const r = lista[Math.min(k, lista.length - 1)];
    if (r === "null") return Promise.resolve(null);
    if (r === "sem_tempo") return Promise.resolve(SEM_TEMPO);
    if (r.length === 0) return Promise.resolve({ movimentos: [], nPagina: 1, nTotPaginas: 0, nRegistros: 0, nTotRegistros: 0 });
    return Promise.resolve({ movimentos: r, nPagina: pagina, nTotPaginas: 1, nRegistros: r.length, nTotRegistros: r.length });
  };
  const deps: DepsReleitura<Mov> = {
    lerTitulo: (codigo) => lerTitulo<Mov>(codigo, { listarPagina }),
    chavesDe: (m) => chavesDoMovimentoOmie(CO, m),
    semDatasDe: (m) => identidadeSemDatas(CO, m),
    duvida: (m) => duvidaDoMovimento(m, true),
    deveParar: () => false,
  };
  return { deps, chamadas };
}
const sempre = (movs: Mov[]) => [movs];

Deno.test("validar: lista curta, dedup por chave; lixo e conflito de tipo recusados", () => {
  const ok = validarPedidoReleitura([
    { titulo: "10", chave: "-77", grupo: REC },
    { titulo: " 10 ", chave: "-77", grupo: REC },
    { titulo: "11", chave: "-78", grupo: REC },
  ]);
  assertEquals(ok, { ok: true, itens: [{ titulo: 10, chave: "-77", grupo: REC }, { titulo: 11, chave: "-78", grupo: REC }] });
  const ruins: unknown[] = [
    undefined, [], "x",
    [{ titulo: "", chave: "-1", grupo: REC }], [{ titulo: 0, chave: "-1", grupo: REC }], [{ titulo: -3, chave: "-1", grupo: REC }],
    [{ titulo: 1.5, chave: "-1", grupo: REC }], [{ titulo: "9007199254740990.5", chave: "-1", grupo: REC }],
    [{ titulo: "1", chave: "", grupo: REC }], [{ titulo: "1", chave: "-0", grupo: REC }], [{ titulo: "1", chave: "1e5", grupo: REC }],
    [{ titulo: "1", chave: "-9999999999999999999", grupo: REC }], [{ titulo: "1", chave: -77, grupo: REC }],
    [{ titulo: "1", chave: "-1" }], [{ titulo: "1", chave: "-1", grupo: " " }],
  ];
  ruins.push([{ titulo: 1e15, chave: "-1", grupo: REC }], [{ titulo: "1000000000000000", chave: "-1", grupo: REC }]);
  // Codex 2ª rodada, P0: a mesma chave com outro título (ou grupo) é contraditória, não duplicata.
  ruins.push([{ titulo: "10", chave: "-77", grupo: REC }, { titulo: "20", chave: "-77", grupo: REC }]);
  ruins.push([{ titulo: "10", chave: "-77", grupo: REC }, { titulo: "10", chave: "-77", grupo: "CONTA_CORRENTE_PAG" }]);
  // Número JSON é recusado: o parser já arredondou (Codex 3ª rodada, P2).
  ruins.push([{ titulo: 10, chave: "-77", grupo: REC }]);
  for (const ruim of ruins) {
    if (validarPedidoReleitura(ruim).ok) throw new Error(`aceitou lixo: ${JSON.stringify(ruim)}`);
  }
  // O maior bigint passa (o teto é o do tipo, não um corte arbitrário).
  if (!validarPedidoReleitura([{ titulo: "1", chave: "-9223372036854775808", grupo: REC }]).ok) throw new Error("recusou o mínimo do bigint");
  const titulos = (k: number) => Array.from({ length: k }, (_, i) => ({ titulo: T(i + 1), chave: String(-(i + 1)), grupo: REC }));
  if (validarPedidoReleitura(titulos(RELEITURA_MAX_TITULOS + 1)).ok) throw new Error("aceitou títulos demais");
  if (!validarPedidoReleitura(titulos(RELEITURA_MAX_TITULOS)).ok) throw new Error("recusou o teto exato");
  const itens = Array.from({ length: RELEITURA_MAX_ITENS + 1 }, (_, i) => ({ titulo: "1", chave: String(-(i + 1)), grupo: REC }));
  if (validarPedidoReleitura(itens).ok) throw new Error("aceitou itens demais");
});

Deno.test("viva: a baixa arquivada está no título", async () => {
  const { deps } = omie(new Map([[10, sempre([tituloLinha(10, 200), baixa(10, 77), baixa(10, 78)])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens.map((i) => i.veredito), ["viva"]);
});

Deno.test("ausente_confirmada: estorno real — título relido 2×, estável, âncora fecha com o que restou", async () => {
  const { deps, chamadas } = omie(new Map([[10, sempre([tituloLinha(10, 100), baixa(10, 78)])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals([r.itens[0].veredito, r.itens[0].motivo], ["ausente_confirmada", "confirmacao (completa+completa)"]);
  assertEquals(chamadas, [10, 10], "duas leituras do título");
});

Deno.test("Codex P0-1: prova de vida que veio na consulta de OUTRO título vale para a chave", async () => {
  // Título 10 lido sozinho confirmaria -77 ausente; a consulta do 20 devolve a linha da baixa 77 (do título 10).
  const { deps } = omie(new Map([
    [10, sempre([tituloLinha(10, 100), baixa(10, 78)])],
    [20, sempre([tituloLinha(20, 100), baixa(20, 88), baixa(10, 77)])],
  ]));
  const r = await relerTitulos([item(10, 77), item(20, 88)], deps);
  assertEquals(r.itens.map((i) => i.veredito), ["viva", "viva"]);
  assertEquals(r.itens[0].motivo.startsWith("linha com a chave na leitura do título 20"), true, r.itens[0].motivo);
});

Deno.test("Codex P0-2: âncora não fecha (título declara mais pago do que as baixas visíveis) ⇒ inconclusiva", async () => {
  const { deps } = omie(new Map([[10, sempre([tituloLinha(10, 200), baixa(10, 78)])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
  assertEquals(r.confirmacao.confirmadas, []);
});

Deno.test("Codex P0-3: título sem movimento (zero explícito) NÃO confirma — degradado ≠ excluído", async () => {
  const { deps } = omie(new Map([[10, sempre([])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
});

Deno.test("leituras instáveis (o Omie mudou entre as duas) ⇒ inconclusiva", async () => {
  const { deps } = omie(new Map([[10, [[tituloLinha(10, 100), baixa(10, 78)], [tituloLinha(10, 200), baixa(10, 78), baixa(10, 79)]]]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
});

Deno.test("ótica errada: candidata CP contra título lido como CR não confirma", async () => {
  const { deps } = omie(new Map([[10, sempre([tituloLinha(10, 100), baixa(10, 78)])]]));
  const r = await relerTitulos([item(10, 77, "CONTA_CORRENTE_PAG")], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
});

Deno.test("chave pelo HASH (positiva) nunca confirma", async () => {
  const { deps } = omie(new Map([[10, sempre([tituloLinha(10, 100), baixa(10, 78)])]]));
  const r = await relerTitulos([{ titulo: 10, chave: "123456789", grupo: REC }], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
});

Deno.test("Omie sem resposta / SEM_TEMPO: inconclusiva, e o resto fica nao_lido", async () => {
  for (const falha of ["null", "sem_tempo"] as const) {
    const { deps } = omie(new Map<number, Array<Mov[] | "null" | "sem_tempo">>([
      [10, [falha]],
      [11, sempre([tituloLinha(11, 100), baixa(11, 90)])],
    ]));
    const r = await relerTitulos([item(10, 77), item(11, 90)], deps);
    assertEquals(r.itens.map((i) => i.veredito), ["inconclusiva", "inconclusiva"], falha);
    assertEquals(r.itens[1].motivo, "nao_lido", falha);
  }
});

Deno.test("sem efeito: nenhuma escrita injetável — as vivas só são capturadas e as linhas cruas voltam", async () => {
  const { deps } = omie(new Map([[10, sempre([tituloLinha(10, 200), baixa(10, 77), baixa(10, 78)])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.confirmacao.marcas_limpas, 1, "a confirmação 'limpou' só no no-op");
  assertEquals(r.leituras.length >= 1 && r.leituras[0].linhas.length, 3, "as três linhas cruas na evidência");
});

Deno.test("Codex 2ª rodada P1: id em texto ('77.0') numa linha prova vida (só veta)", async () => {
  const textual: Mov = { detalhes: { nCodTitulo: 10, cGrupo: REC, dDtPagamento: "01/11/2026", nValorTitulo: 300, nCodBaixa: "77.0" }, resumo: { nValPago: 100 } };
  const { deps } = omie(new Map([[10, sempre([tituloLinha(10, 200), textual, baixa(10, 78)])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens[0].veredito, "viva");
});

Deno.test("Codex 2ª rodada P2: o motivo da viva cita os desfechos do título que trouxe a linha", async () => {
  const { deps } = omie(new Map<number, Array<Mov[] | "null" | "sem_tempo">>([
    [10, sempre([tituloLinha(10, 100), baixa(10, 78)])],
    [20, sempre([tituloLinha(20, 100), baixa(20, 88), baixa(10, 77)])],
  ]));
  const r = await relerTitulos([item(10, 77), item(20, 88)], deps);
  assertEquals(r.itens[0].veredito, "viva");
  // Antes citava "(completa+completa)" — as leituras do 10. A do 20 (filtro estrito: traz linha do 10) é filtro_ignorado.
  assertEquals(r.itens[0].motivo, "linha com a chave na leitura do título 20 (filtro_ignorado)");
});

Deno.test("Codex 3ª rodada P0: lote interrompido não confirma ausência — o título não lido podia trazer a linha", async () => {
  let leiturasFeitas = 0;
  const base = omie(new Map([
    [10, sempre([tituloLinha(10, 100), baixa(10, 78)])],
    [20, sempre([tituloLinha(20, 100), baixa(20, 88), baixa(10, 77)])],
  ]));
  const deps: DepsReleitura<Mov> = {
    ...base.deps,
    lerTitulo: (c) => {
      leiturasFeitas++;
      return base.deps.lerTitulo(c);
    },
    deveParar: () => leiturasFeitas >= 2, // o budget acaba depois das duas leituras do 10
  };
  const r = await relerTitulos([item(10, 77), item(20, 88)], deps);
  assertEquals(r.itens.map((i) => i.veredito), ["inconclusiva", "inconclusiva"]);
  assertEquals(r.itens[0].motivo.startsWith("ausencia_nao_firmada"), true, r.itens[0].motivo);
});

Deno.test("Codex 4ª rodada P0: 2ª leitura PARCIAL de outro título não cobre o lote", async () => {
  // Título 20 em 2 páginas: a 1ª leitura completa; na 2ª a p2 não começa (SEM_TEMPO) — a página pendente podia trazer -77.
  const p1 = { movimentos: [tituloLinha(20, 100)], nPagina: 1, nTotPaginas: 2, nRegistros: 1, nTotRegistros: 2 };
  const p2 = { movimentos: [baixa(20, 88)], nPagina: 2, nTotPaginas: 2, nRegistros: 1, nTotRegistros: 2 };
  let leituras20 = 0;
  const base = omie(new Map([[10, sempre([tituloLinha(10, 100), baixa(10, 78)])]]));
  const deps: DepsReleitura<Mov> = {
    ...base.deps,
    lerTitulo: (c) => {
      if (c !== 20) return base.deps.lerTitulo(c);
      const n = ++leituras20;
      return lerTitulo<Mov>(20, {
        listarPagina: (_c, p) => Promise.resolve(p === 1 ? p1 : n >= 2 ? SEM_TEMPO : p2),
      });
    },
  };
  const r = await relerTitulos([item(10, 77), item(20, 88)], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
  assertEquals(r.itens[0].motivo.startsWith("ausencia_nao_firmada"), true, r.itens[0].motivo);
});

Deno.test("Codex 5ª rodada P0: linha com id ilegível ('+77') em outro título bloqueia a ausência do lote", async () => {
  const ilegivel: Mov = { detalhes: { nCodTitulo: 20, cGrupo: REC, dDtPagamento: "01/11/2026", nValorTitulo: 300, nCodBaixa: "+77" }, resumo: { nValPago: 100 } };
  const { deps } = omie(new Map([
    [10, sempre([tituloLinha(10, 100), baixa(10, 78)])],
    [20, sempre([tituloLinha(20, 200), baixa(20, 88), ilegivel])],
  ]));
  const r = await relerTitulos([item(10, 77), item(20, 88)], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
  assertEquals(r.itens[0].motivo.startsWith("ausencia_nao_firmada"), true, r.itens[0].motivo);
});

Deno.test("Codex 5ª rodada P0: título duvidoso (âncora não fecha) no lote bloqueia a ausência do outro", async () => {
  const { deps } = omie(new Map([
    [10, sempre([tituloLinha(10, 100), baixa(10, 78)])],
    [20, sempre([tituloLinha(20, 300), baixa(20, 88)])], // declara R$ 300 pago, visível R$ 100: pode haver baixa escondida
  ]));
  const r = await relerTitulos([item(10, 77), item(20, 99)], deps);
  assertEquals(r.itens.map((i) => i.veredito), ["inconclusiva", "inconclusiva"]);
});

Deno.test("pedido de VÁRIOS títulos nunca confirma ausência, mesmo limpo — só viva | inconclusiva", async () => {
  const { deps } = omie(new Map([
    [10, sempre([tituloLinha(10, 100), baixa(10, 78)])],
    [20, sempre([tituloLinha(20, 100), baixa(20, 88)])],
  ]));
  const r = await relerTitulos([item(10, 77), item(20, 88)], deps);
  assertEquals(r.itens.map((i) => i.veredito), ["inconclusiva", "viva"]);
  assertEquals(r.itens[0].motivo.startsWith("ausencia_nao_firmada: pedido de vários títulos"), true, r.itens[0].motivo);
  assertEquals(r.confirmacao.confirmadas, ["-77"], "a régua confirmaria; a action é que não firma");
});

Deno.test("Codex 6ª rodada P0: nCodTitulo não estrito ('10.0000000000000001') não firma ausência", async () => {
  const torto = (m: Mov): Mov => ({ ...m, detalhes: { ...m.detalhes, nCodTitulo: "10.0000000000000001" } });
  const { deps } = omie(new Map([[10, sempre([torto(tituloLinha(10, 100)), torto(baixa(10, 78))])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens[0].veredito, "inconclusiva");
});

Deno.test("nCodTitulo em texto de dígitos é estrito e firma (o Omie às vezes manda texto)", async () => {
  const texto = (m: Mov): Mov => ({ ...m, detalhes: { ...m.detalhes, nCodTitulo: "10" } });
  const { deps } = omie(new Map([[10, sempre([texto(tituloLinha(10, 100)), texto(baixa(10, 78))])]]));
  const r = await relerTitulos([item(10, 77)], deps);
  assertEquals(r.itens[0].veredito, "ausente_confirmada");
});
