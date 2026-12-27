import { captureException, track } from '@/lib/analytics';
import { erroComCausa, mensagemDeErro } from '@/lib/erro-mensagem';

/**
 * Helpers pra montar predicados do `.or()` do PostgREST (supabase-js) SEM abrir
 * brecha de injeção.
 *
 * O `.or('col.ilike.%termo%,outra.ilike.%termo%')` recebe uma string crua onde a
 * vírgula separa cláusulas, os parênteses agrupam, e `% _` são wildcards do ILIKE.
 * Se o `termo` vier do usuário sem escape, digitar algo como `x,id.gt.0` quebra a
 * `.ilike` e injeta um predicado extra — alargando o resultado / permitindo
 * enumerar dentro do que a RLS já libera.
 *
 * Regra do projeto (CLAUDE.md §9b): NUNCA interpolar input direto num `.or()` via
 * template literal — use estes helpers, que sanitizam. A regra ESLint
 * `no-restricted-syntax` bloqueia o padrão cru no CI.
 */

/**
 * Remove os caracteres com significado especial no parser do `.or()`: vírgula
 * (separador), parênteses (agrupamento), barra invertida (escape), aspas duplas
 * (delimitador de valor) e os wildcards do ILIKE (`%` `_` e `*`). O `*` entra
 * porque o PostgREST o trata como alias de `%` em like/ilike (truque pra evitar
 * URL-encoding do `%`); sem removê-lo, `a*b` viraria o padrão `%a%b%`. O texto
 * restante vira filtro literal — a busca continua sendo ILIKE parcial.
 */
// MIRROR-START postgrest-or — manter IDÊNTICO (sem `export`) em supabase/functions/_shared/extracao-pedido.ts e no
// tool MCP src/lib/mcp/tools/search-customers.ts: os dois rodam em Deno, que não resolve `@/`. A deriva de
// UMA cópia foi o B1 (o #1051 pôs o `*` só aqui). A paridade — e a descoberta de cópia NOVA fora de bloco —
// é vigiada pelo CI (edge-money-path-invariants). Dentro do bloco, só código e `//`: o normalizador do
// teste descarta linha `//`, não JSDoc.
export function sanitizeForPostgrestOr(input: string): string {
  return input.replace(/[%_,()\\"*]/g, '');
}

// `true` quando `term` ainda tem conteúdo após `sanitizeForPostgrestOr` — i.e. gera um predicado
// `.or()` de ILIKE útil. `false` no caso DEGENERADO: termo vazio OU só-de-metacaracteres do `.or()`
// (`*`, `%%`, `**`, `(),`…), em que `ilikeOr`/`ilike` colapsariam pra `col.ilike.%%` = match-all dos
// valores não-nulos da coluna. Como o `.or(pred)` não tem como virar no-op por dentro (string vazia
// não dropa o filtro), a defesa vive no CALLER, que gateia o `.or()` por isto:
//   - lista c/ filtro opcional → `if (isSearchablePostgrestTerm(t)) q = q.or(…)` (senão = lista base)
//   - busca pura            → `if (!isSearchablePostgrestTerm(t)) return []` (senão = linhas arbitrárias)
// É o análogo, no contexto `.or()`, do `ilikeContainsPattern(t) === null` do `.ilike()` único (#1062);
// um booleano (não pattern-or-null) porque a condição degenerada — `sanitizeForPostgrestOr(term)===''`
// — é a MESMA pras 3 formas de `.or()` com ilike, inclusive o `orFilter` misto (eqInt+ilike), onde
// não há um pattern único a retornar (aí o eqInt vira `eq.0`, inerte, e dropar o `.or()` é correto).
export function isSearchablePostgrestTerm(term: string): boolean {
  return sanitizeForPostgrestOr(term) !== '';
}
// MIRROR-END postgrest-or

/**
 * Sanitiza um termo pra um `.ilike(coluna, `%${termo}%`)` ÚNICO (fora de `.or()`).
 * Remove só os wildcards do operador LIKE/ILIKE: `%` (qualquer sequência), `_` (um
 * caractere) e `*` — alias de `%` que o PostgREST aceita pra evitar URL-encoding (logo
 * `*` do usuário vira `%*%` → `%%%` = match-all dos valores não-nulos da coluna). Strippar
 * só `%`/`_` (intuição) NÃO cobre o `*`: foi esse o gap nos `.ilike()` crus.
 *
 * Ao contrário do sanitizeForPostgrestOr, NÃO remove vírgula/parênteses/aspas: num `.ilike()`
 * único o pattern é o valor de UM predicado — não há parsing de cláusula (isso é exclusivo
 * do `.or()`), então esses caracteres são literais legítimos da busca e devem sobreviver.
 */
export function sanitizeIlikeTerm(input: string): string {
  return input.replace(/[%_*]/g, '');
}

/**
 * Pattern `%termo%` pra um `.ilike(coluna, …)` de "contém", com o termo sanitizado
 * (`sanitizeIlikeTerm`) — ou `null` quando o termo fica VAZIO após sanitizar (input vazio
 * OU só-de-wildcards: `*`, `%`, `_`, `**`, …). Os callers DEVEM gatear:
 * `const p = ilikeContainsPattern(t); if (p) q = q.ilike(col, p)`. Retornar null evita o
 * `%${''}%` = `%%`, que casaria todo valor não-nulo da coluna (match-all) — o caso degenerado
 * do wildcard-only input, que strippar os wildcards do MEIO do termo sozinho não cobre.
 * O template cru no pattern de `.ilike`/`.like` é barrado pelo ESLint em `src/` (classe
 * `pattern-like-cru`, docs/agent/database.md §5).
 */
export function ilikeContainsPattern(input: string): string | null {
  const safe = sanitizeIlikeTerm(input);
  return safe ? `%${safe}%` : null;
}

/**
 * Pattern `termo%` de "começa com": o irmão de PREFIXO do `ilikeContainsPattern`, com o mesmo
 * contrato (termo sanitizado, ou `null` quando fica VAZIO, porque `${''}%` = `%` casaria todo
 * valor não-nulo). Serve `.like` e `.ilike` igual: os curingas são os mesmos e o `i` só tira a
 * caixa, por isso o nome não leva o `i`. Caller: `const p = likePrefixPattern(t); if (p) q = q.like(col, p)`.
 */
export function likePrefixPattern(input: string): string | null {
  const safe = sanitizeIlikeTerm(input);
  return safe ? `${safe}%` : null;
}

/** Uma cláusula `coluna.ilike.%termo%` com o termo sanitizado. */
export function ilike(column: string, term: string): string {
  return `${column}.ilike.%${sanitizeForPostgrestOr(term)}%`;
}

/**
 * Predicado OR de ILIKE do mesmo termo em várias colunas:
 * `c1.ilike.%t%,c2.ilike.%t%`. Atalho pro caso mais comum (busca textual).
 */
export function ilikeOr(columns: string[], term: string): string {
  const safe = sanitizeForPostgrestOr(term);
  return columns.map((c) => `${c}.ilike.%${safe}%`).join(',');
}

/**
 * Cláusula `coluna.eq.<inteiro>` pra colunas numéricas. Coage o termo a um
 * inteiro não-negativo; vira `0` quando não for só dígitos (não casa com nada,
 * que é o comportamento desejado pra busca por código numérico).
 */
export function eqInt(column: string, term: string): string {
  const t = term.trim();
  return `${column}.eq.${/^\d+$/.test(t) ? t : '0'}`;
}

/** Cláusula `coluna.eq.valor` (match exato) com o valor sanitizado. */
export function eqText(column: string, value: string): string {
  return `${column}.eq.${sanitizeForPostgrestOr(value)}`;
}

/** Junta cláusulas num predicado pronto pro `.or()`. */
export function orFilter(...clauses: string[]): string {
  return clauses.join(',');
}

/** Grupo `and(c1,c2,…)` de uma árvore lógica do PostgREST (cláusulas já montadas por helper). */
export function grupoAnd(...clauses: string[]): string {
  return `and(${clauses.join(',')})`;
}

/** Grupo `or(c1,c2,…)` de uma árvore lógica do PostgREST (cláusulas já montadas por helper). */
export function grupoOr(...clauses: string[]): string {
  return `or(${clauses.join(',')})`;
}

/**
 * Valor entre aspas para uma cláusula da árvore lógica. Diferente da busca, aqui o valor é uma
 * CHAVE (cursor) e não pode ser "limpo": tirar um caractere mudaria a chave e o cursor pularia ou
 * repetiria linhas. Metacaractere do parser (`"` `\` — dentro das aspas, `,` `()` já são literais)
 * LANÇA: é bug de código, nunca dado do usuário.
 */
function valorCitado(valor: string): string {
  if (/["\\]/.test(valor)) throw new Error('postgrest: valor de cursor com metacaractere do .or()');
  return `"${valor}"`;
}

/** Uma coluna da chave do keyset, na direção do `.order()` da consulta. */
export interface ColunaKeyset {
  coluna: string;
  ascendente: boolean;
  /** Valor da ÚLTIMA linha já lida, como o PostgREST o devolveu em texto (sem perda de precisão). */
  valor: string | null;
  /** A coluna aceita NULL e ele vem no FIM (`nullsFirst: false` / padrão do ASC). */
  anulavel?: boolean;
}

/**
 * Predicado "depois desta linha" para paginação por CURSOR (keyset) numa ordem de várias colunas,
 * com ASC/DESC misto e NULL no fim: `(c1 depois de v1) OR (c1 = v1 AND (c2 depois de v2) …)`.
 * Devolve UMA cláusula (`or(…)`/`and(…)`/simples) — passe por `.or(orFilter(…))` ou combine com
 * `grupoAnd`. A última coluna tem de ser única e não nula (o desempate), senão o cursor é ambíguo.
 *
 * Por que não offset: excluir uma linha de uma página já lida desloca as seguintes, e a próxima
 * página começaria uma linha adiante — um pedido some sem sinal (achado do Codex no /sales).
 */
export function filtroKeysetApos(chave: readonly ColunaKeyset[]): string {
  const [col, ...resto] = chave;
  if (!col) throw new Error('postgrest: keyset sem colunas');
  if (col.valor === null) {
    if (!col.anulavel || resto.length === 0) throw new Error(`postgrest: keyset com ${col.coluna} nulo`);
    // NULL no fim: depois de uma linha nula só vêm as nulas que desempatam depois dela.
    return grupoAnd(`${col.coluna}.is.null`, filtroKeysetApos(resto));
  }
  const v = valorCitado(col.valor);
  const depois = [`${col.coluna}.${col.ascendente ? 'gt' : 'lt'}.${v}`];
  if (col.anulavel) depois.push(`${col.coluna}.is.null`);
  if (resto.length > 0) depois.push(grupoAnd(`${col.coluna}.eq.${v}`, filtroKeysetApos(resto)));
  return depois.length === 1 ? depois[0] : grupoOr(...depois);
}

/**
 * Igualdade EXATA sem distinção de caixa, para vários valores numa coluna:
 * `col.ilike."v1",col.ilike."v2"` (ILIKE sem curinga = igualdade case-insensitive; aspas
 * porque o valor pode ter espaço/ponto). Com `tambemPrimeiraPalavra`, casa também
 * `"v *"` — o valor como 1ª palavra (o `cor_id` do catálogo é "H109 - BS"; o código é "H109").
 * Valor com metacaractere do `.or()`/LIKE é DESCARTADO (não "limpo": limpar mudaria o valor
 * e casaria outra coisa). `''` ⇔ nenhum valor útil — o caller não consulta.
 */
export function ilikeExatoOr(column: string, values: string[], opts: { tambemPrimeiraPalavra?: boolean } = {}): string {
  return values
    .map((v) => v.trim())
    .filter((v) => v !== '' && sanitizeForPostgrestOr(v) === v)
    .flatMap((v) => (opts.tambemPrimeiraPalavra ? [`${column}.ilike."${v}"`, `${column}.ilike."${v} *"`] : [`${column}.ilike."${v}"`]))
    .join(',');
}

// Variantes acentuadas do pt-BR por letra-base. O catálogo tintométrico grava "AÇÚCAR",
// "PÊSSEGO", "ALGODÃO" (499 de 8.692 cores com acento, medido 2026-10-11) e o ILIKE é
// sensível a acento: "acucar" achava 0. Sem a extensão `unaccent` no banco, a classe de
// caracteres na regex resolve no cliente — e o índice trigram de `nome_cor` segue útil.
const VARIANTES_ACENTO: Record<string, string> = {
  a: 'aáàâãäAÁÀÂÃÄ',
  c: 'cçCÇ',
  e: 'eéèêëEÉÈÊË',
  i: 'iíìîïIÍÌÎÏ',
  o: 'oóòôõöOÓÒÔÕÖ',
  u: 'uúùûüUÚÙÛÜ',
  n: 'nñNÑ',
};

/**
 * Palavras de uma busca, sem acento e em minúsculas. Tudo que não é letra/dígito
 * separa palavras — e por isso nenhum metacaractere (de regex, LIKE ou do `.or()`)
 * sobrevive. `[]` = busca degenerada (só pontuação): o caller não filtra nada.
 */
export function tokensDeBusca(term: string): string[] {
  return term
    .normalize('NFD')
    .replace(/[̀-ͯ]/g, '')
    .toLowerCase()
    .split(/[^a-z0-9]+/)
    .filter(Boolean);
}

/**
 * Busca TOKENIZADA e SEM ACENTO: um predicado `.or()` POR PALAVRA, cada um casando a
 * palavra (em qualquer acentuação) em qualquer das colunas — `c1.imatch."…",c2.imatch."…"`.
 * O caller aplica cada item num `.or()` separado; o PostgREST combina vários `or` com AND
 * ⇒ "verde afiacao" acha "AFIAÇÃO VERDE" (ordem livre). `[]` ⇔ termo sem palavra útil.
 * A regex só contém [a-z0-9] e classes `[…]` de letras — nada a escapar dentro das aspas.
 */
export function imatchTokensSemAcento(columns: string[], term: string): string[] {
  return tokensDeBusca(term).map((tok) => {
    const regex = [...tok].map((ch) => (VARIANTES_ACENTO[ch] ? `[${VARIANTES_ACENTO[ch]}]` : ch)).join('');
    return columns.map((c) => `${c}.imatch."${regex}"`).join(',');
  });
}

/** Tamanho da página do PostgREST — é também a capa por request (CLAUDE.md §9b). */
export const POSTGREST_PAGE_SIZE = 1000;

/**
 * Lê uma tabela INTEIRA respeitando a capa de 1.000 linhas por request do PostgREST.
 *
 * A capa é SILENCIOSA: a resposta vem truncada, sem erro e sem aviso. Quem carrega um
 * catálogo inteiro para montar um Map (custo, produto, perfil) e não pagina fica com um
 * mapa parcial — e a cauda vira "não encontrado", que no money-path é lido como "sem
 * custo"/"produto inexistente". Já mordeu este repo em `product_costs` (ver o teste
 * "O CORAÇÃO DO FIX" em costCompute) e os edges já paginam por isso
 * (`algorithm-a-audit`, `fin-valor-cockpit`).
 *
 * `buscarPagina` DEVE aplicar um `.order()` estável junto do `.range(de, ate)`: sem
 * ordenação definida o Postgres não garante a mesma sequência entre requests, e a
 * paginação pode repetir ou pular linhas.
 *
 * FALHA DE PÁGINA REJEITA — página perdida ≠ fim da tabela. Paginar cura a capa de 1.000,
 * NÃO a falha no meio: uma página que falha (timeout 57014, RLS, 500) devolve
 * `{ data: null, error }`, e tratar isso como "acabou" devolveria o acumulado parcial como
 * se fosse a tabela inteira — o MESMO defeito de leitura parcial silenciosa que este helper
 * existe pra evitar, reintroduzido por outra via. Um farmer de 3.858 clientes que perde a 3ª
 * página fica com 2.000, indistinguível de uma carteira que de fato tem 2.000; nos callers de
 * `product_costs` a página perdida vira "SKU sem custo", que INFLA margem. Por isso o `error`
 * é OBRIGATÓRIO no contrato: sem ele o caller não tem como detectar (era o furo original).
 * Fim legítimo da tabela é `data: []` sem erro — só isso encerra o loop.
 *
 * `fonte` rotula a origem na telemetria (ex.: `'product_costs/bundle'`) e é OBRIGATÓRIA: o
 * propósito dela é agregação ESTÁVEL, e o compilador é quem garante isso. A alternativa —
 * cair no stack trace — é instável (a exceção nasce dentro de `relatarPaginaPerdida`; stack
 * assíncrono, minificação e source-maps mudam entre builds, e o agrupamento junto). Um default
 * silencioso deixaria justo a lacuna no mecanismo criado para observabilidade. (Codex, #1550.)
 *
 * ```ts
 * // Sem cast: `T` sai da inferência do select — o builder do supabase-js já é um
 * // PromiseLike<{ data: Row[] | null; error }>. `as unknown as PromiseLike<…>` só serve para
 * // esconder uma interface local divergente do types.ts (foi o caso dos 10 sítios de reposição).
 * const custos = await fetchAllPages(
 *   (de, ate) =>
 *     supabase.from('product_costs').select('product_id, cost_final')
 *       .order('product_id', { ascending: true }).range(de, ate),
 *   'product_costs/exemplo',
 * );
 * ```
 */
export async function fetchAllPages<T>(
  buscarPagina: (de: number, ate: number) => PromiseLike<{ data: T[] | null; error: unknown }>,
  fonte: string,
): Promise<T[]> {
  const todas: T[] = [];
  for (let pagina = 0; ; pagina++) {
    const de = pagina * POSTGREST_PAGE_SIZE;
    const ate = (pagina + 1) * POSTGREST_PAGE_SIZE - 1;
    // CONSTRUÇÃO e ESPERA em passos separados, de propósito. Construir o builder pode LANÇAR
    // SÍNCRONO (`supabase.rpc(...).order is not a function` quando um encadeamento quebra), e
    // esperar pode REJEITAR (um `PromiseLike` que rejeita em vez de resolver `{data, error}` —
    // p.ex. sob `throwOnError()`, que este contrato não usa). NENHUMA das duas recebe marca:
    // o helper só assina o que ele MESMO decidiu lançar. Assinar uma rejeição de origem
    // desconhecida seria reintroduzir, dentro do helper, exatamente o mascaramento que a marca
    // existe para impedir — um bug de código chegaria ao caller com cara de falha de leitura
    // esperada. (O Codex sugeriu um terceiro motivo `rejeicao_da_leitura` aqui; recusado pelo
    // mesmo argumento — a allowlist fecha em duas, e o resto sobe cru.)
    const requisicao = buscarPagina(de, ate);
    const { data, error } = await requisicao;
    // Falhar alto é a única leitura honesta: o caller escolhe o fallback, mas não pode ser
    // enganado por um total plausível. `data: null` sem `error` é resposta malformada — o
    // único sinal legítimo de fim é `data: []`.
    if (error != null) {
      relatarPaginaPerdida(fonte, pagina, todas.length, error);
      throw falhaDePagina(`fetchAllPages: página ${pagina} (${de}-${ate}) falhou`, error, {
        motivo: 'pagina_falhou',
        fonte,
        pagina,
      });
    }
    if (data == null) {
      relatarPaginaPerdida(fonte, pagina, todas.length, null);
      throw falhaDePagina(`fetchAllPages: página ${pagina} (${de}-${ate}) devolveu data null sem error`, error, {
        motivo: 'data_null_sem_error',
        fonte,
        pagina,
      });
    }
    todas.push(...data);
    if (data.length < POSTGREST_PAGE_SIZE) return todas;
  }
}

/**
 * Lê um conjunto INTEIRO por KEYSET (cursor): cada página pede as linhas com chave MAIOR que a
 * última lida — `buscarPagina(apos)` aplica `.gt(col, apos)` quando `apos` não é null, mais
 * `.order(col)` e `.limit(POSTGREST_PAGE_SIZE)`. Mesmo contrato de falha de `fetchAllPages`:
 * erro e `data: null` sem erro LANÇAM o erro assinado (`ehFalhaDePagina`), com a mesma
 * telemetria; só página curta é fim.
 *
 * POR QUE EXISTE (plano v4, lote 16): o offset (`.range`) é frágil sob escrita concorrente — um
 * INSERT à frente desloca as páginas seguintes e uma linha que existia o tempo todo some (ou
 * repete), sem sinal nenhum. Com cursor, toda linha que existe durante a leitura inteira volta
 * EXATAMENTE uma vez; o que nasce ou morre no meio pode ou não vir (não é fotografia atômica).
 * E é o que permite ler em PARALELO com segurança: faixas disjuntas da chave, cada uma com o seu
 * cursor (ver `@/lib/farmer/universo-pedidos-query`). Não substitui `fetchAllPages` nos callers
 * existentes — trocar dezenas de leituras de uma vez é outra decisão.
 *
 * `chave` devolve a coluna do cursor. A ordem é conferida em JS (unidade de código UTF-16), que
 * coincide com a do Postgres para uuid/hex canônico em minúsculas — o uso pretendido. Chave
 * ausente ou fora de ordem LANÇA `Error` cru (não é falha de leitura: é o `.order`/`.gt` que não
 * casa com o cursor, um bug de código), e a mensagem não leva a chave (dado do cliente).
 */
export async function fetchAllKeyset<T>(
  buscarPagina: (apos: string | null) => PromiseLike<{ data: T[] | null; error: unknown }>,
  chave: (linha: T) => unknown,
  fonte: string,
): Promise<T[]> {
  const todas: T[] = [];
  let apos: string | null = null;
  for (let pagina = 0; ; pagina++) {
    // Construção e espera separadas, pelo mesmo motivo de `fetchAllPages`: só é assinado o que
    // este helper decidiu lançar; throw síncrono do builder e rejeição sobem crus.
    const requisicao = buscarPagina(apos);
    const { data, error } = await requisicao;
    if (error != null) {
      relatarPaginaPerdida(fonte, pagina, todas.length, error);
      throw falhaDePagina(`fetchAllKeyset: página ${pagina} falhou`, error, { motivo: 'pagina_falhou', fonte, pagina });
    }
    if (data == null) {
      relatarPaginaPerdida(fonte, pagina, todas.length, null);
      throw falhaDePagina(`fetchAllKeyset: página ${pagina} devolveu data null sem error`, error, {
        motivo: 'data_null_sem_error',
        fonte,
        pagina,
      });
    }
    for (const linha of data) {
      const k = chave(linha);
      if (typeof k !== 'string' || k === '') {
        throw new Error(`fetchAllKeyset(${fonte}): página ${pagina} trouxe linha sem a chave do cursor`);
      }
      if (apos !== null && !(k > apos)) {
        throw new Error(`fetchAllKeyset(${fonte}): página ${pagina} fora da ordem do cursor`);
      }
      apos = k;
    }
    todas.push(...data);
    if (data.length < POSTGREST_PAGE_SIZE) return todas;
  }
}

/**
 * `fetchAllPages` + a TRADUÇÃO da falha de leitura para a mensagem de DOMÍNIO que o caller
 * exibe (`e.message` em banner/toast/teste). A mensagem do canônico é deliberadamente opaca
 * ("fetchAllPages: página 0 (0-999) falhou") — boa para o plantão, inútil na tela: o usuário
 * perde O QUE falhou e POR QUÊ. Antes deste helper, cada laço manual de `src/` copiava o
 * contrato à mão só para manter `new Error(error.message)` — e ficava SEM a telemetria.
 *
 * Mensagem: `<rotulo>: <message da causa PostgREST>` ou `<rotulo>: data null sem error —
 * malformada, não é fim`. A telemetria continua a do canônico (`fonte`, sem a mensagem crua);
 * a mensagem de domínio só vai para quem a exibe — a mesma exposição do `new Error(error.message)`
 * que os laços manuais já faziam. O erro assinado fica em `cause`.
 *
 * Só traduz o que o canônico ASSINOU (`ehFalhaDePagina`): bug de código (TypeError do builder,
 * rejeição de origem desconhecida) sobe CRU, com stack e mensagem verdadeiras.
 */
export async function fetchAllPagesComMensagem<T>(
  buscarPagina: (de: number, ate: number) => PromiseLike<{ data: T[] | null; error: unknown }>,
  fonte: string,
  rotulo: string,
): Promise<T[]> {
  try {
    return await fetchAllPages(buscarPagina, fonte);
  } catch (e) {
    if (!ehFalhaDePagina(e)) throw e;
    const detalhe =
      e.motivo === 'data_null_sem_error'
        ? 'data null sem error — malformada, não é fim'
        : (mensagemDeErro(e.cause) ?? 'erro sem mensagem');
    throw erroComCausa(`${rotulo}: ${detalhe}`, e);
  }
}

/**
 * As DUAS falhas de leitura que este helper conhece e assina. A allowlist é fechada de
 * propósito: quem discrimina lá no caller precisa saber que a lista tem fim.
 *
 *  - `pagina_falhou`       — a página voltou com `error` (timeout 57014, RLS 42501, 500…);
 *  - `data_null_sem_error` — resposta malformada (`data: null` sem `error`).
 *
 * NÃO exportado: o caller discrimina pelo guard `ehFalhaDePagina`, não pelo literal — quem
 * precisasse importar o tipo estaria comparando `motivo` na mão, que é o acoplamento que o
 * guard existe para evitar. (Exportá-lo reprovava o gate de dead code do CI.)
 */
type MotivoFalhaDePagina = 'pagina_falhou' | 'data_null_sem_error';

/**
 * Marca ESTRUTURAL do erro que este helper lança. Não é `instanceof` (uma classe exportada
 * atravessa mal bundle/HMR/duplicação de módulo — dois `postgrest.ts` na mesma página dariam
 * duas classes distintas e o guard falharia ABERTO), nem casamento pelo TEXTO da mensagem
 * (que já é proibido em telemetria por PII e é igualmente frágil como contrato).
 */
const MARCA_FALHA_DE_PAGINA = 'fetchAllPages/falha-de-pagina';

/** Erro assinado por `fetchAllPages` — o que `ehFalhaDePagina` reconhece. */
type FalhaDePagina = Error & {
  cause?: unknown;
  marcaDeFalha: typeof MARCA_FALHA_DE_PAGINA;
  motivo: MotivoFalhaDePagina;
  fonte: string;
  pagina: number;
};

/**
 * `new Error(msg, { cause })` é ES2022 e o projeto compila com `lib: ES2020` — atribuir a
 * propriedade preserva a causa (o erro original do PostgREST: code/message) sem mexer no
 * target global. Sem ela o incidente chega como "deu erro", sem dizer QUAL fatia sumiu.
 *
 * Além da causa, ASSINA o erro: `marcaDeFalha` + `motivo` + `fonte`/`pagina`. A assinatura
 * existe para o caller poder tratar a falha ESPERADA de leitura sem, no mesmo gesto, engolir
 * um bug de código (ver `ehFalhaDePagina`).
 */
function falhaDePagina(
  mensagem: string,
  causa: unknown,
  { motivo, fonte, pagina }: { motivo: MotivoFalhaDePagina; fonte: string; pagina: number },
): FalhaDePagina {
  const erro = new Error(mensagem) as FalhaDePagina;
  erro.cause = causa;
  erro.marcaDeFalha = MARCA_FALHA_DE_PAGINA;
  erro.motivo = motivo;
  erro.fonte = fonte;
  erro.pagina = pagina;
  return erro;
}

/**
 * "Esta rejeição é uma falha de LEITURA que o `fetchAllPages` assinou?" — o discriminante que
 * separa o esperado do bug.
 *
 * POR QUE EXISTE. Um caller que precisa preservar um fail-closed DECLARADO (registrar head
 * degradado, limpar a lista, emitir mensagem própria) em vez de deixar a exceção subir escreve
 * um `onRejected` que converte a rejeição em `{ data: null, error }`. Sem discriminar, esse
 * handler engole QUALQUER rejeição — inclusive `TypeError` por quebra do builder — e rotula
 * tudo com o mesmo rótulo de negócio ("vendáveis indisponíveis"). Não é hipotético: quando a
 * paginação chegou à RPC dos engines (#1782), mocks que devolviam Promise crua produziram
 * `supabase.rpc(...).order is not a function` e o handler converteu o TypeError em
 * "vendáveis indisponíveis" — em produção, qualquer regressão de builder faria o mesmo, e o
 * incidente chegaria disfarçado de indisponibilidade de dado.
 *
 * Com o guard: falha assinada segue o fail-closed declarado; o resto SOBE CRU, com a stack e a
 * mensagem verdadeiras. (Achado do challenge gpt-5.6-sol sobre o #1791.)
 */
export function ehFalhaDePagina(erro: unknown): erro is FalhaDePagina {
  if (typeof erro !== 'object' || erro === null) return false;
  // Propriedade PRÓPRIA, não herdada: um `marcaDeFalha` plantado em `Error.prototype` (ou numa
  // classe de erro de terceiro) faria o guard aceitar erro que este helper nunca assinou — e o
  // guard falha ABERTO quando aceita demais, que é o defeito que ele existe para fechar.
  const proprio = (chave: string) => Object.prototype.hasOwnProperty.call(erro, chave);
  if (!proprio('marcaDeFalha') || !proprio('motivo')) return false;
  const candidato = erro as { marcaDeFalha?: unknown; motivo?: unknown };
  if (candidato.marcaDeFalha !== MARCA_FALHA_DE_PAGINA) return false;
  // O `motivo` também é verificado contra a allowlist FECHADA: aceitar um literal desconhecido
  // seria confiar num erro meio-assinado. (Endurecimento pedido pelo Codex gpt-5.6-sol.)
  return candidato.motivo === 'pagina_falhou' || candidato.motivo === 'data_null_sem_error';
}

/**
 * Categoriza o erro pelo SQLSTATE (allowlist), NUNCA pelo texto livre. O `code` do PostgREST
 * é seguro — é de transporte, valor fechado do Postgres. A `message`, não: o PostgREST
 * encaminha o MESSAGE do Postgres, e função/view/RLS avaliada num SELECT pode lançar mensagem
 * com valor de linha (`RAISE EXCEPTION` interpolando ID/CPF; erro de cast reproduzindo o valor
 * inválido). Como o helper é GENÉRICO, categorizar por código dá o sinal de observabilidade
 * — "está falhando por timeout? por RLS?" — sem arriscar PII na telemetria. (Achado do Codex
 * gpt-5.6-sol na revisão do #1550: a garantia "message é metadado sem PII" era falsa.)
 */
function categoriaDoErro(code: string | null, causa: unknown): string {
  if (causa === null) return 'data_null_sem_error';
  if (code === null) return 'desconhecido';
  // `code: ''` não é SQLSTATE: é o postgrest-js convertendo a REJEIÇÃO do fetch (sem resposta
  // HTTP, `status: 0`) em `{ error }`. O `hint` do ramo de abort é string FIXA da lib — compará-lo
  // não expõe texto do Postgres, e ele nunca é enviado. Abort inclui timeout do client e o
  // AbortError do lock de sessão do auth; rede é o resto (offline, DNS, CORS). (Alerta
  // "inadimplentes (all)" de 2026-10-18, que chegou como `desconhecido`.)
  if (code === '') {
    const hint = (causa as { hint?: unknown } | null)?.hint;
    return typeof hint === 'string' && hint.startsWith('Request was aborted')
      ? 'transporte_abortado'
      : 'transporte_rede';
  }
  if (code === '57014') return 'timeout';
  if (code === '42501') return 'rls_ou_permissao';
  if (code === 'P0001') return 'excecao_customizada'; // RAISE do plpgsql — o de maior risco de PII
  // JWT expirado (PGRST303) ou inválido (PGRST301): a aba acorda e dispara as queries antes do
  // refresh do auth. É sessão, não dado — a página lança e o retry do react-query refaz com o
  // token novo. (Alertas 830-832 de 2026-12-09 chegaram como `desconhecido`.)
  if (code === 'PGRST303' || code === 'PGRST301') return 'sessao_expirada';
  if (code.startsWith('08')) return 'conexao';
  if (code.startsWith('53')) return 'recursos'; // out of memory, too many connections
  return 'desconhecido';
}

/**
 * Reporta a página perdida ANTES de lançar. Lançar conserta a mentira do número; sem
 * instrumentar, a falha continua invisível para MEDIÇÃO — e não dá para saber se acontece uma
 * vez por mês ou toda tarde, nem se um caller sofre mais que os outros. Antes do contrato de
 * rejeição isso era impossível por construção: a falha virava lista vazia e ninguém sabia.
 *
 * Só METADADO SEGURO — nunca a `message` crua (pode carregar PII interpolada; ver
 * `categoriaDoErro`). Sai o `code` (transporte, valor fechado), a `categoria` normalizada, e
 * `linhas_lidas_antes_da_falha` (uma CONTAGEM — quantas vieram antes de estourar; o total da
 * tabela é desconhecido, então NÃO é "linhas perdidas"). Sem payload, sem texto livre. O
 * caller que quiser diagnosticar a mensagem ainda a tem via `error.cause` na exceção.
 *
 * ⚠️ AO LER A MÉTRICA: um evento por TENTATIVA, não por incidente — e quantas tentativas cabem
 * num incidente DEPENDE DO CALLER. Dentro do `queryFn` de um `useQuery` a chamada herda o
 * `retry: 2` global (App.tsx), então uma falha única do ponto de vista do usuário emite até 3
 * eventos: é o caso das abas de Intelligence (`IntelligenceManagerialTab`/`StrategicTab`).
 * Numa chamada imperativa FORA do react-query não há retentativa nenhuma e 1 evento = 1
 * incidente: é o caso de `useCrossSellEngine`, `useBundleEngine`, `useFarmerScoring`,
 * `useTacticalPlan` e `useFarmerTacticalPlan` — hoje a MAIORIA dos sítios de chamada.
 * Dividir a contagem por 3 uniformemente subestima a frequência real justamente nesses
 * caminhos money-path (product_costs, farmer_client_scores, sales_orders). Confira o caller
 * antes de aplicar qualquer divisor — ou agregue por sessão, que independe disso.
 * Contar tentativas é o que se pode afirmar aqui dentro: o helper não sabe se está numa
 * retentativa (nem deveria — inferir isso seria estado escondido no lugar errado).
 * (A generalização anterior, "os callers em react-query herdam `retry: 2`", era falsa para a
 * maioria deles. Achado do challenge gpt-5.6-sol sobre o #1550, comentado no #1560 tarde demais.)
 */
function relatarPaginaPerdida(fonte: string, pagina: number, lidasAntes: number, causa: unknown): void {
  const pg = causa as { code?: unknown } | null;
  const code = typeof pg?.code === 'string' ? pg.code : null;
  const categoria = categoriaDoErro(code, causa);
  const contexto = { fonte, pagina, linhas_lidas_antes_da_falha: lidasAntes, codigo: code, categoria };
  // Falha do AMBIENTE do cliente (rede caiu, fetch abortado, JWT vencido ao acordar a aba) não é
  // defeito do app: o iOS mata todo fetch em voo ao bloquear a tela, e a exceção virava issue do
  // Error Tracking → e-mail "Erro no app" (alerta 838, 2026-12-10: `cobranca_fila (oben)`,
  // `transporte_rede`, 44/49 eventos da semana em iOS Safari; o retry recuperou). Continua MEDIDA
  // — mesmo contexto, evento comum —, só não vira alerta. A página segue LANÇANDO igual (o
  // contrato fail-closed do caller não muda). Servidor (timeout, RLS, RAISE, desconhecido) segue
  // como exceção.
  if (CATEGORIAS_DE_AMBIENTE.has(categoria)) {
    track('postgrest.pagina_perdida_ambiente', contexto);
    return;
  }
  captureException(new Error(`fetchAllPages(${fonte}): página ${pagina} perdida`), contexto);
}

/** Categorias que descrevem o ambiente do cliente, não o servidor nem o dado. Allowlist FECHADA. */
const CATEGORIAS_DE_AMBIENTE: ReadonlySet<string> = new Set([
  'transporte_rede',
  'transporte_abortado',
  'sessao_expirada',
]);
