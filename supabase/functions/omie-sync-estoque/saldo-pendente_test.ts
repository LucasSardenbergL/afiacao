// O caminho do ListarSaldoPendente devolve o PAR { pendente, pendenteMembros }. Até a v1.11 voltava só o Map
// `pendente`, e o chamador (`s.pendente`, `s.pendenteMembros`) lia undefined nos dois. A função mora no index.ts (que
// sobe o servidor ao ser importado), então o teste recorta o corpo REAL e o executa com um Omie falso.
const FONTE = await Deno.readTextFile(new URL("./index.ts", import.meta.url));
const INICIO = "async function computePendenteViaSaldoPendente(";

type Par = { pendente: Map<string, number>; pendenteMembros: Map<string, number> };

async function carregar(fonte: string): Promise<(paginas: unknown[]) => Promise<Par>> {
  const i = fonte.indexOf(INICIO);
  const f = fonte.indexOf("\n}\n", i);
  if (i < 0 || f < 0) throw new Error("RECORTE_VAZIO: computePendenteViaSaldoPendente não está no index.ts");
  const corpo = fonte.slice(i, f + 3);
  const paginacao = new URL("../_shared/omie-paginacao.ts", import.meta.url).href;
  const modulo = `import { avaliarPagina, proximoTotalPaginas } from ${JSON.stringify(paginacao)};
type OmieSaldoPendenteResponse = any;
const MAX_PAGINAS_SALDO_PENDENTE = 5, PAGE_SIZE = 500;
let paginas: any[] = [];
const callOmie = async <T>(..._a: unknown[]): Promise<T> => paginas.shift() as T;
${corpo}
export default (p: any[]) => {
  paginas = [...p];
  return computePendenteViaSaldoPendente("k", "s", new Map([["10", null]]), (c: string) => c === "20", Date.now() + 60_000);
};`;
  return (await import("data:application/typescript;charset=utf-8," + encodeURIComponent(modulo))).default;
}

// 10 é SKU habilitado, 20 é membro de grupo, 30 não é nem um nem outro.
const PAGINAS = [
  { total_de_paginas: 2, saldo_pendente_lista: [{ id_prod: 10, qtde_entrada: 3 }, { id_prod: 20, qtde_entrada: 5 }] },
  { total_de_paginas: 2, saldo_pendente_lista: [{ id_prod: 10, qtde_entrada: 4 }, { id_prod: 30, qtde_entrada: 9 }] },
];

function resumo(r: Partial<Par>): string {
  const m = (x: unknown) => x instanceof Map ? JSON.stringify([...x]) : String(x);
  return `pendente=${m(r.pendente)} membros=${m(r.pendenteMembros)}`;
}

Deno.test("ListarSaldoPendente: devolve o par habilitados + membros, somando as páginas", async () => {
  const obtido = resumo(await (await carregar(FONTE))(PAGINAS));
  if (obtido !== 'pendente=[["10",7]] membros=[["20",5]]') throw new Error(`FALHOU: ${obtido}`);
});

Deno.test("falsificação: com o retorno da v1.11 o par sai undefined", async () => {
  const velha = FONTE.replace("return { pendente, pendenteMembros };", "return pendente;");
  if (velha === FONTE) throw new Error("SABOTAGEM_NAO_APLICADA");
  const obtido = resumo(await (await carregar(velha))(PAGINAS));
  if (obtido !== "pendente=undefined membros=undefined") throw new Error(`FALHOU: ${obtido}`);
});
