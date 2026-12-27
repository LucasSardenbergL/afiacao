// ListarSaldoPendente (COLACOR): o par { pendente, pendenteMembros } e a prova de completude. Codex retroativo do #4847.
import { lerSaldoPendente, type OmieSaldoPendenteItem, type OmieSaldoPendenteResponse } from "./saldo-pendente.ts";

const parseQtd = (v: unknown): number =>
  typeof v === "number" ? v : typeof v === "string" && /^[+-]?\d+(\.\d+)?$/.test(v.trim()) ? Number(v) : NaN;

const pag = (pagina: number, paginas: number, total: number, itens: OmieSaldoPendenteItem[]): OmieSaldoPendenteResponse =>
  ({ pagina, total_de_paginas: paginas, total_de_registros: total, saldo_pendente_lista: itens });

// 10 é SKU habilitado, 20 é membro de grupo, 30 não é nem um nem outro.
const P1 = [{ id_prod: 10, qtde_entrada: 3 }, { id_prod: 20, qtde_entrada: 5 }];
const P2 = [{ id_prod: 10, qtde_entrada: 4 }, { id_prod: 30, qtde_entrada: 9 }];

async function ler(paginas: OmieSaldoPendenteResponse[]) {
  const pedidas: number[] = [];
  const r = await lerSaldoPendente(
    (p) => { pedidas.push(p); return Promise.resolve(paginas[pedidas.length - 1] ?? {}); },
    (s) => s === "10", (s) => s === "20", parseQtd,
  );
  return { pedidas, r };
}

function igual(obtido: unknown, esperado: unknown) {
  const [o, e] = [JSON.stringify(obtido), JSON.stringify(esperado)];
  if (o !== e) throw new Error(`obtido ${o}, esperado ${e}`);
}

Deno.test("duas páginas: pede 1 e 2, soma o habilitado, separa o membro e ignora o resto", async () => {
  const { pedidas, r } = await ler([pag(1, 2, 4, P1), pag(2, 2, 4, P2)]);
  igual(pedidas, [1, 2]);
  igual([...r.pendente], [["10", 7]]);
  igual([...r.pendenteMembros], [["20", 5]]);
  igual(r.membrosPendenteIlegiveis, []);
});

Deno.test("lista presente e vazia com total 0 é zero legítimo", async () => {
  const { r } = await ler([pag(1, 1, 0, [])]);
  igual([r.pendente.size, r.pendenteMembros.size], [0, 0]);
});

const RECUSAS: Array<[string, string, OmieSaldoPendenteResponse[]]> = [
  ["200 com {}", "RESPOSTA_SEM_LISTA", [{}]],
  ["página 2 sem a lista", "RESPOSTA_SEM_LISTA", [pag(1, 2, 4, P1), { pagina: 2, total_de_paginas: 2, total_de_registros: 4 }]],
  ["sem total de páginas", "SEM_TOTAL", [{ total_de_registros: 4, saldo_pendente_lista: P1 }]],
  ["sem total de registros", "SEM_TOTAL", [{ total_de_paginas: 1, saldo_pendente_lista: P1 }]],
  ["total de páginas sub-reportado", "RETRATO_PARCIAL", [pag(1, 1, 4, P1)]],
  ["página do meio vazia", "PAGINA_VAZIA", [pag(1, 3, 4, P1), pag(2, 3, 4, []), pag(3, 3, 4, P2)]],
  ["última página vazia", "RETRATO_PARCIAL", [pag(1, 2, 4, P1), pag(2, 2, 4, [])]],
  ["página 1 devolvida no lugar da 2", "PAGINA_TROCADA", [pag(1, 2, 4, P1), pag(1, 2, 4, P1)]],
  ["mesma página sem o número dela", "PAGINA_REPETIDA", [pag(1, 2, 4, P1), { ...pag(2, 2, 4, P1), pagina: undefined }]],
  ["total mudou no meio", "TOTAL_VARIOU", [pag(1, 2, 4, P1), pag(2, 2, 5, P2)]],
  ["item sem produto", "ITEM_SEM_PRODUTO", [pag(1, 1, 1, [{ qtde_entrada: 3 }])]],
  ["habilitado sem quantidade", "QUANTIDADE_INVALIDA", [pag(1, 1, 1, [{ id_prod: 10 }])]],
  ["habilitado com null", "QUANTIDADE_INVALIDA", [pag(1, 1, 1, [{ id_prod: 10, qtde_entrada: null }])]],
  ["habilitado com texto vazio", "QUANTIDADE_INVALIDA", [pag(1, 1, 1, [{ id_prod: 10, qtde_entrada: "" }])]],
  ["habilitado negativo", "QUANTIDADE_INVALIDA", [pag(1, 1, 1, [{ id_prod: 10, qtde_entrada: -1 }])]],
];
for (const [nome, marca, paginas] of RECUSAS) {
  Deno.test(`recusa: ${nome} → ${marca}`, async () => {
    let erro = "NAO_LANCOU";
    try { await ler(paginas); } catch (e) { erro = (e as Error).message; }
    if (!erro.includes(marca)) throw new Error(`esperava ${marca}, veio: ${erro}`);
  });
}

Deno.test("membro com quantidade inválida sai do par e não barra o habilitado", async () => {
  const { r } = await ler([pag(1, 1, 3, [...P1, { id_prod: 20 }])]);
  igual([...r.pendente], [["10", 3]]);
  igual([...r.pendenteMembros], []);
  igual(r.membrosPendenteIlegiveis, ["20"]);
});
