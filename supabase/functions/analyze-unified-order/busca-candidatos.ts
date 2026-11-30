// Busca de candidatos do MODO TEXTO no servidor (PR 3.3, "IA rápida e barata").
//
// POR QUE: até a v1.16 o front mandava os DOIS catálogos inteiros (~3,3 mil produtos, ~500 KB de
// JSON no 4G) a cada análise, e a edge usava só os 150 PRIMEIROS da lista (`products.slice(0,150)`):
// um corte arbitrário, na ordem em que o front montou o array, que nada tem a ver com o pedido.
// Em cima disso, até ~40 `ilike` em SÉRIE, só nos 5 primeiros termos do texto, cada um com
// `LIMIT 20/30` SEM ordem — também corte no eixo errado: "lixa" trazia 20 lixas quaisquer, não a
// lixa 120 que o vendedor pediu.
//
// O EIXO (CLAUDE.md, "corte por ranking"): quem sabe qual produto importa é o que o vendedor DISSE.
// Então o catálogo ativo INTEIRO é lido no servidor (a mesma leitura keyset, fail-closed, do modo
// só-imagem — `carregarCatalogoAtivo`) e ranqueado aqui, em memória:
//
//   · cada TERMO do texto (palavra ou código) é uma ocorrência; TODAS entram — sem corte de 5;
//   · os candidatos de uma ocorrência são os produtos que casam com ELA;
//   · a ordem entre eles é a pontuação somada dos termos VIZINHOS no mesmo trecho do texto
//     ("10 lixa 120 norton": a lixa que também casa "120" e "norton" vem antes das outras);
//   · número puro curto ("10", "120") só dá CONTEXTO — é quantidade/grão, não produto;
//   · o top-K por ocorrência vai ao LLM, mais o MESMO produto (código E descrição) na outra empresa (a escolha de conta
//     de `escolha-conta.ts` precisa do par oben×colacor, e cortá-lo trocaria a conta em silêncio).
//
// O top-K é o único corte, e ele é POR TERMO e na ordem da relevância para aquele trecho do pedido.
//
// Módulo sem import remoto: a suíte de edge roda `--no-remote`.
import { normalizar, type ProdutoCatalogoMinimo, termos } from "./transcricao.ts";
import { chaveDeProduto } from "./variantes.ts";

/** Candidatos por ocorrência de termo (antes de somar os irmãos de conta). */
export const TOP_K_POR_TERMO = 10;
/**
 * Empate no corte do top-K entra INTEIRO até este teto: decidir entre iguais pela ordem alfabética
 * era "os N primeiros" disfarçado ("lixa 120" trazia só DISCO de lixa e nenhuma FOLHA — revisão do
 * PR 3.3, P1-1, catálogo real).
 */
export const TETO_COM_EMPATE = 30;
/** Vizinhos de cada lado que dão contexto ao termo, dentro do mesmo trecho. */
const JANELA_CONTEXTO = 3;

interface Indexado {
  linha: ProdutoCatalogoMinimo;
  /** normalizado, com espaço nas bordas (casa palavra inteira). */
  texto: string;
  /** só [a-z0-9] — o código dentro da descrição (`FO05.6717` ≡ `fo056717`). */
  compacto: string;
  /** código do produto compacto. */
  codigo: string;
}

/** Um termo do texto com os vizinhos do MESMO trecho (vírgula, ponto-e-vírgula e quebra de linha separam trechos). */
export interface Ocorrencia {
  termo: string;
  contexto: string[];
}

function compactar(s: string): string {
  return normalizar(s).replace(/ /g, "");
}

/**
 * Termos de um trecho, NA ORDEM: as palavras de `termos()` e, para cada token cru com dígito, o
 * CÓDIGO compacto (`FO05.6717` vira `fo056717` além de `fo05`/`6717`) — `normalizar` quebra o
 * código na pontuação, e o código inteiro é o que mais discrimina.
 */
function termosDoTrecho(trecho: string): string[] {
  const out: string[] = [];
  const vistos = new Set<string>();
  for (const cru of trecho.split(/\s+/)) {
    if (cru === "") continue;
    const candidatos = [...termos(cru)];
    const cod = compactar(cru);
    if (/\d/.test(cod) && /[a-z]/.test(cod) && cod.length >= 4 && !candidatos.includes(cod)) candidatos.push(cod);
    for (const t of candidatos) {
      if (vistos.has(t)) continue;
      vistos.add(t);
      out.push(t);
    }
  }
  return out;
}

/** Todas as ocorrências do texto — sem teto de quantidade (o corte de 5 termos da v1.16 saiu). */
export function ocorrenciasDoTexto(texto: string): Ocorrencia[] {
  const out: Ocorrencia[] = [];
  for (const trecho of texto.split(/[\n;,]+/)) {
    const ts = termosDoTrecho(trecho);
    for (let i = 0; i < ts.length; i++) {
      out.push({
        termo: ts[i],
        contexto: ts.slice(Math.max(0, i - JANELA_CONTEXTO), i + JANELA_CONTEXTO + 1),
      });
    }
  }
  return out;
}

/**
 * Pontua UM termo contra um produto. Palavra inteira vale o dobro de substring; termo com dígito
 * ganha as formas de código que os `ilike` da v1.16 tentavam (parte numérica, 4 últimos dígitos,
 * prefixo + dígitos), agora sobre o catálogo inteiro e sem `LIMIT`.
 */
export function pontuarTermo(t: string, ix: Indexado): number {
  if (t === "") return 0;
  if (ix.codigo !== "" && ix.codigo === t) return 100;
  let s = 0;
  if (ix.texto.includes(` ${t} `)) s += 2 * t.length;
  else if (ix.texto.includes(t)) s += t.length;
  else if (t.length >= 4 && ix.compacto.includes(t)) s += t.length; // código sem a pontuação
  if (!/\d/.test(t)) return s;

  const digitos = t.replace(/\D/g, "");
  if (s === 0 && digitos.length >= 3 && digitos !== t && ix.compacto.includes(digitos)) s += digitos.length;
  if (s === 0 && digitos.length >= 5) {
    const ultimos4 = digitos.slice(-4);
    const prefixo = t.match(/^([a-z]{1,4})\d/)?.[1];
    // Prefixo + 4 últimos ("fo56717" ↔ "FO05.6717") pesa mais que os 4 dígitos soltos.
    if (prefixo && new RegExp(`${prefixo}[a-z0-9]{0,6}${ultimos4}`).test(ix.compacto)) s += 8;
    else if (ix.compacto.includes(ultimos4)) s += 4;
  }
  return s;
}

export function indexarCatalogo(catalogo: readonly ProdutoCatalogoMinimo[]): Indexado[] {
  return catalogo.map((p) => {
    const texto = normalizar(`${p.descricao ?? ""} ${p.codigo ?? ""}`);
    return { linha: p, texto: ` ${texto} `, compacto: texto.replace(/ /g, ""), codigo: compactar(p.codigo ?? "") };
  });
}

/**
 * Formas do termo que pontuam: ele e o singular ingênuo ("colas" → "cola", "vernizes" → "verniz").
 * Quantidade maior que 1 vem no plural, e a v1.16 achava por substring (`broadTerms`); sem isto
 * "2 colas" não tinha candidato nenhum (revisão do PR 3.3, P1-2). Vale o MAIOR ponto entre as formas.
 */
function formasDoTermo(t: string): string[] {
  const formas = [t];
  if (/\d/.test(t) || t.length < 4) return formas;
  if (t.endsWith("es") && t.length - 2 >= 3) formas.push(t.slice(0, -2));
  if (t.endsWith("s") && t.length - 1 >= 3) formas.push(t.slice(0, -1));
  return formas;
}

/** Termo que só pontua como vizinho, sem trazer candidatos próprios. */
function eSoContexto(t: string): boolean {
  return /^\d+$/.test(t) && t.length < 4;
}

export interface ResultadoBuscaTexto {
  candidatos: ProdutoCatalogoMinimo[];
  /** Ocorrências avaliadas (todas as do texto). */
  ocorrencias: number;
  /** Ocorrências sem NENHUM produto que case — telemetria de recall, não erro. */
  semCandidato: number;
}

/**
 * Candidatos do modo texto sobre o catálogo INTEIRO. União deduplicada por id, na ordem do texto;
 * cada candidato traz junto o mesmo código da outra empresa.
 */
export function buscarCandidatosPorTexto(
  texto: string,
  catalogo: readonly ProdutoCatalogoMinimo[],
  k: number = TOP_K_POR_TERMO,
): ResultadoBuscaTexto {
  const ocorrencias = ocorrenciasDoTexto(texto);
  if (ocorrencias.length === 0 || catalogo.length === 0) {
    return { candidatos: [], ocorrencias: ocorrencias.length, semCandidato: ocorrencias.length };
  }
  const indice = indexarCatalogo(catalogo);

  // Pontuação de cada termo DISTINTO, calculada uma vez: índice do produto → pontos (> 0).
  const pontosPorTermo = new Map<string, Map<number, number>>();
  const pontosDe = (t: string): Map<number, number> => {
    let m = pontosPorTermo.get(t);
    if (m === undefined) {
      m = new Map();
      const formas = formasDoTermo(t);
      for (let i = 0; i < indice.length; i++) {
        let s = 0;
        for (const f of formas) s = Math.max(s, pontuarTermo(f, indice[i]));
        if (s > 0) m.set(i, s);
      }
      pontosPorTermo.set(t, m);
    }
    return m;
  };

  // Irmão de conta = MESMO produto (código E descrição): o código sozinho colide entre as contas
  // com produtos diferentes (ver `chaveDeProduto`).
  const chaves = indice.map((ix) => chaveDeProduto(ix.linha));
  const porCodigo = new Map<string, number[]>();
  chaves.forEach((chave, i) => {
    if (chave === "") return;
    const lista = porCodigo.get(chave) ?? [];
    lista.push(i);
    porCodigo.set(chave, lista);
  });

  const desempate = (a: number, b: number): number => {
    const pa = indice[a].linha, pb = indice[b].linha;
    return (pa.descricao ?? "").localeCompare(pb.descricao ?? "") || (pa.id < pb.id ? -1 : pa.id > pb.id ? 1 : 0);
  };

  const vistos = new Set<number>();
  const ordem: number[] = [];
  const incluir = (i: number) => {
    if (vistos.has(i)) return;
    vistos.add(i);
    ordem.push(i);
  };
  let semCandidato = 0;

  for (const oc of ocorrencias) {
    // Número puro curto ("10", "120") é quantidade ou grão: vale como CONTEXTO do vizinho ("lixa
    // 120"), mas sozinho puxaria todo produto com "10" na descrição. Código numérico (≥4) busca.
    if (eSoContexto(oc.termo)) continue;
    const proprios = pontosDe(oc.termo);
    if (proprios.size === 0) {
      semCandidato++;
      continue;
    }
    const contexto = oc.contexto.map(pontosDe);
    const total = (i: number) => contexto.reduce((acc, m) => acc + (m.get(i) ?? 0), 0);
    const ordenados = [...proprios.keys()]
      .map((i) => ({ i, s: total(i) }))
      .sort((a, b) => b.s - a.s || desempate(a.i, b.i));
    const corte = ordenados[k - 1]?.s;
    const melhores = ordenados.filter((x, idx) => idx < k || (x.s === corte && idx < TETO_COM_EMPATE));
    for (const { i } of melhores) {
      incluir(i);
      for (const irmao of porCodigo.get(chaves[i]) ?? []) incluir(irmao);
    }
  }

  return { candidatos: ordem.map((i) => indice[i].linha), ocorrencias: ocorrencias.length, semCandidato };
}
