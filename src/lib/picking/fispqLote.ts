// FISPQ em lote (I1b): regras PURAS de leitura do texto do PDF e de casamento código → SKUs.
// A extração do texto (pdf.js, só no navegador) fica em `fispqPdf.ts`; aqui só há regra testável.
//
// Fail-closed em tudo (spec I1, decisão 4 revista em 2026-12-21):
//  · campo que não deu para ler volta `null` (a tela destaca para o master preencher) — NUNCA
//    inventamos data: duas datas rotuladas diferentes, data futura ou inválida → `null`;
//  · a sugestão de SKU é por CÓDIGO EXATO seguido de sufixo de embalagem conhecido; qualquer
//    descrição que contenha o código com um resto desconhecido torna o código AMBÍGUO e a linha
//    fica SEM sugestão (precisão > recall: FISPQ no SKU errado é pior que nenhuma);
//  · nada é gravado sem o clique do master na tabela de revisão.

export interface LeituraFispq {
  /** Como está no PDF, ex.: "FC.7074 - CATALISADOR PU 7074 VIDRO". */
  produtoNome: string | null;
  /** Código do produto na FISPQ, ex.: "FC.7074", "FL.6269.02", "FC.6975.EXP". */
  codigo: string | null;
  fabricante: string | null;
  /** `YYYY-MM-DD` ou `null` (não lida / conflitante / inválida / futura). */
  revisaoEm: string | null;
}

/** Código no estilo Sayerlack: letras, ponto, 3-5 dígitos e segmentos `.XX` opcionais. */
const RE_CODIGO = /^[A-Z]{1,6}\.\d{3,5}(?:\.[A-Z0-9]{1,5})*$/;

const RE_PRODUTO = /^\s*(?:Produto|Nome do produto|Nome comercial)\s*:\s*(.+?)\s*$/i;
const RE_CODIGO_NOME = /^([A-Z]{1,6}\.\d{3,5}(?:\.[A-Z0-9]{1,5})*)\s*[-–—]\s*\S/;
const RE_FABRICANTE = /^\s*(?:Detalhes do fornecedor|Fornecedor|Fabricante|Raz[aã]o social)\s*:\s*(.+?)\s*$/i;
// Rótulo + ":" obrigatório. "Data:" sozinho é o cabeçalho de revisão das FDS NBR 14725 da
// Sayerlack; "Data de emissão:" NÃO casa (não é revisão).
const RE_DATA_ROTULADA =
  /(?:Data\s+(?:da\s+|de\s+)?revis[aã]o|Revis[aã]o\s+em|Data\s+de\s+atualiza[cç][aã]o|(?<![\p{L}])Data)\s*:\s*(\d{1,2})[/.-](\d{1,2})[/.-](\d{4})/giu;

const limpa = (s: string) => s.replace(/\s+/g, " ").trim();

/** Data dd/mm/aaaa → ISO, só se for uma data de calendário real e não futura. */
export function dataValida(d: number, m: number, a: number, hojeIso: string): string | null {
  if (a < 1990 || m < 1 || m > 12 || d < 1) return null;
  const dt = new Date(Date.UTC(a, m - 1, d));
  if (dt.getUTCFullYear() !== a || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== d) return null;
  const iso = `${a}-${String(m).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
  return iso > hojeIso ? null : iso;
}

/** Lê os campos do texto (linhas reconstruídas das 1ªs páginas). `hojeIso` = data local `YYYY-MM-DD`. */
export function lerTextoFispq(linhas: readonly string[], hojeIso: string): LeituraFispq {
  let produtoNome: string | null = null;
  let fabricante: string | null = null;
  for (const l of linhas) {
    if (produtoNome === null) {
      const m = RE_PRODUTO.exec(l);
      if (m) produtoNome = limpa(m[1]);
    }
    if (fabricante === null) {
      const m = RE_FABRICANTE.exec(l);
      if (m) fabricante = limpa(m[1]);
    }
  }
  const mc = produtoNome ? RE_CODIGO_NOME.exec(produtoNome) : null;
  const codigo = mc && RE_CODIGO.test(mc[1]) ? mc[1] : null;

  const datas = new Set<string>();
  let invalida = false;
  for (const l of linhas) {
    for (const m of l.matchAll(RE_DATA_ROTULADA)) {
      const iso = dataValida(Number(m[1]), Number(m[2]), Number(m[3]), hojeIso);
      if (iso) datas.add(iso);
      else invalida = true;
    }
  }
  const revisaoEm = !invalida && datas.size === 1 ? [...datas][0] : null;

  return { produtoNome, codigo, fabricante, revisaoEm };
}

// ── casamento código → SKUs ─────────────────────────────────────────────────

/** Sufixos de embalagem que podem seguir o código na descrição do SKU (com ou sem espaço). */
const RE_EMBALAGEM = /^\s*(?:QT|GL|LT|L5|BD|BH|BB|FG|BA|Q4|\d{2,4}\s?ML)\s*$/;

export interface SkuCandidato {
  omieCodigoProduto: number;
  codigo: string | null;
  descricao: string | null;
}

export type Casamento<T extends SkuCandidato> =
  | { tipo: "casou"; skus: T[] }
  | { tipo: "sem_codigo" }
  | { tipo: "sem_casamento" }
  | { tipo: "ambiguo"; motivo: string };

const escapaRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/**
 * Casa o código lido da FISPQ com os SKUs ATIVOS (já filtrados por empresa/ativo e por
 * `descricao ILIKE %codigo%`). Só casa "<código><embalagem>" exato no fim da descrição;
 * o código precisa começar num limite de palavra e NÃO pode continuar com dígito/segmento
 * (`FC.697` não casa `FC.6975LT`; `FL.6269` não casa `FL.6269.02BD`).
 * Se alguma descrição contém o código com um resto que não é embalagem → ambíguo (sem sugestão).
 */
export function casarCodigoComSkus<T extends SkuCandidato>(codigo: string | null, candidatos: readonly T[]): Casamento<T> {
  if (!codigo || !RE_CODIGO.test(codigo)) return { tipo: "sem_codigo" };
  // Limite à esquerda: início ou não-[A-Z0-9.]. À direita: o resto inteiro até o fim.
  const re = new RegExp(`(?:^|[^A-Z0-9.])${escapaRe(codigo)}(.*)$`);
  const casados: T[] = [];
  const estranhos: string[] = [];
  for (const c of candidatos) {
    const desc = (c.descricao ?? "").toUpperCase();
    const m = re.exec(desc);
    if (!m) continue; // ILIKE trouxe por substring (ex.: FC.69751…): não é este código
    const resto = m[1];
    // Continuação do código (dígito, ".02", letra colada que não é embalagem) = OUTRO produto.
    if (RE_EMBALAGEM.test(resto)) casados.push(c);
    else if (/^[0-9]/.test(resto) || /^\.[A-Z0-9]/.test(resto)) continue;
    else estranhos.push(c.descricao ?? String(c.omieCodigoProduto));
  }
  if (estranhos.length > 0) {
    return { tipo: "ambiguo", motivo: `descrição com o código mas embalagem desconhecida: ${estranhos.slice(0, 3).join("; ")}` };
  }
  return casados.length > 0 ? { tipo: "casou", skus: casados } : { tipo: "sem_casamento" };
}

// ── prontidão de uma linha do lote ──────────────────────────────────────────

export interface VigenteDoSku {
  produtoNome: string;
  revisaoEm: string;
}

export interface LinhaLote {
  produtoNome: string;
  revisaoEm: string;
  skus: { chave: string; rotulo: string }[];
}

/**
 * Por que a linha NÃO pode ser gravada (ou `null` se pode). `vigentes` = FISPQ vigente por chave
 * de SKU; `chavesEmOutrasLinhas` = SKUs marcados em outra linha do mesmo lote.
 * Versionamento: substituir uma FISPQ vigente por uma revisão MAIS ANTIGA é bloqueado;
 * a mesma revisão do mesmo produto = já cadastrada (re-subir o mesmo PDF não duplica).
 */
export function motivoBloqueio(
  l: LinhaLote,
  vigentes: ReadonlyMap<string, VigenteDoSku>,
  chavesEmOutrasLinhas: ReadonlySet<string>,
  hojeIso: string,
): string | null {
  if (l.produtoNome.trim() === "") return "falta o nome do produto";
  if (!/^\d{4}-\d{2}-\d{2}$/.test(l.revisaoEm)) return "falta a data da revisão";
  if (l.revisaoEm > hojeIso) return "data da revisão no futuro";
  if (l.skus.length === 0) return "nenhum SKU marcado";
  const repetido = l.skus.find((s) => chavesEmOutrasLinhas.has(s.chave));
  if (repetido) return `SKU ${repetido.rotulo} marcado em mais de uma FISPQ do lote`;
  for (const s of l.skus) {
    const v = vigentes.get(s.chave);
    if (!v) continue;
    if (v.revisaoEm > l.revisaoEm) return `SKU ${s.rotulo} já tem FISPQ mais nova (revisão ${v.revisaoEm})`;
  }
  const todosIguais = l.skus.every((s) => {
    const v = vigentes.get(s.chave);
    return v !== undefined && v.revisaoEm === l.revisaoEm && limpa(v.produtoNome) === limpa(l.produtoNome);
  });
  if (todosIguais) return "já cadastrada (mesma revisão em todos os SKUs)";
  return null;
}

/** Data local de hoje em `YYYY-MM-DD` (o servidor compara com America/Sao_Paulo). */
export function hojeLocalIso(agora: Date = new Date()): string {
  const y = agora.getFullYear();
  const m = String(agora.getMonth() + 1).padStart(2, "0");
  const d = String(agora.getDate()).padStart(2, "0");
  return `${y}-${m}-${d}`;
}
