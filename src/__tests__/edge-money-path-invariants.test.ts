import { describe, it, expect } from 'vitest';
import { readdirSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { maiorBlocoDescartado, removerComentarios } from '@/lib/gates/limpeza-fonte';
import { vereditoFronteira } from '@/lib/gates/retorno-consumido';

// repo root: src/__tests__ → src → repo (2 níveis).
const CWD = resolve(__dirname, '../..');
const read = (rel: string) => readFileSync(resolve(CWD, rel), 'utf8');
const count = (hay: string, needle: string) => hay.split(needle).length - 1;

// Remove comentários antes de um assert NEGATIVO sobre a fonte. Obrigatório, não higiene: a prosa
// que EXPLICA por que algo é proibido cita o proibido, então `not.toContain` sobre o texto cru
// reprova código íntegro (§"O ALVO mente"/#1472/#1488 do money-path.md). O `(?<!:)` preserva
// `https://` — sem ele um `://` viraria início de comentário e cortaria o resto da linha.
// O stripper é COMPARTILHADO (`@/lib/gates/limpeza-fonte`) e entende string/template/regex:
// a cópia local aqui limpava bloco com regex, e um `/*` dentro de string pareava com o `*/`
// seguinte apagando o miolo do arquivo ANTES de o fiscal olhar (classe medida em 2026-08-20).

// ── Guard de invariante money-path dos EDGES (Deno, fora do typecheck/vitest do src) ──
// Por que TEXTUAL: edge function roda no Lovable Cloud; o deploy via chat pode REVERTER um
// fix mergeado e COMMITAR a reversão na `main` como "Changes" (mordido 2026-06-26: o fallback
// do analyze #1077 voltou a override no deploy; re-aplicado #1080 — ver docs/agent/deploy.md).
// Este teste roda no CI (`validate`) e FALHA se o invariante sumir da `main` → a reversão do
// bot fica visível em vez de mascarada. NÃO substitui a canária de comportamento, só a fonte.

const ANALYZE = 'supabase/functions/analyze-unified-order/index.ts';
// O miolo da edge (prompt, IA, resgate, resposta) mora no núcleo compartilhado desde a F1.3 do agente de pedido.
const EXTRACAO = 'supabase/functions/_shared/extracao-pedido.ts';
const AUDIT = 'supabase/functions/algorithm-a-audit/index.ts';

// Recortes do edge de vendas para vigiar o WIRING da criação de PV (e não só a presença de tokens):
// o corpo do `case "criar_pedido"` (até o próximo `case` na mesma indentação) e a função de derivação
// de identidade. Textual pelo mesmo motivo do resto do arquivo: o edge roda no Lovable Cloud, fora do
// typecheck/vitest, e o deploy pelo chat pode reverter o fix e commitar a reversão na `main`.
function blocoCriarPedido(s: string): string {
  const i = s.indexOf('case "criar_pedido": {');
  if (i < 0) throw new Error('case "criar_pedido" não encontrado no edge');
  const resto = s.slice(i);
  const fim = resto.search(/\n {6}case "/);
  return fim < 0 ? resto : resto.slice(0, fim);
}

function blocoDeriveIdentity(s: string): string {
  const i = s.indexOf('async function deriveOmieAccountIdentity(');
  if (i < 0) throw new Error('deriveOmieAccountIdentity não encontrada no edge');
  const resto = s.slice(i);
  const fim = resto.search(/\n\}\n/);
  return fim < 0 ? resto : resto.slice(0, fim + 2);
}

// Variante que casa o bloco MIRROR por NOME (`// MIRROR-START <label>`), para arquivos com >1 bloco
// (o edge omie-vendas-sync tem account-coherence E derive-account-identity).
function mirrorBlockNamed(s: string, label: string): string {
  const re = new RegExp(`// MIRROR-START ${label}[^\\n]*\\n([\\s\\S]*?)\\n[^\\n]*// MIRROR-END`);
  const m = s.match(re);
  if (!m) throw new Error(`bloco // MIRROR-START ${label}.../END não encontrado`);
  return m[1]
    .replace(/\bexport\s+/g, '')
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l.length > 0 && !l.startsWith('//'))
    .join('\n');
}

// A IA NÃO PRECIFICA (2026-09-30). Até a v1.3 a edge enriquecia products/suggestions com o "último
// praticado" (order_items cru + ListarPedidos do Omie + merge espelhado de src/) e o carrinho aplicava
// esse `unit_price` VERBATIM — um 2º decisor de preço, divergente do `precoPartida` (medido em prod:
// até 2.571 pares em que a edge mandava a TABELA onde o manual aplicaria o praticado ≤180d; 16.840 em
// que mandava praticado velho onde o manual aplicaria a tabela). Agora a edge só IDENTIFICA, a resposta
// sai por lista fechada (`montarRespostaAnalise`) e o item nasce pela MESMA `nascerItemProduto` da lista.
// Estes pins são TEXTUAIS porque a edge roda no Lovable Cloud (fora do vitest), e o deploy pelo chat já
// reverteu esta edge 1× (08431871); a canária {canary:true} fecha o ciclo provando o bundle SERVIDO.
const SAIDA_IA = 'supabase/functions/_shared/extracao-pedido-saida-ia.ts';
const TIPOS_IA_FRONT = 'src/components/unifiedAI/types.ts';
const USE_UNIFIED_ORDER = 'src/hooks/useUnifiedOrder.ts';
const USE_CART = 'src/hooks/unifiedOrder/useCart.ts';

// Campos declarados numa `export interface X { … }` (1º nível do bloco).
function camposDaInterface(fonte: string, nome: string): string[] {
  const m = fonte.match(new RegExp(`export interface ${nome} \\{([\\s\\S]*?)\\n\\}`));
  if (!m) throw new Error(`interface ${nome} não encontrada`);
  return [...m[1].matchAll(/^\s{2}(\w+)\??:/gm)].map((x) => x[1]).sort();
}
// Strings de um `export const X = [ … ] as const`.
function camposDaLista(fonte: string, nome: string): string[] {
  const m = fonte.match(new RegExp(`export const ${nome} = \\[([\\s\\S]*?)\\] as const`));
  if (!m) throw new Error(`lista ${nome} não encontrada`);
  return [...m[1].matchAll(/"(\w+)"/g)].map((x) => x[1]).sort();
}

describe('guardrail money-path: analyze-unified-order NÃO precifica (a IA só identifica)', () => {
  const src = read(EXTRACAO);
  const codigo = removerComentarios(src);
  const handler = removerComentarios(read(ANALYZE));
  const saida = read(SAIDA_IA);

  it('sentinela: leu os arquivos reais (edge + núcleo + fronteira de saída)', () => {
    expect(handler, 'a edge deixou de chamar o núcleo — os pins abaixo mediriam código órfão').toMatch(/await extrairPedido\(/);
    expect(src).toContain('montarRespostaAnalise');
    expect(saida).toContain('export function montarRespostaAnalise');
  });

  it('a edge não PRODUZ, LÊ nem BUSCA preço: sem unit_price, merge, priceMap nem ListarPedidos no código', () => {
    // Medido SEM comentários: a prosa que explica a remoção cita esses nomes de propósito.
    for (const proibido of ['unit_price', 'mergeCustomerPrices', 'priceMap', 'ListarPedidos', 'localPrices']) {
      expect(codigo, `REGRESSÃO: \`${proibido}\` voltou ao código da analyze-unified-order — a edge volta a ser um 2º decisor de preço`).not.toContain(proibido);
      expect(handler, `REGRESSÃO: \`${proibido}\` voltou ao handler da analyze-unified-order`).not.toContain(proibido);
    }
  });

  it('o prompt não dá preço ao modelo: a lista de produtos não tem `Preço:` (o LLM ecoava a TABELA)', () => {
    expect(codigo, 'a linha de produto do prompt voltou a levar `Preço:`').not.toMatch(/Preço:\$\{/);
  });

  it('a resposta do fluxo real CONSOME a fronteira de saída (não basta definir/importar)', () => {
    expect(vereditoFronteira(codigo, 'montarRespostaAnalise')).toBe('ok');
    expect(codigo, 'o núcleo não devolve o retorno da fronteira').toMatch(
      /const corpoResposta = montarRespostaAnalise\(\{[\s\S]*?\}\);\s*return \{ ok: true, resposta: corpoResposta \}/,
    );
    // O 2º caminho é o da política `agente` (F1.4), com a fronteira dela: `montarRespostaAgente`, lista fechada sem
    // empresa nem preço. Um 3º caminho tem de nascer com a sua.
    expect(vereditoFronteira(codigo, 'montarRespostaAgente')).toBe('ok');
    expect(codigo, 'a política agente não devolve o retorno da fronteira dela').toMatch(
      /if \(agente\) \{\s*const respostaAgente = montarRespostaAgente\([\s\S]*?\}\);\s*return \{ ok: true, resposta: respostaAgente \}/,
    );
    expect(codigo.match(/ok: true,/g), 'nasceu mais um caminho de sucesso — ele também tem de sair por uma fronteira').toHaveLength(2);
    // A outra metade do elo: o handler serve o que o núcleo devolveu, sem remontar.
    expect(handler, 'a Response do fluxo real não serializa o retorno do núcleo').toMatch(
      /const resultado = await extrairPedido\([\s\S]*?"tela",\s*\);\s*return new Response\(JSON\.stringify\(resultado\.ok \? resultado\.resposta : resultado\.corpo\)/,
    );
  });

  it('nenhum JSON de resposta monta `products:` À MÃO com conteúdo (só pela fronteira) — um literal cru reabriria o preço', () => {
    // `products: []` é legítimo: a resposta 400 de "nenhuma foto legível" não tem item, logo não tem preço.
    // O `\s*` vai DENTRO do lookahead: fora dele o backtracking encolhe o espaço e `products: []` casa.
    // As duas formas de montar corpo: `JSON.stringify({…})` no handler e `falhaDaExtracao("motivo", status, {…})` no núcleo.
    const CRU = /(?:JSON\.stringify\(|\bfalhaDaExtracao\("\w+", [\w.]+, )\{[^)]*\bproducts\s*:(?!\s*\[\s*\])/;
    expect(codigo).not.toMatch(CRU);
    expect(handler).not.toMatch(CRU);
    // CALIBRAÇÃO: a forma velha da resposta do fluxo real CASA, e a vazia legítima não.
    expect('return new Response(JSON.stringify({\n      products: validProducts,\n').toMatch(CRU);
    expect('return new Response(JSON.stringify({\n          products: [], services: [],').not.toMatch(CRU);
    expect('return falhaDaExtracao("saida_invalida", 422, {\n      products: validProducts,\n').toMatch(CRU);
    expect('return falhaDaExtracao("saida_invalida", 422, {\n      products: [], services: [],').not.toMatch(CRU);
  });

  it('CONTRATO edge×front: as listas fechadas de saída batem campo a campo com os tipos que o front lê', () => {
    // Nos dois sentidos: o front ganhar `unit_price` de volta (ou qualquer campo) sem a edge mandá-lo
    // fica vermelho aqui — e a lista da edge ganhar um campo que o front não declara também.
    const front = read(TIPOS_IA_FRONT);
    expect(camposDaLista(saida, 'CAMPOS_SAIDA_PRODUTO')).toEqual(camposDaInterface(front, 'AIProduct'));
    expect(camposDaLista(saida, 'CAMPOS_SAIDA_SERVICO')).toEqual(camposDaInterface(front, 'AIService'));
    expect(camposDaLista(saida, 'CAMPOS_SAIDA_SUGESTAO')).toEqual(camposDaInterface(front, 'AISuggestion'));
    for (const nome of ['AIProduct', 'AISuggestion']) {
      expect(camposDaInterface(front, nome), `o tipo ${nome} do front voltou a ter preço`).not.toContain('unit_price');
    }
  });

  it('o item da IA NASCE pela MESMA função da lista do catálogo (um decisor de preço só)', () => {
    const uuo = removerComentarios(read(USE_UNIFIED_ORDER));
    const bloco = uuo.match(/const handleUnifiedAIResult = useCallback\(([\s\S]*?)\n {2}\}, \[/)?.[1] ?? '';
    expect(bloco, 'âncora: não achei o handleUnifiedAIResult').not.toBe('');
    expect(bloco, 'o handler voltou a ler um preço da IA').not.toMatch(/unit_price|aiPrice|usouTabela/);
    expect(vereditoFronteira(bloco, 'nascerItemProduto')).toBe('ok');
    expect(vereditoFronteira(removerComentarios(read(USE_CART)), 'nascerItemProduto')).toBe('ok');
  });

  it('NÃO lê sales_price_history (a sph poluída pelo writer legado)', () => {
    expect(src).not.toContain('from("sales_price_history")');
    expect(src).not.toContain("from('sales_price_history')");
  });
});

// ── Sanitizador do `.or()` do PostgREST: TODO espelho é IDÊNTICO à fonte (classe B1) ──
// `sanitizeForPostgrestOr`/`isSearchablePostgrestTerm` moram em src/lib/postgrest.ts, mas quem não resolve
// `@/` — as edges Deno e o tool MCP que o @lovable.dev/mcp-js bundla para Deno — carrega CÓPIA. O B1 da
// varredura semgrep de 2026-09-27 foi a deriva de UMA cópia: o #1051 pôs o `*` (alias de `%` em like/ilike)
// só na fonte, e a analyze-unified-order seguiu montando `name.ilike.%***%` = match-all em `profiles`.
// Paridade de um espelho só não fecha a classe: a cópia seguinte nasce fora dela. Por isso a DESCOBERTA —
// todo literal de regex com os dois curingas do LIKE na mesma classe (`%` e `_`), em código de src/ ou de
// edge, é a fonte ou mora num bloco `postgrest-or`, e todo bloco desses é comparado com o da fonte. O
// bundle GERADO perde os comentários no esbuild (os marcadores somem): ali se confere o literal da regex,
// que pega o bundle velho (a fonte mudou e ninguém regenerou). Prefixo ASCII `B1-*` nas mensagens: é por
// ele que a falsificação casa o vermelho do assert certo, e não um exit≠0 qualquer.
describe('guardrail (classe B1): sanitizador .or() do PostgREST — todo espelho IDÊNTICO a src/lib/postgrest.ts', () => {
  const FONTE = 'src/lib/postgrest.ts';
  const MCP_TOOL = 'src/lib/mcp/tools/search-customers.ts';
  const MCP_BUNDLE = 'supabase/functions/mcp/index.ts';
  const BANNER_GERADO = '// AUTO-GENERATED by @lovable.dev/mcp-js';
  // Literal de regex cuja classe tem `%` E `_`, com grupo e quantificador opcionais (`/([%_])+/g`).
  // Calibrada na varredura de 2026-09-27 (6 ocorrências): casa o site pré-fix (`/[%_,()\\"]/g`), os
  // espelhos em dia e os 2 helpers da fonte; não casa o `pattern.replace(/%/g, "")` do disparo-gate
  // (pattern de config) nem `replace('_', ' ')` de rótulo. LIMITE declarado: alternância (`/%|_/`),
  // `new RegExp(…)`, escape hex e `.replace` separado por curinga escapam — o Codex procurou essas formas
  // por AST no mesmo dia e não achou nenhuma; a cobertura futura é a da FORMA de classe, a que se copia.
  const CURINGA_LIKE = /\/\(?\[(?=[^\]\n]*%)(?=[^\]\n]*_)[^\]\n]*\]\)?[+*?]?\/[dgimsuyv]*/g;
  // Rótulo EXATO nas duas pontas: `postgrest-or-v2` não abre, e `MIRROR-END <outro>` não fecha (o bloco
  // fica aberto até o fim e reprova como "sem MIRROR-END").
  const INICIO = /^\s*\/\/ MIRROR-START postgrest-or(?=\s|$)/;
  const FIM = /^\s*\/\/ MIRROR-END(?: postgrest-or)?\s*$/;
  // O gate do termo degenerado COM o retorno antecipado: trocar o `return` por um log deixava o `if` de pé
  // e a consulta ampla passava (Codex, B1). Serve ao tool e ao bundle gerado dele.
  const GATE_MCP = /if\s*\(\s*!isSearchablePostgrestTerm\(query\)\s*\)\s*(?:\{[^}]*)?\breturn\b/;

  type Bloco = { inicio: number; fim: number | null; corpo: string };
  // Blocos `postgrest-or` do texto CRU (os marcadores são comentário), com linhas 1-based e o corpo
  // normalizado como no `mirrorBlockNamed`: sem `export`, sem linha `//`, sem espaço de borda.
  const blocos = (cru: string): Bloco[] => {
    const linhas = cru.split('\n');
    const achados: Bloco[] = [];
    for (let i = 0; i < linhas.length; i++) {
      if (!INICIO.test(linhas[i])) continue;
      let j = i + 1;
      while (j < linhas.length && !FIM.test(linhas[j])) j++;
      const corpo = linhas
        .slice(i + 1, j)
        .join('\n')
        .replace(/\bexport\s+/g, '')
        .split('\n')
        .map((l) => l.trim())
        .filter((l) => l.length > 0 && !l.startsWith('//'))
        .join('\n');
      achados.push({ inicio: i + 1, fim: j < linhas.length ? j + 1 : null, corpo });
      i = j;
    }
    return achados;
  };
  // Linha (1-based) de cada literal de curinga no código SEM comentário: prosa que cita a regex não é
  // cópia executável, e o stripper compartilhado preserva a contagem de linhas.
  const hits = (cru: string) =>
    removerComentarios(cru)
      .split('\n')
      .flatMap((l, i) => [...l.matchAll(CURINGA_LIKE)].map((m) => ({ linha: i + 1, literal: m[0] })));
  // Código onde um espelho pode nascer: src/ e as edges, menos teste (vitest e Deno) e a própria fonte.
  // Toda extensão de JS/TS, não só `.ts`/`.tsx`: um `.js` com a cópia passava (Codex, B1).
  const CODIGO = /\.(?:[cm]?[jt]s|[jt]sx)$/;
  const TESTE = /(?:\.test|\.spec|_test)\.(?:[cm]?[jt]s|[jt]sx)$/;
  const listar = (dir: string): string[] =>
    readdirSync(resolve(CWD, dir), { withFileTypes: true }).flatMap((e) => {
      const rel = `${dir}/${e.name}`;
      if (e.isDirectory()) return e.name === 'node_modules' || e.name === '__tests__' ? [] : listar(rel);
      return CODIGO.test(e.name) && !TESTE.test(e.name) ? [rel] : [];
    });

  const fonte = read(FONTE);
  const [blocoFonte] = blocos(fonte);
  const codigos = ['src', 'supabase/functions']
    .flatMap(listar)
    .filter((f) => f !== FONTE)
    .map((f) => ({ f, cru: read(f) }));
  const comCuringa = codigos.filter(({ cru }) => cru.match(CURINGA_LIKE) !== null);
  const escritos = comCuringa.filter(({ cru }) => !cru.startsWith(BANNER_GERADO));
  const gerados = comCuringa.filter(({ cru }) => cru.startsWith(BANNER_GERADO));
  const espelhos = codigos.filter(({ cru }) => cru.includes('// MIRROR-START postgrest-or') && blocos(cru).length > 0);

  it('B1-SENTINELA: a fonte tem UM bloco fechado com os 2 helpers, o walker anda e os espelhos conhecidos aparecem', () => {
    expect(blocos(fonte), 'B1-SENTINELA: a fonte deve ter exatamente 1 bloco postgrest-or').toHaveLength(1);
    expect(blocoFonte.fim, 'B1-SENTINELA: bloco da fonte sem MIRROR-END').not.toBeNull();
    expect(blocoFonte.corpo).toContain('function sanitizeForPostgrestOr(input: string): string {');
    expect(blocoFonte.corpo).toContain('function isSearchablePostgrestTerm(term: string): boolean {');
    expect(blocoFonte.corpo.match(CURINGA_LIKE), 'B1-SENTINELA: a assinatura não casa a regex da fonte').toHaveLength(1);
    expect(codigos.length, 'B1-SENTINELA: o walker não andou').toBeGreaterThan(1000);
    expect(espelhos.map((e) => e.f)).toEqual(expect.arrayContaining([EXTRACAO, MCP_TOOL]));
    expect(gerados.map((e) => e.f)).toEqual(expect.arrayContaining([MCP_BUNDLE]));
    // Herda o alarme de sobre-limpeza (limpeza-fonte.test.ts, teto 150): stripper que come código lê a
    // cópia como comentário, e a DESCOBERTA fica verde por cegueira.
    const comidos = comCuringa.filter(({ cru }) => maiorBlocoDescartado(cru) > 150).map(({ f }) => f);
    expect(comidos, 'B1-SENTINELA: o stripper descartou bloco grande demais para ser comentário').toEqual([]);
  });

  it('B1-DESCOBERTA: todo literal de curinga fora da fonte mora num bloco postgrest-or (a cópia nova nasce vigiada)', () => {
    const fora = escritos.flatMap(({ f, cru }) => {
      const dentro = blocos(cru);
      return hits(cru)
        .filter(({ linha }) => !dentro.some((b) => b.fim !== null && linha > b.inicio && linha < b.fim))
        .map(({ linha, literal }) => `${f}:${linha} ${literal}`);
    });
    expect(
      fora,
      'B1-DESCOBERTA: sanitizador de curinga fora de bloco postgrest-or. Em src/, importe de @/lib/postgrest; em ' +
        'edge/MCP (sem `@/`), espelhe o bloco da fonte, que é o que o B1-PARIDADE compara. Helper da fonte ainda ' +
        'sem bloco (ex.: sanitizeIlikeTerm) → crie o bloco lá primeiro.',
    ).toEqual([]);
  });

  it.each(espelhos.map(({ f }) => f))('B1-PARIDADE: o bloco postgrest-or de %s é IDÊNTICO ao da fonte', (f) => {
    for (const b of blocos(read(f))) {
      expect(b.fim, `B1-PARIDADE: bloco sem MIRROR-END em ${f}:${b.inicio}`).not.toBeNull();
      expect(b.corpo, `B1-PARIDADE: ${f} divergiu de src/lib/postgrest.ts (a deriva do #1051)`).toBe(blocoFonte.corpo);
    }
  });

  it('B1-BUNDLE: o bundle gerado da mcp carrega a MESMA regex da fonte e o gate (pega o bundle velho)', () => {
    const [regex] = blocoFonte.corpo.match(CURINGA_LIKE) ?? [];
    const bundle = removerComentarios(read(MCP_BUNDLE));
    expect(hits(read(MCP_BUNDLE)).length, 'B1-BUNDLE: o bundle da mcp não tem mais o sanitizador').toBeGreaterThan(0);
    // A regex certa não basta: sem o `if`, o bundle monta `name.ilike.%%,document.ilike.%%,…` (Codex, B1).
    const gate = bundle.search(GATE_MCP);
    expect(gate, 'B1-BUNDLE: o bundle perdeu o gate do termo degenerado (com retorno antecipado)').toBeGreaterThan(-1);
    expect(gate, 'B1-BUNDLE: no bundle o gate vem DEPOIS da consulta').toBeLessThan(bundle.indexOf('.or(predicado)'));
    const velhos = gerados.flatMap(({ f, cru }) =>
      hits(cru)
        .filter(({ literal }) => literal !== regex)
        .map(({ linha, literal }) => `${f}:${linha} ${literal}`),
    );
    expect(
      velhos,
      'B1-BUNDLE: bundle gerado com regex diferente da fonte — regenere-o (o plugin do @lovable.dev/mcp-js roda no ' +
        'configResolved do Vite) e commite junto da fonte',
    ).toEqual([]);
  });

  it('B1-GATE-EDGE: a analyze-unified-order gateia o termo DEGENERADO antes de todo .or() com termo do texto', () => {
    const codigo = removerComentarios(read(EXTRACAO));
    expect(
      removerComentarios(read(ANALYZE)).match(/\.or\s*\(/g),
      'B1-GATE-EDGE: nasceu um .or( no handler — a busca por termo mora no núcleo, com o gate',
    ).toBeNull();
    // PR 3.3: a busca de clientes por termo do texto passou a rodar em paralelo (mapearComTeto) e
    // TODOS os termos entram (o `.slice(0, 5)` saiu). O gate do termo degenerado continua no MESMO
    // ponto: a lista que alimenta a consulta é a filtrada.
    expect(codigo, 'B1-GATE-EDGE: busca de clientes sem o gate — `***` traz 20 perfis arbitrários').toMatch(
      /mapearComTeto\(\s*nameTerms\.filter\(isSearchablePostgrestTerm\)/,
    );
    // A busca de PRODUTOS saiu do banco (PR 3.3): ranqueia o catálogo inteiro em memória
    // (extracao-pedido-busca-candidatos.ts), sem predicado PostgREST montado com o termo — nada a gatear ali.
    expect(codigo, 'B1-GATE-EDGE: a busca de produtos voltou a ser .or() por termo').not.toMatch(/searchTerms/);
    expect(codigo, 'B1-GATE-EDGE: sentinela — a busca em memória sumiu').toMatch(/buscarCandidatosPorTexto\(/);
    // Censo: 1 `.or(` com veredito (perfis), via `ilikeOr`, gateado acima. Contagem tolerante a espaço:
    // `.or( ilikeOr(` escapava da grafia exata (Codex, B1). Um 2º `.or(`, de qualquer forma, reprova até
    // alguém decidir se o termo dele precisa do gate.
    expect(
      codigo.match(/\.or\s*\(/g)?.length ?? 0,
      'B1-GATE-EDGE: mudou o censo de .or( — gateie o termo novo com isSearchablePostgrestTerm e atualize',
    ).toBe(1);
    expect(
      codigo.match(/\.or\s*\(\s*ilikeOr\s*\(/g)?.length ?? 0,
      'B1-GATE-EDGE: .or( que não passa pelo ilikeOr — predicado montado sem o sanitizador',
    ).toBe(1);
    // O `ilikeOr` da edge fica FORA do bloco (a assinatura `(term, ...cols)` difere da de src), então o elo
    // com o sanitizador é conferido aqui: `const safe = term` passava a paridade inteira (Codex, B1).
    const corpoIlikeOr = codigo.match(/function ilikeOr\([^)]*\)[^{]*\{([\s\S]*?)\n\}/)?.[1] ?? '';
    expect(corpoIlikeOr, 'B1-GATE-EDGE: sentinela — o ilikeOr da edge sumiu').not.toBe('');
    expect(corpoIlikeOr, 'B1-GATE-EDGE: o ilikeOr da edge não interpola o termo SANITIZADO').toMatch(
      /const (\w+) = sanitizeForPostgrestOr\(term\);[\s\S]*\$\{\1\}/,
    );
    expect(corpoIlikeOr, 'B1-GATE-EDGE: o ilikeOr da edge interpola o termo CRU').not.toMatch(/\$\{term\}/);
  });

  it('B1-GATE-MCP: o tool search_customers gateia o termo degenerado, com retorno, ANTES do .or()', () => {
    const codigo = removerComentarios(read(MCP_TOOL));
    const gate = codigo.search(GATE_MCP);
    const consulta = codigo.indexOf('.or(predicado)');
    expect(consulta, 'B1-GATE-MCP: sentinela — o .or(predicado) sumiu').toBeGreaterThan(-1);
    expect(gate, 'B1-GATE-MCP: sem o gate do termo degenerado (com retorno antecipado)').toBeGreaterThan(-1);
    expect(gate, 'B1-GATE-MCP: o gate vem DEPOIS da consulta').toBeLessThan(consulta);
  });
});

// ── Prompt caching: vigia o WIRING, não só o módulo ──
// `prompt-sistema_test.ts` (Deno) prova o MÓDULO — e continuaria VERDE se um deploy do Lovable
// revertesse o index.ts para o `system: systemPrompt` de string única: o módulo ficaria íntegro,
// porém ÓRFÃO, e o cache voltaria a 100% miss sem nenhum sinal. Foi assim que o #1445→#1478
// apagou o wiring de uma edge 4h depois do merge. Só assert POSITIVO aqui: `not.toMatch` sobre
// fonte com comentários removidos viraria tautologia verde (§"O ALVO mente" do money-path.md).
describe('guardrail money-path: analyze-unified-order mantém o prompt caching LIGADO', () => {
  const src = read(EXTRACAO);
  const codigo = removerComentarios(src);
  const modulo = read('supabase/functions/_shared/extracao-pedido-prompt-sistema.ts');

  it('sentinela: leu o edge real e o módulo de montagem do prompt', () => {
    expect(src).toContain('extracao-pedido-prompt-sistema.ts');
    expect(modulo).toMatch(/export function montarSystemBlocks/);
  });

  it('o edge USA o montador: importa E chama (≥2 menções)', () => {
    expect(codigo, 'edge não importa mais de prompt-sistema.ts').toMatch(/from "\.\/extracao-pedido-prompt-sistema\.ts"/);
    expect(
      codigo,
      'REGRESSÃO: edge não chama mais montarSystemBlocks — voltou ao prompt de string única?',
      // `(?:!!)?` porque o call-site normaliza: `searchCustomer` chega do corpo da
      // requisição como a STRING do termo de busca, e o `!!` é o que torna honesto o
      // parâmetro declarado `boolean` (bytes do prompt cacheado pinados em
      // prompt-sistema_test.ts). As duas grafias passam; `!searchCustomer` NÃO —
      // uma negação simples INVERTERIA a variante do prompt, que é defeito, não estilo.
    ).toMatch(/montarSystemBlocks\(\s*(?:!!)?searchCustomer/);
    expect(
      count(codigo, 'montarSystemBlocks'),
      'montarSystemBlocks deve ser IMPORTADO e CHAMADO (≥2 menções)',
    ).toBeGreaterThanOrEqual(2);
  });

  it('o parâmetro `system` recebe os blocos do montador (sem isso não há breakpoint de cache)', () => {
    expect(
      codigo,
      'system voltou a receber uma string única — o prefixo volta a começar pelo catálogo e todo cache é miss',
    ).toMatch(/system:\s*blocosSistema\b/);
  });

  // Scanner Lovable, lote 7 (v1.11): o system é SÓ o bloco estável e os dados (catálogo, cadastro,
  // candidatos) são o 1º texto da MENSAGEM. A prova do corpo enviado é o teste que EXECUTA o handler
  // (`analyze-unified-order/index_test.ts`); aqui fica o wiring, que aquele teste não vê num revert
  // do Lovable que troque também o teste.
  it('o system NÃO recebe os dados: o montador só leva a variante, e os dados abrem a mensagem', () => {
    expect(codigo, 'montarSystemBlocks voltou a receber os dados do request').toMatch(
      /montarSystemBlocks\(\s*!!searchCustomer\s*\)/,
    );
    expect(modulo, 'montarSystemBlocks voltou a aceitar os dados').toMatch(
      /export function montarSystemBlocks\(searchCustomer: boolean\): \[BlocoTextoSistema\]/,
    );
    expect(codigo, 'os dados deixaram de ser o 1º bloco da mensagem').toMatch(
      /conteudoUsuario: BlocoConteudo\[\] = \[\{ type: "text", text: textoDosDados \}\]/,
    );
  });

  it('o cache_control ephemeral segue no bloco ESTÁVEL (a decisão do #1608 era não ter nenhum)', () => {
    expect(modulo, 'sumiu o cache_control — voltou ao estado do #1608, sem cache algum').toMatch(
      /text: montarBlocoEstavel\(searchCustomer\),\s*\n\s*cache_control: \{ type: "ephemeral" \}/,
    );
  });

  it('a instrumentação de hit rate está viva (o número é a PROVA, não a suposição)', () => {
    expect(
      codigo,
      'sumiu a leitura do usage de cache — o hit rate voltaria a ser suposição (crítica do Codex no #1608)',
    ).toMatch(/resumirUsoCache\(\s*resposta\.usage\s*\)/);
    expect(codigo, 'os contadores de cache não chegam mais ao log').toMatch(
      /escrita=\$\{numero\(usoCache\.escrita\)\}/,
    );
  });

  it('o detector do #1608 (paga escrita e NUNCA lê) segue ligado', () => {
    // Um alerta só de "escrita=0 E leitura=0" NÃO pega o desastre do #1608: prefixo que muda a
    // cada request gera escrita>0/leitura=0 SEMPRE. Achado do challenge Codex nesta entrega.
    expect(
      codigo,
      'sumiu o acumulador por variante — uma chamada isolada não distingue cold miss de miss permanente',
    ).toMatch(/acumularUsoCache\(/);
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/acumularUsoCache\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `acumularUsoCache(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(codigo, 'acumularUsoCache'),
      'REGRESSÃO: o acumulador é calculado e DESCARTADO — o alerta de escrita-sem-leitura nunca dispara',
    ).toBe('ok');
    expect(codigo, 'sumiu o alerta de escrita paga sem nenhuma leitura').toMatch(
      /pagaEscritaSemNuncaLer\(\s*acc\s*\)/,
    );
  });
});

describe('guardrail money-path: algorithm-a-audit (margem)', () => {
  const src = read(AUDIT);

  it('sentinela: leu o arquivo real do edge', () => {
    expect(src).toContain('bestPriceMap');
    expect(src).toContain('margin_audit_log');
  });

  it('bestPriceMap (potencial) só de pedidos praticados: filtra excludedOrderIds', () => {
    expect(
      src,
      'o filtro de praticados sumiu do bestPriceMap — orçamento de preço absurdo voltaria a inflar margin_potential',
    ).toContain('if (excludedOrderIds.has(sp.sales_order_id)) return;');
  });

  it('margem real só de pedidos praticados: filtra excludedOrderIds no agrupamento', () => {
    expect(
      src,
      'o filtro de praticados sumiu do recentOrders — orçamento absurdo voltaria a inflar margin_real',
    ).toContain('if (excludedOrderIds.has(oi.sales_order_id)) return;');
  });

  it('excludedOrderIds compõe as DUAS metades do complemento (apagados + não-venda)', () => {
    // Revisão Codex (#2770): o gate AST prende as duas LEITURAS, não que os resultados entrem no Set —
    // descartar `...naoPraticados.map(...)` deixava gate e guardrails verdes com rascunho/pendente de volta.
    // (E os dois asserts acima casam o ENUNCIADO inteiro: `if (false && excludedOrderIds.has(…))` não passa.)
    const m = src.match(/const excludedOrderIds = new Set<string>\(\[([\s\S]*?)\]\);/);
    expect(m, 'a construção de excludedOrderIds mudou de forma — reveja este guardrail').not.toBeNull();
    const corpo = (m?.[1] ?? '').replace(/\/\/.*$/gm, '');
    expect(corpo, 'a metade NÃO-VENDA saiu do Set — rascunho/pendente/orçamento voltariam ao potencial').toContain(
      '...naoPraticados.map((o) => o.id)',
    );
    expect(corpo, 'a metade APAGADA saiu do Set — pedido apagado voltaria ao potencial').toContain(
      '...deletedOrders.map((o) => o.id)',
    );
  });

  it('bestPriceMap lê order_items (não a sph poluída)', () => {
    // A âncora mudou de FORMA (não de intenção) na erradicação da paginação artesanal
    // (continuação do #1581): o helper LOCAL `fetchAllPaginated(supabase, 'order_items', '...')`
    // — que fazia `?? []` e paginava sem `.order()` — foi trocado pelo `fetchAll` de
    // `_shared/paginate.ts`, então a assinatura posicional que este assert casava deixou de
    // existir. O invariante money-path é o MESMO e segue valendo: a fonte do bestPriceMap é
    // `order_items` (preço PRATICADO), nunca `sales_price_history` (poluída pelo writer legado,
    // com duplicatas divergentes que inflavam o MAX). Ancorado em `.from(...)` + `.select(...)`,
    // que é a forma atual, MAIS a negativa explícita da fonte proibida — a negativa é a metade
    // que de fato protege, e ela não existia antes.
    expect(src).toContain("from('order_items')");
    expect(src).toContain("select('product_id, unit_price, sales_order_id')");
    // A negativa roda sobre o CÓDIGO, não sobre o arquivo cru: o comentário logo acima do
    // bestPriceMap explica "de order_items PRATICADOS — NÃO sales_price_history (poluída…)", e
    // medir o texto cru fazia esta asserção reprovar código ÍNTEGRO (falso-VERMELHO pego na
    // 1ª execução). É o §"O ALVO mente"/#1488 do money-path.md: assert sobre fonte roda com
    // comentários removidos — num assert NEGATIVO o comentário vira falso-vermelho, e num
    // positivo, falso-verde (o silencioso).
    expect(
      removerComentarios(src),
      'a sph poluída voltou como fonte do bestPriceMap — duplicatas divergentes inflam o MAX e destroem margin_potential',
    ).not.toContain('sales_price_history');
  });
});

// ── Trava de crédito Fase 2: log de bloqueio DURÁVEL + canária de deploy ──
// O gate mora no edge (Deno, fora do vitest/typecheck do src). Dois invariantes money-path que
// o deploy do Lovable pode reverter em silêncio (e o CI `validate` reexpõe na main):
//  1. (a) bloqueio sem log gravado vira ERRO, não {blocked} silencioso — a aprovação remota do
//     gestor depende do último log do pedido; bloqueio sem rastro = gestor sem form.
//  2. a canária `credito_gate_probe` existe, chama a RPC (prova de mordida) e é read-only (não
//     cria PV nem toca o Omie) — é a prova do gate DEPLOYADO, mais forte que o commit de deploy.
const VENDAS = 'supabase/functions/omie-vendas-sync/index.ts';

// PR 1 crédito-IA (2026-11-20): o gate saiu do index.ts para gate-credito.ts (testável em Deno);
// os invariantes valem sobre os DOIS arquivos juntos (o call site continua no index).
const GATE_CREDITO = 'supabase/functions/omie-vendas-sync/gate-credito.ts';

describe('guardrail money-path: trava de crédito Fase 2 (gate + log durável + canária)', () => {
  const src = read(VENDAS) + '\n' + read(GATE_CREDITO);

  it('sentinela: leu o edge real e o gate/log existem', () => {
    expect(src).toContain('gateCredito');
    expect(src).toContain('venda_gate_credito_grupo');
    expect(src).toContain('venda_bloqueio_credito_log');
  });

  it('(a) LOG DE BLOQUEIO DURÁVEL: falha do insert vira ERRO, não console.warn best-effort', () => {
    expect(
      src,
      'REGRESSÃO: o log de bloqueado voltou a best-effort (console.warn) — bloqueio ficaria sem rastro',
    ).not.toMatch(/log bloqueado falhou/);
    expect(
      src,
      'sumiu o throw durável do log de bloqueio (aprovação remota do gestor perde a evidência)',
    ).toMatch(/Bloqueio de crédito sem log durável/);
  });

  it('CANÁRIA de deploy: credito_gate_probe existe, expõe gate_no_ar e chama a RPC do gate', () => {
    expect(
      src,
      'canária credito_gate_probe ausente/renomeada — sem prova do gate DEPLOYADO (só o commit, mais fraco)',
    ).toContain('case "credito_gate_probe":');
    expect(src, 'a probe deveria expor gate_no_ar (existência do gate no build deployado)').toContain('gate_no_ar');
    expect(
      src,
      'a probe não CHAMA mais a RPC do gate do grupo — deixou de provar mordida (comentário não conta)',
    ).toMatch(/case "credito_gate_probe":[\s\S]{0,2500}\.rpc\("venda_gate_credito_grupo"/);
  });

  it('CANÁRIA read-only: a probe NÃO cria PV nem chama o Omie (dry-run seguro mesmo com gate fora do ar)', () => {
    // bloco INTEIRO da action (até o próximo case) — a action tem 2 breaks (early-return + fim).
    const m = src.match(/case "credito_gate_probe":[\s\S]*?\n {6}case /);
    expect(m, 'bloco da action credito_gate_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    expect(bloco, 'a probe NÃO pode criar PV (criarPedidoVenda) — deixaria de ser dry-run').not.toContain('criarPedidoVenda');
    expect(bloco, 'a probe NÃO pode chamar o Omie (callOmieVendasApi) — deixaria de ser dry-run').not.toContain('callOmieVendasApi');
    // [P2 Codex] codigo obrigatório: sem código a probe recusa (não dá gate_no_ar sozinho como prova).
    expect(bloco, 'a probe deveria exigir `codigo` (senão falsa-tranquilidade)').toMatch(/requer `codigo`/);
  });

  it('gate é CHAMADO em criar_pedido E alterar_pedido (não só definido)', () => {
    // 1 definição (async function gateCredito) + ≥2 chamadas (criação + edição).
    expect(
      count(src, 'await gateCredito('),
      'gateCredito não é mais chamado nas 2 vias de pedido (criar + alterar) — gate furado',
    ).toBeGreaterThanOrEqual(2);
  });

  it('(a) o throw durável está NO ramo do insert de "bloqueado" (não solto em outro lugar)', () => {
    const m = src.match(/acao: contexto === "edicao"[\s\S]*?return \{ permitido: false/);
    expect(m, 'ramo do log de bloqueado não encontrado').toBeTruthy();
    expect(m![0], 'o throw durável saiu do ramo do insert de bloqueado').toMatch(/Bloqueio de crédito sem log durável/);
  });

  it('P1+P2 anti-duplicação: alterar_pedido aborta se consult falha, sem itens OU item sem id deletável', () => {
    expect(
      src,
      'sumiu o guard anti-duplicação — edição com estado incerto voltaria a duplicar itens no Omie',
    ).toMatch(/!consultEditOk \|\| omieCurrentItems\.length === 0 \|\| itemSemIdDeletavel/);
    // [P2 Codex] item sem chave deletável (ide.codigo_item/codigo_item_integracao) → aborta antes do delete+add.
    expect(
      src,
      'sumiu o guard de identificador deletável — item sem id seria pulado no delete e duplicado no add',
    ).toMatch(/itemSemIdDeletavel = omieCurrentItems\.some/);
    expect(src, 'o guard anti-duplicação perdeu o rótulo').toMatch(/anti-duplicação/);
  });
});

// ── alterar_pedido RECUSA pedido com desconto no Omie e confere a leitura FINAL (2026-09-14) ──
// A edição exclui TODOS os itens do Omie e reinclui sem o trio de desconto: editar pelo app um pedido com
// desconto comercial o apagaria no ERP com "Pedido alterado com sucesso!" (docs/historico/
// edicao-do-app-apaga-desconto-do-omie.md). O guard mora na EDGE — única via que muta itens de pedido
// existente — e só vale sobre a leitura ATUAL do Omie e ANTES da primeira mutação. A régua de presença é
// provada em Deno (`_shared/edicao-desconto-omie_test.ts` + mutcheck); aqui se prova a FIAÇÃO, sobre a
// fonte SEM comentários (a prosa que explica o guard cita as mesmas chamadas).
describe('guardrail money-path: alterar_pedido recusa pedido com desconto no Omie (antes E depois de mutar)', () => {
  const src = removerComentarios(read(VENDAS));
  const bloco = src.match(/case "alterar_pedido": \{[\s\S]*?\n {6}case "/)?.[0] ?? '';
  const PRE = 'const descontoNoOmie = descontoNaLeituraDoOmie({ det: omieCurrentItems, total_pedido: omieTotalPedidoEdit });';
  const POS = 'const descontoNaLeituraFinal = descontoNaLeituraDoOmie({ det: finalOmieItems, total_pedido: finalTotalPedido });';
  // O NÍVEL do `case` (8 espaços). Sem a âncora, o guard embrulhado num `if (editAccount === "oben") { … }`
  // passava em todos os pins — a recusa escopada a uma conta, com cara de guard (pego no auto-challenge).
  const NIVEL = ' '.repeat(8);

  it('sentinela: achou o bloco da action, o import do helper e as DUAS consultas ao guard', () => {
    expect(bloco, 'bloco da action alterar_pedido não encontrado').not.toBe('');
    expect(src, 'o guard deveria vir do helper puro testado em Deno').toMatch(
      /import \{ descontoNaLeituraDoOmie \} from "\.\.\/_shared\/edicao-desconto-omie\.ts";/,
    );
    expect(
      bloco,
      'sumiu o guard ANTES da mutação (ou trocou o argumento: tem de ser a leitura ATUAL do Omie; ou saiu do nível do case — escopado/condicionado)',
    ).toContain(`\n${NIVEL}${PRE}`);
    expect(bloco, 'sumiu a conferência da leitura FINAL antes do write-back (ou saiu do nível do case)').toContain(
      `\n${NIVEL}${POS}`,
    );
    // O 2º eixo (capa) só existe se a leitura o ENTREGA ao guard: trocar a extração por `null` desliga a capa
    // sem que nenhuma outra asserção perceba.
    expect(bloco, 'a capa da leitura ATUAL não chega ao guard — o 2º eixo morre calado').toMatch(
      /omieTotalPedidoEdit = consultResult\?\.pedido_venda_produto\?\.total_pedido\s*\?\? consultResult\?\.total_pedido/,
    );
    expect(bloco, 'a capa da leitura FINAL não chega à pós-checagem — o 2º eixo morre calado').toMatch(
      /const finalTotalPedido = finalConsultResult\?\.pedido_venda_produto\?\.total_pedido\s*\?\? finalConsultResult\?\.total_pedido/,
    );
  });

  it('a recusa roda DEPOIS do ConsultarPedido e ANTES de toda mutação no Omie e de todo gate que escreve', () => {
    const guard = bloco.indexOf(PRE);
    const consulta = bloco.indexOf('"ConsultarPedido"');
    expect(consulta, 'ConsultarPedido sumiu do bloco').toBeGreaterThan(-1);
    expect(guard, 'o guard precisa da leitura ATUAL do Omie — rodou antes do ConsultarPedido').toBeGreaterThan(consulta);
    for (const depois of [
      '"ExcluirItemPedido"',
      '"IncluirItemPedido"',
      '"AlterarPedidoVenda"',
      '"TotalizarPedido"',
      'await gateCredito(',
      '"aplicar_edicao_pedido_omie"',
    ]) {
      const i = bloco.indexOf(depois);
      expect(i, `${depois} sumiu do bloco — a sentinela de ordem ficaria cega`).toBeGreaterThan(-1);
      expect(guard, `o guard de desconto roda depois de ${depois} — a recusa chegaria tarde`).toBeLessThan(i);
    }
  });

  it('o ramo da recusa devolve blocked estruturado (200) e SAI da action — sem throw 500 e sem falar com o Omie', () => {
    const ramo = bloco.match(/\n {8}if \(descontoNoOmie\.acusado\) \{[\s\S]*?\n {8}\}/)?.[0] ?? '';
    expect(ramo, 'o ramo do guard sumiu ou mudou de forma (a condição é a defesa: .acusado)').not.toBe('');
    expect(ramo).toMatch(/success: false/);
    expect(ramo).toMatch(/blocked: "desconto_omie"/);
    expect(ramo, 'sem break a action seguiria para o ExcluirItemPedido').toMatch(/\bbreak;/);
    expect(ramo, 'throw vira 500 e o app mostra só "non-2xx" — a instrução de editar no Omie se perde').not.toMatch(/\bthrow\b/);
    expect(ramo, 'o ramo de recusa não pode falar com o Omie').not.toMatch(/callOmieVendasApi/);
    // A trilha reusa `venda_bloqueio_credito_log`, e `bloqueado`/`bloqueado_edicao` são exatamente o que o fluxo de
    // exceção de crédito (`useExcecaoCredito`) LÊ: a recusa de desconto viraria "peça exceção de crédito ao gestor".
    expect(ramo, 'a recusa de desconto entrou no fluxo de exceção de CRÉDITO (acao bloqueado*)').not.toMatch(/acao: "bloqueado/);
  });

  it('a leitura FINAL com desconto LANÇA antes do write-back — não grava bruto local que o ERP desmente', () => {
    const pos = bloco.indexOf(POS);
    const ultimaConsulta = bloco.lastIndexOf('"ConsultarPedido"');
    const writeBack = bloco.indexOf('"aplicar_edicao_pedido_omie"');
    expect(pos, 'a conferência final roda antes da leitura final').toBeGreaterThan(ultimaConsulta);
    expect(pos, 'a conferência final roda depois do write-back — tarde demais').toBeLessThan(writeBack);
    const ramo = bloco.match(/\n {8}if \(descontoNaLeituraFinal\.acusado\) \{[\s\S]*?\n {8}\}/)?.[0] ?? '';
    expect(ramo, 'o ramo da conferência final sumiu ou mudou de forma').not.toBe('');
    expect(ramo, 'desconto na leitura final tem de LANÇAR (o Omie já foi mutado)').toMatch(/throw new Error\(/);
  });
});

// ── alterar_pedido: transitório ESGOTADO do Omie LANÇA — `null` não passa por mutação aplicada (2026-09-18) ──
// Achado do challenge Codex na entrega do guard de desconto acima. `callOmieVendasApi` devolve `null`
// quando o rate-limit/erro transitório esgota os 3 retries E `throwOnTransient` não foi passado — e a
// action IGNORA o retorno das mutações. Com os MESMOS SKU/quantidade/preço, uma exclusão e a inclusão
// correspondente voltando `null` deixam o pedido do Omie INTOCADO e a assinatura final
// (`codigo_produto:quantidade:valor_unitario`) APROVA: "Pedido alterado com sucesso!" sem ter mutado.
// É `ausente ≠ zero` no eixo do EFEITO — o guard de desconto cobre só o eixo do desconto.
// O pin mede a FIAÇÃO sobre a fonte SEM comentários (a prosa que explica o opt cita o opt).
describe('guardrail money-path: alterar_pedido não lê `null` do Omie como mutação aplicada', () => {
  const src = removerComentarios(read(VENDAS));
  const bloco = src.match(/case "alterar_pedido": \{[\s\S]*?\n {6}case "/)?.[0] ?? '';

  // Junta template concatenado (`a ` + `b` → `ab`) para medir a MENSAGEM e não a quebra de linha:
  // "NÃO re-salve sem recarregar" nasce PARTIDO em duas partes numa das mensagens, e um toContain
  // sobre a fonte crua reprovaria texto íntegro — mesma classe do stripper de comentários.
  const mensagem = (s: string) => s.replace(/`\s*\+\s*`/g, '');

  // Extrai cada `callOmieVendasApi(...)` por BALANCEAMENTO de parênteses, não por regex: a chamada é
  // multilinha e o argumento de opções é o ÚLTIMO — regex de linha nunca o alcança. O `call` é o 2º
  // literal de aspas duplas (o 1º é o endpoint).
  const chamadas = (() => {
    const MARCA = 'callOmieVendasApi(';
    const out: Array<{ call: string; texto: string; fim: number }> = [];
    for (let i = bloco.indexOf(MARCA); i !== -1; i = bloco.indexOf(MARCA, i + 1)) {
      let depth = 0;
      let j = i + MARCA.length - 1;
      for (; j < bloco.length; j++) {
        if (bloco[j] === '(') depth++;
        else if (bloco[j] === ')' && --depth === 0) break;
      }
      const texto = bloco.slice(i, j + 1);
      out.push({ call: texto.match(/"[^"]*"/g)?.[1]?.replace(/"/g, '') ?? '', texto, fim: j });
    }
    return out;
  })();

  // Corpo do `catch` que segue a chamada terminada em `fim` (balanceando chaves).
  const catchApos = (fim: number) => {
    const c = bloco.indexOf('catch (', fim);
    if (c === -1) return '';
    const abre = bloco.indexOf('{', c);
    if (abre === -1) return '';
    let depth = 0;
    for (let j = abre; j < bloco.length; j++) {
      if (bloco[j] === '{') depth++;
      else if (bloco[j] === '}' && --depth === 0) return bloco.slice(abre, j + 1);
    }
    return '';
  };

  // As 4 mutações + a leitura de confirmação: todas deixam o Omie em estado que o app não gravou.
  // Ordem da v1.49: o cabeçalho (AlterarPedidoVenda) vai ANTES do delete+add — se o Omie recusar o
  // cabeçalho/frete reenviado, os itens ficam intactos (docs/historico/edicao-pedido-envio-omie.md).
  const APOS_MUTAR = ['AlterarPedidoVenda', 'ExcluirItemPedido', 'IncluirItemPedido', 'TotalizarPedido'];

  it('sentinela: a extração achou o bloco e EXATAMENTE as chamadas conhecidas ao Omie', () => {
    expect(bloco, 'bloco da action alterar_pedido não encontrado').not.toBe('');
    // Sentinela dos DOIS lados: derrapar no balanceamento (extrair de menos) e chamada NOVA
    // entrando na action sem passar por este pin (extrair de mais) reprovam igual.
    expect(
      chamadas.map((c) => c.call),
      'o conjunto de chamadas ao Omie da action mudou — chamada nova entra neste pin ANTES de ir a prod',
    ).toEqual(['ConsultarPedido', ...APOS_MUTAR, 'ConsultarPedido']);
    for (const c of chamadas) {
      expect(c.texto.endsWith(')'), `extração derrapou em ${c.call} — parêntese não fechou`).toBe(true);
    }
  });

  it('TODA chamada ao Omie da action passa { throwOnTransient: true } — nenhuma lê `null` como resposta', () => {
    for (const c of chamadas) {
      expect(
        c.texto,
        `${c.call} voltou a aceitar o \`null\` do transitório esgotado: a chamada falha em silêncio e a action segue como se tivesse aplicado`,
      ).toMatch(/\{\s*throwOnTransient:\s*true\s*,?\s*\}/);
    }
  });

  it('cada mutação e a leitura de confirmação avisam do estado PARCIAL no Omie e proíbem re-salvar sem recarregar', () => {
    // A leitura de confirmação é a ÚLTIMA ConsultarPedido; a primeira é pré-mutação (abaixo).
    const posMutacao = [
      ...APOS_MUTAR.map((call) => chamadas.find((c) => c.call === call)!),
      chamadas[chamadas.length - 1],
    ];
    for (const c of posMutacao) {
      const corpo = mensagem(catchApos(c.fim));
      expect(corpo, `${c.call} não tem catch — o erro sobe como 500 genérico, sem dizer o que ficou no ERP`).not.toBe('');
      expect(corpo, `o catch de ${c.call} não LANÇA — a falha viraria sucesso`).toMatch(/throw new Error\(/);
      expect(
        corpo,
        `o catch de ${c.call} não avisa que o Omie pode ter ficado PARCIALMENTE alterado`,
      ).toMatch(/PARCIALMENTE alterado/);
      expect(
        corpo,
        `o catch de ${c.call} não proíbe re-salvar sem recarregar — as 4 mutações não são idempotentes`,
      ).toContain('NÃO re-salve sem recarregar');
    }
  });

  it('o catch da consulta INICIAL não lança — quem aborta é o guard anti-duplicação, com trilha durável', () => {
    const inicial = chamadas[0];
    const corpo = catchApos(inicial.fim);
    expect(corpo, 'o catch da consulta inicial sumiu — o throw cru pularia a trilha').not.toBe('');
    expect(
      corpo,
      'a consulta inicial passou a lançar: pula o insert em venda_bloqueio_credito_log e a edição aborta SEM rastro durável',
    ).not.toMatch(/\bthrow\b/);
    // Nada foi mutado ainda aqui — herdar a mensagem de "parcialmente alterado" mandaria o vendedor
    // conferir um pedido intocado (precisão > recall vale também no texto do erro).
    expect(
      corpo,
      'a mensagem de mutação parcial vazou para o caminho PRÉ-mutação — nada foi alterado ainda',
    ).not.toMatch(/PARCIALMENTE alterado/);
  });
});

// ── criar_pedido NÃO depende do espelho legado omie_clientes (inverte o P0-A — 2026-07-16) ──
// O P0-A provava "conta errada" pelo RÓTULO `empresa_omie` do espelho. O rótulo é DEFAULT POLUÍDO:
// 6909/6909 linhas da prod estão como 'colacor' (ZERO 'oben'), e o código oben do bulk syncCustomers
// mora ali sob esse rótulo. Para account='oben' a "prova positiva" era então estruturalmente falsa —
// `matchesTarget` nunca casa e qualquer código conhecido acusa. Bloqueou o PC 214820 (Lider) portando
// o código OBEN CORRETO: 8689689628 é oben na proof-table omie_customer_account_map (user 2ff308c9,
// account='oben', source='document'). A premissa escrita no invariante antigo ("oben não vive no
// espelho") é falsa — oben vive nele, rotulado 'colacor'.
// O design do P0-B já registrava o guard como REDUNDANTE nesta via (§4.3 de docs/superpowers/specs/
// 2026-07-05-identidade-omie-por-conta-design.md): a divergência advisory×derivado já é fail-closed,
// então o guard não barra nenhum código errado que a derivação aceitaria — só adiciona falso-positivo.
// LER era inútil (mirrorRows filtra empresa_omie=account → sempre vazio); ESCREVER era o 2º bloqueio,
// em série: o backfill upsertava sob `unique_user_omie UNIQUE(user_id)` — a constraint REAL da prod,
// enquanto o design §4.4 assumiu (user_id, empresa) — violava, a RPC devolvia 'contested' e o edge
// barrava o MESMO PV legítimo. Fonte única agora: documento + API Omie, divergência fail-closed.
describe('guardrail money-path: criar_pedido não confia no espelho legado omie_clientes', () => {
  const src = read(VENDAS);
  const criar = blocoCriarPedido(src);
  const derive = blocoDeriveIdentity(src);

  it('sentinela: extraiu os blocos REAIS do edge (case criar_pedido + derivação de identidade)', () => {
    expect(criar).toContain('criarPedidoVenda(');
    expect(derive).toContain('decideAccountIdentity(');
  });

  // Vigia DEFINIÇÃO e CHAMADA, não a menção: o tombstone no edge cita o nome de propósito, para que
  // quem for restaurá-lo leia antes por que ele saiu.
  it('não define nem chama codeBelongsToWrongAccount (o rótulo do espelho não é prova de conta)', () => {
    expect(
      src,
      'guard A voltou (definição): empresa_omie é default poluído (6909/6909 "colacor") — prova positiva falsa',
    ).not.toMatch(/function codeBelongsToWrongAccount/);
    expect(
      src,
      'guard A voltou (chamada): o rótulo local não prova conta — barra PV legítimo (PC 214820)',
    ).not.toMatch(/codeBelongsToWrongAccount\(/);
  });

  it('NÃO LÊ o espelho omie_clientes em nenhuma via do edge', () => {
    expect(
      src,
      'voltou a ler o espelho: o rótulo mente e mirrorRows nunca casa (não há linha "oben"/"colacor_sc")',
    ).not.toMatch(/from\("omie_clientes"\)/);
  });

  it('NÃO ESCREVE no espelho (o backfill contesta sob UNIQUE(user_id) e barra PV legítimo)', () => {
    expect(
      src,
      'backfill voltou: upsert sob unique_user_omie devolve "contested" e bloqueia o pedido — 2º bloqueio em série',
    ).not.toMatch(/omie_cliente_upsert_mapping/);
  });

  it('criarPedidoVenda recebe o código DERIVADO (ident), nunca o advisory do payload', () => {
    expect(criar).toMatch(
      /criarPedidoVenda\(\s*supabaseAdmin,\s*sales_order_id,\s*ident\.codigo_cliente,\s*ident\.codigo_vendedor,/,
    );
  });

  it('a derivação autoritativa (documento + API Omie) segue na fronteira', () => {
    expect(criar).toMatch(/deriveOmieAccountIdentity\(/);
    expect(derive, 'a derivação parou de consultar o Omie por documento').toMatch(/buscarClienteVendasMatches\(/);
  });

  it('deriva do PEDIDO LOCAL (customer_user_id + customer_document), não confia no payload', () => {
    // checkout_id entrou no select na fase 2 do ATP (o gate ATP ancora a reserva nele);
    // omie_pedido_id + hash_payload entraram no guard de reenvio (Codex 2026-08-29) — sem
    // eles o guard classifica linha ENVIADA como virgem e volta a duplicar no Omie.
    // O pin segue EXATO na forma nova — perder qualquer campo fica vermelho.
    // items + updated_at (v1.53): a versão lida ANTES do gate ATP e os itens da pré-checagem do claim conferido.
    expect(
      src,
      'o edge deixou de ler customer_user_id/customer_document do pedido local — voltaria a confiar no payload',
    ).toMatch(
      /select\("account, customer_user_id, customer_document, created_by, checkout_id, omie_pedido_id, hash_payload, deleted_at, ready_by_date, items, updated_at"\)/,
    );
  });
});

// ── Guard de REENVIO da fronteira criar_pedido (achado Codex 2026-08-29, /codex do #2117) ──
// A decisão é PURA e testada em Deno (_shared/reenvio-pedido_test.ts). Este bloco vigia o
// WIRING no edge — que o Lovable pode reverter e commitar na main como "Changes".
describe('guardrail money-path: criar_pedido recusa reenvio ANTES do IncluirPedido', () => {
  const src = read(VENDAS);
  const criar = blocoCriarPedido(src);
  // Assert NEGATIVO sobre a fonte → limpar comentário primeiro (a prosa do guard cita
  // criarPedidoVenda/IncluirPedido de propósito, ao explicar a ordem).
  const criarLimpo = removerComentarios(criar);

  it('sentinela: extraiu o bloco REAL do case criar_pedido (e o stripper não o esvaziou)', () => {
    expect(criar).toContain('criarPedidoVenda(');
    expect(criarLimpo).toContain('criarPedidoVenda(');
    expect(criarLimpo.length, 'stripper comeu o miolo do bloco').toBeGreaterThan(500);
  });

  it('o edge USA a decisão pura (import + chamada), não uma cópia inline', () => {
    expect(src, 'sumiu o import de reenvio-pedido.ts').toMatch(
      /import \{[^}]*classificarEnvioPedido[^}]*\} from "\.\.\/_shared\/reenvio-pedido\.ts"/,
    );
    expect(criarLimpo, 'REGRESSÃO: o case criar_pedido parou de chamar o guard de reenvio')
      .toMatch(/classificarEnvioPedido\(\s*soRow\s*\)/);
  });

  it('lê os campos que o guard precisa (sem eles, linha ENVIADA parece virgem)', () => {
    expect(criarLimpo, 'omie_pedido_id saiu do select — o guard ficaria cego').toContain('omie_pedido_id');
    expect(criarLimpo, 'hash_payload saiu do select — linha pull ficaria indistinguível').toContain('hash_payload');
  });

  it('a recusa é um throw (fail-closed), não um blocked que caller antigo lê como sucesso', () => {
    expect(criarLimpo).toMatch(/if \(!vereditoEnvio\.permitido\) \{[\s\S]{0,400}?throw new Error\(/);
    expect(
      criarLimpo,
      'a recusa de reenvio virou blocked — caller antigo trata blocked desconhecido como sucesso',
    ).not.toMatch(/blocked:\s*["'](ja_enviado|reenvio)["']/);
  });

  it('ORDEM: o guard roda ANTES de criarPedidoVenda (um CHECK no banco seria tarde demais)', () => {
    const iGuard = criarLimpo.indexOf('classificarEnvioPedido(');
    const iEnvio = criarLimpo.indexOf('criarPedidoVenda(');
    expect(iGuard, 'guard de reenvio não encontrado no bloco').toBeGreaterThan(-1);
    expect(iEnvio, 'criarPedidoVenda não encontrado no bloco').toBeGreaterThan(-1);
    expect(iGuard, 'o guard passou a rodar DEPOIS do IncluirPedido — o pedido já existiria no Omie')
      .toBeLessThan(iEnvio);
  });

  it('o guard NÃO está atrás do if (account === "oben") do gate ATP (vale para toda conta)', () => {
    const iGuard = criarLimpo.indexOf('classificarEnvioPedido(');
    const iOben = criarLimpo.indexOf('account === "oben"');
    expect(iOben, 'gate ATP oben-only não encontrado — bloco mudou de forma').toBeGreaterThan(-1);
    expect(iGuard, 'o guard caiu dentro do ramo oben — pedido colacor voltaria a duplicar')
      .toBeLessThan(iOben);
  });

  it('a decisão pura NÃO foi duplicada dentro do edge (fonte única)', () => {
    expect(
      removerComentarios(src),
      'o edge redefiniu classificarEnvioPedido — cópia divergiria do módulo testado em Deno',
    ).not.toMatch(/function classificarEnvioPedido/);
  });
});

// ── Derivação de identidade Omie por conta (prova POSITIVA server-side) — P0-B ──
// Fecha o gap do P0-A (código de OUTRO user passava): o edge deriva o código AUTORITATIVO do DOCUMENTO
// do pedido (âncora imune ao fallback customer_user_id || user.id) e fail-closa em ambiguidade/ausência/
// divergência. Decisão pura em src/ (vitest) ESPELHADA verbatim no edge; a paridade aqui pega a reversão
// do deploy do Lovable. A prova do COMPORTAMENTO deployado é a canária `identidade_probe` (roda a decisão
// pura no build no ar, read-only); o quote OBEN que converte pós-deploy é a prova end-to-end.
const DERIVE = 'src/lib/omie/derive-account-identity.ts';

describe('guardrail money-path: derivação de identidade Omie por conta (edge USA a decisão espelhada)', () => {
  const src = read(VENDAS);
  const helper = read(DERIVE);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('deriveOmieAccountIdentity');
    expect(helper).toContain('decideAccountIdentity');
  });

  it('o helper puro existe e exporta decideAccountIdentity', () => {
    expect(helper).toMatch(/export function decideAccountIdentity/);
  });

  it('o edge USA a decisão: define o espelho E deriva na fronteira (deriveOmieAccountIdentity)', () => {
    expect(src, 'edge não define mais decideAccountIdentity espelhada').toMatch(/function decideAccountIdentity/);
    expect(
      src,
      'REGRESSÃO: edge não chama mais deriveOmieAccountIdentity — voltou a confiar no código do payload?',
    ).toMatch(/await deriveOmieAccountIdentity\(/);
    expect(
      count(src, 'deriveOmieAccountIdentity'),
      'deve ser DEFINIDO e CHAMADO (≥2 menções)',
    ).toBeGreaterThanOrEqual(2);
  });

  it('criar_pedido USA o DERIVADO (ident.*), não o codigo_cliente do payload, no gate e no PV', () => {
    expect(src, 'gateCredito/criarPedidoVenda deixaram de usar ident.codigo_cliente — voltaram ao payload?')
      .toContain('ident.codigo_cliente');
    expect(src, 'criarPedidoVenda deixou de usar ident.codigo_vendedor — voltou ao payload?')
      .toContain('ident.codigo_vendedor');
  });

  it('alterar_pedido verifica a identidade antes da edição destrutiva (verify-before-edit)', () => {
    expect(
      src,
      'sumiu o verify-before-edit — a edição voltaria a poder mutar um PV mal-atribuído',
    ).toMatch(/omieCodigoClienteEdit !== null[\s\S]{0,200}deriveOmieAccountIdentity\(/);
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO à decisão de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'omie derive-account-identity'),
      'edge divergiu da decisão de src/ — o Lovable reescreveu a derivação no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'omie derive-account-identity'));
  });

  // ── Canária comportamental: fecha a assimetria de verificação (frontend prova-se por bytes do
  // bundle; edge prova-se por CANÁRIA). O guard TEXTUAL acima cobre a FONTE (paridade src×edge); a
  // probe HTTP `identidade_probe` é a única prova do COMPORTAMENTO no build DEPLOYADO — roda a decisão
  // pura com fixtures fixos e retorna {resolved, expected, ok}. Ver docs/agent/money-path.md (§ canária).
  it('CANÁRIA de deploy: identidade_probe existe, expõe probe_no_ar e roda a decisão pura {resolved,expected,ok}', () => {
    expect(
      src,
      'canária identidade_probe ausente/renomeada — sem prova do COMPORTAMENTO deployado (só o commit + paridade textual, mais fraco)',
    ).toContain('case "identidade_probe":');
    // bloco INTEIRO da action (até o próximo case) — read-only mais robusto que limites {0,N}.
    const m = src.match(/case "identidade_probe":[\s\S]*?\n {6}case /);
    expect(m, 'bloco da action identidade_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    expect(bloco, 'a probe deveria expor probe_no_ar (existência da derivação P0-B no build deployado)').toContain('probe_no_ar');
    expect(bloco, 'a probe não roda mais decideAccountIdentity — deixou de provar a tabela-verdade deployada').toContain('decideAccountIdentity(');
    expect(bloco, 'a probe perdeu o contrato {resolved, expected, ok}').toMatch(/resolved[\s\S]{0,120}expected[\s\S]{0,80}ok:/);
  });

  it('CANÁRIA read-only: identidade_probe roda a decisão PURA (sem deriveOmieAccountIdentity/Omie/PV/DB) e cobre fail-closed', () => {
    const m = src.match(/case "identidade_probe":[\s\S]*?\n {6}case /);
    expect(m, 'bloco da action identidade_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    expect(bloco, 'a probe NÃO pode chamar deriveOmieAccountIdentity (faz I/O — perderia o dry-run determinístico)').not.toContain('deriveOmieAccountIdentity(');
    expect(bloco, 'a probe NÃO pode chamar o Omie (callOmieVendasApi) — deixaria de ser dry-run').not.toContain('callOmieVendasApi');
    expect(bloco, 'a probe NÃO pode criar PV (criarPedidoVenda) — deixaria de ser dry-run').not.toContain('criarPedidoVenda');
    // [Codex] read-only textual mais forte: barra QUALQUER escrita/leitura no DB, não só os 3 nomes
    // literais (um insert/update/rpc via supabaseAdmin passaria pelo guard antigo).
    expect(bloco, 'a probe NÃO pode tocar o client supabase (supabaseAdmin) — deixaria de ser dry-run puro').not.toContain('supabaseAdmin');
    expect(bloco, 'a probe NÃO pode escrever/consultar o DB (.insert/.update/.delete/.upsert/.rpc)').not.toMatch(/\.(insert|update|delete|upsert|rpc)\(/);
    // precisão>recall: a probe morde só se cobrir a tabela-verdade, não só o caminho feliz. [Codex]
    // cobertura completa: os fail-closeds do mirror-path E do omie-path.
    expect(bloco, 'a probe deveria cobrir o fail-closed de divergência (advisory ≠ derivado)').toContain('divergence');
    expect(bloco, 'a probe deveria cobrir o fail-closed de ambiguidade no espelho (2 códigos → não chuta)').toContain('ambiguous_mirror');
    expect(bloco, 'a probe deveria cobrir ambiguous_omie (duplicata-CNPJ no Omie)').toContain('ambiguous_omie');
    expect(bloco, 'a probe deveria cobrir unsafe_integer (código ≥ 2^53 não vai pro Omie)').toContain('unsafe_integer');
    expect(bloco, 'a probe deveria cobrir o omie-path com backfill (source omie)').toContain('backfill: true');
  });
});

// ── Fatia 1 do fix de rótulo (BUG-1) — SUPERADA em 2026-07-16, ver o invariante do espelho acima ──
// A Fatia 1 tirava o espelho poluído do derive SÓ para account='colacor' (gates `account !== "colacor"`
// no mirrorRows e no backfill), porque o rótulo 'colacor' é o default nunca-setado pelos 5 writers.
// A premissa que sobrou era falsa: "oben não vive no espelho". Vive — 6909/6909 linhas da prod estão
// rotuladas 'colacor', e é lá que mora o código oben do bulk syncCustomers. Com oben fora dos gates,
// o backfill oben violava `unique_user_omie` e devolvia 'contested' → bloqueava PV legítimo, o mesmo
// perigo que os gates evitavam para colacor. Em vez de estender os gates conta a conta, o espelho saiu
// INTEIRO do caminho de criação (todas as contas) — o invariante 'criar_pedido não confia no espelho
// legado omie_clientes' cobre isto e é estritamente mais forte: sem leitura, sem escrita, em conta
// nenhuma. Não recrie gates por conta aqui; se o espelho voltar, é este describe que precisa voltar.

// ── P1b (fail-closed no doc-dup-Omie) — syncCustomers USA o helper espelhado ──
// A proof-table omie_customer_account_map é populada document-first. Se 2 registros Omie DISTINTOS na
// MESMA conta compartilham o mesmo doc normalizado, o last-write-wins gravava um código arbitrário (o lado
// profile já era fail-closed; o lado Omie não). O helper puro (vitest) espelhado no edge detecta o doc
// ambíguo; a paridade textual aqui pega a reversão do deploy do Lovable. Fail-closed COMPLETO exige remover
// do mapa E deletar o vínculo pré-existente (furo P1 do Codex — "só não upsertar" deixa a linha antiga viva
// até o TTL). Ver docs/superpowers/specs/2026-07-09-omie-proof-table-staleness-doc-ambiguo-design.md.
const ANALYTICS = 'supabase/functions/omie-analytics-sync/index.ts';
const DOC_AMBIGUO = 'src/lib/omie/omie-doc-ambiguo.ts';

describe('guardrail money-path: P1b doc-ambíguo-Omie (syncCustomers USA o helper espelhado)', () => {
  const src = read(ANALYTICS);
  const helper = read(DOC_AMBIGUO);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('omie_customer_account_map');
    expect(helper).toContain('docsComCodigoAmbiguoNoOmie');
  });

  it('o helper puro existe e exporta docsComCodigoAmbiguoNoOmie', () => {
    expect(helper).toMatch(/export function docsComCodigoAmbiguoNoOmie/);
  });

  // Bloco INTEIRO da action doc_ambiguo_probe (até o próximo case/default). A probe TAMBÉM chama o
  // helper — sem removê-la, o assert de "o edge chama o helper" abaixo passaria mesmo se a chamada do
  // REAL-PATH (syncCustomers) sumisse. Ver o `it` da canária no fim deste describe.
  const PROBE_RE = /case "doc_ambiguo_probe":[\s\S]*?\n {6}(?=case |default:)/;

  it('o edge USA o helper: define o espelho E o chama NO REAL-PATH (não só define, nem só na probe)', () => {
    expect(src, 'edge não define mais o helper espelhado de doc-ambíguo').toMatch(/function docsComCodigoAmbiguoNoOmie/);
    expect(
      src,
      'REGRESSÃO: edge não chama mais docsComCodigoAmbiguoNoOmie — P1b voltou a gravar last-write-wins?',
    ).toMatch(/docsComCodigoAmbiguoNoOmie\(/);
    // precisão: a chamada tem de existir FORA da canária. Senão a probe (que chama o helper para
    // testá-lo) mascararia a remoção do fail-closed do syncCustomers — o guard viraria teatro.
    const semProbe = src.replace(PROBE_RE, '');
    expect(
      semProbe,
      'REGRESSÃO: a ÚNICA chamada a docsComCodigoAmbiguoNoOmie está na canária — o real-path (syncCustomers) parou de aplicar o fail-closed',
    ).toMatch(/docsComCodigoAmbiguoNoOmie\(/);
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/docsComCodigoAmbiguoNoOmie\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `docsComCodigoAmbiguoNoOmie(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(semProbe, 'docsComCodigoAmbiguoNoOmie'),
      'REGRESSÃO: o real-path calcula os docs ambíguos e DESCARTA — o fail-closed do P1b evapora',
    ).toBe('ok');
    expect(
      count(src, 'docsComCodigoAmbiguoNoOmie'),
      'helper deve ser DEFINIDO e CHAMADO (≥2 menções)',
    ).toBeGreaterThanOrEqual(2);
  });

  it('fail-closed COMPLETO: remove do mapa, deleta o vínculo pré-existente E preserva source=manual (Codex)', () => {
    expect(src, 'sumiu a remoção do accountMapByUser — voltaria a gravar código ambíguo').toMatch(/accountMapByUser\.delete\(/);
    expect(
      src,
      'REGRESSÃO: sumiu o DELETE cirúrgico — a linha antiga do last-write-wins viveria até o TTL (furo P1)',
    ).toMatch(/\.delete\(\)[\s\S]{0,220}\.in\("user_id", ambiguosList/);
    // [Hotfix Fatia 4] O filtro era `.eq("source","document")`. O que ele protege — override HUMANO
    // (`manual`) não é apagado pelo sync — permanece intacto; o que mudou é o outro lado: `rpc` PRECISA
    // estar no alcance do delete. Enquanto a RPC gravava 'manual', ela produzia linhas imunes ao
    // fail-closed de ambiguidade (vínculo suspeito sobrevivia com vendedor possivelmente errado).
    // Os dois asserts abaixo são um par: um garante que 'rpc' entra, o outro que 'manual' fica de fora.
    expect(
      src,
      'REGRESSÃO: o DELETE deixou de alcançar as linhas da RPC (source=rpc) — writer automatizado volta ' +
        'a ficar imune ao fail-closed de ambiguidade',
    ).toMatch(/\.delete\(\)[\s\S]{0,200}\.in\("source", \["document", "rpc"\]\)/);
    expect(
      src,
      'REGRESSÃO: o DELETE passou a alcançar source=manual — apagaria override humano (Codex item 3)',
    ).not.toMatch(/\.delete\(\)[\s\S]{0,200}"manual"/);
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO ao helper de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'omie doc-ambiguo'),
      'edge divergiu do helper de src/ — o Lovable reescreveu a detecção no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'omie doc-ambiguo'));
  });

  // ── Canária comportamental: os asserts acima cobrem a FONTE na main (paridade textual src×edge). A
  // probe HTTP `doc_ambiguo_probe` é a única prova do COMPORTAMENTO no build DEPLOYADO — e aqui ela é
  // indispensável: a ausência do helper NÃO aparece no dado (a proof-table só encolhe se houver
  // duplicata-CNPJ real na conta, e não há — colacor_sc 5275→5275, psql-ro 2026-07-10). Sem a probe, uma
  // reversão do Lovable (como #1272) seria invisível em prod. Ver docs/agent/money-path.md (§ canária).
  it('CANÁRIA de deploy: doc_ambiguo_probe existe, expõe probe_no_ar e roda o helper {resolved,expected,ok}', () => {
    expect(
      src,
      'canária doc_ambiguo_probe ausente/renomeada — sem prova do COMPORTAMENTO deployado (só o commit + paridade textual, mais fraco)',
    ).toContain('case "doc_ambiguo_probe":');
    const m = src.match(PROBE_RE);
    expect(m, 'bloco da action doc_ambiguo_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    expect(bloco, 'a probe deveria expor probe_no_ar (existência do helper P1b no build deployado)').toContain('probe_no_ar');
    expect(bloco, 'a probe não roda mais docsComCodigoAmbiguoNoOmie — deixou de provar o helper deployado').toContain('docsComCodigoAmbiguoNoOmie(');
    expect(bloco, 'a probe perdeu o contrato {resolved, expected, ok}').toMatch(/resolved[\s\S]{0,160}expected[\s\S]{0,80}ok:/);
  });

  it('CANÁRIA read-only: doc_ambiguo_probe é dry-run puro e cobre a tabela-verdade (+/- se falsificam)', () => {
    const m = src.match(PROBE_RE);
    expect(m, 'bloco da action doc_ambiguo_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    expect(bloco, 'a probe NÃO pode tocar o client supabase (supabaseAdmin) — deixaria de ser dry-run puro').not.toContain('supabaseAdmin');
    expect(bloco, 'a probe NÃO pode escrever/consultar o DB (.insert/.update/.delete/.upsert/.rpc)').not.toMatch(/\.(insert|update|delete|upsert|rpc)\(/);
    expect(bloco, 'a probe NÃO pode chamar o Omie — deixaria de ser dry-run determinístico').not.toMatch(/callOmie|fetchOmie/);
    // precisão>recall: a probe só morde se cobrir os DOIS lados. Um helper sempre-∅ (o que a reversão do
    // Lovable produz) passa nos casos limpos; um que marca tudo passa no caso ambíguo. Exigir ambos.
    expect(bloco, 'a probe deveria cobrir o caso AMBÍGUO (2 códigos distintos) — senão um helper sempre-∅ passaria').toContain('doc_2_codigos_distintos');
    expect(bloco, 'a probe deveria cobrir o doc de 1 código (limpo) — senão um helper que marca tudo passaria').toContain('doc_1_codigo');
    expect(bloco, 'a probe deveria cobrir o MESMO código repetido (duplicata da paginação ≠ ambiguidade)').toContain('doc_mesmo_codigo_repetido');
    expect(bloco, 'a probe deveria cobrir o doc vazio (não vira chave)').toContain('doc_vazio_ignorado');
    expect(bloco, 'a probe deveria cobrir a mutilação de alfanumérico (fatia v2) — senão um bundle pré-cnpj-alfanumerico passaria').toContain('alfanumerico_mutilacao_de_outro');
  });
});

// ── P1/P2 hardening do resolver de identidade do syncPedidos (omie-vendas-sync) — Codex xhigh 2026-07-10 ──
// Resolver de identidade dos pedidos (evolução: #1288 fez o fail-closed em TS; PR-1/A1 moveu p/ SQL).
// (A1) o docToUserMap (doc->user de profiles) era montado por paginação NO EDGE — não-atômica (Codex xhigh):
// um profile nascendo/mudando entre páginas escapava da detecção de doc-ambíguo. Migrado p/ a RPC atômica
// omie_sync_identity_snapshot (doc com 2+ users DISTINTOS fica FORA de doc_to_user, fail-closed no SQL,
// provado em db/test-omie-identidade-snapshot.sh). (P2, do #1288, MANTIDO) o resolveClientUserId passa
// throwOnTransient INCONDICIONAL — transitório no incremental não vira skip permanente. A sentinela textual
// aqui pega a reversão do deploy do Lovable. Ver docs/superpowers/specs/2026-07-11-omie-identidade-snapshot-atomico-design.md.

const IDENTITY_SNAPSHOT = 'src/lib/omie/omie-identity-snapshot.ts';

describe('guardrail money-path: identidade dos pedidos pela RPC atômica + contrato fail-closed (A1 + P2)', () => {
  const src = read(VENDAS);
  const analytics = read(ANALYTICS);
  const helper = read(IDENTITY_SNAPSHOT);

  it('sentinela: leu os arquivos reais (edge vendas + edge analytics + helper)', () => {
    expect(src).toContain('async function syncPedidos');
    expect(analytics).toContain('async function fetchProfileDocUserMap');
    expect(helper).toContain('parseIdentitySnapshot');
  });

  // ── A1 VENDAS: docToUserMap vem do snapshot atômico + validação estrita de contrato ──
  it('A1 vendas: docToUserMap vem da RPC via parseIdentitySnapshot (não paginação, não helper antigo)', () => {
    expect(src, 'edge vendas não chama mais a RPC').toContain("rpc('omie_sync_identity_snapshot'");
    // O gap era {0,40}: o destructuring do PR-2/A2 ganhou `clientToUser` e `revokedClientCodes` e
    // passou de 50 chars entre `docToUserMap` e `=`. Ampliado ao mínimo que acomoda as 4 chaves — a
    // âncora (docToUserMap … = … parseIdentitySnapshot) continua a mesma.
    expect(src, 'REGRESSÃO: docToUserMap não vem mais de parseIdentitySnapshot').toMatch(/docToUserMap[\s\S]{0,80}=[\s\S]{0,40}parseIdentitySnapshot\(/);
    expect(src, 'erro da RPC deve ser FAIL-CLOSED (throw)').toMatch(/if \(snapErr\) throw new Error/);
    expect(src, 'REVERSÃO Lovable? voltou a paginar profiles por keyset').not.toMatch(/from\('profiles'\)[\s\S]{0,200}\.order\('user_id'\)[\s\S]{0,120}\.gt\('user_id'/);
    expect(src, 'REVERSÃO: voltou a chamar o helper TS antigo').not.toMatch(/buildDocUserMapFailClosed\(/);
  });

  // ── A1 ANALYTICS: fetchProfileDocUserMap idem (Codex PR-1: o analytics podia ser revertido sem o CI ver) ──
  it('A1 analytics: fetchProfileDocUserMap usa a RPC + parseIdentitySnapshot + fail-closed, não paginação OFFSET', () => {
    // escopa ao CORPO da função (o analytics tem outros leitores legítimos de profiles com .range noutros pontos)
    const bloco = analytics.match(/async function fetchProfileDocUserMap[\s\S]*?\n}/)?.[0] ?? '';
    expect(bloco, 'não achei o corpo de fetchProfileDocUserMap (âncora quebrada)').not.toBe('');
    expect(bloco, 'analytics não chama mais a RPC').toContain("rpc('omie_sync_identity_snapshot'");
    expect(bloco, 'REGRESSÃO: analytics não usa mais parseIdentitySnapshot').toContain('parseIdentitySnapshot(snap)');
    expect(bloco, 'erro da RPC deve ser FAIL-CLOSED (throw)').toMatch(/if \(error\) throw new Error/);
    expect(
      bloco,
      'REVERSÃO Lovable? fetchProfileDocUserMap voltou a paginar profiles por OFFSET (.range)',
    ).not.toMatch(/\.range\(/);
  });

  // ── Contrato fail-closed (Codex challenge PR-1): error=null não prova o JSON; shape inválido LANÇA ──
  it('contrato: o helper valida shape/UUID/disjunção e LANÇA (não Map vazio silencioso)', () => {
    expect(helper).toMatch(/throw new Error/);
    expect(helper, 'valida UUID dos user_id').toMatch(/OMIE_SNAPSHOT_UUID_RE/);
    expect(helper, 'valida disjunção doc_to_user × ambiguous_docs').toMatch(/ambiguousDocs\.has\(doc\)/);
  });

  it('canário identidade_snapshot_probe valida o contrato e reprova deploy quebrado (PGRST202/nulls)', () => {
    expect(src, 'canário de deploy da RPC ausente').toContain('identidade_snapshot_probe');
    expect(src, 'canário deve VALIDAR o contrato via parseIdentitySnapshot').toContain('parseIdentitySnapshot(snapProbe)');
    expect(
      src,
      'REGRESSÃO (Codex PR-1): canário voltou a success:true fixo — PGRST202/nulls davam falso-verde',
    ).toMatch(/success: !snapProbeErr && parsedOk/);
  });

  // ── PARIDADE: o MIRROR do helper é idêntico entre src e os DOIS edges (pega reversão do Lovable) ──
  it('PARIDADE: parseIdentitySnapshot idêntico em src × vendas × analytics', () => {
    const h = mirrorBlockNamed(helper, 'omie identity-snapshot-parse');
    expect(mirrorBlockNamed(src, 'omie identity-snapshot-parse'), 'vendas divergiu do helper de src/').toBe(h);
    expect(mirrorBlockNamed(analytics, 'omie identity-snapshot-parse'), 'analytics divergiu do helper de src/').toBe(h);
  });

  // ── P2 (do #1288, MANTIDO): resolveClientUserId fail-safe em transitório nos DOIS modos ──
  it('P2: resolveClientUserId passa throwOnTransient INCONDICIONAL (não só no cursor) e sem catch fail-open', () => {
    const bloco = src.match(/async function resolveClientUserId[\s\S]*?async function getClientAddressPhone/)?.[0] ?? '';
    expect(bloco, 'não achei o corpo de resolveClientUserId (âncora quebrada)').not.toBe('');
    expect(
      bloco,
      'REGRESSÃO P2: resolveClientUserId voltou a condicionar throwOnTransient ao cursor — transitório no incremental vira skip permanente',
    ).not.toMatch(/cursor \?/);
    expect(
      bloco,
      'REGRESSÃO P2: resolveClientUserId não passa mais { throwOnTransient: true } ao ConsultarCliente',
    ).toMatch(/\{ throwOnTransient: true \}/);
    expect(
      bloco,
      'REGRESSÃO P2: voltou o catch que engole o transitório no incremental (fail-open → null cacheado + skip)',
    ).not.toMatch(/catch\s*\(/);
  });
});

// ── PR-2 / achado A2: PROVA POSITIVA `client_to_user` vence o cache de identidade ──────────────────
// O clientCache do syncPedidos vinha só da view `omie_customer_account_map_fresco`, que atesta "existe
// vínculo com menos de 7 dias" mas nunca QUAL documento o provou — vínculo por ausência de
// contraindicação. A migration 20260821192817 adiciona a evidência e faz a RPC devolver `client_to_user`
// com a prova viva; o edge a sobrepõe ao cache. Textual pelo mesmo motivo do resto do arquivo (o deploy
// pelo chat do Lovable pode reverter e commitar a reversão), e sobre a fonte SEM comentários — a prosa
// que explica o achado cita os mesmos tokens que o assert procura.
describe('guardrail money-path: prova positiva client_to_user sobre o cache de identidade (PR-2/A2)', () => {
  const srcCru = read(VENDAS); // a paridade MIRROR precisa dos marcadores, que SÃO comentários
  const src = removerComentarios(srcCru);
  const analytics = removerComentarios(read(ANALYTICS));
  const helper = read(IDENTITY_SNAPSHOT);

  it('sentinela: o stripper não comeu o arquivo (asserts abaixo mediriam vazio)', () => {
    expect(src).toContain('async function resolveClientUserId');
    expect(src.length).toBeGreaterThan(50_000);
    expect(analytics).toContain('async function syncCustomers');
    expect(analytics.length).toBeGreaterThan(30_000);
  });

  it('PARIDADE: aplicarProvaPositivaNoCache idêntico em src × vendas', () => {
    expect(
      mirrorBlockNamed(srcCru, 'omie prova-positiva-cache'),
      'vendas divergiu do helper de src/ (reversão do deploy?)',
    ).toBe(mirrorBlockNamed(helper, 'omie prova-positiva-cache'));
  });

  it('o edge USA o helper: DEFINE o espelho E o CHAMA (≥2 menções)', () => {
    expect(src).toMatch(/function aplicarProvaPositivaNoCache\(/);
    expect(src, 'REGRESSÃO: o edge não chama mais aplicarProvaPositivaNoCache').toMatch(
      /aplicarProvaPositivaNoCache\(clientCache, clientToUser, revokedClientCodes\)/,
    );
    expect(count(src, 'aplicarProvaPositivaNoCache')).toBeGreaterThanOrEqual(2);
  });

  it('o edge destrutura clientToUser E revokedClientCodes do snapshot', () => {
    expect(src).toMatch(
      /const \{ docToUserMap, ambiguousDocs, clientToUser, revokedClientCodes \} = parseIdentitySnapshot\(snap\)/,
    );
  });

  it('a REVOGAÇÃO acontece ANTES de unknownCodes — senão o código podre nunca vai à API', () => {
    // O par indispensável da prova (challenge Codex): a prova positiva só EMITE o código quando a
    // evidência ainda concorda com a linha que alimenta a view, então em estado estável ela sempre
    // concorda e omitir o vínculo podre deixa o cache servindo-o igual. Quem fecha o achado é o
    // `delete` do cache — e ele só tem efeito se acontecer antes de `unknownCodes` ser calculado,
    // porque é `unknownCodes` que decide quem é refeito pelo ConsultarCliente.
    const iProva = src.indexOf('aplicarProvaPositivaNoCache(clientCache');
    const iUnknown = src.indexOf('const unknownCodes = uniqueClientCodes.filter');
    expect(iProva, 'sobreposição/revogação sumiu do syncPedidos').toBeGreaterThan(-1);
    expect(iUnknown, 'âncora quebrada: não achei o cálculo de unknownCodes').toBeGreaterThan(-1);
    expect(iProva, 'REGRESSÃO: a revogação passou a rodar DEPOIS de unknownCodes — vira no-op').toBeLessThan(iUnknown);
  });

  it('a sobreposição vem DEPOIS do pré-load da view — não no lugar dele', () => {
    // Substituir o pré-load pela prova (em vez de sobrepor) jogaria os ~10.822 vínculos frescos sem
    // evidência direto no fallback ConsultarCliente → rate-limit no Omie. A prova é aditiva.
    const iView = src.indexOf("from('omie_customer_account_map_fresco')");
    const iProva = src.indexOf('aplicarProvaPositivaNoCache(clientCache');
    expect(iView, 'REGRESSÃO: o pré-load da view fresca sumiu do syncPedidos').toBeGreaterThan(-1);
    expect(iProva).toBeGreaterThan(-1);
    expect(iProva, 'a prova precisa sobrepor o cache JÁ montado, não substituí-lo').toBeGreaterThan(iView);
  });

  it('resolveClientUserId consulta a PROVA antes do cache (precedência no ponto de decisão)', () => {
    const bloco = src.match(/async function resolveClientUserId[\s\S]*?async function getClientAddressPhone/)?.[0] ?? '';
    expect(bloco, 'âncora quebrada: não achei o corpo de resolveClientUserId').not.toBe('');
    const iProva = bloco.indexOf('clientToUser.get(codigoCliente)');
    const iCache = bloco.indexOf('clientCache.has(codigoCliente)');
    expect(iProva, 'REGRESSÃO A2: resolveClientUserId não consulta mais clientToUser').toBeGreaterThan(-1);
    expect(iCache).toBeGreaterThan(-1);
    expect(iProva, 'REGRESSÃO A2: o cache voltou a ser consultado ANTES da prova positiva').toBeLessThan(iCache);
  });

  it('o writer do analytics grava a EVIDÊNCIA no vínculo document-first', () => {
    // Sem isto a coluna nasce e permanece NULL, client_to_user fica vazio para sempre e o PR inteiro
    // é INERTE — a falha mais provável desta entrega, e a que nenhum erro de runtime denunciaria.
    const i = analytics.indexOf('accountMapByUser.set(userIdByDoc, {');
    expect(i, 'âncora quebrada: não achei o writer da proof-table').toBeGreaterThan(-1);
    const objeto = analytics.slice(i, i + 700);
    expect(objeto, 'REGRESSÃO: o writer voltou a gravar o vínculo SEM o documento que o provou').toMatch(
      /evidence_document_normalized: doc,/,
    );
    expect(objeto).toMatch(/source: "document",/);
  });

  it('o p_account da RPC e o filtro da view usam a MESMA expressão de conta', () => {
    // A falha MAIS PROVÁVEL desta entrega, e a única que não emite erro nenhum: `client_to_user` é
    // filtrado por `account = p_account`, e a coluna guarda 'oben'/'colacor' — o mesmo domínio que a
    // view fresca filtra. Se um lado passasse o rótulo cru do run ('vendas'/'colacor_vendas', como o
    // omie-analytics-sync faz de propósito, já que só usa doc_to_user, que é global), a prova voltaria
    // VAZIA para sempre e a correção seria inerte em silêncio — indistinguível do estado de hoje.
    expect(src, 'a RPC precisa receber a MESMA variável de conta que filtra a view').toMatch(
      /rpc\('omie_sync_identity_snapshot', \{ p_account: account \}\)/,
    );
    expect(src, 'REGRESSÃO: o pré-load da view deixou de filtrar pela mesma variável').toMatch(
      /\.eq\('account', account\)/,
    );
  });

  it('o canário de deploy reporta a cobertura da prova (o sensor da fase seguinte)', () => {
    expect(src, 'sem clientes_provados não há como saber se a prova saiu do zero em produção').toContain(
      'clientes_provados: clientesProvados',
    );
    expect(src, 'sem codigos_revogados não há como medir o achado se manifestando').toContain(
      'codigos_revogados: codigosRevogados',
    );
  });
});

// ── P0-B-bis PR-1 (omie-sync self-service USA a view fresca account-correta + helper espelhado) ──
// O pedido self-service (conta colacor_sc) resolvia a identidade Omie pelo espelho poluído omie_clientes
// (mix de contas, rótulo 'colacor' mentiroso) e fallback registros:1 (last-write-wins). Migrado p/ a view
// fresca omie_customer_account_map_fresco + fallback API fail-closed (registros:2, rejeita doc-ambíguo)
// via helper puro espelhado. A paridade textual aqui pega a reversão do deploy do Lovable (mesma armadilha
// do #1272). Ver docs/superpowers/plans/2026-07-09-omie-sync-self-service-view-fresca-pr1.md.
const OMIE_SYNC = 'supabase/functions/omie-sync/index.ts';
const SYNC_IDENTIDADE = 'src/lib/omie/omie-sync-identidade.ts';

describe('guardrail money-path: omie-sync self-service USA view fresca account-correta (P0-B-bis PR-1)', () => {
  const src = read(OMIE_SYNC);
  const helper = read(SYNC_IDENTIDADE);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('syncClienteOmie');
    expect(helper).toContain('decidirIdentidadeSelfService');
  });

  it('o helper puro existe e exporta decidirIdentidadeSelfService', () => {
    expect(helper).toMatch(/export function decidirIdentidadeSelfService/);
  });

  it('o edge USA o helper: define o espelho MIRROR E o chama (≥2 menções)', () => {
    expect(src, 'edge não define mais o helper espelhado de identidade').toMatch(/function decidirIdentidadeSelfService/);
    expect(
      src,
      'REGRESSÃO: edge não chama mais decidirIdentidadeSelfService — voltou a usar o espelho direto?',
    ).toMatch(/decidirIdentidadeSelfService\(/);
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/decidirIdentidadeSelfService\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `decidirIdentidadeSelfService(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(src, 'decidirIdentidadeSelfService'),
      'REGRESSÃO: a identidade é decidida e DESCARTADA — o espelho direto volta a mandar',
    ).toBe('ok');
    expect(
      count(src, 'decidirIdentidadeSelfService'),
      'helper deve ser DEFINIDO e CHAMADO (≥2 menções)',
    ).toBeGreaterThanOrEqual(2);
  });

  it('LÊ a view fresca account-correta (colacor_sc); omie_clientes só resta como WRITER', () => {
    // As 3 leituras money-path (pedido, vendedor, check_client) usam a view fresca por conta, mais a 4ª da onda D
    // 4b-3: `conferirVinculoOS` (o código da OS é do titular?), e a 5ª do 2.2 PR-A2: `vendedorDaOsRecibo` (o
    // vendedor da OS do recibo, pelo TITULAR congelado).
    expect(
      count(src, '.from("omie_customer_account_map_fresco")'),
      'REVERSÃO Lovable? sumiu leitura da view fresca account-correta (esperado 5: pedido, vendedor, check_client, conferirVinculoOS, vendedorDaOsRecibo)',
    ).toBe(5);
    // O filtro de conta é o fail-closed por-conta. Codex P2: contar == 3 (uma por leitura), não um toMatch
    // genérico — senão o pedido poderia perder o filtro e o teste passar só porque check_client o mantém.
    expect(
      count(src, '.eq("account", "colacor_sc")'),
      'cada uma das 5 leituras da view DEVE filtrar account=colacor_sc (fail-closed por-conta)',
    ).toBe(5);
    // [Fatia 4] O write-back saiu do espelho p/ a RPC: este edge não toca mais omie_clientes, em via
    // nenhuma. Zero é o teto — qualquer reaparição é reversão de deploy do Lovable ou regressão.
    expect(
      count(src, '.from("omie_clientes")'),
      'REGRESSÃO: omie_clientes voltou ao omie-sync (o write-back migrou p/ register_carteira_member na Fatia 4)',
    ).toBe(0);
    // O write-back continua existindo — só mudou de destino. Some-lo silenciosamente deixaria o vínculo
    // do self-service sem registro nenhum (nem ledger, nem proof).
    expect(
      src,
      'REGRESSÃO: sumiu o write-back do vínculo self-service (deveria chamar register_carteira_member)',
    ).toMatch(/\.rpc\("register_carteira_member"/);
    // A conta é o coração do fail-closed: colacor_sc é a conta que TODO este caminho consulta. Gravar
    // com outra conta anexaria o cliente ao vendedor errado.
    expect(
      src,
      'REGRESSÃO: o write-back do self-service não grava mais na conta colacor_sc',
    ).toMatch(/register_carteira_member"[\s\S]{0,200}p_account:\s*"colacor_sc"/);
  });

  it('fallback API do PEDIDO é fail-closed: registros:2 + guard de truncamento (não 1=last-write-wins)', () => {
    // Ancorado no log único do pedido self-service (evita casar outros handlers que legitimamente usam :1).
    expect(
      src,
      'REVERSÃO Lovable? o fallback do pedido self-service não usa mais registros_por_pagina:2',
    ).toMatch(/buscando no Omie por CPF\/CNPJ[\s\S]{0,300}registros_por_pagina:\s*2/);
    expect(
      src,
      'REGRESSÃO: o fallback do pedido self-service voltou a registros_por_pagina:1 (last-write-wins)',
    ).not.toMatch(/buscando no Omie por CPF\/CNPJ[\s\S]{0,300}registros_por_pagina:\s*1/);
    // Codex P1: registros:2 não prova unicidade se truncado → o edge deriva omieTruncado de total_de_paginas
    // e passa ao helper. Sem isso, [200,200] na pág.1 esconderia um 201 na pág.2 (chuta 200).
    expect(
      src,
      'REGRESSÃO: sumiu o guard de truncamento (total_de_paginas → omieTruncado) — furo do registros:2 reaberto',
    ).toMatch(/omieTruncado\s*=\s*\(searchResult\.total_de_paginas[\s\S]{0,140}omieTruncado/);
  });

  it('fail-closed em doc-ambíguo presente (não chuta o 1º código na duplicata-CNPJ)', () => {
    expect(src, 'sumiu o ramo fail-closed doc-ambíguo do pedido').toMatch(/erro === "doc-ambíguo"/);
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO ao helper de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'omie-sync-identidade'),
      'edge divergiu do helper de src/ — o Lovable reescreveu a lógica de identidade no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'omie-sync-identidade'));
  });
});

// ── P0-B-bis PR-2 (omie-vendas-sync syncPedidos: cache codigo->user pela view fresca account-correta) ──
// O cache que resolve codigo_cliente->user_id nos pedidos vinha do espelho poluído omie_clientes SEM filtro
// de conta. Código Omie é numerado POR conta → o mesmo número em contas diferentes colidia na chave global
// do cache e mapeava o user_id ERRADO (bug #4 do design; o espelho é sobrescrito ao longo do dia pelos
// writers colacor_sc, então a colisão é intermitente). Migrado p/ a view fresca account-correta
// (.eq('account', account)) + .order estável no .range (armadilha PostgREST). A paridade textual aqui pega
// a reversão do deploy do Lovable. As leituras de omie_clientes em ~:1703/~:2393 são o guard
// codeBelongsToWrongAccount (P0-A, precisa ver TODAS as contas) — FORA desta PR, intocadas. Ver design §4/§5.
const VENDAS_SYNC = 'supabase/functions/omie-vendas-sync/index.ts';

describe('guardrail money-path: syncPedidos resolve user pela view fresca account-correta (P0-B-bis PR-2)', () => {
  const src = read(VENDAS_SYNC);

  it('sentinela: leu o arquivo real (edge)', () => {
    expect(src).toContain('syncPedidos');
    expect(src).toContain('clientCache');
  });

  it('o cache codigo->user vem da VIEW FRESCA account-correta, por conta, paginado por KEYSET', () => {
    // Exige a cadeia keyset completa: from(fresco) → eq(account) → gt(codigo) → limit. Fecha o furo Codex P3
    // (o regex antigo não exigia paginação: remover o .limit truncaria o cache em 1 página e passaria).
    expect(
      src,
      'REVERSÃO Lovable? o cache do syncPedidos não lê a view fresca por conta com paginação keyset (.gt+.limit)',
    ).toMatch(/from\('omie_customer_account_map_fresco'\)[\s\S]{0,180}\.eq\('account', account\)[\s\S]{0,80}\.gt\('omie_codigo_cliente'[\s\S]{0,80}\.limit\(/);
  });

  it('o pré-load do cache é FAIL-CLOSED em erro de query (não engole o error → cache parcial, Codex P2)', () => {
    expect(
      src,
      'REGRESSÃO: o pré-load engole o erro da query — cache parcial silencioso → rate-limit no fallback',
    ).toMatch(/if \(cacheErr\) throw new Error/);
  });

  it('o cache NÃO voltou a carregar do espelho poluído omie_clientes (anti-reversão do bug #4)', () => {
    expect(
      src,
      'REGRESSÃO: o cache do syncPedidos voltou a carregar do espelho omie_clientes (bug #4 reaberto)',
    ).not.toMatch(/Client cache from omie_clientes/);
    expect(
      src,
      'sentinela do log novo: o cache reporta a fonte account-correta',
    ).toMatch(/Client cache from omie_customer_account_map_fresco/);
  });

  // [2026-07-16] O assert que travava a NÃO-migração do guard `codeBelongsToWrongAccount` saiu com o
  // guard. Ele exigia que o guard lesse o espelho por user SEM filtro de conta — correto para a ideia
  // ("filtrar só a conta-alvo o desligaria"), mas a leitura sem filtro é justamente o que trazia a
  // linha rotulada 'colacor' com o código OBEN e produzia a prova positiva FALSA. O guard foi removido
  // (ver o invariante do espelho no topo); esta via segue vigiada pelo assert do cache acima.
});

// ── Fencing token do lease do backfill (vendas_sync_cursor, migration 20261015221600) ──
// O banco recusa o worker que perdeu o lease; a edge tem de (a) usar SÓ as RPCs cercadas e passar o
// token, (b) PARAR o laço quando o heartbeat volta 'perdido' e (c) não chamar o finish nesse caso.
// O lado SQL está provado no PG17 (db/test-vendas-sync-cursor-fencing.sh) e os helpers no Deno
// (cursor-lease_test.ts); aqui fica o WIRING, contra a reversão do bot do Lovable.
const VENDAS_LEASE = 'supabase/functions/omie-vendas-sync/cursor-lease.ts';

describe('guardrail money-path: backfill de pedidos usa o lease CERCADO (fencing token)', () => {
  const edge = removerComentarios(read(VENDAS_SYNC));
  const lease = removerComentarios(read(VENDAS_LEASE));

  it('sentinela: leu os arquivos reais', () => {
    expect(edge).toContain('syncPedidos');
    expect(lease).toContain('export async function heartbeatVendasCursor');
  });

  it('as 4 chamadas são às RPCs _fenced, com o token em heartbeat/finish/release', () => {
    for (const nome of ['lease_acquire', 'heartbeat', 'finish', 'release']) {
      expect(lease, `cursor-lease.ts não chama vendas_sync_${nome}_fenced`).toContain(`db.rpc("vendas_sync_${nome}_fenced"`);
    }
    expect(lease, 'cursor-lease.ts não chama vendas_sync_registrar_falhas_fenced').toContain('db.rpc("vendas_sync_registrar_falhas_fenced"');
    expect(count(lease, 'p_lease_token: lease.leaseToken'), 'heartbeat/finish/release/registrar têm de mandar o token').toBe(4);
  });

  it('nenhuma chamada às RPCs ANTIGAS (sem cerca) sobrou na edge ou no módulo', () => {
    const antigas = /\.rpc\(\s*['"]vendas_sync_(lease_acquire|heartbeat|finish|release)['"]/;
    expect(edge, 'REVERSÃO Lovable? a edge voltou a chamar a RPC de lease sem cerca').not.toMatch(antigas);
    expect(lease).not.toMatch(antigas);
  });

  it('o laço PARA quando o heartbeat não confirma a posse (perdido OU erro)', () => {
    // Ancorado como a 1ª instrução do `while` da paginação: um `break` embrulhado em outro bloco
    // (`do { … } while (false)`) sairia só do bloco e a paginação seguiria (challenge Codex, P3).
    expect(
      edge,
      'REGRESSÃO: o syncPedidos não para o laço sem posse confirmada — o zumbi seguiria trabalhando na janela do sucessor',
    ).toMatch(
      /while \(pagesProcessed < maxPages\) \{\s*if \(cursor\) \{\s*const posse = await heartbeatVendasCursor\([^)]*cursor\.lease, pagina\);\s*if \(posse === 'perdido'\) \{ leasePerdido = true; break; \}\s*if \(posse === 'erro'\) \{ lastErrorKind = 'transient';(?: lastErrorMessage = [^;{}]+;)? break; \}/,
    );
    expect(edge, 'lease perdido não pode contar como janela completa').toContain('const complete = reachedEnd && !leasePerdido;');
  });

  it('falha honesta: o failed[] da página é REGISTRADO na janela e, sem confirmação, a invocação LANÇA', () => {
    expect(lease, 'cursor-lease.ts não chama a RPC cercada de registro').toContain('db.rpc("vendas_sync_registrar_falhas_fenced"');
    expect(
      edge,
      'REGRESSÃO: os pedidos falhos voltaram a ser só log — a janela fecharia completa com pedido perdido',
    ).toMatch(
      /if \(cursor && fails\.length > 0\) \{\s*const registro = await registrarFalhasVendasCursor\([^)]*falhasDaPagina\(fails, pagina\)\);\s*if \(registro === 'perdido'\) \{ leasePerdido = true; break; \}\s*if \(registro === 'erro'\) \{\s*throw new Error\(/,
    );
  });

  it('pendência PROVADA: o lote é pré-registrado ANTES de criar_pedidos_com_itens (2º challenge Codex, P2)', () => {
    const iPre = edge.indexOf('pendenciasDoLote(pedidosRpc, pagina)');
    const iRpc = edge.indexOf("supabase.rpc('criar_pedidos_com_itens', { p_pedidos: pedidosRpc })");
    expect(iPre, 'REGRESSÃO: sumiu o pré-registro das pendências do lote').toBeGreaterThan(-1);
    expect(iRpc, 'sentinela: a chamada da RPC de pedidos mudou de forma').toBeGreaterThan(-1);
    expect(iPre, 'REGRESSÃO: o pré-registro foi para DEPOIS da gravação — volta o intervalo em que o pedido some').toBeLessThan(iRpc);
    // Forma EXATA, ancorada no início do bloco da RPC: `if (cursor && false)` ou outro desvio deixaria o
    // pré-registro inalcançável com o texto ainda presente (3º challenge Codex, P7).
    expect(edge, 'o pré-registro tem de rodar em TODO lote do modo cursor, e sem confirmação LANÇAR antes de gravar').toMatch(
      /if \(pedidosRpc\.length > 0\) \{\s*if \(cursor\) \{\s*const pendencias = pendenciasDoLote\(pedidosRpc, pagina\);\s*if \(pendencias\.length > 0\) \{\s*const pre = await registrarFalhasVendasCursor\(supabase, account, cursor\.df, cursor\.dt, cursor\.lease, pendencias\);\s*if \(pre === 'perdido'\) \{ leasePerdido = true; break; \}\s*if \(pre === 'erro'\) \{\s*throw new Error\(/,
    );
  });

  it('o finish NÃO é chamado com lease perdido', () => {
    expect(
      edge,
      'REGRESSÃO: o finish voltou a ser chamado incondicionalmente depois do syncPedidos',
    ).toMatch(/r\.leasePerdido\s*\?\s*"lease_perdido"\s*:\s*await finishVendasCursor\(/);
  });
});

// ── P0-B-bis (incidente carteira, ponta 1/2): o writer popula o vendedor de recomendacoes NA PROOF ──
// A carteira estava 100% Hunter: o writer gravava omie_codigo_vendedor lendo só c.codigo_vendedor (raiz
// vazio) → proof NULL → todo cliente órfão. O vendedor mora em recomendacoes.codigo_vendedor. O writer
// popula o vendedor SÓ na PROOF (document-first, account-safe) via helper extrairCodigoVendedor (Codex R2:
// recomendacoes é autoritativa, só inteiro safe positivo). O mirror code-first NÃO recebe (Codex BLOCKou
// popular o mirror inseguro). A ponta 2/2 (carteira-rebuild LER a proof) é PR próprio — o rebuild tem
// consolidação B-lite (herança cross-account) que exige redesign account-safe (Codex R2: 3 P1).
const ANALYTICS_V = 'supabase/functions/omie-analytics-sync/index.ts';
const VEND_HELPER = 'src/lib/omie/codigo-vendedor.ts';

describe('guardrail money-path: writer popula vendedor de recomendacoes na PROOF (P0-B-bis)', () => {
  const analytics = read(ANALYTICS_V);
  const helper = read(VEND_HELPER);

  it('sentinela: leu os arquivos reais', () => {
    expect(analytics).toContain('syncCustomers');
    expect(helper).toContain('extrairCodigoVendedor');
  });

  it('o helper puro existe e exporta extrairCodigoVendedor', () => {
    expect(helper).toMatch(/export function extrairCodigoVendedor/);
  });

  it('o writer USA o helper espelhado na PROOF (define + chama), NÃO o campo raiz cru', () => {
    expect(analytics, 'sumiu a definição espelhada do helper').toMatch(/function extrairCodigoVendedor/);
    expect(
      analytics,
      'REVERSÃO Lovable? a proof não usa mais extrairCodigoVendedor (vendedor volta a NULL → carteira Hunter)',
    ).toMatch(/omie_codigo_vendedor: extrairCodigoVendedor\(c\),\s*\n\s*source: "document"/);
    expect(count(analytics, 'extrairCodigoVendedor'), 'helper deve ser DEFINIDO e CHAMADO (≥2)').toBeGreaterThanOrEqual(2);
  });

  it('PARIDADE: o bloco espelhado do helper é IDÊNTICO ao src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(analytics, 'omie-codigo-vendedor'),
      'edge divergiu do helper de src/ — Lovable reescreveu a extração do vendedor?',
    ).toBe(mirrorBlockNamed(helper, 'omie-codigo-vendedor'));
  });
});

// ── P0-B-bis (incidente carteira, ponta 2/2): carteira-rebuild LÊ o vendedor da PROOF oben ──
// O rebuild deixou de tirar o vendedor do espelho poluído (omie_clientes.omie_codigo_vendedor, NULL) e
// passou a lê-lo da view fresca account-correta omie_customer_account_map_fresco(account='oben'). A LISTA
// de membros continua do espelho (preserva a herança B-lite + cobertura). Guards fail-closed: proof oben
// anômala (vazia/<50%/0-vendedor) OU resultado 100% Hunter → aborta ANTES de escrever (não zera a carteira).
const REBUILD = 'supabase/functions/carteira-rebuild/index.ts';
const REBUILD_HELPER = 'src/lib/carteira/rebuild-helpers.ts';

describe('guardrail money-path: carteira-rebuild lê o vendedor da PROOF oben (P0-B-bis ponta 2/2)', () => {
  const rebuild = read(REBUILD);
  const rebuildHelper = read(REBUILD_HELPER);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(rebuild).toContain('computeCarteira');
    expect(rebuildHelper).toContain('coerceCodigoVendedor');
  });

  it('o VENDEDOR vem da view fresca account=oben (4ª leitura money-path), não do espelho poluído', () => {
    expect(
      rebuild,
      'REVERSÃO Lovable? sumiu a leitura da proof fresca account-correta (vendedor volta ao espelho NULL → carteira Hunter)',
    ).toMatch(/from\(['"]omie_customer_account_map_fresco['"]\)[\s\S]{0,220}\.eq\(['"]account['"],\s*['"]oben['"]\)/);
  });

  // D1/D6: o outro lado do join TEM de ser account-scoped. Esta é a única defesa contra a remoção do filtro:
  // a quarentena do conflito (D2) NÃO pega o caso mais perigoso — um código oben que casa com UMA única linha
  // de outra conta resolve users.size===1 → source='omie', eligible=true, vendedor ERRADO, sem conflito nenhum
  // (misatribuição SILENCIOSA). O helper puro não pode detectá-la: ele só vê o mapa que o edge lhe entrega.
  it('D1: o omie_vendedor_map é lido account-scoped (oben) — sem isso o join cruza namespaces de conta', () => {
    expect(
      rebuild,
      'REVERSÃO Lovable? sumiu o .eq(omie_account, oben) do vendedor_map — código oben pode casar com linha colacor/colacor_sc de OUTRO vendedor → source=omie + eligible=true + vendedor ERRADO, sem sinal de conflito',
    ).toMatch(/from\(['"]omie_vendedor_map['"]\)[\s\S]{0,160}\.eq\(['"]omie_account['"],\s*['"]oben['"]\)/);
  });

  // D3: sem Hunter o helper não emite órfão NEM conflito (owner_user_id é NOT NULL) → ~4162 membros sem row →
  // upsert-only preserva o assignment ANTIGO (stale). Nenhum guard de cardinalidade pega (contam linhas).
  it('D3: aborta quando carteira_hunter_user_id está ausente (senão órfão/conflito somem → stale)', () => {
    expect(
      rebuild,
      'sumiu o guard fail-closed de Hunter ausente — órfãos e conflitos ficariam sem row e o assignment antigo seguiria válido',
    ).toMatch(/if\s*\(!hunterUserId\)\s*\{[\s\S]{0,200}failLease\(/);
  });

  // D4: a pós-condição prova o CONJUNTO (os outros guards contam LINHAS e são cegos ao membro omitido).
  it('D4: pós-condição de cobertura roda sobre o payload real e ANTES do upsert', () => {
    expect(rebuild, 'sumiu a chamada de verificarCobertura').toMatch(/verificarCobertura\(membroIds,\s*rows\)/);
    expect(
      rebuild,
      'cobertura não aborta o run — membro sem row entraria como assignment antigo STALE',
    ).toMatch(/if\s*\(!cobertura\.ok\)[\s\S]{0,160}failLease\(/);
    const iCobertura = rebuild.indexOf('verificarCobertura(membroIds, rows)');
    // ancora no UPSERT (não em qualquer acesso à tabela): a trava de saída do bootstrap também lê
    // carteira_assignments (count omie elegível) ANTES daqui, e um indexOf genérico casaria com ela.
    const iUpsert = rebuild.indexOf(".from('carteira_assignments').upsert(");
    expect(iCobertura, 'âncora: não achei a chamada de verificarCobertura').toBeGreaterThan(-1);
    expect(iUpsert, 'âncora: não achei o upsert de carteira_assignments').toBeGreaterThan(-1);
    expect(iCobertura, 'a cobertura é verificada DEPOIS do upsert — inútil: o stale já foi gravado').toBeLessThan(iUpsert);
  });

  it('A LISTA de membros vem do carteira_membership_ledger, COM identity_state (Fatia 1 + 2)', () => {
    expect(
      rebuild,
      'REVERSÃO Lovable? a LISTA de membros não vem mais do ledger — voltou ao espelho omie_clientes?',
    ).toMatch(/from\(['"]carteira_membership_ledger['"]\)[\s\S]{0,80}select\(['"]user_id,\s*identity_state['"]\)/);
  });

  // ── P0-B-bis Fatia 2 (quarantine). O erro CATASTRÓFICO seria filtrar o quarantinado no BANCO: o membro
  // sumiria da entrada e o upsert-only (sem DELETE) preservaria o assignment antigo STALE — vendedor errado,
  // válido, cobrando comissão. É o mecanismo exato pelo qual o Codex refutou a opção A′ deste épico.
  it('o rebuild NÃO filtra identity_state no banco — o membro quarantinado TEM que vir na lista', () => {
    const selectLedger = /from\(['"]carteira_membership_ledger['"]\)[\s\S]{0,200}?\.range\(/;
    const bloco = rebuild.match(selectLedger)?.[0] ?? '';
    expect(bloco, 'sentinela: não achei o bloco de leitura do ledger').toContain('carteira_membership_ledger');
    expect(
      bloco,
      'REGRESSÃO GRAVE: o rebuild passou a filtrar identity_state no banco → o membro quarantinado SOME da entrada → o upsert-only deixa o assignment antigo STALE (vendedor errado cobrando comissão). Filtre em memória (extrairQuarantinados), nunca na query.',
    ).not.toMatch(/\.(eq|neq|in|not|filter)\(\s*['"]identity_state['"]/);
  });

  it('o quarantine é aplicado às rows finais (máscara ligada — não é dead code)', () => {
    expect(rebuild, 'sumiu a extração dos quarantinados do ledger').toContain('extrairQuarantinados(ledgerRows)');
    expect(
      rebuild,
      'REVERSÃO: as rows finais não passam mais por aplicarMascaras(flaggeds, quarantinados) → quarantine inerte, ambíguo volta a gerar comissão',
    ).toMatch(/aplicarMascaras\(assignments,\s*flaggeds,\s*quarantinados\)/);
  });

  it('o consumo de identity_state é FAIL-CLOSED (!== verified), não === ambiguous', () => {
    expect(
      rebuildHelper,
      'FAIL-OPEN: extrairQuarantinados passou a testar um estado específico — estado futuro/NULL deixaria de quarantinar',
    ).toMatch(/identity_state\s*!==\s*['"]verified['"]/);
  });

  it('anti-reversão: o carteira-rebuild NÃO lê mais omie_clientes em lugar nenhum (nem lista, nem vendedor)', () => {
    expect(
      rebuild,
      'REGRESSÃO: o carteira-rebuild voltou a ler o espelho poluído omie_clientes (lista ou vendedor)',
    ).not.toMatch(/from\(['"]omie_clientes['"]\)/);
  });

  it('guards presentes E USADOS — não ignorados (wiring, P2 Codex)', () => {
    expect(rebuild, 'guard pré não usa proofCrua como denominador (#4)').toMatch(/avaliarGuardProof\(\{\s*proofCrua/);
    expect(rebuild, 'retorno do guard pré ignorado').toContain('guardPre.abortar');
    expect(rebuild, 'sumiu o guard comparativo pós-compute (#1/#2)').toMatch(/avaliarGuardResultado\(\{\s*omieElegivelNovo/);
    expect(rebuild, 'retorno do guard pós ignorado').toContain('guardPos.abortar');
    expect(rebuild, 'guard pós não filtra por eligible — conta inelegíveis (#3)').toMatch(/r\.source === 'omie' && r\.eligible/);
    expect(rebuild, 'sumiu a leitura de count (proof crua + carteira atual)').toContain("count: 'exact'");
  });
  it('hardening: BOOTSTRAP trava a SAÍDA vs a carteira atual — presente, alimentada e com escape (Codex R4)', () => {
    // O furo R4: o >0 sozinho gravava carteira ~Hunter no bootstrap (perda de vendedor grande / flaggeds em massa
    // / corrupção de 1 código). Agora o guard recebe omieAtual (count omie elegível da carteira) + forcado; o ramo
    // bootstrap aborta se a carteira omie elegível encolher < 80% da atual, salvo &force=1.
    expect(
      rebuild,
      'REGRESSÃO: o guard pós não recebe mais omieAtual+forcado — bootstrap voltaria a gravar só com >0 (furo R4)',
    ).toMatch(/avaliarGuardResultado\(\{[\s\S]{0,160}omieAtual,\s*forcado\s*\}\)/);
    expect(
      rebuild,
      'REGRESSÃO: sumiu a leitura da carteira atual (count omie elegível) — denominador da trava fica vazio',
    ).toMatch(/from\('carteira_assignments'\)[\s\S]{0,120}\.eq\('source', 'omie'\)[\s\S]{0,60}\.eq\('eligible', true\)/);
    expect(
      rebuild,
      'REGRESSÃO: a leitura da carteira atual não é mais condicional a autorizado — I/O inerte + fail-closed espúrio no cron (Codex R4b P2-6a)',
    ).toMatch(/if \(autorizado\) \{[\s\S]{0,240}from\('carteira_assignments'\)/);
    expect(
      rebuild,
      'REGRESSÃO: o flag &force=1 não é lido/gated — reset legítimo perderia o escape (ou staff comum forçaria)',
    ).toMatch(/forcado = params\.get\('force'\) === '1' && via/);
    // o guard de cobertura da FONTE foi REMOVIDO (media a coisa errada — Codex R4 rejeitou): não pode reaparecer.
    expect(rebuild, 'avaliarGuardCobertura voltou ao edge — mede a fonte, não a saída (Codex R4)').not.toContain('avaliarGuardCobertura');
    expect(rebuildHelper, 'avaliarGuardCobertura voltou ao helper de src/').not.toContain('avaliarGuardCobertura');
  });
  it('HIGH-WATER: o baseline é persistido ANTES do upsert e de forma FATAL (Codex R6 P1 — erosão por persistência falha)', () => {
    // A ordem antiga (carteira → baseline não-fatal) perdia o high-water quando a gravação falhava: o run
    // seguinte lia a carteira DEGRADADA como omieAtual e deixava cair mais 20% sem force (2747→2198→1759).
    const iBaseline = rebuild.indexOf("key: 'carteira_omie_baseline'");
    const iUpsert = rebuild.indexOf(".from('carteira_assignments').upsert(");
    expect(iBaseline, 'âncora: não achei a persistência do baseline').toBeGreaterThan(-1);
    expect(iUpsert, 'âncora: não achei o upsert da carteira').toBeGreaterThan(-1);
    expect(iBaseline, 'REGRESSÃO: o baseline voltou a ser persistido DEPOIS do upsert — erosão por falha de persistência reabre').toBeLessThan(iUpsert);
    expect(
      rebuild,
      'REGRESSÃO: a falha ao persistir o baseline voltou a ser não-fatal (console.warn) — sem high-water, o próximo run eroderia',
    ).not.toMatch(/falha ao persistir baseline \(nao-fatal\)/);
    expect(
      rebuild,
      'a falha de persistência do baseline não aborta via failLease',
    ).toMatch(/persistir baseline: \$\{bErr\.message\}/);
    // Guardrail (Codex R8 P3): com o high-water gravado ANTES do upsert, um run que falha JÁ moveu a
    // referência — a resposta de erro precisa dizer isso, senão o operador não sabe que o baseline subiu.
    expect(
      rebuild,
      'a resposta de erro do upsert parcial não reporta baseline_persisted — run falho move a referência em silêncio',
    ).toMatch(/baseline_persisted: guardPos\.novoBaseline/);
    expect(
      rebuild,
      'a resposta de erro não reporta baseline_anterior — sem o par, não dá p/ ver que a referência mudou',
    ).toMatch(/baseline_anterior: baselinePersistido/);
  });

  it('guard comparativo vem ANTES do upsert da carteira (não movido p/ depois — P2 Codex)', () => {
    const iGuard = rebuild.indexOf('avaliarGuardResultado({');
    const iUpsert = rebuild.indexOf("from('carteira_assignments').upsert(");
    expect(iGuard, 'avaliarGuardResultado não encontrado').toBeGreaterThan(0);
    expect(iUpsert, 'upsert da carteira não encontrado').toBeGreaterThan(0);
    expect(iGuard, 'guard comparativo foi movido p/ DEPOIS do upsert').toBeLessThan(iUpsert);
  });
  it('baseline persistido + bootstrap flag presentes E USADOS (Codex R2-R3)', () => {
    expect(rebuild, 'sumiu a leitura do baseline persistido').toContain("'carteira_omie_baseline'");
    expect(rebuild, 'guard não recebe baselinePersistido + autorizado').toMatch(/avaliarGuardResultado\(\{[\s\S]{0,140}baselinePersistido,\s*autorizado,\s*omieAtual/);
    expect(rebuild, 'params não vem do query string da request').toMatch(/params = new URL\(req\.url\)\.searchParams/);
    expect(rebuild, 'flag de bootstrap não é lida do query param').toMatch(/params\.get\('bootstrap'\) === '1'/);
    expect(rebuild, 'baseline não é PERSISTIDO após o upsert (catraca volta)').toMatch(/upsert\(\{\s*key: 'carteira_omie_baseline'/);
    // R3 #2: a flag é gated em service_role/cron (não staff comum — employee comprometido não força bootstrap)
    expect(rebuild, 'flag de bootstrap não é gated por auth.via').toMatch(/auth\.via === 'service_role'/);
    // R3 P2: o baseline lido é VALIDADO (corrompido → aborta, não vira valor inseguro)
    expect(rebuild, 'baseline lido não é validado (parseBaselineSaudavel)').toContain('parseBaselineSaudavel(');
    expect(rebuild, 'baseline corrompido não aborta').toMatch(/baselinePersistido === null/);
  });

  it('hardening: owner account-safe — omie_vendedor_map filtrado por omie_account=oben', () => {
    // omie_vendedor_map É por-conta (o MESMO vendedor tem código distinto em oben/colacor/colacor_sc).
    // Como o código do cliente vem da proof oben, o mapa código→owner tem de ser oben também.
    expect(
      rebuild,
      'REGRESSÃO: o mapa código→owner voltou a ler TODAS as contas — código colidente mapearia owner não-oben',
    ).toMatch(/from\(['"]omie_vendedor_map['"]\)[\s\S]{0,120}\.eq\(['"]omie_account['"],\s*['"]oben['"]\)/);
  });

  it('PARIDADE: as funções de load espelhadas são IDÊNTICAS ao src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(rebuild, 'carteira-load'),
      'edge divergiu de rebuild-helpers.ts — Lovable reescreveu o load/guard?',
    ).toBe(mirrorBlockNamed(rebuildHelper, 'carteira-load'));
  });

  // ── CANÁRIA DE DEPLOY (?canary=1) — prova o que está SERVIDO (a paridade textual só cobre a FONTE) ──
  describe('canária de deploy ?canary=1', () => {
    const bloco = rebuild.match(/searchParams\.get\('canary'\) === '1'\)[\s\S]*?\n {2}\}/)?.[0] ?? '';

    it('sentinela: o bloco da canária existe no edge', () => {
      expect(bloco, 'sumiu a canária ?canary=1 — sem ela não há prova do DEPLOY, só da fonte').not.toBe('');
    });

    it('roda o helper REAL (computeCarteira + verificarCobertura + avaliarGuardResultado), não uma reimplementação', () => {
      expect(bloco, 'canária não chama computeCarteira — não provaria o helper deployado').toContain('computeCarteira(');
      expect(bloco, 'canária não chama verificarCobertura').toContain('verificarCobertura(');
      // Codex R5 P2: sem exercitar o guard, um deploy VELHO (sem omieAtual/forcado) roda computeCarteira e
      // verificarCobertura igual → canária verde apesar da trava de saída ter sumido no deploy.
      expect(
        bloco,
        'canária não exercita avaliarGuardResultado — não discrimina um deploy sem a trava de saída do bootstrap',
      ).toContain('avaliarGuardResultado(');
    });

    it('o `expected` casa a verdade-base provada em rebuild-helpers.test.ts (senão a canária mente verde)', () => {
      expect(bloco).toMatch(/membroConflitadoPresente: true/);
      expect(bloco).toMatch(/conflitadoSource: 'hunter_orphan'/);
      expect(bloco).toMatch(/conflitadoEligible: false/);
      expect(bloco).toMatch(/conflitadoCodigo: 222/);
      expect(bloco).toMatch(/coberturaOk: true/);
      // trava de saída do bootstrap: aborta sem force, passa com force, e o baseline herda o MAIOR dos três.
      expect(bloco, 'expected não cobre o abort sem force').toMatch(/guardSemForceAborta: true/);
      expect(bloco, 'expected não cobre o escape com &force=1').toMatch(/guardComForcePassa: true/);
      expect(bloco, 'expected não cobre o baseline herdando o atual (erosão acumulada)').toMatch(/guardBaselineHerdaAtual: 2747/);
    });

    it('a canária expõe o VERSION MARKER `contrato` E o guia manda o verificador exigir esse VALOR (Codex R6/R7 P2)', () => {
      expect(
        bloco,
        'sumiu o marcador `contrato` — um deploy integralmente velho responderia ok:true e a canária não discriminaria',
      ).toMatch(/contrato: 'trava-saida-v1'/);
      // O marcador só fecha o furo se o CONSUMIDOR exigir o valor. Sem isto, o produtor emite e o
      // procedimento documentado segue aceitando `ok` sozinho — foi exatamente o que o Codex R7 bloqueou.
      // Matchers ANCORADOS (Codex R8 P3): um `toContain` solto aceitaria o valor em qualquer trecho do doc.
      const deployDoc = read('docs/agent/deploy.md');
      expect(
        deployDoc,
        'o guia não instrui a exigir o PREDICADO COMPLETO (canary === true E contrato === ... E ok === true)',
      ).toMatch(/canary === true\s+E\s+contrato === '<marcador da fatia>'\s+E\s+ok === true/);
      expect(
        deployDoc,
        'a LINHA da tabela do carteira-rebuild não fixa o contrato trava-saida-v1 — o verificador não sabe o valor esperado',
      ).toMatch(/\|\s*`carteira-rebuild`\s*\|[^|]*\|\s*`trava-saida-v1`\s*\|/);
    });

    it('a fixture tem o CONFLITO (código 222 → 2 vendedores) — é o que discrimina velho×novo', () => {
      expect(bloco, 'fixture sem código repetido p/ 2 user_ids → canária não discrimina deploy velho').toMatch(
        /omie_codigo_vendedor: 222, user_id: '[^']*a'[\s\S]{0,120}omie_codigo_vendedor: 222, user_id: '[^']*b'/,
      );
    });

    it('NÃO escreve e NÃO toma o lease: roda ANTES do claim e retorna dentro do próprio bloco', () => {
      const iCanary = rebuild.indexOf("searchParams.get('canary')");
      const iClaim = rebuild.indexOf('claim_carteira_rebuild');
      expect(iCanary, 'âncora: não achei a canária').toBeGreaterThan(-1);
      expect(iClaim, 'âncora: não achei o claim do lease').toBeGreaterThan(-1);
      expect(iCanary, 'canária DEPOIS do lease — uma checagem bloquearia um rebuild real').toBeLessThan(iClaim);
      expect(bloco, 'canária faz escrita (upsert/insert/update/delete) — deve ser PURA').not.toMatch(/\.(upsert|insert|update|delete)\(/);
      expect(bloco, 'canária não retorna dentro do bloco — cairia no fluxo de rebuild real').toContain('return new Response(');
    });

    it('é staff-gated: vem DEPOIS do authorizeCronOrStaff', () => {
      const iAuth = rebuild.indexOf('authorizeCronOrStaff(req)');
      expect(iAuth).toBeGreaterThan(-1);
      expect(iAuth, 'canária ANTES do gate de auth — exposta a anônimo').toBeLessThan(rebuild.indexOf("searchParams.get('canary')"));
    });
  });

  // D5: computeCarteira (o CORE money-path) vivia duplicada no edge FORA de qualquer guarda de paridade —
  // dava p/ corrigir o helper testado e esquecer o edge real (achado Codex). Agora está no bloco carteira-compute.
  it('PARIDADE: computeCarteira é IDÊNTICA ao src/ (o core money-path — pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(rebuild, 'carteira-compute'),
      'edge divergiu de rebuild-helpers.ts — Lovable reescreveu computeCarteira?',
    ).toBe(mirrorBlockNamed(rebuildHelper, 'carteira-compute'));
  });

  // D2: o conflito de mapeamento é QUARANTINADO no edge, não omitido (senão upsert-only → stale).
  it('D2: emitLegado quarantina o conflito (hunter_orphan + eligible:false), não omite', () => {
    const bloco = mirrorBlockNamed(rebuild, 'carteira-compute');
    expect(
      bloco,
      'REGRESSÃO: o ramo de conflito de emitLegado voltou a NÃO emitir → membro some → assignment antigo STALE',
    ).toMatch(/else if \(hunterUserId\)[\s\S]{0,220}source: 'hunter_orphan'[\s\S]{0,80}eligible: false/);
  });
});

// ── P0-B-bis Fatia 2 — ESCRITOR do identity_state (omie-analytics-sync). Par do DELETE da proof: o vínculo
// sai da proof, mas o MEMBRO fica no ledger marcado `ambiguous` → o rebuild o quarantina. Sem a marcação o
// ambíguo perde o vendedor, vira órfão e cai no Hunter com eligible=TRUE (comissão sobre identidade que não
// conhecemos). Sem a REVERSÃO vira catraca de mão única (doc corrigido → cliente invisível para sempre).
describe('guardrail money-path: omie-analytics-sync popula identity_state no ledger (P0-B-bis Fatia 2)', () => {
  const src = read(ANALYTICS);

  it('sentinela: leu o arquivo real', () => {
    expect(src).toContain('docsComCodigoAmbiguoNoOmie');
  });

  it('marca `ambiguous` no ledger — o par do DELETE da proof', () => {
    expect(
      src,
      'REVERSÃO: sumiu a marcação de ambiguous no ledger → o doc ambíguo volta a cair no Hunter ELEGÍVEL (comissão indevida)',
    ).toMatch(/from\(["']carteira_membership_ledger["']\)[\s\S]{0,160}identity_state:\s*["']ambiguous["']/);
  });

  it('reverte `ambiguous`→`verified` p/ quem o run PROVOU limpo (senão: catraca de mão única)', () => {
    expect(
      src,
      'REGRESSÃO: sumiu a reversão → doc corrigido no Omie deixaria o cliente quarantinado (invisível, sem comissão) PARA SEMPRE',
    ).toMatch(/identity_state:\s*["']verified["']/);
    expect(
      src,
      'a reversão não está escopada ao que o run provou limpo (accountMapByUser) → risco de reverter ambíguo real',
    ).toMatch(/accountMapByUser\.has\(/);
  });

  it('SÓ o run oben (account===vendas) escreve o ledger — identity_state é global, ambiguidade é por conta', () => {
    // D5: os 3 runs escrevendo se sobrescreveriam (flapping — um marca, o outro desmarca).
    const marcacao = src.match(/if \(account === "vendas" && usersAmbiguosOmie\.size > 0\)/);
    expect(marcacao, 'a marcação de ambiguous não está gateada em account==="vendas" → flapping entre contas').not.toBeNull();
  });

  // [ATUALIZADO na Fatia 4] Este invariante dizia "o ledger NUNCA recebe INSERT/upsert aqui — quem
  // popula é o trigger da Fatia 0". Isso valia enquanto o trigger existia. A Fatia 4 corta o writer do
  // espelho, e a Fatia 5 dropa a tabela — o trigger `AFTER INSERT` cai junto. Se o bulk não passasse a
  // popular o ledger direto, NENHUM cliente novo entraria na carteira depois do DROP (sem vendedor, sem
  // comissão, em silêncio). Medido em 18/07: ledger = 6909 linhas, TODAS source='backfill' — zero
  // 'trigger', a via de admissão já estava inerte.
  // O que o invariante protege AGORA não é "não escreva", é "escreva sem destruir": o acumulador exige
  // ON CONFLICT DO NOTHING, senão o upsert sobrescreve `first_seen_at` e RESSUSCITA quarantinado
  // (ambiguous → verified = comissão sobre cliente de identidade desconhecida).
  it('o ledger só recebe update/select/upsert — e TODO upsert é acumulador (ignoreDuplicates)', () => {
    const blocos = src.match(/from\(["']carteira_membership_ledger["']\)\s*\.\w+/g) ?? [];
    expect(blocos.length, 'sentinela: não achei acesso ao ledger no sync').toBeGreaterThan(0);
    for (const b of blocos) {
      expect(b, `acesso destrutivo ao ledger ("${b}") — delete/insert cru fura o acumulador`).toMatch(/\.(update|select|upsert)$/);
    }
    // CADA upsert (não "algum") precisa do ignoreDuplicates: um único sem ele já ressuscita quarantinado.
    const upserts = src.match(/from\(["']carteira_membership_ledger["']\)[\s\S]{0,240}?\.upsert\([\s\S]{0,240}?\)/g) ?? [];
    for (const u of upserts) {
      expect(
        u,
        'upsert no ledger SEM ignoreDuplicates: sobrescreve first_seen_at e devolve um quarantinado a verified (comissão indevida)',
      ).toMatch(/ignoreDuplicates:\s*true/);
    }
  });
});

// ── P0-B-bis PR-4 #8 (fin-valor-cockpit: mapa user->codigo de DISPLAY pela view fresca account=oben) ──
// O cockpit (COMPANY='oben') montava o mapa user_id->omie_codigo_cliente lendo o espelho poluído
// omie_clientes SEM filtro de conta — o código exibido podia ser de OUTRA conta do mesmo user (colacor_sc
// domina o espelho). Migrado p/ a view fresca account-correta com account=oben. Display (ℹ️ baixo, não
// roteia dinheiro) → paginação offset .range basta (o syncPedidos, money-path, exige keyset; aqui um miss
// de TTL entre páginas só omitiria 1 código do display). Este canário pega a reversão do deploy do Lovable.
const VALOR_COCKPIT = 'supabase/functions/fin-valor-cockpit/index.ts';

describe('guardrail: fin-valor-cockpit lê o código do cliente pela view fresca account=oben (P0-B-bis PR-4 #8)', () => {
  const src = read(VALOR_COCKPIT);

  it('sentinela: leu o arquivo real (mapa de display userToOmie)', () => {
    expect(src).toContain('userToOmie');
  });

  it('o mapa user->codigo (display) vem da view fresca account=oben, não do espelho poluído', () => {
    expect(
      src,
      'REVERSÃO Lovable? o cockpit voltou a ler o código do cliente do espelho omie_clientes sem conta',
    ).toMatch(/from\("omie_customer_account_map_fresco"\)[\s\S]{0,200}\.eq\("account", "oben"\)/);
    expect(
      src,
      'REGRESSÃO: fin-valor-cockpit ainda lê o espelho poluído omie_clientes no mapa de display',
    ).not.toMatch(/from\("omie_clientes"\)/);
  });
});

// ── PR1 reconciliação PO excluído: publicação diferida (edge USA os predicados espelhados) — Codex xhigh 2026-07-12 ──
// A edge omie-sync-pedidos-compra publica o marcador de run + last_seen SÓ no fim de um completo LIMPO e
// NÃO-filtrado (P1#1/#2) e só avança a cadência com volume_ok=true (P1#3). Essas 2 decisões são helpers puros
// (vitest) espelhados no edge; a paridade textual aqui pega a reversão do deploy do Lovable. O coração
// money-path (volume_ok robusto, atomicidade, RLS) é provado no PG17 (db/test-reposicao-publicar-run-completo.sh).
const SYNC_PEDIDOS = 'supabase/functions/omie-sync-pedidos-compra/index.ts';
const PUBLICACAO_RUN = 'src/lib/reposicao/publicacao-run.ts';
const OMIE_PAGINA = 'src/lib/reposicao/omie-pagina.ts';

describe('guardrail money-path: publicação diferida de run (edge USA os predicados espelhados) — PR1 PO excluído', () => {
  const src = read(SYNC_PEDIDOS);
  const helper = read(PUBLICACAO_RUN);
  const parser = read(OMIE_PAGINA);

  it('sentinela: leu os arquivos reais (edge + helpers)', () => {
    expect(src).toContain('reposicao_publicar_run_completo');
    expect(helper).toContain('devePublicarRun');
    expect(parser).toContain('classificarPagina');
  });

  it('o helper puro existe e exporta devePublicarRun', () => {
    expect(helper).toMatch(/export function devePublicarRun/);
  });

  it('o edge USA o predicado: define o MIRROR de devePublicarRun E o chama (≥2 menções)', () => {
    expect(src, 'edge não define mais devePublicarRun espelhado').toMatch(/function devePublicarRun/);
    expect(count(src, 'devePublicarRun'), 'devePublicarRun deve ser DEFINIDO e CHAMADO (≥2)').toBeGreaterThanOrEqual(2);
  });

  it('v3.2 P1#2: devePublicarRun NÃO gateia por summary.erros (erro de persistência do espelho não barra)', () => {
    // erro de PERSISTÊNCIA (upsert torto) não corrompe idsVistos; erro de COLETA já vira varredura_completa=false.
    const bloco = mirrorBlockNamed(src, 'reposicao publicacao-run');
    expect(bloco, 'REGRESSÃO Codex v3.2 P1#2: devePublicarRun voltou a checar erros===0 (trava em upsert torto)')
      .not.toMatch(/erros\s*===\s*0/);
  });

  it('P1#1/single-writer: a edge NÃO escreve o last_seen direto (só a RPC toca reposicao_po_last_seen)', () => {
    // o last_seen mora numa tabela DEDICADA service_role-only — a edge só chama a RPC, nunca escreve nela.
    expect(
      src,
      'REGRESSÃO: a edge escreve reposicao_po_last_seen direto (deveria ser só pela RPC service_role-only)',
    ).not.toMatch(/from\(["']reposicao_po_last_seen["']\)/);
  });

  it('P1#3/v3.2 P1: marcarCompletoOk é gated pelo SUCESSO da publicação (publicou), NÃO por volume_ok', () => {
    // a cadência avança se a RPC publicou (marcador gravado) — não pelo volume_ok, senão um run de baixo
    // volume/vazio travaria o completo permanentemente (Codex v3.2 P1). Erro da RPC → publicou=false → não avança.
    expect(
      src,
      'REGRESSÃO P1#3: a cadência não é mais gated pelo sucesso da publicação',
    ).toMatch(/if\s*\(publicou\)\s*await marcarCompletoOk/);
    expect(
      src,
      'REGRESSÃO Codex v3.2 P1: a cadência voltou a depender de volume_ok (trava o completo em baixo volume)',
    ).not.toMatch(/cadenciaPodeAvancar/);
  });

  it('v3.9: a edge DELEGA a classificação ao parser PURO e falha fechado em anomalia', () => {
    // SEIS Codex challenge xhigh acharam furos na classificação inline, um shape por vez — e os guardrails eram
    // textuais (grep de nome), que não provam comportamento. Agora a decisão vive no parser PURO
    // (src/lib/reposicao/omie-pagina.ts) com matriz COMPORTAMENTAL em omie-pagina.test.ts; aqui só garantimos
    // que a edge realmente delega, trata anomalia fail-closed e não reintroduz o TETO.
    expect(src, 'a edge não acumula o piso pelo parser (acumularPiso)').toContain('piso = acumularPiso(resp, piso)');
    expect(
      src,
      'a edge não classifica a página pelo parser (classificarPagina)',
    ).toMatch(/classificarPagina\(resp,\s*\{\s*pagina,\s*idsVistos,\s*piso\s*\}\)/);
    expect(src, 'a edge não aborta em anomalia do parser (fail-closed)').toMatch(/cls\.tipo === "anomalia"/);
    expect(src, 'a edge não encerra pelo fim do parser').toMatch(/cls\.tipo === "fim"/);
    expect(
      src,
      'varredura_completa deixou de exigir fim && !abortado (toda invalidação vem como anomalia → abortado)',
    ).toMatch(/varredura_completa = fim && !abortado/);
    // o TETO segue PROIBIDO: parar a paginação por nTotalPaginas reintroduz #979/#1009 (o Omie SUB-REPORTA).
    expect(
      src,
      'REGRESSÃO: a edge voltou a PARAR a paginação por nTotalPaginas (sub-reporta → perde POs)',
    ).not.toMatch(/pagina\s*>\s*(resp\.)?nTotalPaginas|>=\s*(resp\.)?nTotalPaginas\)\s*(\{)?\s*break/);
  });

  it('v3.3 P1/fencing: a edge aloca o run_seq ANTES da coleta e passa p_seq à RPC (ordem de INÍCIO)', () => {
    // fencing token (reposicao_alocar_run_seq) alocado ANTES de syncEmpresa e passado como p_seq: um coletor que
    // começa antes mas publica depois recebe seq MENOR → NÃO suprime a prova por ID de um PO excluído (Codex v3.3 P1).
    expect(src, 'a edge não aloca o fencing token (reposicao_alocar_run_seq)').toContain('reposicao_alocar_run_seq');
    expect(src, 'a RPC de publicação não recebe p_seq (perdeu a ordem total de INÍCIO)').toMatch(/p_seq:\s*runSeq/);
    // escopo: o run principal (processarTudo) — a passada de encerrados (R59) tem fencing próprio, asseverado abaixo
    const idxRun = src.indexOf('const processarTudo');
    expect(idxRun, 'processarTudo não encontrado').toBeGreaterThan(0);
    const idxAloca = src.indexOf('await alocarRunSeq(', idxRun);
    const idxSync = src.indexOf('await syncEmpresa(', idxRun);
    expect(idxAloca, 'alocarRunSeq não é chamado com await').toBeGreaterThan(0);
    expect(
      idxAloca < idxSync,
      'REGRESSÃO Codex v3.3 P1: o fencing token deve ser alocado ANTES de syncEmpresa (ordem de INÍCIO, não de publicação)',
    ).toBe(true);
    // Codex #9 P1: NENHUM await de REDE entre o token e a 1ª página. Com o heartbeatRunning no meio, um run mais
    // NOVO coleta e publica primeiro enquanto o R1 trava no heartbeat; o token velho deixa de refletir a ordem de
    // início, e um PO excluído nessa janela fica com last_seen == marcador → nunca vira candidato, a prova por ID
    // nunca roda e o fantasma sobrevive. O heartbeat tem de vir ANTES da alocação.
    const idxHeartbeat = src.indexOf('await heartbeatRunning(', idxRun);
    expect(idxHeartbeat, 'heartbeatRunning não encontrado').toBeGreaterThan(0);
    expect(
      idxHeartbeat < idxAloca,
      'REGRESSÃO Codex #9 P1: heartbeatRunning (await de REDE) voltou a ficar ENTRE o fencing token e a coleta',
    ).toBe(true);
  });

  it('R59: a passada de encerrados aloca o PRÓPRIO token depois do heartbeat e só coleta com a tentativa fenced aberta', () => {
    // Mesma regra do Codex #9 P1: o heartbeat (rede) vem ANTES do token. Entre o token e a 1ª página fica só a
    // tentativa 'coletando' — que é ela mesma fenced (seq menor que o aceito = obsoleto, não coleta).
    const ini = src.indexOf('async function passadaEncerrados(');
    expect(ini, 'passadaEncerrados não encontrada').toBeGreaterThan(0);
    const corpo = src.slice(ini, src.indexOf('\n}\n', ini));
    const iHb = corpo.indexOf('await heartbeatEncerrados(supabase, empresa, "running"');
    const iSeq = corpo.indexOf('await alocarRunSeq(');
    const iTent = corpo.indexOf('"coletando"');
    const iCol = corpo.indexOf('await coletarEncerrados(');
    expect(iHb > 0 && iSeq > iHb, 'heartbeat running tem de vir ANTES do token da passada').toBe(true);
    expect(iTent > iSeq && iCol > iTent, 'a coleta só pode começar depois da tentativa fenced aberta').toBe(true);
    expect(corpo, 'a coleta precisa de fechamento só com a tentativa aberta').toMatch(/aberta !== "coletando"/);
    expect(corpo, 'a RPC de registro recebe o seq da passada').toMatch(/p_seq:\s*seq/);
  });

  it('PARIDADE: o parser omie-pagina espelhado no edge é IDÊNTICO ao de src/ (pega reversão do Lovable)', () => {
    // A classificação de página é a lógica que SEIS Codex challenge furaram, um shape por vez. Ela vive no parser
    // PURO (matriz comportamental em src/lib/reposicao/omie-pagina.test.ts); o edge carrega um espelho, porque
    // Deno não importa de src/. Se o deploy do Lovable reescrever o espelho, a divergência aparece AQUI.
    expect(
      mirrorBlockNamed(src, 'reposicao omie-pagina'),
      'edge divergiu do parser de src/ — o Lovable reescreveu a classificação de página no deploy?',
    ).toBe(mirrorBlockNamed(parser, 'reposicao omie-pagina'));
  });

  it('PARIDADE: o helper publicacao-run espelhado no edge é IDÊNTICO ao de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'reposicao publicacao-run'),
      'edge divergiu do helper de src/ — o Lovable reescreveu os predicados no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'reposicao publicacao-run'));
  });
});

// ── P0-B-bis ponta 3 (ai-ops-agent: farmer_id vem da carteira canônica, não do espelho circular) ──
// DOIS bugs (investigados 2026-07-12, psql-ro + leitura): BUG-1 (circular, PRÉ-EXISTENTE) — o edge fazia
// `farmer_id: assignment?.user_id` com assignment.user_id === m.customer_user_id → o "dono" era o PRÓPRIO
// cliente (useExcecoesGestor.ts:112 `donoNome: nome(d.farmer_id)` mostra o nome do cliente como dono no
// Console de Exceções do gestor). BUG-2 (regressão da ponta 1 #1293) — omie_clientes.omie_codigo_vendedor
// virou 100% NULL (o vendedor mudou-se p/ a proof). Fix (Opção A, decisão do founder 2026-07-12): resolve o
// farmer da fonte CANÔNICA carteira_assignments.owner_user_id via owner-map (buildOwnerMap/resolveOwner),
// herdando os guards fail-closed + Hunter/B-lite/eligible da ponta 2 (carteira-rebuild). Edge TS puro, sem SQL.
// Este canário textual pega a reversão do deploy do Lovable (mesma armadilha do #1272). Ver
// docs/agent/money-path.md e o design da ponta 2 (2026-07-11-carteira-rebuild-vendedor-proof-ponta2-design.md).
const AIOPS = 'supabase/functions/ai-ops-agent/index.ts';
const OWNER_MAP = 'src/lib/carteira/owner-map.ts';

describe('guardrail money-path: ai-ops-agent resolve farmer_id da carteira (Opção A, anti-circular)', () => {
  const src = read(AIOPS);
  const helper = read(OWNER_MAP);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('farmer_id');
    expect(helper).toContain('buildOwnerMap');
  });

  it('o helper puro existe e exporta buildOwnerMap + resolveOwner', () => {
    expect(helper).toMatch(/export function buildOwnerMap/);
    expect(helper).toMatch(/export function resolveOwner/);
  });

  it('o edge LÊ a carteira canônica (carteira_assignments) por KEYSET, e monta o mapa dos dados REAIS', () => {
    expect(
      src,
      'REVERSÃO Lovable? o ai-ops não lê mais carteira_assignments — o farmer voltou ao espelho circular?',
    ).toMatch(/from\(["']carteira_assignments["']\)/);
    // Keyset (.gt + .limit), não offset: carteira_assignments é dinâmica (rebuild concorrente 07:30) e o
    // offset pularia linha por churn → farmer_id null (Codex ponta 3 #3). Sem paginação a cauda >1000 sumiria.
    expect(
      src,
      'a leitura da carteira precisa ser KEYSET: .gt(customer_user_id) + .order + .limit',
    ).toMatch(/from\(["']carteira_assignments["']\)[\s\S]{0,260}\.gt\(["']customer_user_id["'][\s\S]{0,140}\.limit\(/);
    expect(
      src,
      'REGRESSÃO (Codex #2): a paginação keyset perdeu o avanço do cursor — truncaria em 1 página',
    ).toMatch(/lastCustomerId\s*=\s*rows\[rows\.length - 1\]/);
    // REGRESSÃO real (o 1º deploy ABORTOU em runtime): o cursor keyset em coluna UUID não pode iniciar em
    // "" — "" não casta para uuid no Postgres (invalid input syntax for type uuid ""). Sentinela = nil UUID.
    expect(
      src,
      'REGRESSÃO: cursor keyset inicia em "" — inválido em coluna UUID; derrubou o 1º deploy do ai-ops-agent',
    ).not.toMatch(/lastCustomerId\s*=\s*""/);
    expect(
      src,
      'o cursor keyset precisa de sentinela nil UUID válida (00000000-...-000000000000)',
    ).toMatch(/0{8}-0{4}-0{4}-0{4}-0{12}/);
    // Falso-verde que o Codex #2 pegou: buildOwnerMap([]) passaria os asserts frouxos. Trava o argumento REAL.
    expect(
      src,
      'REGRESSÃO (Codex #2): o ownerMap não é montado dos assignments reais (virou buildOwnerMap([])?)',
    ).toMatch(/buildOwnerMap\(assignmentsRaw\)/);
  });

  it('ANTI-CIRCULAR (BUG-1): farmer_id NÃO é mais o user_id do próprio cliente — vem de resolveOwner', () => {
    expect(
      src,
      'REGRESSÃO BUG-1: farmer_id voltou a ser assignment.user_id (o próprio cliente) — referência circular',
    ).not.toMatch(/farmer_id:\s*assignment\?\.user_id/);
    // Args EXATOS (Codex #2): fallback null e chave = customer_user_id. `farmer_id: m.customer_user_id`
    // (o bug circular) NÃO casaria isto — fecha o falso-verde do resolveOwner-sem-args.
    expect(
      src,
      'farmer_id deveria vir de resolveOwner(ownerMap, m.customer_user_id, null) — dono account-safe da carteira',
    ).toMatch(/farmer_id:\s*resolveOwner\(ownerMap,\s*m\.customer_user_id,\s*null\)/);
  });

  it('ANTI-REVERSÃO (BUG-2): o farmer NÃO vem mais do espelho poluído nem do dead code de employees', () => {
    expect(
      src,
      'REGRESSÃO BUG-2: o ai-ops voltou a ler omie_clientes p/ o vendedor (espelho 100% NULL)',
    ).not.toMatch(/from\(["']omie_clientes["']\)/);
    expect(
      src,
      'sumiu a limpeza do dead code — o edge ainda busca profiles is_employee sem usar (mapeamento fantasma)?',
    ).not.toContain('is_employee');
  });

  it('PURGE completo (Codex #1): apaga TODAS as pending, sem filtro de data — limpa o farmer_id circular antigo', () => {
    // O delete antigo filtrava created_at de HOJE → as 228 linhas circulares antigas (BUG-1) sobreviviam e
    // reapareciam no Console de Exceções quando a run gerava < 200 decisões. Purge sem data limpa o legado.
    expect(
      src,
      'REGRESSÃO (Codex #1): o purge de pending voltou a filtrar por created_at — o circular antigo sobrevive',
    ).not.toMatch(/\.eq\("status",\s*"pending"\)[\s\S]{0,140}created_at/);
    expect(
      src,
      'o purge de pending deveria ser fail-closed (erro do delete aborta antes de inserir → sem duplicata)',
    ).toMatch(/if \(purgeError\) throw/);
  });

  it('o edge USA o helper espelhado (define buildOwnerMap E chama), ≥2 menções', () => {
    expect(src, 'edge não define mais o helper espelhado owner-map').toMatch(/function buildOwnerMap/);
    expect(src, 'edge não chama mais buildOwnerMap — voltou à lógica inline?').toMatch(/buildOwnerMap\(/);
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/buildOwnerMap\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `buildOwnerMap(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(src, 'buildOwnerMap'),
      'REGRESSÃO: o owner-map é construído e DESCARTADO — farmer_id volta a sair de mapa vazio',
    ).toBe('ok');
    expect(src, 'edge não chama mais resolveOwner').toMatch(/resolveOwner\(/);
    expect(
      count(src, 'buildOwnerMap'),
      'helper deve ser DEFINIDO e CHAMADO (≥2 menções)',
    ).toBeGreaterThanOrEqual(2);
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO ao owner-map de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'owner-map'),
      'edge divergiu de owner-map.ts — o Lovable reescreveu o mapeamento no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'owner-map'));
  });
});

// ── Fila do sync de leadtime por item de NFe (omie-sync-sku-items) ──
// Incidente OBEN 2026-07-14: NFe cuja ConsultarRecebimento responde 0 itens não upserta,
// então nunca saía da fila (a fila era "sem linha em sku_leadtime_history") e era
// re-consultada em todo run — sob rate-limit, UMA consulta come os 50s do guard e as NFes
// antigas expiram da janela sem virar leadtime. O backoff vive num helper puro espelhado
// aqui; sem a paridade, um deploy do Lovable pode reverter o espelho e ressuscitar o poison.
const SKU_ITEMS = 'supabase/functions/omie-sync-sku-items/index.ts';
const SKU_ITEMS_FILA = 'src/lib/reposicao/sku-items-fila-helpers.ts';
const SKU_ITEMS_ADIAMENTO = 'supabase/functions/omie-sync-sku-items/adiamento.ts';
const SKU_ITEMS_CONSULTA = 'supabase/functions/omie-sync-sku-items/consulta.ts';

describe('guardrail money-path: omie-sync-sku-items (fila de leadtime)', () => {
  const src = read(SKU_ITEMS);
  const helper = read(SKU_ITEMS_FILA);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('sku_leadtime_history');
    expect(src).toContain('ConsultarRecebimento');
    expect(helper).toContain('skuItemsBackoffMs');
  });

  it('o edge USA o helper espelhado: define E chama a elegibilidade + a ordenação', () => {
    expect(src, 'edge não define mais skuItemsElegivel').toMatch(/function skuItemsElegivel/);
    expect(src, 'REGRESSÃO: edge não filtra mais por elegibilidade — poison volta a entupir a fila')
      .toMatch(/skuItemsElegivel\(/);
    expect(src, 'REGRESSÃO: edge não ordena mais a fila — antigas voltam a nunca ser alcançadas')
      .toMatch(/skuItemsCompararFila\(/);
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/skuItemsElegivel\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `skuItemsElegivel(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(src, 'skuItemsElegivel'),
      'REGRESSÃO: a elegibilidade é avaliada e DESCARTADA — poison volta a entupir a fila',
    ).toBe('ok');
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/skuItemsCompararFila\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `skuItemsCompararFila(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(src, 'skuItemsCompararFila'),
      'REGRESSÃO: a comparação roda e é DESCARTADA — o sort vira no-op e as antigas nunca são alcançadas',
    ).toBe('ok');
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO ao helper de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'sku-items-fila'),
      'edge divergiu de sku-items-fila-helpers.ts — o Lovable reescreveu a fila no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'sku-items-fila'));
  });

  it('CT-e (modelo 57) sai da fila ANTES do backoff, do dedup e de qualquer consulta Omie (OBEN 2026-10-05)', () => {
    // O frete não tem item de produto: era 17 de 17 linhas da fila do diário das 07:00, e ~51 das 55
    // consultas desses runs. A decisão é pura (escopo.ts, testada em Deno); aqui se prova que ela
    // CHEGA à fila, e no lugar certo. Tudo sobre o código SEM comentários: a linha certa comentada,
    // com `pendentes = pendentesBrutos` no lugar, passava em todos os asserts (revisão adversarial,
    // Caminho B) — e o `vereditoFronteira` não enxerga desestruturação, então a âncora `.map(` é que
    // prova que a fila ordenada nasce da saída do filtro (`.concat(ctesForaDaFila)` e
    // `&& pendentesBrutos` também passavam).
    const codigo = removerComentarios(src);
    expect(
      vereditoFronteira(codigo, 'separarCtes'),
      'REGRESSÃO: a separação do CT-e roda e é DESCARTADA — o frete volta a queimar a cota da Omie',
    ).toBe('ok');
    expect(codigo, 'REGRESSÃO: a fila voltou a nascer dos pendentes BRUTOS, com CT-e')
      .toMatch(/const \{ consultaveis: pendentes, ctes: ctesForaDaFila \} = separarCtes\(pendentesBrutos\);/);
    expect(codigo, 'REGRESSÃO: a fila ordenada não nasce mais da saída do filtro')
      .toMatch(/const filaOrdenada: NFeFilaRow\[\] = pendentes\s*\.map\(/);
    expect(codigo, 'o CT-e excluído tem de ficar VISÍVEL no results (ausente ≠ zero)')
      .toMatch(/ctes_fora_da_fila: ctesForaDaFila\.length/);
    // POSIÇÃO (achado do Codex no desenho): pendentes brutos → filtro → backoff/ordem → dedup →
    // consulta. Depois do dedup, o CT-e podia ser eleito no lugar da NF-e; depois do backoff, contava
    // em `fila_em_backoff` e no sensor `fila_parada_48h`.
    const etapas: Array<[string, number]> = [
      // Desde a pendência por item (2026-10-05) os pendentes brutos vêm de `pendenteNaFila` — o filtro
      // "sem linha" cru é justamente o que o pino da pendência proíbe. A ordem das etapas não mudou.
      ['pendentes brutos', codigo.indexOf('.filter((n) => pendenteNaFila(controleMap.get(n.id), existingTrackingIds.has(n.id)))')],
      ['separarCtes', codigo.indexOf('separarCtes(pendentesBrutos)')],
      ['backoff', codigo.indexOf('.filter((n) => skuItemsElegivel(')],
      ['dedup', codigo.indexOf('skuItemsDedupPorRecebimento(filaOrdenada)')],
      ['consulta Omie', codigo.indexOf('await consultarNfe(')],
    ];
    for (const [nome, pos] of etapas) {
      expect(pos, `etapa "${nome}" não encontrada na edge — renomeada? o assert de ordem ficaria cego`).toBeGreaterThan(-1);
    }
    for (let k = 1; k < etapas.length; k++) {
      expect(etapas[k - 1][1], `"${etapas[k - 1][0]}" tem de vir ANTES de "${etapas[k][0]}"`).toBeLessThan(etapas[k][1]);
    }
  });

  it('toda consulta marca tentativa: sem isso a NFe de 0 itens nunca sai da fila', () => {
    expect(
      count(src, 'marcarTentativa('),
      'marcarTentativa deve ser DEFINIDA e chamada no sucesso E na falha (≥3 menções)',
    ).toBeGreaterThanOrEqual(3);
  });

  it('erro sistêmico mede FALHAS REAIS com 0 OK — nem NFes pendentes (07-14) nem adiamento por limite do run (08-27..09-23)', () => {
    const adiamento = read(SKU_ITEMS_ADIAMENTO);
    expect(adiamento, 'sentinela: leu o módulo real').toContain('function decidirErroDoRun');
    expect(
      adiamento,
      'REGRESSÃO: o erro sistêmico deixou de medir FALHAS reais — ou voltou a medir tentadas, que ' +
        'inclui o adiamento por limite do run (OBEN 2026-08-27..09-23: 46 runs error falsos)',
    ).toMatch(/consultas_falhas\s*>\s*0\s*&&\s*\w*\.?consultas_detalhadas\s*===\s*0/);
    expect(adiamento).not.toMatch(/consultas_tentadas\s*>\s*0\s*&&\s*\w*\.?consultas_detalhadas\s*===\s*0/);
    expect(
      src,
      'REGRESSÃO: voltou a marcar error por NFes pendentes — janela só com NFe sem nIdReceb ' +
        'acorda o Sentinela com "rate-limit?" falso, sem ter chamado a Omie (OBEN 2026-07-14)',
    ).not.toMatch(/nfes_processadas\s*>\s*0\s*&&\s*\w*\.?consultas_detalhadas\s*===\s*0/);
    expect(src, 'REGRESSÃO: a fórmula do incidente voltou para o index.ts')
      .not.toMatch(/consultas_tentadas\s*>\s*0\s*&&\s*\w*\.?consultas_detalhadas\s*===\s*0/);
    expect(
      vereditoFronteira(src, 'decidirErroDoRun'),
      'REGRESSÃO: o veredito do run é calculado e DESCARTADO — todo run fecha complete',
    ).toBe('ok');
  });

  it('adiamento por limite do run NÃO marca tentativa nem cai no catch (OBEN 2026-08-27..09-23)', () => {
    // O desfecho chega CLASSIFICADO de consulta.ts (a marca estrutural é conferida lá, e a prova de
    // encanamento é o consulta_test.ts em Deno). Aqui se vigia o que só o laço decide: o ramo
    // adiado termina SEM marcarTentativa — o backoff de 6h por um limite de 50s era o defeito.
    // Sabotagem que este assert pega: "só marcar de leve" no ramo adiado, ou contá-lo como falha.
    const ini = src.indexOf('if (resultado.tipo === "adiada")');
    expect(ini, 'sentinela: o laço trata o desfecho ADIADO num ramo próprio').toBeGreaterThan(-1);
    const fim = src.indexOf('continue;', ini);
    expect(fim, 'sentinela: o ramo adiado termina em continue').toBeGreaterThan(ini);
    const ramo = src.slice(ini, fim);
    expect(ramo, 'REGRESSÃO: adiamento voltou a punir a NFe com backoff').not.toContain('marcarTentativa(');
    expect(ramo, 'REGRESSÃO: adiamento voltou a contar como falha').not.toContain('consultas_falhas++');
    expect(ramo, 'o adiamento tem de ser CONTADO — sumir do results é ausência de dado').toContain('consultas_adiadas_por_limite++');
    // A consulta devolve a marca em vez de lançar: `throw` com o texto do limite é a forma velha,
    // que cai no catch e marca tentativa. Vale para a edge E para o módulo da chamada.
    const consulta = read(SKU_ITEMS_CONSULTA);
    expect(consulta, 'sentinela: leu o módulo real da chamada').toContain('export async function consultarNfe');
    for (const [nome, fonte] of [['index.ts', src], ['consulta.ts', consulta]] as const) {
      expect(fonte, `REGRESSÃO (${nome}): voltou a LANÇAR no limite que não cabe`).not.toMatch(/limite pede \$\{/);
      expect(fonte, `REGRESSÃO (${nome}): voltou a LANÇAR no rate limit persistente`).not.toMatch(/rate limit após \$\{/);
    }
    expect(
      vereditoFronteira(src, 'avaliarFilaParada'),
      'REGRESSÃO: o sensor "fila não anda" é medido e DESCARTADO',
    ).toBe('ok');
    // O sensor recebe a fila elegível ANTES do dedup, INTEIRA. Achado do Codex: trocar o argumento
    // por `fila.slice(0, 0)` deixava o `vereditoFronteira` verde (o retorno segue consumido) e o
    // sensor devolvia 0 para sempre. O primeiro argumento é exigido LITERAL.
    expect(src, 'REGRESSÃO: o sensor não recebe mais a fila elegível inteira (filaOrdenada)')
      .toMatch(/avaliarFilaParada\(\s*filaOrdenada\s*,/);
    // Falha só é TRATADA se a marcação persistiu (achado do Codex: NFe com socket falhando e
    // controle quebrado sumia do sensor).
    const iniFalha = src.indexOf('if (resultado.tipo === "falhou")');
    expect(iniFalha, 'sentinela: o laço trata o desfecho FALHOU num ramo próprio').toBeGreaterThan(-1);
    const ramoFalha = src.slice(iniFalha, src.indexOf('continue;', iniFalha));
    expect(ramoFalha, 'REGRESSÃO: falha conta como tratada mesmo sem a marcação persistir')
      .toMatch(/if \(marcou\) recebimentosTratados\.add\(nIdReceb\);/);
    expect(ramoFalha.match(/recebimentosTratados\.add/g)?.length ?? 0, 'só UMA entrada nos tratados, a condicional').toBe(1);
  });

  // v1.5: a leitura mora em leituras.ts e o fail-closed é o `FalhaLeituraCritica` do `fetchAllKeyset`
  // (erro do PostgREST LANÇA). A borda vigiada aqui: ninguém engole o lançamento no caminho.
  it('controle da fila é FAIL-CLOSED: tabela ausente grita, não degrada em silêncio', () => {
    const codigo = removerComentarios(src);
    const leituras = removerComentarios(read('supabase/functions/omie-sync-sku-items/leituras.ts'));
    const fn = leituras.slice(leituras.indexOf('export async function carregarControleDaFila'));
    expect(fn, 'sentinela: carregarControleDaFila em leituras.ts').toContain('tabela: "sku_items_sync_controle"');
    expect(fn.slice(0, fn.indexOf('\n}\n')), 'o controle lê pela paginação que LANÇA').toMatch(/await lerEmLotes</);
    expect(leituras, 'REGRESSÃO: leituras.ts engole erro — o poison reviveria sem ninguém saber').not.toMatch(/\bcatch\b/);
    expect(
      codigo,
      'REGRESSÃO: voltou a degradar quando sku_items_sync_controle falha (edge deployada antes da migration)',
    ).not.toMatch(/carregarControleDaFila\([^)]*\)\s*\.catch/);
    // Nenhum `try` LOCAL em volta da chamada (achado do Caminho B, 2026-10-08): o único try que pode
    // envolvê-la é o do handler, cujo catch fecha o run como 'error'. Entre o começo do corpo do
    // handler e a leitura do controle não pode nascer outro.
    const ini = codigo.indexOf('const fornecedorFiltro');
    const fim = codigo.indexOf('await carregarControleDaFila(db, trackingIds)');
    expect(ini, 'sentinela: início do corpo do handler').toBeGreaterThan(-1);
    expect(fim, 'sentinela: a leitura do controle').toBeGreaterThan(ini);
    expect(codigo.slice(ini, fim), 'REGRESSÃO: try local em volta da leitura do controle — o poison voltaria em silêncio')
      .not.toMatch(/\btry\s*\{/);
  });

  // ── Pendência por item (2026-10-05): o recebimento só sai da fila com evidência de completude ──
  // O comportamento é provado em Deno (recebimento_test.ts, banco falso). Aqui se vigia a BORDA que o
  // Deno não vê: o index.ts lê a pendência, decide a fila por ela e consome o desfecho da gravação.
  // Todo pino daqui mede o CÓDIGO sem comentários (`removerComentarios`): o 1º lote de falsificação
  // achou um pino destes VERMELHO no código íntegro porque o comentário explicativo do ramo citava a
  // coluna — o "ALVO mente" (money-path §9). Prosa não pode nem reprovar nem aprovar a borda.
  it('a fila LÊ a pendência medida — sem a coluna no select a correção é INERTE (tudo cai na regra antiga)', () => {
    const codigo = removerComentarios(src);
    // v1.5: a leitura do controle mora em leituras.ts (paginada).
    const leituras = removerComentarios(read('supabase/functions/omie-sync-sku-items/leituras.ts'));
    const fn = leituras.slice(leituras.indexOf('export async function carregarControleDaFila'));
    const colunas = fn.match(/colunas: "([^"]*)"/);
    expect(colunas, 'sentinela: a leitura do controle').not.toBeNull();
    expect(colunas![1], 'REGRESSÃO: a leitura do controle não traz itens_pendentes').toContain('itens_pendentes');
    expect(fn, 'o mapa do controle carrega a pendência lida').toMatch(/itens_pendentes:\s*row\.itens_pendentes\s*\?\?\s*null/);
    expect(codigo, 'o mapa do controle chega à fila').toMatch(/const controleMap = trackingIds\.length > 0\s*\?\s*await carregarControleDaFila\(db, trackingIds\)/);
    expect(
      vereditoFronteira(src, 'pendenteNaFila'),
      'REGRESSÃO: o predicado da fila é avaliado e DESCARTADO',
    ).toBe('ok');
    expect(codigo, 'REGRESSÃO: a fila voltou a ser só "sem linha"')
      .not.toMatch(/\.filter\(\(n\) => !existingTrackingIds\.has\(n\.id\)\)/);
  });

  it('o desfecho da gravação é CONSUMIDO — e só conta como tratado com o controle persistido', () => {
    const codigo = removerComentarios(src);
    expect(vereditoFronteira(src, 'gravarRecebimento'), 'REGRESSÃO: a gravação roda e o desfecho é descartado').toBe('ok');
    expect(codigo, 'REGRESSÃO: recebimento sem controle persistido conta como tratado (some do sensor)')
      .toMatch(/if \(gravado\.controle === "persistiu"\) recebimentosTratados\.add\(nIdReceb\);/);
    // Fora do ramo da falha, a ÚNICA entrada nos tratados é a condicionada ao controle.
    expect(codigo.match(/recebimentosTratados\.add\(/g)?.length ?? 0, 'falha + respondida, ambas condicionais').toBe(2);
  });

  it('o fechamento é CAS no carimbo e a falha da consulta NÃO toca a pendência', () => {
    const codigo = removerComentarios(src);
    expect(codigo, 'REGRESSÃO: o fechamento perdeu o CAS — resposta antiga sobrescreve a nova')
      .toMatch(/\.update\(\{ itens_pendentes: final\.itens_pendentes[\s\S]{0,200}?\.eq\("ultima_tentativa", carimbo\)/);
    const iniFalha = codigo.indexOf('if (resultado.tipo === "falhou")');
    expect(iniFalha, 'sentinela: o ramo da falha').toBeGreaterThan(-1);
    const ramoFalha = codigo.slice(iniFalha, codigo.indexOf('continue;', iniFalha));
    expect(ramoFalha, 'REGRESSÃO: a falha da consulta passou a escrever a pendência').not.toContain('itens_pendentes');
    expect(codigo, 'sem itens_pendentes no estado, a coluna fica FORA do payload (o upsert não a toca)')
      .toMatch(/estado\.itens_pendentes !== undefined \? \{ itens_pendentes: estado\.itens_pendentes \} : \{\}/);
  });

  it('o sensor que PAGINA ignora os incompletos — e o conjunto deles nasce das linhas gravadas', () => {
    // Recebimento com linha e pendência volta à fila; se o sensor de página o contasse, a retentativa de
    // item que nunca é associado fabricaria `error` "fila não anda" no diário das 07:00 (achado do
    // auto-adversarial, 2026-10-05). Os incompletos parados vão para `fila_incompleta_parada_48h`.
    const codigo = removerComentarios(src);
    expect(codigo, 'REGRESSÃO: o sensor de página voltou a contar recebimento com linha')
      .toMatch(/fila_parada_48h = viaOrquestrador \? null : avaliarFilaParada\(\s*filaOrdenada,\s*controleMap,\s*recebimentosTratados,\s*Date\.now\(\),\s*skuItemsBackoffMs,\s*ELEGIVEL_HA_MUITO_MS,\s*recebimentosComLinha,?\s*\)/);
    expect(codigo, 'o conjunto dos com-linha nasce das linhas de leadtime da janela')
      .toMatch(/const recebimentosComLinha = new Set\(\s*todas\.filter\(\(n\) => existingTrackingIds\.has\(n\.id\)\)/);
    expect(vereditoFronteira(src, 'avaliarFilaParada'), 'os dois sensores são consumidos').toBe('ok');
  });

  // v1.5 (2026-10-08): as leituras da montagem da fila moram em leituras.ts (keyset + `.in()` em lotes,
  // fail-closed por `FalhaLeituraCritica`) — o teste Deno `leituras_test.ts` prova a paginação contra um
  // banco que corta em 1.000. Aqui, o WIRING: a edge usa as quatro e não lê nenhuma das tabelas cru.
  // Incidente: run dirigido de 2026-10-08 00:58Z, `fila_pendente` 228 em vez de 18 (o `.in()` cru do
  // histórico voltou 1.000 de 2.962 linhas) — docs/historico/sku-items-cte-fora-da-fila.md §10.
  it('as leituras que montam a fila vêm PAGINADAS de leituras.ts; nenhuma volta a ser .in() cru', () => {
    const codigo = removerComentarios(src);
    for (const f of ['carregarNfesDaJanela', 'carregarTrackingsComLinha', 'carregarControleDaFila', 'carregarIrmas']) {
      // O retorno é CONSUMIDO (atribuído), não só chamado — `vereditoFronteira` não lê chamada genérica `f<T>(`.
      expect(codigo, `REGRESSÃO: a edge não consome mais ${f}`).toMatch(new RegExp(`(=|\\?)\\s*await ${f}(<[^(]*>)?\\(db,`));
    }
    expect(codigo, 'REGRESSÃO: leitura crua de sku_leadtime_history na edge (o teto de 1.000 volta)')
      .not.toMatch(/from\("sku_leadtime_history"\)\s*\.select\(/);
    expect(codigo, 'REGRESSÃO: leitura crua do controle na edge (o teto de 1.000 volta)')
      .not.toMatch(/from\("sku_items_sync_controle"\)\s*\.select\(/);
    expect(codigo, 'REGRESSÃO: leitura crua de purchase_orders_tracking por .in() na edge')
      .not.toMatch(/\.in\("nid_receb"/);
    expect(codigo, 'REGRESSÃO: a janela de NF-e voltou a ser lida crua na edge (o teto de 1.000 volta)')
      .not.toMatch(/\.gte\("t2_data_faturamento"/);
    const leituras = removerComentarios(read('supabase/functions/omie-sync-sku-items/leituras.ts'));
    expect(leituras, 'leituras.ts pagina por keyset').toMatch(/fetchAllKeyset</);
    expect(leituras, 'leituras.ts não pode chamar .range()/.in() fora de lotes').toMatch(/for \(const lote of emLotes\(/);
  });

  it('o lookup do pedido ordena (ordem total)', () => {
    const codigo = removerComentarios(src);
    expect(codigo, 'REGRESSÃO: lookup do pedido sem ordem total — a rota muda entre runs')
      .toMatch(/\.eq\("numero_contrato_fornecedor", numero\)\s*\.order\("id"\)\s*\.limit\(1\)/);
  });

  // O recompute derivado (RPC recomputar_leadtime_derivado) conserta o leadtime que nasce
  // NULL no faturamento e nunca volta à fila quando o t4 chega. Ele é LOCAL — não gasta Omie.
  it('o recompute derivado roda ANTES do loop da Omie, não depois', () => {
    const chamada = src.indexOf('await recomputarLeadtimeDerivado(supabase');
    const loop = src.indexOf('for (const nfeRaw of fila)');
    expect(chamada, 'edge não chama mais o recompute derivado — o leadtime volta a morrer NULL').toBeGreaterThan(-1);
    expect(loop, 'sentinela: o loop da fila sumiu do edge').toBeGreaterThan(-1);
    expect(
      chamada,
      'REGRESSÃO: o recompute saiu do início do run. O guard de 50s dá break no meio do ' +
        'loop justamente quando a fila está grande — no fim, ele deixaria de rodar EXATAMENTE ' +
        'nos dias com mais t4 novo para derivar.',
    ).toBeLessThan(loop);
  });

  it('falha do recompute é reportada ao Sentinela, não engolida', () => {
    // Desde 2026-09-24 o status do run é UMA decisão pura (adiamento.ts, decidirErroDoRun, com a
    // precedência testada em Deno). As duas pontas que só o texto pega: a edge entrega o erro do
    // recompute ao summary, e a decisão o lê. O `vereditoFronteira` da decisão está no teste acima.
    expect(
      src,
      'REGRESSÃO: o erro do recompute não chega mais ao summary — a causa provável é migration não ' +
        'aplicada (deploy fora de ordem), e o gap de ~30% voltaria a crescer sem ninguém saber',
    ).toMatch(/recompute_erro:\s*recompute\.erro/);
    expect(
      read(SKU_ITEMS_ADIAMENTO),
      'REGRESSÃO: a decisão do status do run parou de ler o erro do recompute',
    ).toMatch(/if \(e\.recompute_erro\)/);
  });
});

// ── Fatia 3-edges PR-B (omie-analytics-sync: o snapshot de não-vinculados lê a proof por conta) ──
// classifyClienteForSnapshot decide se um cliente Omie entra no relatório omie_clientes_nao_vinculados:
// código no Set = "linked" (fica de fora). O Set vinha do espelho omie_clientes SEM filtro de conta —
// mas o espelho é UNIQUE(user_id) (1 linha/user, sobrescrita pelo writer da vez, hoje dominado por oben)
// e por isso NÃO contém os códigos das outras contas. Medido em prod (2026-07-16), códigos da proof
// ausentes do espelho: colacor 5.148/5.148 (100%), colacor_sc 3.604/5.275 (68%), oben 0/5.238 (0%).
// Rodar o snapshot de colacor/colacor_sc reportava clientes VINCULADOS como não-vinculados em massa;
// só oben roda hoje, o que mascarava o furo. Agora o Set vem da fresca com .eq("account", empresa).
// O omie_clientes que sobra neste edge é a leitura :240 fetchOmieClienteUserMap, que alimenta o
// upsertByUser CODE-FIRST. [CORRIGIDO na Fatia 4] esta baseline dizia que ela era "par indivisível do
// WRITER (:515) → morrem juntos na Fatia 4" — o writer morreu e ela NÃO: `userByCodigo` também chaveia
// `tagsByUser` e a própria lista code-first, que na Fatia 4 passou a alimentar o LEDGER (o writer do
// espelho virou upsert no ledger). É a code-first que cobre os ~1633 aliases fiscais ausentes da proof
// document-first — trocá-la pela proof ENCOLHERIA a membership. Resíduo estrutural da Fatia 5.
//
// ── PR-C: as 2 funções de CLONE foram DELETADAS (não migradas) ────────────────────────────────
// fetchAlvosSemProfile/fetchOmieCodigoPorUser (+ syncBackfillCadastro/mapaConsolidacao) liam o
// espelho para achar clones (user sem profile). O bloqueio "só o espelho tem o par (clone→código)"
// era FALSO: customer_canonical_alias.alias_omie_codigo tem o par e o ledger tem a data. Paridade
// medida em prod (2026-07-18): `ledger ⋈ alias` = 1.633 = espelho, diferença simétrica 0 nos DOIS
// sentidos, sobre a tripla (user_id, código, created_at/first_seen_at).
// Não foram migradas porque as duas eram INVOCÁVEIS-BOMBA, não capacidade viva:
//   • syncBackfillCadastro inseria 0 PERMANENTEMENTE (telemetria do único run, 12/06:
//     alvos_total=1633 → doc_em_outro_profile=1633 → seriam_inseridos=0 — o gêmeo bloqueia por
//     documento) e dar profile ao clone é PROIBIDO pela spec da consolidação (criaria 2 entradas
//     para o mesmo cliente);
//   • mapaConsolidacao gravava status:'inactive' FIXO com dry_run default FALSE → re-executá-la
//     é, verbatim, o rollback da B-lite documentado no spec ("update customer_canonical_alias set
//     status='inactive' + rodar o rebuild"): rebaixaria os 1.633 aliases active de uma vez.
// Nenhuma tinha cron (0 de 82) nem chamador de UI; rodaram 1x cada, em jun/2026. Deletá-las
// PRESERVA a canonicalização completa (follow-up legítimo de produto, database.md §clones): ela
// consome customer_canonical_alias como ENTRADA, e o mapa era o único capaz de destruí-la.
// A Fatia 2 (identity_state) não depende delas — lê a TABELA de aliases, não a função que a gerou.
const OMIE_ANALYTICS = 'supabase/functions/omie-analytics-sync/index.ts';

describe('guardrail money-path: snapshot de não-vinculados lê a proof por conta (Fatia 3-edges PR-B)', () => {
  const src = read(OMIE_ANALYTICS);

  it('sentinela: leu o arquivo real (edge)', () => {
    expect(src).toContain('syncNaoVinculados');
    expect(src).toContain('classifyClienteForSnapshot');
  });

  it('o Set de "já vinculados" vem da fresca, filtrado pela conta do run, paginado com .order', () => {
    expect(
      src,
      'REVERSÃO Lovable? o Set de vinculados não lê a fresca com .eq("account", empresa) + .order + .range',
    ).toMatch(
      /\.from\("omie_customer_account_map_fresco"\)[\s\S]{0,120}\.eq\("account", empresa\)[\s\S]{0,240}\.order\("omie_codigo_cliente"\)[\s\S]{0,120}\.range\(/,
    );
    // A conta TEM de chegar na função: sem o parâmetro o Set volta a ser global (o bug).
    expect(
      src,
      'REGRESSÃO: fetchAllOmieClienteCodigos perdeu o parâmetro de conta — Set global de novo',
    ).toMatch(/async function fetchAllOmieClienteCodigos\(db: SupabaseClient, empresa: Empresa\)/);
    expect(
      src,
      'REGRESSÃO: o chamador não passa mais a empresa do run para o Set de vinculados',
    ).toMatch(/fetchAllOmieClienteCodigos\(db, empresa\)/);
  });

  it('o Set de vinculados NÃO voltou ao espelho poluído', () => {
    expect(
      src,
      'REGRESSÃO: fetchAllOmieClienteCodigos voltou a ler omie_clientes (Set global → falso não-vinculado)',
    ).not.toMatch(/fetch omie_clientes codigos/);
  });

  it('omie_clientes ZERADO neste edge — a última leitura migrou p/ proof ∪ alias (Fatia 5)', () => {
    // Trava o escopo: 4 antes da PR-C (que deletou as 2 funções de clone) → 2 depois dela → 1 quando a
    // Fatia 4 tirou o WRITER → **0 agora**, que a Fatia 5 migrou a última leitura CODE-FIRST (:240).
    // Zero é o teto definitivo: a tabela vai ser DROPADA, então qualquer reaparição não é só regressão
    // de arquitetura — é `42P01` em runtime, atrás do cron de sync.
    expect(
      count(src, '.from("omie_clientes")'),
      'REGRESSÃO: omie_clientes voltou ao omie-analytics-sync — a tabela foi DROPADA na Fatia 5, ' +
        'qualquer leitura dela quebra o sync de clientes em runtime (42P01, silencioso atrás do cron)',
    ).toBe(0);
    // Contar 0 sozinho NÃO prova que a capacidade sobreviveu — apagar a função deixaria isto verde.
    // ⚠️ Pós-hotfix Codex-C (#1444) este mapa NÃO alimenta mais o ledger nem a proof (ambos passaram à
    // lista document-first `accountMapByUser`). Ele sobrevive para chavear as TAGS do cadastro Omie —
    // e as tags são `vendas`-ONLY, o que é a metade do invariante que a versão anterior deste bloco
    // não enxergava (ver abaixo).
    expect(
      src,
      'REGRESSÃO: sumiu a resolução código→user (userByCodigo) — sem ela as tags do cadastro Omie ' +
        '(is_fornecedor / excluir_da_carteira) deixam de ser aplicadas',
    ).toMatch(/async function fetchCodigoUserMap\(/);
    expect(
      src,
      'REGRESSÃO: fetchCodigoUserMap parou de ler a proof — é a ÚNICA fonte do mapa desde 2026-08-25',
    ).toMatch(/\.from\("omie_customer_account_map"\)/);
    // ── invariantes que o /codex xhigh obrigou (a 1ª versão do mapa era GLOBAL) ──
    // O código Omie só é único DENTRO de uma conta: `UNIQUE(codigo, account)` NÃO o torna único
    // globalmente. Um mapa global deixa o último `map.set` vencer em silêncio e pode resolver o
    // código do run oben para o user de outra conta — que entra PERMANENTEMENTE no ledger
    // (acumulador) e recebe as tags Omie de outro cliente.
    expect(
      src,
      'REGRESSÃO: fetchCodigoUserMap voltou a ser GLOBAL (sem a conta do run) — código de OUTRA ' +
        'conta pode resolver o user errado e admiti-lo no ledger, de forma irreversível',
    ).toMatch(/async function fetchCodigoUserMap\(\s*db: SupabaseClient,\s*account: OmieAccount,?\s*\)/);
    expect(
      src,
      'REGRESSÃO: a leitura da proof perdeu o filtro de conta (.eq("account", empresa))',
    ).toMatch(/\.from\("omie_customer_account_map"\)[\s\S]{0,200}\.eq\("account", empresa\)/);
    // ── A fonte `customer_canonical_alias` SAIU deste mapa (2026-08-25) ─────────────────────────
    // Ela congelou o sync de `servicos` por 37 dias: alias e proof guardam, por DESENHO, duas
    // identidades da MESMA entidade comercial (clone sem `profiles` × canônico com `profiles`), e o
    // guard de colisão lia isso como corrupção — 1633 desacordos, e em 1633/1633 o user da proof era
    // exatamente o `canonical_user_id` do alias. Falso-positivo de 100%.
    // Reintroduzir a união RECONGELA o sync. O argumento que a justificava ("sem o alias os clones
    // ficam SEM tag no run servicos") é FALSO e está travado pelo teste de tags `vendas`-only abaixo.
    expect(
      count(src, '.from("customer_canonical_alias")'),
      'REGRESSÃO: a fonte alias voltou ao fetchCodigoUserMap — foi ela que congelou o sync de ' +
        '`servicos` por 37 dias (1633 colisões alias×proof que são o par canônico, não corrupção)',
    ).toBe(0);
    // A OUTRA METADE do invariante: retirar o alias só é NO-OP porque as tags são `vendas`-only. Se
    // alguém ligar tags fora de `vendas` sem reavaliar a resolução código→user, o run `servicos`
    // passa a gravar `excluir_da_carteira` a partir de um mapa que nunca foi exercitado em produção
    // — e aí a decisão de qual user recebe a tag (clone × canônico) deixa de ser inerte.
    expect(
      src,
      'MUDANÇA DE CONTRATO: as tags do cadastro Omie deixaram de ser `vendas`-only. Reavalie ' +
        'fetchCodigoUserMap ANTES de liberar: em servicos o mapa era inerte, e a retirada da fonte ' +
        'alias (2026-08-25) foi provada no-op justamente por isso',
    ).toMatch(/const tagRows = account === "vendas"/);
    // Colisão dentro da MESMA conta é corrupção — resolver "o último que chegou" anexaria o cliente
    // ao vendedor errado. Fail-closed: aborta o run.
    expect(
      src,
      'REGRESSÃO: sumiu o guard de colisão do mapa — dois users para o mesmo código na mesma conta ' +
        'voltariam a ser resolvidos silenciosamente pelo último',
    ).toMatch(/colisão de código na conta/);
    // Paginação com `.range()` exige `.order` estável (§CLAUDE.md) — E com desempate: ordenar só
    // pelo código deixa a ordem indefinida se o código repetir, e linha que some entre páginas vira
    // membro a menos no ledger, em silêncio.
    for (const [col, desempate] of [['omie_codigo_cliente', 'user_id']]) {
      expect(
        src,
        `REGRESSÃO: a paginação de ${col} perdeu o .order estável com desempate por ${desempate} — ` +
          'linha pode sumir entre páginas e virar membro a menos no ledger (falha silenciosa)',
      ).toMatch(new RegExp(`\\.order\\("${col}"\\)\\s*\\.order\\("${desempate}"\\)`));
    }
    // E a membership tem de continuar sendo alimentada: sem isto, nenhum cliente novo entra na carteira
    // depois que a Fatia 5 dropar o espelho e o trigger AFTER INSERT cair junto.
    expect(
      src,
      'REGRESSÃO: o bulk parou de alimentar o ledger — admissão de membro novo morre no DROP da Fatia 5',
    ).toMatch(/\.from\("carteira_membership_ledger"\)\s*\.upsert\(/);
    expect(
      src,
      'REGRESSÃO: o upsert do ledger perdeu o ignoreDuplicates — sobrescreveria first_seen_at e ' +
        'RESSUSCITARIA quarantinado (ambiguous → verified = comissão indevida)',
    ).toMatch(/carteira_membership_ledger"\)[\s\S]{0,160}ignoreDuplicates:\s*true/);
  });

  // ── Hotfix do /codex retroativo (2026-07-18): 2 achados VERIFICADOS na Fatia 4 ──
  it('achado A: o delete de ambiguidade ALCANÇA as linhas da RPC (só override humano é imune)', () => {
    // A RPC gravava source='manual', e o delete do sync escopava só 'document' para preservar override
    // HUMANO. Efeito: todo vínculo criado pela RPC ficava IMUNE ao fail-closed de ambiguidade — vendedor
    // possivelmente errado sobrevivendo à detecção, com comissão em cima. 'rpc' TEM de estar no filtro.
    expect(
      src,
      'REGRESSÃO: o delete de ambiguidade voltou a escopar só source=document — as linhas da RPC ' +
        'ficam imunes ao fail-closed (vínculo suspeito sobrevive com vendedor possivelmente errado)',
    ).toMatch(/\.in\("source",\s*\["document",\s*"rpc"\]\)/);
    expect(
      src,
      'REGRESSÃO: o delete voltou a .eq("source","document") — perdeu as linhas da RPC',
    ).not.toMatch(/\.delete\(\)[\s\S]{0,200}\.eq\("source",\s*"document"\)/);
  });

  it('achado C: a admissão nova no ledger vem da DOCUMENT-FIRST, não do espelho poluído', () => {
    // `upsertByUser` é CODE-FIRST e resolve por `userByCodigo`, que vem do espelho legado SEM conta — a
    // fonte que este épico existe para aposentar — e que VENCE o documento (`userByCodigo ?? userByDoc`).
    // Caminho do erro: código reaproveitado faz o legado dizer "K → X" enquanto o documento prova
    // "K → Y"; a code-first escolhe X (já no ledger, upsert vira no-op) e Y, o cliente novo e correto,
    // NUNCA entra na membership. Os ~1633 aliases não justificam a code-first: já estão no ledger pelo
    // backfill da Fatia 0, e o acumulador não encolhe.
    expect(
      src,
      'REGRESSÃO: o ledger voltou a ser alimentado pela lista CODE-FIRST (upsertByUser) — admissão nova ' +
        'passa a ser decidida pelo espelho poluído sem conta',
    ).toMatch(/ledgerRows\s*=\s*Array\.from\(accountMapByUser\.values\(\)\)/);
    expect(
      src,
      'REGRESSÃO: ledgerRows voltou a derivar de upsertByUser (code-first)',
    ).not.toMatch(/ledgerRows\s*=\s*rows\.map/);
  });

  it('PR-C: as 2 funções de clone não voltaram (re-adicioná-las rearma o rollback da B-lite)', () => {
    // mapaConsolidacao gravava status:'inactive' fixo com dry_run default false: uma invocação
    // rebaixaria os 1.633 aliases ATIVOS de uma vez — o rollback da consolidação, por acidente.
    for (const simbolo of [
      'fetchAlvosSemProfile',
      'fetchOmieCodigoPorUser',
      'syncBackfillCadastro',
      'mapaConsolidacao',
      'start_backfill_cadastro',
    ]) {
      expect(
        src,
        `REGRESSÃO: ${simbolo} voltou ao edge — reabre leitura do espelho e rearma o rollback da B-lite (ver PR-C)`,
      ).not.toContain(simbolo);
    }
  });
});

// ── Fatia 3-edges PR-A (omie-cliente: os 3 LEITORES saem do espelho → proof fresca account-correta) ──
// Os 3 leitores do edge de cadastro resolviam identidade por um código de conta INDETERMINADA. O espelho
// omie_clientes é UNIQUE(user_id) — 1 linha por user, sobrescrita pelo writer da vez (oben, colacor_sc…) —
// e empresa_omie está 'colacor' em 6.909/6.909 linhas (o DEFAULT, nunca populado): o rótulo de conta é
// mentiroso. Migrados p/ omie_customer_account_map_fresco, que é UNIQUE(user_id, account) e
// UNIQUE(omie_codigo_cliente, account) → .maybeSingle() seguro. A conta de CADA leitor saiu do CHAMADOR,
// não de presunção (as credenciais do edge enganam: callOmieApi é colacor_sc, mas não é ela que decide):
//   • criar_perfil_local → 'oben'  — useUnifiedOrder.handleStaffAddTool passa selectedCustomer.codigo_cliente
//     (código OBEN) e resolve o MESMO código com .eq('account','oben') logo antes de invocar (#1331);
//   • sync_all_clients   → conta do account_index (useAnalyticsSync itera "Conta N/3", 0→2);
//   • sync_addresses     → multi-conta por natureza: usa o account de CADA linha da proof (não filtra uma).
// [Fatia 4] Os 3 WRITERS que restavam migraram para a RPC `register_carteira_member`, que escreve as
// duas pontas (ledger + proof) e não toca mais o espelho — este edge foi a ZERO.
// A paridade textual pega a reversão do deploy do Lovable (armadilha do #1272). Ver design §4/§5.
const OMIE_CLIENTE = 'supabase/functions/omie-cliente/index.ts';
const UNIFIED_ORDER = 'src/hooks/useUnifiedOrder.ts';

// Recorta o corpo de um `case "<nome>": {` do edge (até o próximo case na mesma indentação). Necessário
// porque o omie-cliente tem 9 handlers e vários compartilham vocabulário: `for (const account of accounts)`
// é REGRESSÃO no sync_addresses (chutar o código nas 3 contas) e LEGÍTIMO no buscar_logos_empresas, que
// varre as contas de propósito. Um assert no arquivo inteiro confundiria os dois.
function blocoCaseCliente(s: string, nome: string): string {
  const i = s.indexOf(`case "${nome}": {`);
  if (i < 0) throw new Error(`case "${nome}" não encontrado no omie-cliente`);
  const resto = s.slice(i);
  const fim = resto.search(/\n {6}case "/);
  return fim < 0 ? resto : resto.slice(0, fim);
}

// Recorta handleStaffAddTool (o único chamador de criar_perfil_local) para amarrar edge × chamador
// dentro do MESMO fluxo, sem depender de contar caracteres entre as duas âncoras.
function blocoHandleStaffAddTool(s: string): string {
  const i = s.indexOf('const handleStaffAddTool = async () => {');
  if (i < 0) throw new Error('handleStaffAddTool não encontrada em useUnifiedOrder');
  const resto = s.slice(i);
  const fim = resto.search(/\n {2}\};\n/);
  return fim < 0 ? resto : resto.slice(0, fim);
}

describe('guardrail money-path: vínculo novo do employee só com o código conferido na Omie (b339bb5b residual)', () => {
  const src = read(OMIE_CLIENTE);
  const caso = (nome: string) => {
    const i = src.indexOf(`case "${nome}": {`);
    if (i < 0) throw new Error(`case ${nome} não encontrado no omie-cliente`);
    const resto = src.slice(i + 10);
    const fim = resto.search(/\n {6}case "/);
    return fim < 0 ? resto : resto.slice(0, fim);
  };

  it('criar_perfil_local: o employee confere o código na Omie da conta OBEN antes de casar perfil ou criar placeholder', () => {
    const c = caso('criar_perfil_local');
    const iConf = c.indexOf('conferirCodigoNaOmie(');
    expect(iConf, 'FALHA ABERTA: criar_perfil_local não confere mais o código na Omie').toBeGreaterThan(0);
    expect(c.slice(iConf, iConf + 300), 'a conferência deixou de usar a credencial da conta oben')
      .toMatch(/callOmieNaConta\("oben", "geral\/clientes\/", "ConsultarCliente"/);
    expect(iConf, 'a conferência precisa vir ANTES da criação do usuário placeholder')
      .toBeLessThan(c.indexOf('auth.admin.createUser'));
    expect(c, 'conferência que não passou precisa devolver erro (nada criado)')
      .toMatch(/if \(conferencia\.tipo !== "conferido"\) \{[\s\S]{0,200}return jsonRes/);
    expect(c, 'o perfil precisa ser casado pelo documento DA OMIE, não pelo do body')
      .toMatch(/if \(documentoBase\) \{\s*const docLimpo = normalizarDocumento\(documentoBase\)/);
    expect(c, 'o employee precisa cair na admissão conferida (o master segue na RPC)')
      .toMatch(/chamadorEhMaster\s*\?\s*adminClient\.rpc\("register_carteira_member"[\s\S]{0,300}:\s*adminClient\.rpc\("admitir_vinculo_conferido"/);
    expect(c, 'FALHA ABERTA: o employee voltou a gravar vínculo com o próprio JWT').not.toMatch(/exigirClienteDoChamador/);
  });

  it('vincular_aprovado: staff-only, lê o documento do CADASTRO e confere na conta colacor_sc', () => {
    expect(src, 'vincular_aprovado fora do gate de staff').toMatch(/STAFF_ONLY_ACTIONS = new Set\(\[[\s\S]{0,400}"vincular_aprovado"/);
    const c = caso('vincular_aprovado');
    expect(c, 'o documento precisa vir do profiles, não do body').toMatch(/\.from\("profiles"\)\.select\("document"\)\.eq\("user_id", userId\)/);
    expect(c, 'FALHA ABERTA: vincular_aprovado aceita código do body').not.toMatch(/body\.codigo/);
    expect(c, 'gate already_linked na MESMA fonte e conta do writer (par indivisível)')
      .toMatch(/\.from\("omie_customer_account_map"\)[\s\S]{0,120}\.eq\("account", "colacor_sc"\)/);
    expect(c, 'erro de leitura do vínculo não pode virar "sem vínculo"').toMatch(/if \(vinculoErro\) return jsonRes/);
    expect(c, 'a busca e a conferência usam a credencial da conta colacor_sc')
      .toMatch(/callOmieNaConta\("colacor_sc", "geral\/clientes\/", "ListarClientes"[\s\S]*callOmieNaConta\("colacor_sc", "geral\/clientes\/", "ConsultarCliente"/);
    expect(c, 'a admissão é na conta colacor_sc').toMatch(/admitir_vinculo_conferido", \{[\s\S]{0,80}p_account: "colacor_sc"/);
    expect(c, 'falha da Omie é pendente (503), nunca vínculo').toMatch(/listagem\.tipo === "falha"\) return jsonRes\(\{ status: "pendente"/);
  });
});

describe('guardrail money-path: omie-cliente lê a proof fresca account-correta (Fatia 3-edges PR-A)', () => {
  const src = read(OMIE_CLIENTE);

  it('sentinela: leu o arquivo real (edge) e os 3 handlers migrados', () => {
    expect(src).toContain('criar_perfil_local');
    expect(src).toContain('sync_all_clients');
    expect(src).toContain('sync_addresses');
  });

  it('os 3 LEITORES vêm da view fresca e os 3 WRITERS migraram para a RPC (Fatia 4)', () => {
    expect(
      count(src, '.from("omie_customer_account_map_fresco")'),
      'REVERSÃO Lovable? sumiu leitura da view fresca (esperado 4: criar_perfil_local, sync_all_clients, sync_addresses + o gate de PII usuariosDoCodigoFresco)',
    ).toBe(4);
    // Onda D 4b-3: o gate `codigosComContatoVisivel` foi para `_shared/pii-carteira.ts` (a mesma regra da
    // omie-vendas-sync); a leitura dele segue no mapa FRESCO, filtrada pela conta pedida.
    const piiShared = read('supabase/functions/_shared/pii-carteira.ts');
    expect(count(piiShared, '.from("omie_customer_account_map_fresco")'), 'o gate de PII compartilhado deixou o mapa fresco').toBe(1);
    expect(count(piiShared, '.eq("account", account)'), 'o gate de PII compartilhado perdeu o filtro de conta').toBe(1);
    expect(src).toContain('codigosVisiveisNaConta(admin, clienteDoChamador, chamadorId, "colacor_sc", codigos)');
    // [Fatia 4] Os 3 writers INSERT viraram 3 chamadas da RPC. Este edge não toca mais o espelho.
    expect(
      count(src, '.from("omie_clientes")'),
      'REGRESSÃO: omie_clientes voltou ao omie-cliente (os 3 writers migraram p/ register_carteira_member)',
    ).toBe(0);
    // Contar 0 sozinho não prova que os writers sobreviveram — some-los deixaria o cliente sem vínculo
    // nenhum, falha silenciosa pior que o espelho poluído.
    // v1.12 (b339bb5b residual): o criar_perfil_local tem UM writer (`vincular`), que é a RPC para o master
    // e a admissão conferida para o employee; o sync_all_clients segue na RPC. Total da RPC: 2.
    expect(
      count(src, '.rpc("register_carteira_member"'),
      'REGRESSÃO: os writers de vínculo pela RPC do omie-cliente não são mais 2 (criar_perfil_local/master e sync_all_clients)',
    ).toBe(2);
    expect(
      count(src, '.rpc("admitir_vinculo_conferido"'),
      'REGRESSÃO: a admissão conferida não está nos 2 caminhos do employee (criar_perfil_local e vincular_aprovado)',
    ).toBe(2);
    // A conta de cada writer é o que impede anexar o cliente ao vendedor de OUTRA conta: os 2 do
    // criar_perfil_local (master e employee) são 'oben' (o chamador é o fluxo de vendas OBEN) e o do
    // sync_all_clients usa a conta do run. Nenhum pode virar literal errado nem cair no default.
    expect(
      (src.match(/p_account:\s*"oben"/g) ?? []).length,
      'REGRESSÃO: os writers do criar_perfil_local perderam a conta oben (chamador é o fluxo OBEN)',
    ).toBe(2);
    expect(
      src,
      'REGRESSÃO: o writer do sync_all_clients não usa mais a conta DO RUN (account.account)',
    ).toMatch(/p_account:\s*account\.account/);
  });

  it('a credencial Omie carrega o slug canônico da conta (não o índice instável nem o nome de UI)', () => {
    // getOmieAccounts monta a lista CONDICIONALMENTE (só com as env vars presentes): faltar
    // OMIE_OBEN_APP_KEY faria o índice 1 virar Colacor e o filtro de conta mentir em silêncio.
    expect(src, 'sumiu o slug canônico do OmieAccountConfig — o filtro de conta volta a depender do índice')
      .toMatch(/account:\s*OmieAccountSlug/);
    // Lookbehind `(?<!p_)`: a Fatia 4 introduziu `p_account: "oben"` nas chamadas da RPC, que contém
    // `account: "oben"` como SUBSTRING — sem a âncora, os writers inflariam a contagem das declarações
    // de credencial e o assert passaria a medir outra coisa.
    expect(
      (src.match(/(?<!p_)account:\s*"(?:colacor_sc|oben|colacor)"/g) ?? []).length,
      'as 3 contas devem declarar seu slug canônico (domínio do CHECK chk_ocam_account)',
    ).toBe(3);
  });

  it('criar_perfil_local resolve codigo->user na fresca account=oben (a conta do chamador)', () => {
    expect(
      src,
      'REVERSÃO Lovable? criar_perfil_local não resolve mais o código pela fresca com account=oben',
    ).toMatch(
      /\.from\("omie_customer_account_map_fresco"\)[\s\S]{0,200}\.eq\("omie_codigo_cliente", cliente\.codigo_cliente\)[\s\S]{0,120}\.eq\("account", "oben"\)/,
    );
    // Miss (ausente/stale >7d) NÃO pode virar código chutado: o ramo cai no fallback por documento.
    expect(
      src,
      'REGRESSÃO: sumiu o guard de miss (existingMapping?.user_id) — user_id null da view viraria hit falso',
    ).toMatch(/if \(existingMapping\?\.user_id\)/);
  });

  it('COERÊNCIA cross-file: o edge usa a MESMA conta que o chamador — senão resolvem users diferentes', () => {
    // O frontend resolve o código pela fresca account=oben e SÓ ENTÃO invoca criar_perfil_local com ele.
    // Se um dos dois mudar de conta, o edge acha um user diferente do que o chamador acabou de achar e
    // a ferramenta é anexada ao cliente ERRADO (Codex P2). Este assert amarra os dois lados no MESMO fluxo.
    const fluxo = blocoHandleStaffAddTool(read(UNIFIED_ORDER));
    expect(
      fluxo,
      'sentinela: handleStaffAddTool deixou de ser o chamador de criar_perfil_local',
    ).toMatch(/action: 'criar_perfil_local'/);
    expect(
      fluxo,
      'o chamador de criar_perfil_local não resolve mais o código pela fresca account=oben — o edge divergiu dele?',
    ).toMatch(/omie_customer_account_map_fresco[\s\S]{0,260}\.eq\('account', 'oben'\)/);
  });

  it('sync_all_clients dedupa pela conta DO LOTE, paginado por keyset e fail-closed em erro de query', () => {
    expect(
      src,
      'REVERSÃO Lovable? o dedup do sync_all_clients não lê a fresca filtrando a conta do account_index',
    ).toMatch(
      /\.from\("omie_customer_account_map_fresco"\)[\s\S]{0,140}\.eq\("account", account\.account\)[\s\S]{0,140}\.order\("omie_codigo_cliente"\)[\s\S]{0,140}\.limit\(codePageSize\)/,
    );
    // Sem paginar, o PostgREST capa em 1.000 linhas SILENCIOSO (eram 1.000 de 6.909 → o dedup enxergava 1/7).
    expect(
      src,
      'REGRESSÃO: o pré-load do dedup perdeu a paginação — volta a capar em 1.000 e reprocessar o resto',
    ).toMatch(/codePage\.length < codePageSize/);
    // Keyset e não offset: a fresca é uma view DESLIZANTE (TTL 7d) — linha que expira entre páginas
    // desloca as seguintes, o dedup PULA códigos, e código pulado vira cliente RECRIADO.
    expect(
      src,
      'REGRESSÃO: o dedup trocou keyset por offset — numa view deslizante isso pula códigos → clientes recriados',
    ).toMatch(/codeQuery\.gt\("omie_codigo_cliente", codeCursor\)/);
    // Codex P2 do PR-2: engolir o erro deixa o Set vazio e o loop tenta RECRIAR milhares de clientes.
    expect(
      src,
      'REGRESSÃO: o pré-load do dedup engole o erro da query — Set vazio → reimportação em massa',
    ).toMatch(/if \(codeErr\) throw new Error/);
  });

  it('sync_addresses lê (user, conta, código) da proof e consulta a conta CERTA de cada código', () => {
    // Ancorado no bloco do handler: `for (const account of accounts)` é regressão AQUI e legítimo no
    // buscar_logos_empresas (que varre as contas de propósito) — no arquivo inteiro os dois se confundem.
    const bloco = blocoCaseCliente(src, 'sync_addresses');
    expect(
      bloco,
      'REVERSÃO Lovable? sync_addresses não lê mais (user_id, account, omie_codigo_cliente) da fresca paginada',
    ).toMatch(
      /\.from\("omie_customer_account_map_fresco"\)[\s\S]{0,140}\.select\("user_id, account, omie_codigo_cliente"\)[\s\S]{0,200}\.limit\(fetchPageSize\)/,
    );
    // Keyset com `.gte` (não `.gt`): a fronteira da página parte um user multi-conta ao meio e `.gt`
    // descartaria as contas restantes dele — o Set de pares desduplica a sobra reprocessada.
    expect(
      bloco,
      'REGRESSÃO: a paginação dos mapeamentos trocou keyset por offset — view deslizante pula users',
    ).toMatch(/query\.gte\("user_id", userCursor\)/);
    // O código agora vem PAREADO com a conta dele: nada de chutar o mesmo código nas 3 contas.
    expect(
      bloco,
      'REGRESSÃO: sync_addresses voltou a varrer as 3 contas com o mesmo código indeterminado',
    ).not.toMatch(/for \(const account of accounts\)/);
    expect(
      bloco,
      'sentinela: a consulta usa a credencial da conta DA LINHA da proof',
    ).toMatch(/accountBySlug\.get\(entry\.account\)/);
    // A proof tem até 1 linha por (user, conta) — sem agrupar, batch_size=30 viraria ~10 users.
    expect(
      bloco,
      'REGRESSÃO: sumiu o agrupamento por user — o lote passa a contar LINHAS da proof, não clientes',
    ).toMatch(/codesByUser/);
    expect(
      bloco,
      'REGRESSÃO: o pré-load dos mapeamentos engole o erro — vira "No client mappings found" (no-op mudo)',
    ).toMatch(/if \(pageErr\) throw new Error/);
  });
});

// ── Hardening P1 do omie-cliente (parecer Codex sobre a Fatia 3-edges PR-A) — 2026-07-18 ──
// Migrar os 3 leitores para a proof trocou a FONTE do dedup e deixou de pé a porta que fabricou os
// clones já existentes. Medido em prod (psql-ro 2026-07-18): profiles=5.276 · users na proof=5.276 ·
// espelho=6.909 → 1.633 linhas do espelho SEM profile. O `profileByDoc` do sync_all_clients lia
// `profiles` sem paginar — 1.000 de 5.276 (19%) — e para os outros 81% o dedup por documento
// devolvia undefined: o handler criava um usuário Auth NOVO para quem já tinha cadastro. Como o
// supabase-js devolve `{ error }` em vez de lançar, os inserts falhos passavam mudos e o contador
// ainda somava "importado". A fresca é a base filtrada por `updated_at >= now() - 7 dias`: se o
// omie-analytics-sync parar uma semana ela ESVAZIA, e consulta OK com zero linhas não acusa erro
// nenhum — dedup cego reimporta tudo. Estas canárias travam as PORTAS; a fonte já foi migrada.
describe('guardrail money-path: omie-cliente não fabrica identidade (hardening P1 do Codex)', () => {
  const src = read(OMIE_CLIENTE);

  it('a varredura de profiles passa por uma helper paginada por keyset (teto de 1.000 é silencioso)', () => {
    expect(src, 'sumiu a helper de paginação de profiles').toMatch(
      /async function\* paginarProfilesComDocumento/,
    );
    // Keyset e não offset: o sync_all_clients INSERE profiles enquanto varre — com `.range()` cada
    // inserção desloca as páginas seguintes e pula linhas.
    expect(src, 'REGRESSÃO: a paginação de profiles deixou de ser keyset').toMatch(
      /query\.gt\("user_id", cursor\)/,
    );
    // Os DOIS deduplicadores por documento (criar_perfil_local e sync_all_clients) passam por ela.
    expect(
      count(src, 'for await (const pagina of paginarProfilesComDocumento(adminClient))'),
      'REGRESSÃO: algum dedup por documento voltou a varrer profiles fora da helper paginada',
    ).toBe(2);
    // A varredura crua que fabricou os clones não pode voltar em handler nenhum.
    expect(
      src,
      'REGRESSÃO: voltou o SELECT cru de profiles — 1.000 de 5.276 lidas como se fossem todas',
    ).not.toMatch(/\.from\("profiles"\)\s*\.select\("user_id, document"\)\s*\.not\("document", "is", null\);/);
  });

  it('proof degradada barra a importação ANTES de criar identidade (zero linhas não é erro SQL)', () => {
    expect(src, 'sumiu o guard de cobertura da proof').toMatch(/async function assertProofFrescaSaudavel/);
    const bloco = blocoCaseCliente(src, 'sync_all_clients');
    const posGuard = bloco.indexOf('await assertProofFrescaSaudavel(');
    const posCreate = bloco.indexOf('auth.admin.createUser(');
    expect(posGuard, 'REGRESSÃO: sumiu a chamada do guard de cobertura no sync_all_clients').toBeGreaterThan(-1);
    expect(posCreate, 'sentinela: sync_all_clients deixou de criar usuários?').toBeGreaterThan(-1);
    expect(
      posGuard,
      'REGRESSÃO: o guard de cobertura passou a rodar DEPOIS da criação de usuários — não barra nada',
    ).toBeLessThan(posCreate);
    // A base entra só como DENOMINADOR (count/head). Ler vínculo dela é o stale infinito que o
    // épico-drop existe para fechar — nem "para consertar a cobertura".
    expect(
      src,
      'REGRESSÃO: o guard passou a LER vínculo da tabela base — reabre o stale infinito',
    ).not.toMatch(/\.from\("omie_customer_account_map"\)\s*\.select\("user_id/);
  });

  it('erro de escrita conta como erro — o supabase-js devolve {error}, não lança', () => {
    const bloco = blocoCaseCliente(src, 'sync_all_clients');
    expect(
      bloco,
      'REGRESSÃO: o insert de profiles voltou a ser disparado sem checar o retorno — Auth órfão contado como importado',
    ).toMatch(/const \{ error: profileError \} = await adminClient\.from\("profiles"\)\.insert\(/);
    expect(
      bloco,
      'REGRESSÃO: falha no insert de profiles deixou de abortar o cliente (segue para vínculo e endereço)',
    ).toMatch(/if \(profileError\)[\s\S]{0,240}accErrors\+\+;[\s\S]{0,60}continue;/);
    // [Fatia 4] O vínculo saiu do espelho para a RPC `register_carteira_member` (ledger + proof). O que
    // este assert protege é inalterado e continua valendo: o supabase-js devolve `{error}` em vez de
    // lançar, então ignorar o retorno marcaria como "importado" um cliente SEM vínculo — que some do
    // dedup e é recriado na execução seguinte (a fábrica de clones do #1425, agora sobre a RPC).
    expect(
      bloco,
      'REGRESSÃO: a escrita do vínculo voltou a ignorar o retorno — "importado" sem vínculo é recriado na próxima execução',
    ).toMatch(/const \{ error: mappingError \} = await adminClient\.rpc\("register_carteira_member"/);
    // O `sync_all_clients` é best-effort POR LINHA: conta o erro e segue para o próximo cliente (≠ do
    // criar_perfil_local, que aborta com 409 — lá o chamador é interativo e usaria o user_id de volta).
    expect(bloco, 'REGRESSÃO: falha no vínculo deixou de contar erro').toMatch(
      /if \(mappingError\)[\s\S]{0,240}accErrors\+\+;/,
    );
  });

  // ── Hotfix do /codex retroativo (achado B), 2026-07-18 ──
  it('achado B: criar_perfil_local é FAIL-LOUD — 23505 não vira user_id de sucesso', () => {
    const bloco = blocoCaseCliente(src, 'criar_perfil_local');
    // O tratamento antigo (`if (mappingError) console.error(...)` e segue) era herdado de quando o
    // destino era o espelho poluído, onde o erro era inócuo. Com a UNIQUE(codigo,account) fail-closed da
    // proof, 23505 significa "este código é de OUTRO user": devolver user_id faz a UI seguir e anexar a
    // ferramenta ao cliente ERRADO (useUnifiedOrder.handleStaffAddTool usa o user_id de volta).
    // A FORMA migrou no #1767: as respostas da edge passaram por um helper `jsonRes(body, status)`
    // para carregar o marcador `versao` da sonda em TODA resposta. O 409 que este assert protege
    // continua exatamente onde estava — só deixou de ser escrito como `{ status: 409, headers }` e
    // virou o 2º argumento. O padrão aceita as duas grafias e o poder discriminante é o mesmo: o
    // que reprova continua sendo um ramo do `mappingError` que NÃO responde 409 (ou seja, que
    // engole o erro e devolve `user_id` como sucesso), e a contagem `toBe(2)` segue exigindo que
    // os DOIS ramos respondam. Falsificado apagando o 409 de um ramo: cai para 1 e fica vermelho.
    // v1.12 (b339bb5b residual): os 2 ramos respondem pelo helper `respostaFalhaVinculo`, que devolve 409
    // ao master e o status de `traduzirErroAdmissao` (409/422/500, nunca 2xx: conferencia-vinculo_test.ts)
    // ao employee. O que reprova segue sendo um ramo do `mappingError` que não responde erro.
    expect(
      (bloco.match(/if \(mappingError\) \{[\s\S]{0,200}?return respostaFalhaVinculo\(mappingError/g) ?? []).length,
      'REGRESSÃO: algum dos 2 ramos do criar_perfil_local voltou a engolir o erro do vínculo e devolver ' +
        'user_id como sucesso — a UI anexaria a ferramenta ao cliente ERRADO',
    ).toBe(2);
    expect(bloco, 'o helper de falha do vínculo deixou de responder erro ao master (409) e ao employee')
      .toMatch(/const respostaFalhaVinculo = [\s\S]{0,300}jsonRes\(\{ error: t\.motivo, \.\.\.extra \}, t\.status\)[\s\S]{0,500}\}, 409\);/);
    expect(
      bloco,
      'REGRESSÃO: sumiu a mensagem que nomeia a colisão de código (23505) — o operador perde a causa',
    ).toMatch(/mappingError\.code === "23505"/);
  });

  it('upsertAddressFromOmie devolve false quando a escrita falha (senão o synced mente)', () => {
    expect(
      src,
      'REGRESSÃO: o update de endereço voltou a ignorar o retorno — synced conta endereço que não gravou',
    ).toMatch(/const \{ error: updateError \} = await adminClient[\s\S]{0,160}\.update\(addressData\)/);
    expect(src, 'REGRESSÃO: falha no update deixou de devolver false').toMatch(
      /if \(updateError\)[\s\S]{0,200}return false;/,
    );
    expect(src, 'REGRESSÃO: o insert de endereço voltou a ignorar o retorno').toMatch(
      /const \{ error: insertError \} = await adminClient\.from\("addresses"\)\.insert\(addressData\)/,
    );
    expect(src, 'REGRESSÃO: falha no insert deixou de devolver false').toMatch(
      /if \(insertError\)[\s\S]{0,200}return false;/,
    );
  });

  it('sync_addresses drena: lote que não progride não repete para sempre', () => {
    const bloco = blocoCaseCliente(src, 'sync_addresses');
    // Bastam batchSize "poison users" (sem credencial da conta, sem endereço na Omie) para o
    // slice(0, n) devolver sempre os mesmos e o `while (hasMore)` do useAnalyticsSync girar sem fim.
    expect(
      bloco,
      'REGRESSÃO: o lote voltou a sair sempre do início — poison users travam o caller em loop',
    ).toMatch(/clientsNeedingAddress\.slice\(offset, offset \+ batchSize\)/);
    expect(bloco, 'REGRESSÃO: sumiu o avanço do offset pelos não-drenados').toMatch(
      /naoDrenados = batch\.length - totalSynced/,
    );
    expect(
      bloco,
      'REGRESSÃO: hasMore voltou a ignorar se ALGO drenou — o caller legado (sem offset) gira para sempre',
    ).toMatch(/totalSynced > 0 && nextOffset < totalNeeding/);
  });

  it('a conta que dá o endereço é escolha explícita, não ordem alfabética', () => {
    const bloco = blocoCaseCliente(src, 'sync_addresses');
    // Sem rank, a ordem caía do `.order("account")` da consulta: colacor < colacor_sc < oben — ou
    // seja, collation virando regra de negócio (a ordem declarada em getOmieAccounts é outra).
    expect(
      bloco,
      'REGRESSÃO: a prioridade de conta voltou a cair da ordenação alfabética da consulta',
    ).toMatch(/accountRank/);
    expect(bloco, 'REGRESSÃO: as contas do user deixaram de ser ordenadas pela prioridade declarada').toMatch(
      /entradasDoUser[\s\S]{0,240}\.sort\(/,
    );
  });

  it('proof fresca vazia é erro, não "concluído"', () => {
    const bloco = blocoCaseCliente(src, 'sync_addresses');
    expect(
      bloco,
      'REGRESSÃO: proof vazia voltou a responder 200/zeros — a UI pinta "concluído" com a base inteira por fazer',
    ).toMatch(/Proof fresca vazia com \$\{baseCount\}/);
  });

  it('criar_perfil_local não confunde erro de consulta com miss', () => {
    const bloco = blocoCaseCliente(src, 'criar_perfil_local');
    expect(
      bloco,
      'REGRESSÃO: erro da view voltou a ser indistinguível de miss — falha transitória vira clone permanente',
    ).toMatch(/if \(mappingLookupError\)[\s\S]{0,240}throw new Error/);
  });
});

// ── Fix da sobrescrita item-a-item no writer de leadtime (omie-sync-sku-items) — 2026-07-17 ──
// O writer fazia 1 upsert por item de NFe com onConflict (tracking_id, sku_codigo_omie). SKU
// repetido na NFe caindo no mesmo tracking → o 2º upsert SOBRESCREVIA o 1º em vez de somar
// (valor_total virava o do ÚLTIMO item). Medido em prod (psql-ro 2026-07-17): PRD02377 gravou
// R$139,90 de R$1.214,37; 10,9% das NFes recentes têm SKU repetido — e o volume subestimado
// rebaixa o SKU no score_volume (peso 1.0) do ranking de negociação. Fix: helper puro
// agregarItensRecebimento agrega por (tracking, sku) ANTES do upsert, espelhado MIRROR no edge.
// A paridade textual aqui pega a reversão do deploy do Lovable (mesma armadilha do resto do arquivo).
// Desde 2026-10-05 a gravação do recebimento (com a agregação e o espelho) mora em recebimento.ts —
// o index.ts só a chama; os pinos seguem o código para onde ele foi.
const SYNC_SKU_ITEMS = 'supabase/functions/omie-sync-sku-items/recebimento.ts';
const SKU_ITEMS_HELPER = 'src/lib/reposicao/sku-items-fila-helpers.ts';

describe('guardrail money-path: omie-sync-sku-items agrega itens por (tracking, sku) antes do upsert', () => {
  const src = read(SYNC_SKU_ITEMS);
  const helper = read(SKU_ITEMS_HELPER);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('agregarItensRecebimento');
    expect(helper).toContain('agregarItensRecebimento');
  });

  it('o helper puro existe e exporta agregarItensRecebimento', () => {
    expect(helper).toMatch(/export function agregarItensRecebimento/);
  });

  it('o edge USA o helper: define o espelho E o chama (≥2 menções)', () => {
    expect(src, 'edge não define mais o helper espelhado de agregação').toMatch(/function agregarItensRecebimento/);
    expect(
      src,
      'REGRESSÃO: edge não chama mais agregarItensRecebimento — voltou ao upsert item-a-item (sobrescrita)?',
    ).toMatch(/agregarItensRecebimento\(/);
    expect(
      count(src, 'agregarItensRecebimento'),
      'helper deve ser DEFINIDO e CHAMADO (≥2 menções)',
    ).toBeGreaterThanOrEqual(2);
  });

  it('WIRING: o upsert de sku_leadtime_history itera sobre os AGREGADOS, não sobre os itens crus', () => {
    // O bug era upsertar dentro de `for (const item of itens)`. Anti-regressão: a agregação
    // acontece, o upsert itera os agregados, e a passada 1 (itens crus) NÃO toca a tabela.
    expect(src, 'sumiu a agregação dos itens roteáveis').toMatch(/agregarItensRecebimento\(roteaveis\)/);
    expect(src, 'REGRESSÃO: o upsert não itera mais sobre os agregados').toMatch(/for \(const ag of agregados\)/);
    const passada1 = src.match(/for \(const it of itens\)[\s\S]*?const agregados = agregarItensRecebimento\(roteaveis\)/)?.[0] ?? '';
    expect(passada1, 'não achei a passada 1 (âncora quebrada)').not.toBe('');
    // A gravação é `deps.gravarLinha` (o upsert de sku_leadtime_history injetado pelo index.ts).
    expect(
      passada1,
      'REGRESSÃO: o upsert de sku_leadtime_history voltou para dentro do loop de itens crus — sobrescrita de novo',
    ).not.toMatch(/gravarLinha\(|from\("sku_leadtime_history"\)\s*\.upsert/);
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO ao helper de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'sku-items-agregacao'),
      'edge divergiu do helper de src/ — o Lovable reescreveu a agregação no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'sku-items-agregacao'));
  });
});

// ── Retenção do sinal do recebimento (nid_receb) ──
// purchase_orders_tracking.raw_data é jsonb MULTI-WRITER: o sync de pedidos grava o payload
// do PEDIDO por cima e apaga o nIdReceb que o sync de NFes acabou de resolver. A cada rodada
// do cron o reparo é desfeito — o backfill nunca converge (contador de identificadas travado
// por dias no fin_sync_log) e queima rate-limit da Omie re-resolvendo o que já estava pronto.
// O sinal foi para uma COLUNA DEDICADA com UM escritor. Os três guardrails abaixo vigiam as
// três pontas do circuito; se qualquer uma cair, o Sísifo volta em silêncio.
const POT_PEDIDOS = 'supabase/functions/omie-sync-pedidos-compra/index.ts';
const POT_NFES = 'supabase/functions/omie-sync-nfes-recebidas/index.ts';

describe('guardrail money-path: retenção do nid_receb (coluna dedicada + 1 writer)', () => {
  const pedidos = read(POT_PEDIDOS);
  const nfes = read(POT_NFES);
  const skuItems = read(SKU_ITEMS);

  it('sentinela: leu os arquivos reais das três edges', () => {
    expect(pedidos).toContain('PRESERVE_FIELDS');
    expect(nfes).toContain('ConsultarRecebimento');
    expect(skuItems).toContain('sku_leadtime_history');
  });

  it('pedidos-compra PRESERVA o sinal (não pode voltar a apagá-lo a cada rodada)', () => {
    const bloco = pedidos.match(/const PRESERVE_FIELDS = new Set\(\[([\s\S]*?)\]\)/);
    expect(bloco, 'PRESERVE_FIELDS sumiu do sync de pedidos').not.toBeNull();
    expect(
      bloco![1],
      'REGRESSÃO: nid_receb saiu do PRESERVE_FIELDS — o sync de pedidos volta a apagar o sinal a cada rodada e o backfill volta ao Sísifo',
    ).toContain('nid_receb');
  });

  it('nfes-recebidas decide o pendente pela COLUNA, no banco (não pelo jsonb, em memória)', () => {
    // Ancorado no SELECT do backfill, não solto no arquivo: `.is("nid_receb", null)` também
    // aparece no compare-and-set do UPDATE, e um regex solto passaria verde com o filtro do
    // select removido — o Sísifo voltaria sem ninguém ver. (Pego pela falsificação F2.)
    expect(
      nfes,
      'REGRESSÃO: o SELECT do backfill não filtra mais por nid_receb no banco — volta a redescobrir como pendente o que já resolveu, e o teto de 1.000 linhas do PostgREST volta a truncar em silêncio',
    ).toMatch(/\.not\("nfe_chave_acesso",\s*"is",\s*null\)\s*\n\s*\.is\("nid_receb",\s*null\)/);
  });

  it('nfes-recebidas é o writer ÚNICO e grava com compare-and-set', () => {
    expect(
      nfes,
      'REGRESSÃO: o writer não grava mais a coluna — a migration fica inerte e nada converge',
    ).toMatch(/updateRow\.nid_receb/);
    expect(
      nfes,
      'REGRESSÃO: sumiu a trava da chave no update — um run concorrente pode carimbar nesta linha o recebimento de OUTRA NFe',
    ).toMatch(/\.eq\("nfe_chave_acesso",\s*linha\.nfe_chave_acesso\)/);
  });

  it('sku-items lê a COLUNA primeiro (jsonb só como fallback da transição)', () => {
    expect(
      skuItems,
      'REGRESSÃO: o leitor voltou a depender só do jsonb — quando o backfill convergir ele para de regravar o raw_data e o leadtime morre em silêncio',
    ).toMatch(/n\.nid_receb\s*!=\s*null/);
  });
});

// ── Falha do Omie no varredor de contas: PERMANENTE pula a conta, e nunca em silêncio ──────
// O `sync_all_clients` tratava só o EOF do contrato Omie ("Não existem registros para a
// página"). Todo OUTRO faultstring caía num `break` cru, que sai do laço SEM avançar `page` e
// SEM marcar fim real: o cursor voltava apontando para a MESMA conta e a MESMA página, o
// caller (useAnalyticsSync, `while (true)`) reinvocava na hora — laço quente contra o Omie —
// e as contas SEGUINTES do array nunca sincronizavam. Uma credencial revogada numa conta
// derrubava o sync das três. Nada disso tinha teste: o cálculo do cursor era inline.
//
// Os invariantes abaixo são TEXTUAIS pelo mesmo motivo dos demais deste arquivo: o deploy de
// edge no Lovable pode reverter um fix mergeado e commitar a reversão como "Changes". O
// COMPORTAMENTO das duas decisões (classificar/decidir e cursor da conta) é testado de
// verdade nos helpers puros, sob Deno: _shared/omie-falha_test.ts e _shared/omie-paginacao_test.ts.
describe('guardrail money-path: erro Omie permanente não prende o sync_all_clients', () => {
  const src = read(OMIE_CLIENTE);
  const caller = read('src/components/analyticsSync/useAnalyticsSync.ts');
  // Sempre sobre o código SEM comentários: a prosa que EXPLICA o bug cita `break` e
  // `const hasMore = !fimReal`, e mediria a si mesma (§"O ALVO mente").
  const bloco = removerComentarios(blocoCaseCliente(src, 'sync_all_clients'));

  it('sentinela: os helpers puros da decisão estão importados (detector vivo)', () => {
    expect(
      src,
      'REVERSÃO Lovable? sumiu o import de _shared/omie-falha.ts — a classificação de falha voltou a não existir',
    ).toMatch(/from "\.\.\/_shared\/omie-falha\.ts"/);
    expect(
      src,
      'REVERSÃO Lovable? sumiu o import de desfechoContaListagem — o cursor da conta voltou a ser inline',
    ).toMatch(/desfechoContaListagem/);
  });

  it('os DOIS caminhos de saída do laço classificam a falha e decidem — nenhum `break` cru', () => {
    // Faultstring do Omie e exceção (transporte esgotado, anomalia de página vazia, teto
    // anti-runaway do total declarado) são as duas portas para o mesmo laço quente. Cada uma
    // tem de passar por decidirDesfechoFalha: 2, nem 1 nem 0.
    expect(
      count(bloco, 'decidirDesfechoFalha({'),
      'REGRESSÃO: um dos caminhos de falha do sync_all_clients voltou a sair do laço sem decidir — ' +
        'cursor parado na mesma conta/página = laço quente + contas seguintes reféns',
    ).toBe(2);
    expect(
      bloco,
      'REGRESSÃO: o faultstring deixou de ser classificado (o EOF do Omie virou comparação de string solta?)',
    ).toMatch(/classificarFaultstring\(listResult\.faultstring\)/);
    // `classificarExcecao`, NÃO `classificarFaultstring`: exceção nunca é o EOF do Omie, e
    // `fim_de_pagina` é a única classe cujo desfecho não termina (nem retenta nem abandona) —
    // encaminhá-la do catch faria o laço girar sem sair e sem avançar a página.
    expect(
      bloco,
      'REGRESSÃO: a exceção da página deixou de ser classificada — erro de transporte volta a prender o cursor',
    ).toMatch(/const classe = classificarExcecao\(pageError\)/);
    expect(
      bloco,
      'REGRESSÃO: o catch voltou a classificar a exceção como resposta do Omie — uma mensagem que cite o EOF vira desfecho que não termina',
    ).not.toMatch(/classificarFaultstring\(motivo\)/);
    // Só o EOF do contrato Omie encerra a conta. Se `fim_de_pagina` deixar de ser o gate do
    // `fimReal`, uma falha qualquer voltaria a poder ser lida como fim (completude fabricada).
    expect(
      bloco,
      'REGRESSÃO: `fimReal` não é mais exclusivo do EOF do contrato Omie',
    ).toMatch(/classe === "fim_de_pagina"[\s\S]{0,80}fimReal = true/);
  });

  // Achado Codex P1, o mais grave da revisão: `fetch` NÃO lança em HTTP não-2xx. Um
  // `{"error":"Service unavailable"}` de um 503 chegava ao laço sem `faultstring`, virava
  // `clientes_cadastro || []`, e `avaliarPagina(0,1,1)` devolvia "fim" — a conta era encerrada
  // como CONCLUÍDA, com errors:0 e nenhuma falha, sem passar pelo mecanismo de abandono.
  it('resposta HTTP não-2xx ou fora do contrato vira FALHA, nunca fim de conta', () => {
    const wrapper = removerComentarios(src);
    expect(
      wrapper,
      'REGRESSÃO: o wrapper voltou a ignorar o status HTTP — um 503 com JSON encerra a conta como concluída',
    ).toMatch(/if \(!response\.ok\)[\s\S]{0,160}throw new Error\(/);
    expect(
      wrapper,
      'REGRESSÃO: faultcode sem faultstring deixou de ser erro — erro sinalizado que o parse não vê',
    ).toMatch(/resultado\?\.faultcode[\s\S]{0,200}throw new Error\(/);
    // `clientes_cadastro || []` é o outro meio do mesmo defeito: transforma QUALQUER corpo
    // inesperado em "página vazia", e página vazia no fim declarado é fim de conta.
    expect(
      bloco,
      'REGRESSÃO: voltou o `clientes_cadastro || []` — corpo fora do contrato vira página vazia = fim de conta',
    ).not.toMatch(/clientes_cadastro \|\| \[\]/);
    expect(
      bloco,
      'REGRESSÃO: sumiu a exigência de array no shape da resposta — ausência do array não prova catálogo vazio',
    ).toMatch(/if \(!Array\.isArray\(clientes\)\)[\s\S]{0,200}throw new Error\(/);
  });

  it('o retry é opt-in e todo fetch tem deadline (senão sync_addresses estoura os 150s)', () => {
    const wrapper = removerComentarios(src);
    // Retry ligado para todo caller multiplicava a latência do sync_addresses (30
    // ConsultarCliente por lote × sleeps) além do orçamento da edge — achado Codex P1.
    expect(
      wrapper,
      'REGRESSÃO: o retry voltou a ser global — os callers de N chamadas por invocação estouram o tempo da edge',
    ).toMatch(/const TENTATIVAS_PADRAO = 1/);
    expect(
      wrapper,
      'REGRESSÃO: o laço de páginas deixou de pedir retry explícito (ou o pedido virou global)',
    ).toMatch(/\{ tentativas: 3 \}/);
    // Fetch sem deadline pendura a invocação e o contador de tentativas nunca avança: o laço
    // deixa de terminar por inanição, não por decisão.
    expect(
      wrapper,
      'REGRESSÃO: sumiu o deadline do fetch — um request pendurado impede o laço de terminar',
    ).toMatch(/signal: AbortSignal\.timeout\(/);
  });

  it('o motivo que sai da edge é redigido: a faultstring de credencial ECOA a app_key', () => {
    // O motivo é persistido em acoes_execucoes.detalhes e exibido num toast. "Chave de acesso
    // não cadastrada para o aplicativo [1503123456]" contém a app_key (achado Codex P2, provado
    // com a fixture do próprio teste) — publicá-la nesses sinks é vazamento, não diagnóstico.
    expect(
      count(bloco, 'redigirSegredo('),
      'REGRESSÃO: algum dos 2 motivos voltou a sair cru — a app_key ecoada pelo Omie vaza para a tabela e para a tela',
    ).toBe(2);
  });

  it('o cursor da conta passa pelo helper puro e recebe `contaAbandonada`', () => {
    expect(
      bloco,
      'REGRESSÃO: o hasMore da conta voltou a ser calculado inline — sem teste e sem o ramo de abandono',
    ).not.toMatch(/const hasMore = !fimReal/);
    expect(
      bloco,
      'REGRESSÃO: desfechoContaListagem perdeu o contaAbandonada — a conta interrompida volta a repetir para sempre',
    ).toMatch(/desfechoContaListagem\(\{[\s\S]{0,200}contaAbandonada,/);
  });

  it('abandonar a conta NUNCA é silencioso: a falha viaja no resultado e conta como erro', () => {
    // O par que impede a troca de um laço quente por uma mentira de sucesso (money-path §8):
    // o campo rico `falha` para quem o lê, e o `errors` para o número que a tela já mostra.
    expect(
      bloco,
      'REGRESSÃO: o resultado do sync_all_clients não carrega mais a falha — a conta pulada some do relatório',
    ).toMatch(/falha: falhaConta/);
    expect(
      bloco,
      'REGRESSÃO: conta abandonada deixou de contar erro — um caller antigo leria "0 erros" sobre import parcial',
    ).toMatch(/if \(contaAbandonada\) accErrors\+\+/);
  });

  // Desde a migration 20261101200000 o "caller" do bloco não é mais um laço na aba: é a ação
  // `continuar_import_clientes` (cron + lease da clientes_import_rodada). As MESMAS garantias moram
  // agora na edge (planejarAvanco), na RPC de avanço e no estado que a tela deriva da rodada.
  it('o caller no servidor acumula a falha, só conclui com contrato validado e a tela não diz "concluída" sobre parcial', () => {
    const plano = removerComentarios(read('supabase/functions/omie-cliente/import-servidor.ts'));
    const mig = removerComentarios(read('supabase/migrations/20261101200000_clientes_import_servidor.sql'));
    const tela = removerComentarios(read('src/components/analyticsSync/rodadaClientes.ts'));
    expect(
      plano,
      'REGRESSÃO: o avanço da rodada parou de levar a falha da conta — a edge pula a conta e ninguém fica sabendo',
    ).toMatch(/falha,\s*contas_sem_credencial: semCredencial/);
    expect(
      mig,
      'REGRESSÃO: a RPC de avanço parou de acumular as contas interrompidas',
    ).toMatch(/coalesce\(\(p_falha->>'conta_abandonada'\)::boolean, false\)[\s\S]{0,120}r\.falhas \|\| jsonb_build_array/);
    expect(
      plano,
      'REGRESSÃO: "não sei" virou "acabou" — o fim tem de exigir done===true ou hasMore booleano',
    ).toMatch(/typeof resultado\.hasMore !== "boolean"\)\s*\{\s*throw new Error\(/);
    expect(
      tela,
      'REGRESSÃO: rodada concluída com conta interrompida/sem credencial/erros voltou a aparecer como "concluida"',
    ).toMatch(/const pendente = r\.falhas\.length > 0 \|\| r\.contas_sem_credencial\.length > 0 \|\| r\.erros > 0;/);
    expect(
      mig,
      'REGRESSÃO: sumiu o guard de progresso do cursor — edge revertida volta a girar na mesma conta/página',
    ).toMatch(/invocacoes_sem_progresso \+ 1 >= 20 THEN 'sem_progresso'/);
    expect(
      mig,
      'REGRESSÃO: conta sem credencial voltou a sumir do relatório — o import sai "concluído" com um terço da base fora',
    ).toMatch(/contas_sem_credencial = \(SELECT coalesce\(jsonb_agg\(DISTINCT x\)/);
    expect(
      removerComentarios(caller),
      'REGRESSÃO: a tela voltou a conduzir o laço de páginas — recarregar a aba volta a matar o import no meio',
    ).not.toMatch(/action: "sync_all_clients"/);
  });
});

// ── Canária comportamental dos guards de paginação do omie-financeiro (#1598 → paginacao_probe) ──
// Assimetria de verificação deste setup: o Supabase é da org do Lovable e o founder não tem conta
// com acesso ao ref, então a Management API (N2 — prova de VERSÃO da edge) é estruturalmente
// indisponível (docs/agent/deploy.md #1590). Pós-deploy do #1598 só deu para provar N1 (existência)
// + rastro do commit do bot; a canária é a ÚNICA prova do COMPORTAMENTO deployado. Os asserts
// abaixo cobrem a FONTE na main (pegam remoção/rename pelo bot do Lovable); a probe HTTP cobre o
// DEPLOY; o gate G4/G5 de paginacao-artesanal-gate cobre o REAL-PATH. Nenhum substitui os outros.

const FIN_PAGINACAO = 'supabase/functions/omie-financeiro/index.ts';

describe('guardrail money-path: canária paginacao_probe (omie-financeiro)', () => {
  const src = read(FIN_PAGINACAO);
  // Bloco INTEIRO da action, até o próximo case/default.
  const PROBE_RE = /case "paginacao_probe":[\s\S]*?\n {6}(?=case |default:)/;

  it('sentinela: leu o arquivo real da edge financeira', () => {
    expect(src).toContain('ListarMovimentos');
    expect(src).toContain('desfechoVarreduraReversa');
  });

  it('CANÁRIA de deploy: paginacao_probe existe, é versionada (contrato) e expõe {canary, ok, casos}', () => {
    expect(
      src,
      'canária paginacao_probe ausente/renomeada — sem prova do COMPORTAMENTO deployado (sobra N1 + rastro do commit, mais fraco)',
    ).toContain('case "paginacao_probe":');
    const m = src.match(PROBE_RE);
    expect(m, 'bloco da action paginacao_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    expect(bloco, 'a probe perdeu o `canary: true` exigido por docs/agent/deploy.md').toMatch(/canary:\s*true/);
    // Version marker: sem ele, um deploy INTEGRALMENTE velho compara velho×velho e mente ok:true.
    expect(bloco, 'a probe perdeu o `contrato` (version marker) — deploy velho voltaria a mentir verde').toMatch(/contrato:\s*"paginacao-guards-v1"/);
    expect(bloco, 'a probe perdeu o contrato {caso, resolved, expected, ok}').toMatch(/caso[\s\S]{0,120}resolved[\s\S]{0,120}expected[\s\S]{0,120}ok:/);
    expect(bloco, 'o `ok` agregado deixou de exigir TODOS os casos').toMatch(/casosProbe\.every\(/);
    // A action tem de ser anunciada no default — é o que discrimina binário velho de action com typo.
    expect(src, '`paginacao_probe` sumiu de acoes_disponiveis: o default deixaria de discriminar bundle velho').toMatch(/acoes_disponiveis:[\s\S]{0,320}"paginacao_probe"/);
  });

  it('CANÁRIA read-only: paginacao_probe é dry-run puro (sem Omie, sem DB) e NÃO abre linha em fin_sync_log', () => {
    const m = src.match(PROBE_RE);
    expect(m, 'bloco da action paginacao_probe não encontrado').toBeTruthy();
    const bloco = removerComentarios(m![0]);
    expect(bloco, 'a probe NÃO pode chamar o Omie — deixaria de ser dry-run determinístico').not.toMatch(/callOmie\(/);
    expect(bloco, 'a probe NÃO pode tocar o DB (.insert/.update/.delete/.upsert/.rpc)').not.toMatch(/\.(insert|update|delete|upsert|rpc)\(/);
    expect(bloco, 'a probe NÃO pode usar o client supabase').not.toMatch(/\bsupabase\b/);
    // ⚠️ O invariante que não é óbvio: `logSync` roda ANTES do switch, e DOIS consumidores de frescor
    // leem fin_sync_log sem filtrar action (`_data_health_compute` do cartão omie_sync_financeiro e
    // `fin_calcular_confiabilidade`, conferidos via psql-ro). Uma probe logada carimbaria "sync
    // financeiro recente" nas 3 empresas sem sincronizar nada — canária que envenena o dado que ela
    // deveria proteger. Sem PROBE_ACTIONS no cálculo do logId, isso volta em silêncio.
    const semCom = removerComentarios(src);
    expect(semCom, 'sumiu PROBE_ACTIONS — a canária voltaria a abrir linha em fin_sync_log').toMatch(/PROBE_ACTIONS\s*=\s*new Set\(\[[^\]]*"paginacao_probe"/);
    expect(
      semCom,
      'REGRESSÃO: o logId da probe não é mais "" — fin_sync_log ganharia um "complete" que fabrica frescor em _data_health_compute/fin_calcular_confiabilidade',
    ).toMatch(/usaLogPorCompany \|\| PROBE_ACTIONS\.has\(action\)[\s\S]{0,80}\?\s*""/);
  });

  it('CANÁRIA cobre os 5 helpers e os casos que se falsificam MUTUAMENTE', () => {
    const m = src.match(PROBE_RE);
    expect(m, 'bloco da action paginacao_probe não encontrado').toBeTruthy();
    const bloco = m![0];
    // Um helper sempre-X tem de reprovar algum caso. Os pares abaixo são o que garante isso.
    for (const helper of ['proximoTotalPaginas(', 'avaliarPagina(', 'desfechoVarreduraReversa(', 'fingerprintPagina(', 'listaOmie<']) {
      expect(bloco, `a probe deixou de exercitar ${helper} — o helper deployado ficaria sem prova`).toContain(helper);
    }
    for (const caso of [
      // veredito de página: sem o par processar/anomalia/fim, um helper constante passaria
      'pagina_com_itens_processar', 'pagina_vazia_ANTES_do_piso_anomalia', 'pagina_vazia_NO_piso_fim', 'pagina_vazia_ALEM_do_piso_fim',
      // piso monotônico: crescer + os três "não encolhe" (ausente/0/menor) + o fail-fast do teto
      'piso_cresce_com_declaracao_maior', 'piso_NAO_encolhe_sem_declaracao', 'piso_NAO_encolhe_com_declaracao_zero',
      'piso_NAO_encolhe_com_declaracao_menor', 'teto_anti_runaway_LANCA',
      // varredura reversa: completa só com sonda vazia E descida inteira
      'reversa_desceu_tudo_e_sonda_VAZIA_completa', 'reversa_sonda_COM_dado_nao_completa_cursor_na_sonda', 'reversa_parou_no_meio_cursor_na_pagina_atual',
      // fingerprint: o furo do `1ºcódigo:count` + determinismo (senão um hash aleatório passaria)
      'fingerprint_NAO_colide_com_1o_codigo_ausente', 'fingerprint_deterministico_mesma_pagina',
      // listaOmie: os dois lados — `[]` de verdade passa, ausente/null LANÇA
      'lista_array_de_verdade_passa', 'lista_vazia_de_verdade_e_fim_legitimo', 'lista_campo_AUSENTE_lanca', 'lista_campo_NULL_lanca',
    ]) {
      expect(bloco, `a probe perdeu o caso ${caso} — a enumeração deixa de falsificar mutuamente`).toContain(caso);
    }
    // O caso negativo do listaOmie só vale se a exceção for CAPTURADA e AFIRMADA (deixar vazar
    // derrubaria a probe inteira em 500 e o founder leria "edge quebrada", não "guard ausente").
    expect(bloco, 'a probe deixou de capturar/afirmar o LANÇA do listaOmie').toMatch(/catch[\s\S]{0,120}lancou:\s*true/);
  });
});

// ── Guard money-path: visit-score-recalc-client não fabrica score de missão sem insumo ──
// `farmer_client_scores.expansion_score`, `.recover_score` e `.revenue_potential` são NULL em
// 6.633/6.633 linhas em produção (medido via psql-ro 2026-07-29; nenhum writer as calcula — ver
// migration 20260727130000_farmer_scores_colunas_orfas_null). O edge duplica inline a lógica de
// src/lib/visit-scoring/missions.ts (Deno não importa de src/): a paridade textual do bloco
// `valorMedido` aqui pega a reversão do deploy do Lovable, e o guard de fonte (item 2) pega a
// reintrodução de `?? 0` nessas 3 colunas ANTES das 4 missões terem a chance de tratar a
// ausência como "não avaliada" em vez de fabricar zero.
const VISIT_SCORE_RECALC = 'supabase/functions/visit-score-recalc-client/index.ts';
const MARGIN_HELPER = 'src/lib/scoring/margin.ts';
const CAMPOS_SEM_WRITER_VISIT_SCORE = ['expansion_score', 'recover_score', 'revenue_potential'];

// Mesmo padrão de src/__tests__/potencial-nao-medido-gate.test.ts: ancorado no NOME da coluna, não
// na forma do fallback (`?? 0` e `|| 0` são a mesma fabricação — uma regex por forma vira corrida
// entre o gate e a criatividade de quem escreve, money-path.md §"O GATE mente...").
function coercoesSemWriterVisitScore(codigo: string): string[] {
  const achados: string[] = [];
  for (const campo of CAMPOS_SEM_WRITER_VISIT_SCORE) {
    for (const m of codigo.matchAll(new RegExp(`${campo}[^;\\n]{0,80}?(\\?\\?|\\|\\|)\\s*0`, 'g'))) {
      achados.push(m[0]);
    }
  }
  return achados;
}

describe('guardrail money-path: visit-score-recalc-client não coage score de missão sem writer', () => {
  const src = read(VISIT_SCORE_RECALC);
  const helper = read(MARGIN_HELPER);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('valorMedido');
    expect(src).toContain('MissionResult');
    expect(helper).toContain('export function valorMedido');
  });

  it('PARIDADE: o bloco valor-medido do edge é IDÊNTICO ao helper de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'valor-medido'),
      'edge divergiu do helper de src/lib/scoring/margin.ts — o Lovable reescreveu valorMedido no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'valor-medido'));
  });

  // Plano v8, D13: a regra "carteira sem pedido abaixo de quem compra" vive em src/ (testada) e é
  // duplicada inline na edge (que é quem GRAVA o score). Divergência = a tela volta a mostrar o
  // importado sem pedido com 90 sem nenhum teste de src/ perceber.
  it('PARIDADE: o bloco carteira-sem-pedido do edge é IDÊNTICO ao de src/lib/visit-scoring/missions.ts', () => {
    const missoes = read('src/lib/visit-scoring/missions.ts');
    const bloco = mirrorBlockNamed(src, 'carteira-sem-pedido');
    expect(bloco, 'sentinela: o bloco tem a regra (não é um par vazio)').toContain('SCORE_CARTEIRA_SEM_PEDIDO = 10');
    expect(bloco, 'edge divergiu de src/lib/visit-scoring/missions.ts (Lovable reescreveu no deploy?)')
      .toBe(mirrorBlockNamed(missoes, 'carteira-sem-pedido'));
    // As 3 missões da edge consultam a regra (sem isto o bloco poderia ficar idêntico e morto).
    const usos = removerComentarios(src).match(/if \(nuncaComprou\(c\)\)/g) ?? [];
    expect(usos.length, 'recuperação, relacionamento e prospecção da edge chamam nuncaComprou').toBe(3);
    expect(removerComentarios(src)).toContain('cadastroRecente(c) ? 20 : 0');
  });

  it('NÃO coage expansion_score/recover_score/revenue_potential a 0 (ausente != zero)', () => {
    const ofensas = coercoesSemWriterVisitScore(removerComentarios(src));
    expect(
      ofensas,
      'Campo sem writer coagido a 0 no cálculo de missão — "ausente != zero".\n' +
        'expansion_score/recover_score/revenue_potential sao NULL em 6.633/6.633 linhas em prod.\n' +
        'Use valorMedido (mirror inline no topo do arquivo):\n  ' +
        ofensas.join('\n  '),
    ).toEqual([]);
  });

  it('o DETECTOR enxerga a coerção quando ela existe (par obrigatório)', () => {
    // Sem este par, "nenhuma ofensa" e "o predicado está quebrado" têm o mesmo output — um
    // regex morto passa sempre (money-path.md §"O DETECTOR mente").
    const formasReais = [
      'expansion_score: Number(scores.expansion_score ?? 0),',
      'recover_score: Number(scores.recover_score ?? 0),',
      'revenue_potential: Number(scores.revenue_potential ?? 0),',
      'const x = (scores.expansion_score as number) || 0;',
    ];
    for (const forma of formasReais) {
      expect(coercoesSemWriterVisitScore(forma).length, `o detector NÃO pegou: ${forma}`).toBeGreaterThan(0);
    }
  });

  it('não acusa o código correto nem o comentário que cita o bug', () => {
    const corretas = [
      'expansion_score: valorMedido(scores.expansion_score),',
      'recover_score: valorMedido(scores.recover_score),',
      'revenue_potential: valorMedido(scores.revenue_potential),',
    ];
    for (const forma of corretas) {
      expect(coercoesSemWriterVisitScore(forma), `falso-VERMELHO em código correto: ${forma}`).toEqual([]);
    }

    const prosa = '  // Com `Number(x ?? 0)` o revenue_potential ?? 0 chegava como 0 para toda a base';
    expect(coercoesSemWriterVisitScore(removerComentarios(prosa))).toEqual([]);
  });
});

// ── Guard money-path: a renormalização de calculate-scores é um módulo TESTÁVEL, não inline ──
// `priority_score` e `health_score` são calculados dentro do laço de `calculate-scores/index.ts`,
// que importa `npm:@supabase/supabase-js` — e `test:edges` roda com `--no-remote`. Enquanto a
// aritmética morou lá, ela era estruturalmente inalcançável por teste de comportamento e só um gate
// de FONTE a vigiava; gate de fonte pega a reintrodução do `|| 0`, não a renormalização feita errado
// (dividir pelo denominador cheio devolve número plausível e sistematicamente baixo). O módulo
// `_shared/score-ponderado.ts` existe para tornar isso testável — se alguém reinlinar a conta, o
// teste de comportamento morre em silêncio, e é isso que este bloco pega.
const SCORE_PONDERADO = 'supabase/functions/_shared/score-ponderado.ts';
const CALCULATE_SCORES = 'supabase/functions/calculate-scores/index.ts';

describe('guardrail money-path: calculate-scores renormaliza via módulo testável', () => {
  const modulo = read(SCORE_PONDERADO);
  const edge = read(CALCULATE_SCORES);

  it('sentinela: leu os arquivos reais (módulo + edge)', () => {
    expect(modulo).toContain('export function mediaPonderadaRenormalizada');
    expect(edge).toContain('calculate-scores');
  });

  it('PARIDADE: o bloco valor-medido do módulo é IDÊNTICO ao helper de src/', () => {
    expect(
      mirrorBlockNamed(modulo, 'valor-medido'),
      'score-ponderado.ts divergiu de src/lib/scoring/margin.ts — o Lovable reescreveu no deploy?',
    ).toBe(mirrorBlockNamed(read(MARGIN_HELPER), 'valor-medido'));
  });

  it('o edge USA o módulo nos DOIS scores (não só o define)', () => {
    expect(edge, 'calculate-scores parou de importar a renormalização compartilhada').toContain(
      '../_shared/score-ponderado.ts',
    );
    // Desde a v1.9 (onda A de Clientes) só o HEALTH é média ponderada — a prioridade é a exposição ao
    // atraso por faixas (_shared/prioridade-valor.ts), sem pesos. O health tem de seguir renormalizando,
    // e a prioridade tem de usar o módulo novo (não voltar a somar componentes inline).
    const chamadas = (edge.match(/mediaPonderadaRenormalizada\s*\(/g) ?? []).length;
    expect(chamadas, 'o health precisa renormalizar').toBeGreaterThanOrEqual(1);
    expect(edge, 'a prioridade precisa usar a regra testável de exposição ao atraso').toMatch(/calcularPrioridade\s*\(/);
    expect(edge, 'o teto do potencial voltou a incluir o não medido').toContain('maximoMedido(');
  });

  it('o zero fabricado não volta pelo arredondamento nem pela chave omitida', () => {
    // `Math.round(null)` é 0, e as três colunas de destino são nullable com DEFAULT 0: omitir a
    // chave faz o Postgres refabricar o mesmo zero. Os dois caminhos precisam do null EXPLÍCITO.
    // v1.9: os quatro *_component do log passaram a NULL literal (a nota nova não é composta por eles);
    // `campo: null,` também é o null EXPLÍCITO que o teste exige.
    for (const campo of ['x_score', 's_score', 'margin_potential_component']) {
      expect(
        new RegExp(`${campo}:\\s*null,|${campo}:[^,\\n]*== null \\? null`).test(edge),
        `${campo} perdeu o null explícito — Math.round(null) grava 0 e o histórico volta a mentir`,
      ).toBe(true);
    }
  });

  it('sem_historico não volta a ganhar prioridade fabricada (67) nem 0 no seed', () => {
    // A regra mora em _shared/prioridade-historico.ts (Deno-testada); o edge tem de USÁ-LA nos dois ramos
    // (run saudável e salesRefreshFatal). Reinlinar devolve o 67 que o churn=100 fabricava.
    expect(edge).toContain('../_shared/prioridade-historico.ts');
    expect(edge).toMatch(/prioridadePorStatus\s*\(/);
    expect(edge).toMatch(/prioridadeNoRefreshFatal\s*\(/);
    expect(edge, 'o seed voltou a gravar priority_score 0').not.toMatch(/priority_score:\s*0\s*,/);
    // O que vai para o UPDATE e para o log é a prioridade GRAVADA (pós-regra), nunca a calculada: trocar
    // uma pela outra no payload restaura o 67 com o helper intacto (achado Codex de código).
    const gravadas = (edge.match(/^\s*priority_score:\s*priorityScore,/gm) ?? []).length;
    expect(gravadas, 'update e log precisam AMBOS gravar priorityScore').toBe(2);
    expect(edge, 'a calculada vazou para um payload').not.toMatch(/priority_score:\s*priorityCalculada/);
    // Ramo fatal: o payload segue mandando o status do run (null quando a RPC de vendas falhou).
    expect(edge).toMatch(/^\s*sales_history_status:\s*statusDoRun,/m);
  });
});

// ── computeAssociationRules: o universo do Apriori é PAGINADO, ORDENADO e FILTRADO ──────
//
// O defeito (medido em prod via psql-ro, 2026-08-20/21): a leitura era UMA chamada só,
// `db.from("order_items").select("sales_order_id, product_id").not("product_id","is",null)`,
// sem paginação, sem `.order()`, sem filtro de status, e com o `error` DESCARTADO na
// desestruturação. O cap silencioso de 1.000 do PostgREST entregava 479 dos 30.259 pedidos —
// e o `sample_size` das 24 regras vigentes era 479 em TODAS, o que prova que o universo de
// PRODUÇÃO era a fatia. Uma réplica SQL do algoritmo rodada sobre `LIMIT 1000` reproduziu as
// 24 regras EXATAMENTE (mesmos pares, mesmo lift até 6 casas).
//
// Por que TEXTUAL e por que AQUI: a edge é Deno, fora do typecheck e do vitest; `test:edges`
// não enxerga a FORMA da query e `edges:typecheck` não roda a leitura. Este é o único dos
// três gates de edge que pega a regressão — inclusive uma reescrita do Lovable no deploy.
const ASSOC_INICIO = 'async function computeAssociationRules(';

function blocoAssoc(s: string): string {
  const i = s.indexOf(ASSOC_INICIO);
  if (i < 0) throw new Error('computeAssociationRules não encontrada (âncora quebrada)');
  const resto = s.slice(i);
  const fim = resto.search(/\n\/\/ ======== /);
  return fim < 0 ? resto : resto.slice(0, fim);
}

// A QUERY MUDOU DE ARQUIVO (keyset + pedido pai embedado). Ela saiu do `index.ts` para
// `_shared/itens-com-pedido.ts` pelo motivo do `recommend-leituras.ts`: a edge importa
// `npm:@supabase/supabase-js@2` e nunca roda sob `--no-remote`, então nada dela era
// EXECUTÁVEL. Hoje existem DUAS provas de comportamento, e elas cobrem metades diferentes:
// `itens-com-pedido_test.ts` (Deno) prova o lado do CLIENTE — uma única ida ao banco, o parâmetro
// certo, fail-closed no envelope —, e `db/test-snapshot-universo-itens.sh` (PG17) prova o lado do
// BANCO, com escrita concorrente real e falsificação. Estes gates textuais continuam necessários
// pelo que nenhuma das duas cobre: o double não é o PostgREST e o PG17 não vê o TypeScript, então
// quem garante que o loader não VOLTOU a paginar — e que a denylist que ele manda vem do espelho
// canônico — é a forma.
const ASSOC_LOADER = 'supabase/functions/_shared/itens-com-pedido.ts';

// Recorta a fatia APRIORI do loader. Antes a âncora era `const COLUNAS_APRIORI` (a string do
// `.select()`); com a paginação removida, a única âncora que resta é a própria função.
//
// ⚠️ O recorte continua sendo por BLOCO e não pelo arquivo, pelo mesmo furo pego na falsificação
// da entrega anterior: o loader tem DUAS leituras que se PARECEM (as duas chamam uma RPC-snapshot,
// as duas validam o mesmo envelope), então medir o arquivo inteiro deixa uma satisfazer o assert
// da outra. É o §"o DETECTOR mente" na forma mais barata de acontecer. (As exceções deliberadas
// são os asserts de AUSÊNCIA — `.range(`, `.from(`, `fetchAll` —, medidos no arquivo TODO: nenhuma
// das duas leituras pode paginar, e ali um falso positivo do vizinho é o desfecho que se quer.)
function blocoApriori(fonte: string): string {
  const i = fonte.indexOf('export async function carregarItensApriori(');
  if (i < 0) throw new Error('carregarItensApriori não encontrada no loader (âncora quebrada)');
  const resto = fonte.slice(i);
  const fim = resto.slice(1).search(/\nexport (async function|interface|const) /);
  return fim < 0 ? resto : resto.slice(0, fim + 1);
}

describe('guardrail money-path: Apriori lê o universo INTEIRO de cestas, num único instante', () => {
  it('a leitura delega ao loader compartilhado — nunca uma chamada single-shot', () => {
    const bloco = removerComentarios(blocoAssoc(read(ANALYTICS)));

    expect(bloco, 'âncora quebrada: bloco vazio').not.toBe('');
    expect(
      /const items = await carregarItensApriori\(/.test(bloco),
      'a leitura de order_items parou de delegar ao loader — o cap de 1.000 volta em silêncio',
    ).toBe(true);
    // O defeito original tinha ESTA forma. Assert negativo sobre a fonte SEM comentários:
    // a prosa acima cita o código proibido de propósito (§"O ALVO mente").
    expect(
      /const\s*\{\s*data:\s*items\s*\}\s*=\s*await/.test(bloco),
      'voltou a desestruturar só `data` — o error da leitura vira "0 regras, preservadas"',
    ).toBe(false);
    // Paginar à mão AQUI é a reintrodução por fora do loader — o padrão que custou ~20 PRs.
    expect(
      bloco.includes('.range('),
      'voltou a paginar por offset dentro da edge — o loader existe justamente para isso não voltar',
    ).toBe(false);
  });

  it('NÃO pagina: a leitura é uma RPC-snapshot, e é a ausência de páginas que fecha a cesta rasgada', () => {
    const arquivo = removerComentarios(read(ASSOC_LOADER));
    const loader = blocoApriori(arquivo);

    // Os três são asserts de AUSÊNCIA sobre o arquivo TODO, e cada um tapa uma porta distinta de
    // volta ao defeito. A cesta rasgava porque a leitura atravessava VÁRIAS transações: irmãos do
    // mesmo pedido caem em páginas diferentes, e o pai que muda de estado no meio elimina uns e
    // deixa outros. Qualquer forma de multi-ida reabre isso — não só `.range()`.
    expect(
      arquivo.includes('.range('),
      'o loader voltou ao offset — multi-ida, e a cesta volta a rasgar entre as idas',
    ).toBe(false);
    expect(
      /fetchAll(Keyset)?</.test(arquivo),
      'o loader voltou a paginar — keyset conserta o deslocamento, mas NÃO a consistência do pedido',
    ).toBe(false);
    expect(
      /\bdb\.from\(/.test(arquivo),
      'o loader voltou a ler tabela direto — a leitura tem de passar pela RPC-snapshot',
    ).toBe(false);
    // E o assert POSITIVO correspondente: pinar só a ausência deixaria passar um loader que não
    // lê nada. É o §9 — "quando o que defende é a CHAMADA, pine a chamada".
    // A FORMA mudou em 2026-09-08 e o pin acompanhou: era `lerSnapshot(db, "apriori_…", …)`, um
    // helper que recebia o nome por parâmetro. O nome saiu do parâmetro e voltou para o `.rpc(`
    // porque o pré-flight de RPCs (`scripts/lib/edge-rpcs.ts`) é estático e só enxerga o literal
    // colado na chamada — com o helper, a dependência de banco ficava invisível para ele, e o gate
    // de deploy recusava liberar a edge por não conseguir MEDIR a cobertura. O invariante aqui é o
    // mesmo de antes (a leitura passa pela RPC-snapshot); o literal INLINE é o que o torna também
    // verificável de fora.
    expect(
      /\bdb\.rpc(<[^>]*>)?\(\s*"apriori_universo_snapshot"/.test(loader),
      'a leitura do Apriori parou de chamar a RPC-snapshot pelo nome LITERAL — se virou variável ou helper, o pré-flight deixa de ver a dependência e o gate de deploy trava',
    ).toBe(true);
  });

  it('o envelope da RPC é CONFERIDO — `total` do banco contra o array que chegou', () => {
    const arquivo = removerComentarios(read(ASSOC_LOADER));

    // Sem paginação não há mais o guard de página curta, e o cap de 1.000 do PostgREST vale
    // também para `.rpc()`. O que substitui aquela defesa é a conferência do envelope: o banco
    // diz quantos itens produziu, e o cliente compara com o que chegou. Um loader que ignore
    // `total` volta a poder seguir com um pedaço achando que é o todo.
    expect(
      /total !== envelope\.itens\.length/.test(arquivo),
      'sumiu a conferência de `total` contra o array — a truncagem no transporte volta a ser silenciosa',
    ).toBe(true);
    expect(
      /SNAPSHOT_TRUNCADO/.test(arquivo),
      'a truncagem perdeu o código próprio — vira "falhou", que manda o operador caçar a coisa errada',
    ).toBe(true);
  });

  it('manda a denylist da autoridade para a RPC (nunca uma literal local)', () => {
    const loader = blocoApriori(removerComentarios(read(ASSOC_LOADER)));

    // ⚠️ Pinar só o NOME da constante é guard frouxo (achado do challenge Codex xhigh): daria para
    // deixá-la num uso decorativo e mandar outra coisa para o banco. Quando o que defende é a
    // CHAMADA, pine a chamada — aqui, a constante DENTRO do argumento nomeado da RPC. O filtro em
    // si mudou de lugar: ele agora é aplicado no SQL da função, que ainda por cima REJEITA uma
    // denylist divergente da canônica dela.
    expect(
      /p_status_nao_venda:\s*STATUS_NAO_VENDA\b/.test(loader),
      'a denylist deixou de ir para a RPC vinda do espelho canônico',
    ).toBe(true);
  });

  it('o loader IMPORTA o espelho da denylist (não redeclara uma cópia local)', () => {
    const loader = removerComentarios(read(ASSOC_LOADER));

    expect(
      /import\s*\{[^}]*STATUS_NAO_VENDA[^}]*\}\s*from\s*"\.\/universo-pedidos\.ts"/.test(loader),
      'a constante deixou de vir de _shared/universo-pedidos.ts',
    ).toBe(true);
    expect(
      /const\s+STATUS_NAO_VENDA/.test(loader),
      'o loader redeclarou a denylist localmente — vira a 4ª cópia, que é o defeito que este PR fechou',
    ).toBe(false);
  });
});

// ── PARIDADE do espelho da denylist: src × edge (pega reversão do Lovable no deploy) ──────
// O edge não importa de `src/` (Deno + suíte com `--no-remote`), então a constante é copiada.
// Cópia sem guard textual É a divergência esperando acontecer — foi assim que
// `mapas-paginados.ts` ficou com 3 dos 4 status. Ver money-path.md § "Helper espelhado".
const UNIVERSO_SRC = 'src/lib/farmer/universo-pedidos.ts';
const UNIVERSO_EDGE = 'supabase/functions/_shared/universo-pedidos.ts';

// Compara a LISTA PARSEADA, não um bloco textual normalizado.
//
// O padrão MIRROR do resto deste arquivo exige marcadores-comentário nos DOIS lados. Aqui isso
// custaria caro no lado `src/`: `universo-pedidos.ts` é 90% prosa por desenho (é o documento da
// autoridade, com o histórico de medição inteiro), e 7 linhas de código em 69. Cinco linhas de
// marcador+explicação derrubaram a fração preservada de 0,101 para 0,095 e reprovaram a
// sentinela de `limpeza-fonte` — um falso positivo da PREMISSA dela (ela existe para pegar
// stripper que engole código, não densidade de comentário), mas resolver enfraquecendo o
// detector seria pior que o problema.
//
// Extrair a lista é, além de mais barato, um guard MAIS FORTE: pina os VALORES em vez da
// formatação. Reordenar, reindentar ou trocar aspas não reprova; ACRESCENTAR ou REMOVER um
// status reprova — que é exatamente a divergência que este gate existe para pegar (a 3ª cópia
// em `mapas-paginados.ts` tinha três dos quatro).
function listaDeStatus(fonte: string): string[] {
  const m = fonte.match(/STATUS_NAO_VENDA:\s*readonly string\[\]\s*=\s*\[([\s\S]*?)\]/);
  if (!m) throw new Error('não achei o literal de STATUS_NAO_VENDA (âncora quebrada)');
  return [...m[1].matchAll(/'([^']+)'/g)].map((x) => x[1]).sort();
}

describe('guardrail money-path: denylist do universo de pedidos não divergiu entre src e edge', () => {
  it('a lista de status é a mesma dos dois lados', () => {
    expect(
      listaDeStatus(read(UNIVERSO_EDGE)),
      'o espelho do edge divergiu da autoridade em src/',
    ).toEqual(listaDeStatus(read(UNIVERSO_SRC)));
  });

  it('os quatro status estão lá — e a lista não encolheu para os três da cópia antiga', () => {
    expect(listaDeStatus(read(UNIVERSO_EDGE))).toEqual([
      'cancelado',
      'orcamento',
      'pendente',
      'rascunho',
    ]);
  });

  it('a expressão do valor PostgREST é a mesma nos dois — a forma com aspas é a que roda em prod', () => {
    const expr = /STATUS_NAO_VENDA_POSTGREST\s*=\s*`\("\$\{STATUS_NAO_VENDA\.join\('","'\)\}"\)`/;
    expect(expr.test(read(UNIVERSO_SRC)), 'a autoridade mudou a forma do valor').toBe(true);
    expect(expr.test(read(UNIVERSO_EDGE)), 'o espelho do edge mudou a forma do valor').toBe(true);
  });

  it('nenhuma edge cita a denylist como literal solta (era a 3ª cópia divergente)', () => {
    const mapas = removerComentarios(read('supabase/functions/_shared/mapas-paginados.ts'));
    expect(
      mapas.includes('(cancelado,rascunho,pendente)'),
      'a literal divergente voltou a mapas-paginados.ts — ela citava 3 dos 4 status',
    ).toBe(false);
    expect(mapas.includes('STATUS_NAO_VENDA_POSTGREST')).toBe(true);
  });
});


// ── Guardrail money-path: amostra e denominador do `sim_score` do motor de recomendação ──
// Por que TEXTUAL e não Deno: `recommend/index.ts` importa `npm:@supabase/supabase-js@2` e
// NUNCA roda sob `--no-remote`, então o consumo do denominador não é executável na suíte de
// edge. O contrato (denominador, `truncado`, whitelist) é provado lá, em
// `supabase/functions/_shared/recommend-leituras_test.ts`; o que se prova AQUI é que o
// consumidor de fato usa o campo certo — e que a whitelist do edge não sai de sincronia com a
// união de `SalesHistoryStatus`, que é a fonte da verdade e mora em `src/`.
describe('guardrail money-path: denominador e amostra do sim_score (recommend)', () => {
  const LEITURAS = 'supabase/functions/_shared/recommend-leituras.ts';
  const CONSUMIDOR = 'supabase/functions/recommend/index.ts';
  const FONTE_STATUS = 'src/lib/scoring/salesHistoryStatus.ts';
  // A whitelist e a agregação migraram para o SQL: o gate precisa vigiar os DOIS lados do
  // espelho, senão a migration pode divergir do edge sem ninguém ver (o CI não executa SQL).
  const MIGRATION = 'supabase/migrations/20260822000358_recommend_cluster_agregado.sql';
  const migration = read(MIGRATION);
  const leituras = read(LEITURAS);
  const consumidor = read(CONSUMIDOR);
  const fonteStatus = read(FONTE_STATUS);

  it('sentinela: leu os três arquivos reais', () => {
    expect(leituras).toContain('carregarCluster');
    expect(consumidor).toContain('clusterSize');
    expect(fonteStatus).toContain('SalesHistoryStatus');
  });

  it('DENOMINADOR: `clusterSize` sai de `observados` — população conta quem NÃO é mensurável', () => {
    // Medido em prod 2026-08-22: dos 780 elegíveis de `critico`, 146 têm compra e pedido válido
    // e são eliminados SÓ por `omie_products.ativo`. Contá-los como "não comprou" é o
    // `Number(null)===0` mudado do numerador para o denominador. Detalhe e contra-medição (eles
    // são leves: mediana 2 linhas) em `docs/historico/recommend-teto-linhas-cluster.md`.
    const limpo = removerComentarios(consumidor);
    expect(limpo, 'clusterSize deixou de sair de `observados` — volta a contar quem não é mensurável')
      .toMatch(/clusterSize\s*=\s*Math\.max\(\s*observados\s*\?\?\s*0\s*,\s*1\s*\)/);
    expect(limpo, 'REGRESSÃO: clusterSize voltou à população elegível (o zero fabricado no denominador)')
      .not.toMatch(/clusterSize\s*=\s*Math\.max\(\s*denominador\s*,/);
    expect(limpo, 'REGRESSÃO: clusterSize voltou a contar uma amostra local')
      .not.toMatch(/clusterSize\s*=\s*Math\.max\(\s*(clusterUserIds|usuariosAmostrados)\.length/);
  });

  it('o teto de 1.000 LINHAS de compra não voltou: a agregação não é feita no edge', () => {
    // O defeito consertado: agregar no TypeScript obriga a LER linhas, e ler linhas obriga a um
    // teto — que zerava 5 clientes em `atencao` e 2 em `estavel` (medido em prod 2026-08-21).
    const limpo = removerComentarios(leituras);
    expect(limpo, 'a agregação do cluster tem de vir da RPC, não de um .limit() local')
      .toMatch(/db\.rpc<[^>]*>\(\s*["']recommend_cluster_agregado["']/);
    expect(limpo, 'carregarCluster voltou a ler order_items — o teto de linhas volta atrás disso')
      .not.toMatch(/TETO_CLUSTER_COMPRAS/);
  });

  it('TRUNCADO: o consumidor DESLIGA o componente em vez de tratar ausência como zero', () => {
    const limpo = removerComentarios(consumidor);
    expect(limpo, 'sumiu o ramo de indisponibilidade — o disjuntor vira cap silencioso de novo')
      .toMatch(/simIndisponivel\s*=\s*truncado\s*\|\|\s*clientesPorProduto\s*===\s*null/);
    expect(limpo, '`sim` voltou a ser number puro: ausência de medição vira 0 e fabrica "ninguém compra"')
      .toMatch(/const\s+sim:\s*number\s*\|\s*null\s*=\s*simIndisponivel\s*\?\s*null/);
    // Sem a renormalização, o peso do componente ausente ficaria distribuído por acidente.
    expect(limpo, 'a renormalização dos pesos sumiu — o score muda de escala em silêncio')
      .toMatch(/const\s+fator\s*=\s*simIndisponivel/);
  });

  it('PARIDADE edge↔migration: a whitelist do SQL é a MESMA do TypeScript', () => {
    // Os dois lados são espelho: o edge nomeia a constante, o SQL repete os literais. Se um
    // mudar sozinho, o cluster medido deixa de ser o cluster filtrado — e nada falha, só o
    // número fica errado.
    const doEdge = [...(removerComentarios(leituras)
      .match(/CLUSTER_STATUS_COM_HISTORICO\s*=\s*\[([^\]]*)\]/)?.[1] ?? '')
      .matchAll(/["']([^"']+)["']/g)].map((x) => x[1]).sort();
    const mSql = migration.match(/sales_history_status\s+IN\s*\(([^)]*)\)/i);
    expect(mSql, 'não achei a whitelist na migration — ela é metade do espelho').not.toBeNull();
    const doSql = [...mSql![1].matchAll(/'([^']+)'/g)].map((x) => x[1]).sort();
    expect(doEdge.length, 'o parse do edge veio vazio — o gate ficaria verde por cegueira')
      .toBeGreaterThan(0);
    expect(doSql, 'a whitelist da migration divergiu da do edge').toEqual(doEdge);
  });

  it('a migration NÃO exclui por negação (NULL-blind vale em SQL também)', () => {
    expect(migration, 'trocaram a whitelist por negação — NULL sai por efeito colateral invisível')
      .not.toMatch(/sales_history_status\s*(<>|!=|NOT\s+IN)/i);
  });

  it('a migration DEDUPLICA (cliente,produto) — sem isso o numerador conta recompra', () => {
    expect(migration, 'sumiu o DISTINCT: comprador que recompra passa a valer por vários clientes')
      .toMatch(/SELECT\s+DISTINCT\s+i\.customer_user_id,\s*i\.product_id/);
  });

  it('PARIDADE: a whitelist do edge é exatamente a união `SalesHistoryStatus` menos `sem_historico`', () => {
    const mWhitelist = removerComentarios(leituras).match(
      /CLUSTER_STATUS_COM_HISTORICO\s*=\s*\[([^\]]*)\]/,
    );
    expect(mWhitelist, 'não achei a constante CLUSTER_STATUS_COM_HISTORICO no edge').not.toBeNull();
    const doEdge = [...mWhitelist![1].matchAll(/["']([^"']+)["']/g)].map((x) => x[1]).sort();

    const mUniao = removerComentarios(fonteStatus).match(
      /export\s+type\s+SalesHistoryStatus\s*=([^;]+);/,
    );
    expect(mUniao, 'não achei a união SalesHistoryStatus na fonte da verdade').not.toBeNull();
    const daFonte = [...mUniao![1].matchAll(/["']([^"']+)["']/g)]
      .map((x) => x[1])
      .filter((v) => v !== 'sem_historico')
      .sort();

    expect(daFonte.length, 'a união da fonte ficou vazia — o parse quebrou').toBeGreaterThan(0);
    expect(
      doEdge,
      'a whitelist do edge divergiu de SalesHistoryStatus: um status novo entra ou some da amostra em silêncio',
    ).toEqual(daFonte);
  });
});

// ════════════════════════════════════════════════════════════════════════════════════════════════
// VERSIONAMENTO DAS 3 CANÁRIAS QUE NASCERAM SEM MARCADOR DE CONTRATO
// ════════════════════════════════════════════════════════════════════════════════════════════════
// A ⚠️ #2 de docs/agent/deploy.md §Canárias ("mente verde"): um deploy INTEGRALMENTE VELHO carrega a
// canária de uma fatia anterior — com o `expected` VELHO junto — e compara velho×velho. Responde
// `canary:true, ok:true` e passa como aprovado, sem discriminar reversão de fatia. O `ok` sozinho
// separa "a função respondeu" de nada; o `contrato` é o que separa "respondeu" de "é a versão que eu
// deployei". Enquanto houve `contrato = —` na tabela do deploy.md, a dívida ficou aberta
// (docs/historico/deploy-no-op-por-desenho.md, lição 2: "canária não-versionada é meia-canária").
//
// O marcador NOMEIA a fatia que a canária verifica HOJE — não `v1.0-sensor-inicial`, que só é
// honesto quando o sensor nasce na mesma fatia. Estas três canárias são PRÉ-EXISTENTES: o marcador
// nomeia o contrato que cada uma já verificava, e o BUMP passa a ser obrigatório a cada fatia que
// mude esse contrato (senão a próxima reversão volta a passar despercebida).
//
// Cada gate abaixo amarra as DUAS pontas — produtor (a edge emite o marcador) e consumidor (a linha
// da tabela do deploy.md fixa o valor esperado). Sem a segunda, o produtor emite e o verificador
// segue aceitando `ok` sozinho: foi exatamente o que o Codex R7 bloqueou no carteira-rebuild.

const DEPLOY_DOC = 'docs/agent/deploy.md';

// Matcher ANCORADO na LINHA da tabela: `| \`<edge>\` | <rota> | \`<contrato>\` | …`. Um `toContain`
// solto aceitaria o valor em qualquer trecho do doc — inclusive na prosa que explica a armadilha.
const linhaDaTabela = (edge: string, contrato: string) =>
  new RegExp(`\\|\\s*\`${edge}\`\\s*\\|[^|]*\\|\\s*\`${contrato}\`\\s*\\|`);

describe('canária VERSIONADA: analyze-unified-order (a IA não precifica)', () => {
  const src = read(ANALYZE);
  const saida = read(SAIDA_IA);
  const deployDoc = read(DEPLOY_DOC);
  const CONTRATO = 'ia-nao-precifica-v4';

  it('a canária emite o VERSION MARKER `contrato` LITERAL no fonte da edge — e CONSOME a medição de saida-ia.ts', () => {
    // LITERAL e no index.ts: é por ele que o `canaria-contrato-bump-gate` localiza a canária. Numa
    // constante importada ela some do gate (o vermelho do CI do #2700 que pegou isso).
    expect(
      src,
      'sumiu o marcador `contrato` literal da canária de preço — o gate de bump fica cego e um deploy velho responderia a canária velha',
    ).toMatch(/contrato: ['"]ia-nao-precifica-v4['"]/);
    expect(removerComentarios(saida), 'a medição não pode carregar o contrato (ele é do envelope, no index.ts)').not.toMatch(/\bcontrato\s*:/);
    expect(removerComentarios(src), 'o ramo da canária não espalha a medição de canariaSemPreco()').toMatch(
      /decisaoCanaria\.tipo === ['"]sonda['"][\s\S]{0,600}\.\.\.canariaSemPreco\(\)/,
    );
  });

  it('o CONSUMIDOR (card de Governança, código do FRONT) exige o MESMO contrato que a edge emite', () => {
    // Sem esta ponta o card seguiria exigindo o contrato velho: vermelho para a edge nova e — pior — verde
    // para a edge que ainda precifica. A troca só discrimina com o Publish E o deploy (deploy.md §Canárias).
    const card = read('src/lib/governanca/canaria-preco.ts');
    expect(card).toMatch(/const CONTRATO_ESPERADO = ['"]ia-nao-precifica-v4['"]/);
  });

  it('a LINHA da tabela do deploy.md fixa o MESMO marcador (senão o verificador não sabe o que exigir)', () => {
    expect(
      deployDoc,
      'a linha do `analyze-unified-order` na tabela de canárias não fixa `ia-nao-precifica-v4` — o founder leria `—` e aceitaria `ok` sozinho',
    ).toMatch(linhaDaTabela('analyze-unified-order', CONTRATO));
  });

  it('o marcador NOMEIA o que a canária atesta — nada de `v1.0-sensor-inicial` genérico', () => {
    // Regra 1 de deploy.md: `v1.0-sensor-inicial` só é honesto quando o sensor NASCE ali. Esta canária
    // existe desde o #1089 e mudou de OBJETO (o merge saiu da edge): o marcador nomeia o novo.
    expect(CONTRATO).not.toMatch(/sensor-inicial/);
    expect(CONTRATO, 'marcador genérico não discrimina fatia').toMatch(/precifica|preco/);
  });

  it('decide a canária pelo classificador ROBUSTO — `canary === true` cru manda a string do SQL Editor pro LLM', () => {
    const limpo = removerComentarios(src);
    expect(
      limpo,
      'a canária voltou a decidir por `canary === true` cru: `jsonb_build_object(\'canary\', true)` vira a STRING "true" com facilidade e cairia no FLUXO REAL (análise de pedido com LLM), cuja resposta é indistinguível de "bundle velho"',
    ).not.toMatch(/canary === true/);
    expect(
      limpo,
      'a canária não usa classificarFlag — sem ele o valor não reconhecido executa em vez de recusar',
    ).toMatch(/classificarFlag\(\s*body\s*,\s*['"]canary['"]\s*\)/);
  });

  it('valor AMBÍGUO recusa com 400 em vez de gastar LLM', () => {
    const limpo = removerComentarios(src);
    expect(
      limpo,
      'o ramo ambíguo da canária não recusa com 400 — valor não reconhecido cairia no fluxo real caro',
    ).toMatch(/ambiguo[\s\S]{0,400}status:\s*400/);
  });

  it('a canária continua PURA (não toca LLM/Omie/DB) — é o que a torna barata de sondar', () => {
    // Âncora no `decisaoCanaria`: o 1º `tipo === "sonda"` do arquivo é a SONDA DE VERSÃO (antes do gate
    // de staff), e até 2026-09-30 este teste casava ELA — a canária nunca foi de fato inspecionada aqui.
    const bloco = removerComentarios(src).match(/decisaoCanaria\.tipo === ['"]sonda['"][\s\S]*?\n {4}\}/)?.[0] ?? '';
    expect(bloco, 'âncora: não achei o bloco da canária').not.toBe('');
    expect(bloco, 'âncora casou outro bloco: o da canária serializa canariaSemPreco()').toContain('canariaSemPreco()');
    expect(bloco, 'canária faz I/O (Omie/DB) — deixaria de ser dry-run barato').not.toMatch(/\bfetch\(|\bsupabase\./);
    expect(bloco, 'canária faz escrita no DB — deve ser dry-run puro').not.toMatch(/\.(upsert|insert|update|delete)\(/);
    expect(bloco, 'canária chama a Anthropic — deixaria de ser barata e gastaria token').not.toMatch(/anthropic|messages\.create/i);
  });
});

describe('canária VERSIONADA: omie-vendas-sync (identidade fail-closed)', () => {
  const src = read(VENDAS);
  const deployDoc = read(DEPLOY_DOC);
  // Bumpado ao a canária ganhar a assinatura comportamental do #1888 (PR-2/A2). O marcador
  // anterior nasceu no #1922, DEPOIS do #1888, então já provava aquela fatia por transitividade
  // — mas responderia idêntico antes e depois da prova COMPORTAMENTAL, que é a única a
  // sobreviver a um deploy em que o Lovable reinterpreta o código (#1272, #1445→#1478).
  const CONTRATO = 'identidade-a2-client-to-user-v6';
  // Sobre a fonte SEM comentários: a prosa que EXPLICA o campo cita o campo (`// \`canary: true\`
  // acompanha o probe_no_ar...`), então um assert POSITIVO sobre o texto cru passa lendo o
  // comentário e sobrevive à remoção do código. Falsificação S3 pegou exatamente isso.
  const bloco = removerComentarios(src).match(/case "identidade_probe":[\s\S]*?\n {6}case /)?.[0] ?? '';

  it('sentinela: o bloco da canária existe', () => {
    expect(bloco, 'sumiu a action identidade_probe — sem ela não há prova do DEPLOY, só da fonte').not.toBe('');
  });

  it('a canária emite o VERSION MARKER `contrato`', () => {
    expect(
      bloco,
      'sumiu o marcador `contrato` do identidade_probe — a canária responderia igual num bundle de hoje e num de três fatias atrás',
    ).toMatch(new RegExp(`contrato: ['"]${CONTRATO}['"]`));
  });

  it('emite TAMBÉM `canary: true` — a receita SQL do deploy.md lê esse campo', () => {
    // A probe nasceu respondendo só `probe_no_ar`. A receita documentada faz
    // `content::jsonb->'canary'` e leria NULL: o verificador não conseguiria aplicar o predicado
    // dos cinco campos sem uma variante por edge. `probe_no_ar` FICA (o gate acima o exige).
    expect(bloco, 'a canária não expõe `canary: true` — a receita SQL do deploy.md leria NULL').toMatch(/canary: true/);
    expect(bloco, 'sumiu `probe_no_ar` — o campo histórico da probe').toContain('probe_no_ar');
  });

  it('a LINHA da tabela do deploy.md fixa o MESMO marcador', () => {
    expect(
      deployDoc,
      `a linha do \`omie-vendas-sync\` na tabela de canárias não fixa \`${CONTRATO}\``,
    ).toMatch(linhaDaTabela('omie-vendas-sync', CONTRATO));
  });

  it('o marcador NOMEIA a fatia que a canária verifica hoje', () => {
    expect(CONTRATO).not.toMatch(/sensor-inicial/);
    expect(CONTRATO, 'marcador genérico não discrimina fatia').toMatch(/identidade/);
  });

  it('a canária ecoa TAMBÉM o `versao` da sonda — o discriminador de BUNDLE', () => {
    // Os dois marcadores têm trabalhos diferentes e nenhum cobre o outro: o `contrato` acima nomeia
    // a FATIA que a fixture verifica e pode ficar parado de forma legítima; o `versao` diz qual
    // BUNDLE respondeu e é gateado pelo `sonda:bump`, então não depende de alguém lembrar.
    // Sem este eco, verificar a canária exigiria uma segunda chamada (a rota `probe`) para saber
    // se o bundle que respondeu é o que se deployou — que é o buraco desta edge até 2026-08-25.
    expect(
      bloco,
      'sumiu o eco `versao: VERSAO` do identidade_probe — a canária volta a não discriminar bundle',
    ).toMatch(/versao: VERSAO/);
  });

  it('a sonda da edge existe e é servida pelo `versao.ts` dela', () => {
    // O eco acima só vale se `VERSAO` vier do módulo da sonda — um literal local responderia a
    // mesma string sem entrar no `sonda:bump` nem no mapa de fingerprints.
    expect(
      removerComentarios(src),
      'o `VERSAO` do eco não vem de `./versao.ts` — sem isso ele não é gateado por nada',
    ).toMatch(/import \{[^}]*\bVERSAO\b[^}]*\} from ['"]\.\/versao\.ts['"]/);
  });

  it('a fixture DISCRIMINA: o caso de divergência advisory×derivado está na tabela-verdade', () => {
    // É o coração do P0-B. Sob a forma ANTIGA (advisory sobrescrevia o derivado) este caso responde
    // {ok:true, codigo_cliente:999} em vez de {ok:false, reason:'divergence'} → canária VERMELHA.
    // Sem este caso a probe só provaria que a função responde.
    expect(bloco, 'sumiu o caso divergencia_supplied — a canária pararia de discriminar o override').toContain('divergencia_supplied');
    expect(bloco).toMatch(/reason: ['"]divergence['"]/);
  });
});

describe('canária VERSIONADA: omie-analytics-sync (doc ambíguo não vira vínculo)', () => {
  const src = read(ANALYTICS);
  const deployDoc = read(DEPLOY_DOC);
  const CONTRATO = 'doc-ambiguo-mutilacao-nao-e-ambiguidade-v3';
  // Idem vendas-sync: medir o CÓDIGO, não a prosa que o descreve.
  const bloco = removerComentarios(src).match(/case "doc_ambiguo_probe":[\s\S]*?\n {6}(?=case |default:)/)?.[0] ?? '';

  it('sentinela: o bloco da canária existe', () => {
    expect(bloco, 'sumiu a action doc_ambiguo_probe — sem ela não há prova do DEPLOY, só da fonte').not.toBe('');
  });

  it('a canária emite o VERSION MARKER `contrato`', () => {
    expect(
      bloco,
      'sumiu o marcador `contrato` do doc_ambiguo_probe — foi a canária citada em docs/historico/deploy-no-op-por-desenho.md como "tinha canária, mas NÃO-VERSIONADA"',
    ).toMatch(/contrato: ['"]doc-ambiguo-mutilacao-nao-e-ambiguidade-v3['"]/);
  });

  it('emite TAMBÉM `canary: true`, sem perder `probe_no_ar`', () => {
    expect(bloco, 'a canária não expõe `canary: true` — a receita SQL do deploy.md leria NULL').toMatch(/canary: true/);
    expect(bloco, 'sumiu `probe_no_ar` — o campo histórico da probe').toContain('probe_no_ar');
  });

  it('a LINHA da tabela do deploy.md fixa o MESMO marcador', () => {
    expect(
      deployDoc,
      'a linha do `omie-analytics-sync` na tabela de canárias não fixa `doc-ambiguo-mutilacao-nao-e-ambiguidade-v3`',
    ).toMatch(linhaDaTabela('omie-analytics-sync', CONTRATO));
  });

  it('o marcador NOMEIA a fatia que a canária verifica hoje', () => {
    expect(CONTRATO).not.toMatch(/sensor-inicial/);
    expect(CONTRATO, 'marcador genérico não discrimina fatia').toMatch(/ambiguo/);
  });

  it('o deploy.md avisa que esta resposta vem EMBRULHADA em `data` (senão a receita lê NULL)', () => {
    // Esta edge responde `{success:true, data:{...}}`; as outras respondem no topo. Uma receita que
    // só faz `content::jsonb->'canary'` devolve NULL aqui — e NULL lido como "sem canária" é a
    // ausência de dado sendo lida como veredito.
    expect(
      deployDoc,
      'a receita SQL do guia não desce no envelope `data` — leria NULL nesta edge e o verificador concluiria "não tem canária"',
    ).toMatch(/COALESCE\(content::jsonb->'data',\s*content::jsonb\)/);
    expect(
      deployDoc,
      'a linha da tabela não avisa que esta resposta vem embrulhada em `data`',
    ).toMatch(/`omie-analytics-sync`[^|]*\|[^|]*embrulhada em `data`/);
  });

  it('a fixture DISCRIMINA: o caso de 2 códigos distintos no mesmo doc está na tabela-verdade', () => {
    // Sob um helper sempre-∅ (a regressão que o Lovable já causou em #1272/#1273) este caso responde
    // [] em vez de ["111"] → canária VERMELHA. É o caso que o run normal NUNCA exercita, porque não
    // há duplicata-CNPJ real em prod: some sem deixar rastro no dado.
    expect(bloco, 'sumiu o caso doc_2_codigos_distintos — a canária pararia de discriminar o helper sempre-∅').toContain('doc_2_codigos_distintos');
  });
});

// ── P1-c: colisão onConflict(user_id,account) × UNIQUE(omie_codigo_cliente,account) ────────────────
// O writer document-first gravava a proof com um ON CONFLICT que não enxerga a 2ª unicidade: um código
// que muda de dono levantava 23505, e o `throw` derrubava o chunk de 500 e o run inteiro. A correção NÃO
// é aplicar a transferência — parecer Codex (gpt-5.6-sol xhigh, 2026-08-24): o documento prova o
// PAREAMENTO ATUAL, não a AUTORIZAÇÃO da transferência; migração legítima e captura de vínculo por edição
// do CNPJ no Omie são observacionalmente IDÊNTICAS. Transferir automaticamente promoveria qualquer editor
// do Omie a autoridade sobre dono de pedido e comissão.
const ANALYTICS_TC = 'supabase/functions/omie-analytics-sync/index.ts';
const HELPER_TC = 'src/lib/omie/omie-transferencia-codigo.ts';

describe('guardrail money-path: P1-c transferência de código (writer NÃO transfere dono)', () => {
  const src = read(ANALYTICS_TC);
  const helper = read(HELPER_TC);

  it('sentinela: leu os arquivos reais (edge + helper)', () => {
    expect(src).toContain('omie_customer_account_map');
    expect(helper).toContain('classificarLoteProof');
  });

  it('o helper puro existe e exporta as duas funções de decisão', () => {
    expect(helper).toMatch(/export function classificarEntradaProof/);
    expect(helper).toMatch(/export function classificarLoteProof/);
  });

  // Bloco INTEIRO da action transferencia_probe (até o próximo case/default). A probe TAMBÉM chama o
  // classificador — sem removê-la, o assert de "o edge chama o helper" passaria mesmo se a chamada do
  // REAL-PATH (syncCustomers) sumisse, e o guard viraria teatro. Mesma mecânica do PROBE_RE do P1b.
  const PROBE_TC_RE = /case "transferencia_probe":[\s\S]*?\n {6}(?=case |default:)/;

  it('o edge USA o classificador NO REAL-PATH (define o espelho E o chama FORA da canária)', () => {
    expect(src, 'edge não define mais o classificador espelhado').toMatch(/function classificarLoteProof/);
    expect(
      src,
      'REGRESSÃO: edge não chama mais classificarLoteProof — o lote voltaria a ir cru para o upsert (23505 derruba o run)',
    ).toMatch(/classificarLoteProof\(/);
    const semProbe = src.replace(PROBE_TC_RE, '');
    expect(
      semProbe,
      'REGRESSÃO: a ÚNICA chamada a classificarLoteProof está na canária — o real-path (syncCustomers) parou ' +
        'de classificar e o lote volta cru para o upsert',
    ).toMatch(/classificarLoteProof\(/);
    // FRONTEIRA (classe do #1985, medida de novo em 2026-08-25): `toMatch(/classificarLoteProof\(/)` prova que
    // a função é CHAMADA, nunca que o produto dela chegou a alguém. `classificarLoteProof(args);` solto ficava
    // VERDE aqui. O assert é POSICIONAL — qualquer posição que RECEBA o retorno passa.
    expect(
      vereditoFronteira(semProbe, 'classificarLoteProof'),
      'REGRESSÃO: o lote é classificado e DESCARTADO — vai cru para o upsert (23505 derruba o run)',
    ).toBe('ok');
  });

  it('a canária existe e discrimina: tem o caso de transferência E o de refresh (falsificam-se mutuamente)', () => {
    const bloco = src.match(PROBE_TC_RE)?.[0] ?? '';
    expect(bloco, 'sumiu a action transferencia_probe — o helper deployado volta a ser inverificável').not.toBe('');
    // um classificador sempre-"aplicar" reprova no primeiro; um sempre-"transferencia" reprova no segundo
    expect(bloco, 'sumiu o caso transferencia_de_dono — a canária pararia de pegar um classificador sempre-aplicar').toContain('transferencia_de_dono');
    expect(bloco, 'sumiu o caso refresh_mesmo_user — a canária pararia de pegar um classificador sempre-transferencia').toContain('refresh_mesmo_user');
    expect(bloco, 'canária sem VERSION MARKER (deploy.md §Canárias): responderia igual num bundle velho').toContain('contrato');
  });

  it('o upsert recebe o lote FILTRADO por "aplicar" — não o lote cru', () => {
    // é exatamente a pré-condição que impede a violação de uq_ocam_codigo_account
    expect(
      src,
      'REGRESSÃO: mapRows voltou a ser o lote cru (Array.from(accountMapByUser.values())) — a transferência ' +
        'volta a bater na UNIQUE e derrubar o run',
    ).toMatch(/const mapRows = candidatos\.filter\([\s\S]{0,120}"aplicar"/);
  });

  it('a transferência NÃO é aplicada em silêncio: há aviso nomeando o conflito de dono', () => {
    expect(
      src,
      'REGRESSÃO: sumiu a observabilidade do conflito de dono — o evento de identidade mais caro do sistema ' +
        'passaria despercebido',
    ).toMatch(/P1-c CONFLITO DE DONO/);
  });

  it('o incumbente é QUARANTINADO (identity_state=conflict), fail-closed dos dois lados', () => {
    expect(
      src,
      'REGRESSÃO: sumiu a marcação conflict — o incumbente seguiria gerando comissão sobre um cliente cuja ' +
        'identidade está em disputa',
    ).toMatch(/identity_state: "conflict"/);
  });

  it('a quarentena TEM saída: existe a reversão conflict→verified (senão é catraca de mão única)', () => {
    // o §11 do design nomeia a catraca como defeito: doc corrigido no Omie deixaria o incumbente sem
    // comissão PARA SEMPRE, dependendo de um UPDATE manual que ninguém saberia que precisa fazer
    expect(
      src,
      'REGRESSÃO: sumiu a reversão de conflict — o quarantine virou catraca de mão única',
    ).toMatch(/\.eq\("identity_state", "conflict"\)[\s\S]{0,200}\.in\("user_id", reverterCf/);
  });

  it('a reversão usa mapRows (APLICADOS), não accountMapByUser — o critério estrito', () => {
    // accountMapByUser inclui quem virou transferência; reverter por ele soltaria o conflito na hora
    // exata em que ele foi detectado, zerando a quarentena
    expect(
      src,
      'REGRESSÃO: a reversão de conflict voltou a usar accountMapByUser — soltaria o incumbente ainda em disputa',
    ).toMatch(/const aplicados = new Set\(mapRows\.map/);
  });

  it('a UNIQUE do schema permanece — a correção é no writer, não afrouxando a constraint', () => {
    expect(
      src,
      'REGRESSÃO: alguém dropou/alterou uq_ocam_codigo_account pelo edge — ela é a barreira do writer SEM ' +
        'evidência (a RPC pontual), cujo 23505 é fail-closed correto',
    ).not.toMatch(/DROP CONSTRAINT uq_ocam_codigo_account/);
  });

  it('PARIDADE: o bloco espelhado no edge é IDÊNTICO ao helper de src/ (pega reversão do Lovable)', () => {
    expect(
      mirrorBlockNamed(src, 'omie transferencia-codigo'),
      'edge divergiu do helper de src/ — o Lovable reescreveu o classificador no deploy?',
    ).toBe(mirrorBlockNamed(helper, 'omie transferencia-codigo'));
  });
});

describe('guardrail money-path: o write-back da EDIÇÃO grava as DUAS metades do pedido', () => {
  // O defeito que esta entrega fechou: `alterar_pedido` mutava o pedido no Omie e depois gravava
  // SÓ o cabeçalho (`items` jsonb + total) por PostgREST, deixando `order_items` na revisão
  // VELHA. Medido em 2026-09-07: 15 pedidos canônicos, 14 `faturado`, R$ 27.795,25 — e como o
  // cockpit/apriori ancoram em `order_items`, o item não escrito vira VAZIO, não erro.
  // Voltar a um `.update()` aqui NÃO daria erro nenhum: por isso o assert é sobre a AUSÊNCIA da
  // forma, sobre a fonte já sem comentários (a prosa acima cita `.update()` de propósito).
  const EDGE = 'supabase/functions/omie-vendas-sync/index.ts';
  const src = removerComentarios(read(EDGE));
  const bloco = (() => {
    const i = src.indexOf('case "alterar_pedido"');
    const f = src.indexOf('case "excluir_pedido"');
    expect(i, 'case alterar_pedido não encontrado').toBeGreaterThan(-1);
    expect(f, 'case excluir_pedido não encontrado').toBeGreaterThan(i);
    return src.slice(i, f);
  })();

  it('a edição NÃO volta a gravar o pedido por .update() do PostgREST', () => {
    // Desde a v1.55 nem a reserva é `.update()`: a versão se move dentro da RPC de despacho (posse durável,
    // migration 20261127120100), sob FOR UPDATE.
    expect(bloco, 'alterar_pedido voltou a escrever sales_orders por PostgREST — o cabeçalho iria sem as linhas')
      .not.toContain('.update(');
    expect(bloco, 'alterar_pedido escrevendo order_items solto: fora da transação do cabeçalho')
      .not.toContain('from("order_items")');
  });

  it('a posse é reivindicada UMA vez, antes de ler o PV e de registrar a revisão de crédito', () => {
    const REIV = 'rpc("pedido_edicao_omie_reivindicar"';
    expect(bloco.split(REIV).length - 1, 'reivindicação ausente ou duplicada').toBe(1);
    const iReiv = bloco.indexOf(REIV);
    for (const depois of ['registrarRevisao(', '"ConsultarPedido"', '.eq("hash_payload", `omie_${editAccount}_']) {
      const i = bloco.indexOf(depois);
      expect(i, `${depois} sumiu do bloco`).toBeGreaterThan(-1);
      expect(iReiv, `a reivindicação tem de vir antes de ${depois}`).toBeLessThan(i);
    }
    // Só quem recebeu `reivindicado` marca (e libera) a posse: um reenvio do mesmo token não solta a do original.
    expect(bloco.slice(0, iReiv), 'a posse marcada ANTES da reivindicação liberaria a reserva de outra invocação')
      .not.toContain('posseEdicao.fase = "reservada"');
    const depois = bloco.slice(iReiv, iReiv + 1200);
    const iVeredito = depois.indexOf('recusaDaReivindicacao(');
    expect(iVeredito, 'a reivindicação perdeu o veredito estrito').toBeGreaterThan(-1);
    expect(depois.indexOf('posseEdicao.fase = "reservada"'), 'a posse tem de ser marcada DEPOIS do veredito').toBeGreaterThan(iVeredito);
    // A revisão de crédito leva o token: só grava se esta tentativa ainda está reservada (mesma transação).
    const iRev = bloco.indexOf('registrarRevisao(');
    expect(bloco.slice(iRev, iRev + 600), 'a revisão da edição perdeu a posse').toContain('tokenEdicao: posseEdicao.token');
  });

  it('o despacho vem UMA vez, antes da 1ª mutação no Omie, com o gêmeo lido e a fase despachada', () => {
    const DESP = 'rpc("pedido_edicao_omie_despachar"';
    expect(bloco.split(DESP).length - 1, 'despacho ausente ou duplicado').toBe(1);
    const iDesp = bloco.indexOf(DESP);
    for (const mutacao of ['"AlterarPedidoVenda"', '"ExcluirItemPedido"', '"IncluirItemPedido"']) {
      const iMut = bloco.indexOf(mutacao);
      expect(iMut, `${mutacao} sumiu do bloco`).toBeGreaterThan(-1);
      expect(iDesp, `o despacho tem de vir antes de ${mutacao}`).toBeLessThan(iMut);
    }
    const trecho = bloco.slice(iDesp, bloco.indexOf('"AlterarPedidoVenda"'));
    for (const peca of ['p_versao: versaoEdit.valor', 'p_gemeo_presente:', 'p_gemeo_status:', 'recusaDoDespacho(', 'posseEdicao.fase = "despachada"', 'edicaoReservada = true']) {
      expect(trecho, `o despacho perdeu ${peca}`).toContain(peca);
    }
  });

  it('e chama a RPC atômica com as OITO chaves do contrato + o token, e exige a posse concluída', () => {
    expect(bloco).toContain('rpc("aplicar_edicao_pedido_omie"');
    for (const chave of [
      'p_sales_order_id:', 'p_items:', 'p_itens:', 'p_total:',
      'p_notes:', 'p_omie_payload:', 'p_omie_response:', 'p_lido_em:', 'p_token: posseEdicao.token',
    ]) {
      expect(bloco, `chave ${chave} sumiu do payload da RPC`).toContain(chave);
    }
    expect(bloco, 'o write-back aceitaria o overload SEM posse').toContain('editWbPosse !== "concluida"');
  });

  it('toda saída da action encerra a posse (recusa → libera, erro pós-despacho → divergente)', () => {
    const fim = src.slice(src.indexOf('case "excluir_pedido"'));
    const iSwitchFim = fim.indexOf('if (vendaLogId && !vendaSyncFinalized)');
    expect(fim.slice(0, iSwitchFim), 'saída normal sem encerrar a posse').toContain('await encerrarPosseEdicao(');
    const iCatch = fim.indexOf('console.error("[Omie Vendas] Erro:", error);');
    expect(iCatch, 'catch da action não encontrado').toBeGreaterThan(-1);
    expect(fim.slice(iCatch, iCatch + 400), 'catch sem encerrar a posse').toContain('await encerrarPosseEdicao(');
  });

  it('os DOIS espelhos carregam desconto/discount — NULL é distinto de 0 na invariante', () => {
    // Sem `desconto` no jsonb, o espelho relacional diria 0 onde o jsonb diz NULL e o pedido
    // seria RECUSADO mesmo com as linhas certas. Medido: 100% dos 70.860 order_items têm
    // discount = 0 e 100% dos 70.889 itens do jsonb têm a chave `desconto`.
    expect(bloco, 'o jsonb da edição perdeu a chave desconto').toMatch(/desconto:\s*0/);
    expect(bloco, 'o espelho relacional perdeu discount').toMatch(/discount:\s*0/);
  });

  it('o carimbo da leitura é tirado ANTES do ConsultarPedido final, não depois', () => {
    // `p_lido_em` é o compare-and-set contra um pull atrasado. Carimbo tirado DEPOIS da consulta
    // seria mais NOVO que a leitura que ele representa — e encobriria a leitura de outro.
    // A âncora da consulta é a ATRIBUIÇÃO (a chamada em si), não a declaração: era
    // `const finalConsultResult =` e reprovou código íntegro quando a consulta ganhou try/catch
    // para o throwOnTransient e a variável virou `let` declarada antes. O que a invariante mede é
    // a ordem carimbo→chamada, e nenhum `let`/`const` muda isso.
    const iCarimbo = bloco.indexOf('const finalLidoEm =');
    const iConsulta = bloco.indexOf('finalConsultResult = (await callOmieVendasApi(');
    expect(iCarimbo, 'finalLidoEm não encontrado').toBeGreaterThan(-1);
    expect(iConsulta, 'a atribuição de finalConsultResult pela chamada ao Omie não foi encontrada').toBeGreaterThan(-1);
    expect(iCarimbo, 'o carimbo saiu de antes da consulta final').toBeLessThan(iConsulta);
  });

  it('a falha do write-back segue devolvendo ERRO explícito (o Omie já foi mutado)', () => {
    expect(bloco).toContain('if (editWbErr || editWbEco !== editSoId || editWbPosse !== "concluida")');
    const i = bloco.indexOf('if (editWbErr || editWbEco !== editSoId || editWbPosse !== "concluida")');
    const trecho = bloco.slice(i, i + 500);
    expect(trecho).toContain('throw new Error(');
    // A frase existe para o operador não re-salvar por cima de um Omie já na versão nova.
    expect(trecho).toContain('re-salve sem recarregar');
  });

  it('a migration da RPC declara a fronteira nas DUAS pontas e a postcondição de coerência', () => {
    const mig = read('supabase/migrations/20260907210000_pedido_edicao_omie_atomica.sql');
    expect(mig).toMatch(/REVOKE ALL ON FUNCTION public\.aplicar_edicao_pedido_omie[\s\S]{0,200}FROM PUBLIC, anon, authenticated;/);
    expect(mig).toMatch(/GRANT EXECUTE ON FUNCTION public\.aplicar_edicao_pedido_omie[\s\S]{0,200}TO service_role;/);
    // as duas metades + o predicado que a trigger irmã usa
    expect(mig).toContain('DELETE FROM public.order_items');
    expect(mig).toContain('INSERT INTO public.order_items');
    expect(mig).toContain('UPDATE public.sales_orders');
    expect(mig).toContain('EXCEPT ALL');
  });
});

describe('guardrail money-path: reconciliação do pedido é ATÔMICA e a lista de status tem paridade TS↔SQL', () => {
  const REPROCESS = 'supabase/functions/sync-reprocess/index.ts';
  const CANON = 'supabase/functions/_shared/omie-pedido.ts';
  const MIGRATION = 'supabase/migrations/20260830190000_reconciliar_pedidos_omie.sql';
  const src = removerComentarios(read(REPROCESS));

  it('o reconcile de pedido NÃO volta a escrever order_items por PostgREST', () => {
    // O defeito que esta entrega fechou: N inserts + M updates + 1 delete + 1 update de cabeçalho,
    // cada um a sua transação, deixando um instante REAL e commitado com itens da revisão velha
    // convivendo com os da nova. Um `.from("order_items").insert/update/delete` de volta aqui
    // reabre a janela SEM erro nenhum — por isso o assert é sobre a AUSÊNCIA da forma, sobre a
    // fonte já sem comentários (a prosa acima cita as três operações de propósito).
    for (const op of ['insert', 'update', 'delete']) {
      expect(
        src,
        `sync-reprocess voltou a escrever order_items por PostgREST (.${op}) — a reconciliação tem de passar pela RPC atômica`,
      ).not.toContain(`from("order_items").${op}`);
    }
    expect(src).not.toContain('.from("order_items")');
  });

  it('e chama a RPC atômica com as TRÊS chaves do contrato', () => {
    expect(src).toContain('db.rpc("reconciliar_pedidos_omie"');
    expect(src).toContain('p_pedidos: pedidosRpc');
    expect(src).toContain('p_status_gerido_omie: STATUS_GERIDO_OMIE');
    // `p_lido_em` é o compare-and-set: sem ele a RPC LANÇA (fail-closed), mas o CI pega antes.
    expect(src).toContain('p_lido_em: lidoEm');
  });

  it('o carimbo de leitura é por PÁGINA, não por run', () => {
    // Uma run longa com o carimbo tirado uma vez só faria a última página parecer tão fresca
    // quanto a primeira, e o compare-and-set perderia resolução exatamente onde ele importa.
    const iPag = src.indexOf('const pedidosRpc: PedidoReconciliarReprocess[] = []');
    const iLido = src.indexOf('const lidoEm = new Date().toISOString()');
    expect(iPag, 'acumulador pedidosRpc não encontrado').toBeGreaterThan(-1);
    expect(iLido, 'lidoEm não encontrado').toBeGreaterThan(-1);
    // ambos dentro do laço de páginas: lidoEm imediatamente antes do acumulador da página
    expect(iLido).toBeLessThan(iPag);
    expect(iPag - iLido, 'lidoEm ficou longe do laço da página — saiu para o escopo da run?').toBeLessThan(400);
  });

  it('página inteira falhando LANÇA — falha sistêmica não sai como run verde', () => {
    // A decisão e o throw moram em `reconciliarPagina` (./apuracao-pedidos.ts — P2 Codex
    // 2026-09-27: o catch passou a gravar o metadata apurado, e a apuração saiu para um módulo
    // EXECUTADO pelo teste Deno). O index passa a cardinalidade REAL da página (`pedidosRpc.length`).
    const apuracao = removerComentarios(read('supabase/functions/sync-reprocess/apuracao-pedidos.ts'));
    expect(apuracao).toContain('nFalhas > 0 && nFalhas === nPedidos && nPedidos > 1');
    const i = apuracao.indexOf('if (paginaInteiraFalhou(fails.length, nPedidos))');
    expect(i, 'decisão de abortar não encontrada em reconciliarPagina').toBeGreaterThan(-1);
    expect(apuracao.slice(i, i + 400)).toContain('throw new Error(');
    expect(src).toContain('await reconciliarPagina(ap, pedidosRpc.length,');
  });

  it('erro da RPC LANÇA — run verde sem reconciliar nada mascararia perda total', () => {
    // A chamada é injetada em `reconciliarPagina` (./apuracao-pedidos.ts), que lança no `error`.
    const i = src.indexOf('db.rpc("reconciliar_pedidos_omie"');
    expect(i, 'chamada da RPC não encontrada').toBeGreaterThan(-1);
    expect(src.slice(Math.max(0, i - 200), i)).toContain('reconciliarPagina(');
    const apuracao = removerComentarios(read('supabase/functions/sync-reprocess/apuracao-pedidos.ts'));
    const j = apuracao.indexOf('const { data, error } = await chamarRpc();');
    expect(j, 'chamada injetada não encontrada').toBeGreaterThan(-1);
    const bloco = apuracao.slice(j, j + 400);
    expect(bloco).toContain('if (error)');
    expect(bloco).toContain('throw new Error(');
  });

  it('a lista de status enviada à RPC é a MESMA que a migration exige (paridade por CONJUNTO)', () => {
    // A RPC compara `p_status_gerido_omie` por conjunto com a sua cópia canônica e LANÇA se
    // divergir — fail-closed, mas só em runtime. Este assert pega no CI. Sem ele, mudar a lista
    // num lado deixaria a reconciliação parada em produção até alguém ler o error_message.
    const ts = read(CANON).match(/export const STATUS_GERIDO_OMIE[^=]*=\s*\[([\s\S]*?)\]/);
    expect(ts, 'STATUS_GERIDO_OMIE não encontrada no canon TS').not.toBeNull();
    const sql = read(MIGRATION).match(/c_status_omie\s+constant\s+text\[\]\s*:=\s*ARRAY\[([^\]]*)\]/);
    expect(sql, 'c_status_omie não encontrada na migration').not.toBeNull();

    const extrair = (bruto: string) =>
      [...bruto.matchAll(/['"]([a-z_]+)['"]/g)].map((m) => m[1]).sort();
    const doTs = extrair(ts![1]);
    const doSql = extrair(sql![1]);

    // Guard anti-teatro: uma regex que não casasse nada deixaria dois arrays VAZIOS iguais, e o
    // assert passaria sem ter comparado coisa alguma.
    expect(doTs.length, 'a extração do TS não achou nenhum status — regex quebrada').toBe(5);
    expect(doSql).toEqual(doTs);
  });
});

// ── desconto de item: a régua tem de ser a ÚNICA, e o `null` dela não pode virar 0 ────────────
// Por que TEXTUAL, e por que aqui: `fin-valor-cockpit` é a edge que compunha receita à mão com
// `l.discount ?? 0` em quatro pontos. O `?? 0` já renasceu três vezes nesta frente — na ingestão
// (`prod.desconto || 0`), dentro da própria régua (`finitoNaoNegativo(discount) ?? 0`, #2406) e
// como próximo endereço natural, aqui no primeiro consumidor. Nenhuma dessas encarnações produz
// exceção: elas devolvem a receita CHEIA, numericamente idêntica ao caso legítimo "não há
// desconto". Um teste de valor não as distingue; a forma, sim.
describe('desconto de item — a régua única, e o null que não pode virar zero', () => {
  const cockpit = () => removerComentarios(read('supabase/functions/fin-valor-cockpit/index.ts'));

  it('fin-valor-cockpit não compõe receita a partir da coluna LEGADO `discount`', () => {
    const fonte = cockpit();
    // A prosa do arquivo CITA o padrão proibido ao explicar por que ele saiu — por isso o
    // stripper compartilhado é obrigatório aqui, e não higiene: sem ele este assert reprovaria
    // justamente o código consertado.
    expect(count(fonte, 'discount ?? 0')).toBe(0);
    expect(count(fonte, 'discount || 0')).toBe(0);
  });

  it('fin-valor-cockpit calcula receita pela régua compartilhada', () => {
    const fonte = cockpit();
    expect(fonte).toContain('receitaLiquidaItem');
    expect(fonte).toContain('_shared/desconto-omie.ts');
  });

  it('CALIBRAÇÃO: o gate reprova a forma PRÉ-fix e o stripper não o cega', () => {
    // Sem este par, os dois asserts acima passariam sobre um arquivo vazio — e passariam também
    // se o stripper apagasse o arquivo inteiro. O primeiro caso prova que a forma antiga É
    // reprovada; o segundo, que código real sobrevive à limpeza.
    const preFix = removerComentarios('const receita = l.unit_price * l.quantity - (l.discount ?? 0);');
    expect(count(preFix, 'discount ?? 0')).toBe(1);
    const soComentario = removerComentarios('// era `l.discount ?? 0` e virou receitaLiquidaItem\nconst x = 1;');
    expect(count(soComentario, 'discount ?? 0')).toBe(0);
    expect(soComentario).toContain('const x = 1');
  });

  it('a régua devolve null quando o desconto é desconhecido — e ninguém a reescreve com `?? 0`', () => {
    // O eixo que o #2406 consertou DENTRO da régua. Se alguém o desfizer lá, todo consumidor
    // volta a receber receita cheia sem que nenhum teste de consumidor mude de cor.
    const regua = removerComentarios(read('supabase/functions/_shared/desconto-omie.ts'));
    expect(count(regua, 'finitoNaoNegativo(discount) ?? 0')).toBe(0);
    expect(regua).toContain('if (desc === null) return null;');
  });

  it('a migration dos escritores carrega a DEFESA contra o coalesce, e ela é provada executando', () => {
    // ⚠️ Aqui NÃO cabe um `not.toContain('coalesce(...desconto_valor..., 0)')`, e a primeira
    // versão deste teste caiu exatamente nisso: a migration CITA o padrão proibido na prosa que
    // explica por que o predicado da postcondição precisou mudar. Reprovava o arquivo íntegro.
    //
    // O stripper compartilhado não resolve: ele entende `//` de TS, não `--` de SQL, e escrever
    // um stripper de SQL local é a classe de bug que este arquivo inteiro documenta (regex que
    // não sabe o que é string apaga o miolo ANTES da medição — verde por cegueira).
    //
    // O que se mede aqui é a presença da DEFESA. O EFEITO — que um coalesce sabotado de fato faz
    // o ausente virar 0 — é provado executando, em db/test-desconto-valor-escritores.sh (asserts
    // E1 e E2, com sabotagem e controle verde na mesma invocação). Camadas distintas de propósito.
    const mig = read('supabase/migrations/20260908215704_desconto_valor_atravessa_os_escritores.sql');
    expect(mig).toContain("(it->>'desconto_valor')::numeric");
    expect(mig).toContain('FALHOU: % faz coalesce(desconto_valor, 0)');
    expect(mig).toContain('desconto_valor = NULL');
  });
});

// ── subtotal do pedido: UMA fórmula — a da régua — nos três escritores do total ──────────────
// Por que TEXTUAL: o subtotal é montado DENTRO das edges, e só o helper é testável por valor
// (_shared/omie-pedido_test.ts). O que este bloco pega é a volta da conta inline
// `qtd·preço·(1 − desc/100)` sobre `prod.desconto` — chave que a API do Omie NÃO tem, e que gravou
// o total BRUTO em 31.315/31.315 pedidos — em qualquer dos três escritores, inclusive pela
// reversão que o deploy do Lovable já commitou na main (docs/agent/deploy.md). E pega o `null`
// do helper sendo ignorado: pedido de líquido desconhecido não pode chegar à RPC.
describe('subtotal do pedido — a fórmula única dos três escritores do total', () => {
  const SYNC = 'supabase/functions/omie-vendas-sync/index.ts';
  const REPROCESS = 'supabase/functions/sync-reprocess/index.ts';
  const CANON_PEDIDO = 'supabase/functions/_shared/omie-pedido.ts';

  it('omie-vendas-sync não recalcula o subtotal inline — helper nos DOIS caminhos (sync e reparo), null tratado', () => {
    const fonte = removerComentarios(read(SYNC));
    expect(count(fonte, 'desc / 100')).toBe(0);
    // `toBe(2)`, não `> 0`: um caminho só convertido deixaria o reparo de órfão comparando o G5
    // contra uma conta diferente da que o pai gravou ao nascer.
    expect(count(fonte, 'apurarSubtotalPedido(')).toBe(2);
    expect(count(fonte, 'apurado.subtotal === null')).toBe(2);
    // A FIAÇÃO, não só a chamada: o número que vai ao payload é o do helper. Sem estes, chamar o
    // helper para o `null` e somar o total por fora passaria verde.
    expect(fonte).toMatch(/const subtotal = apurado\.subtotal;/);
    expect(fonte).toMatch(/\n\s+subtotal,\n[\s\S]{0,400}?\n\s+total: subtotal,\n/);
    expect(fonte).toContain('total: apurado.subtotal, status, order_date_kpi: pai.order_date_kpi,');
  });

  it('sync-reprocess usa o helper e NÃO reconcilia pedido de líquido desconhecido', () => {
    const fonte = removerComentarios(read(REPROCESS));
    expect(count(fonte, 'desc / 100')).toBe(0);
    expect(fonte).toMatch(/const total = subtotalPedidoComDesconto\(itens\);\s*if \(total === null\) \{/);
    // e é ESSE `total` que vai à RPC
    expect(fonte).toMatch(/\n\s+total,\n\s+items: construirItemsJson\(itens\),/);
  });

  it('o helper lê o desconto pela régua (nunca pela chave inexistente) e degrada o PEDIDO para null', () => {
    const canon = removerComentarios(read(CANON_PEDIDO));
    const corpo = canon.match(/export function apurarSubtotalPedido[\s\S]*?\n}\n/);
    expect(corpo, 'apurarSubtotalPedido não encontrada no canon').not.toBeNull();
    expect(corpo![0]).toContain('descontoItemOmie(prod, bruto)');
    expect(corpo![0]).not.toContain('prod.desconto');
    expect(corpo![0]).toContain('return { subtotal: null, itensDescontoIlegivel, itensQuantidadeIlegivel }');
  });

  it('CALIBRAÇÃO: a forma pré-fix é reprovada, e a prosa que a cita não', () => {
    // Sem este par, os asserts negativos acima passariam sobre um arquivo que o stripper tivesse
    // esvaziado. O primeiro prova que a forma antiga É contada; o segundo, que código sobrevive.
    const preFix = removerComentarios('const desc = prod.desconto || 0;\nif (price !== null) subtotal += qty * price * (1 - desc / 100);');
    expect(count(preFix, 'desc / 100')).toBe(1);
    const soComentario = removerComentarios('// era `qty * price * (1 - desc / 100)`\nconst x = 1;');
    expect(count(soComentario, 'desc / 100')).toBe(0);
    expect(soComentario).toContain('const x = 1');
  });
});

// ── desconto da LINHA na reconciliação: a régua sobre a MESMA base, e o sensor ausente não vira 0 ──
// Por que TEXTUAL: o item do payload é montado dentro da edge. O EFEITO — a RPC grava o desconto
// lido, o NULL não vira 0, o pedido incoerente vira falha do pedido — é provado EXECUTANDO em
// db/test-desconto-valor-escritores.sh §G-§I, com falsificação. Aqui se pega a FIAÇÃO: sem ela a
// migration nova recebe payload sem a chave e segue a regra antiga, e o pai volta a ter o total
// líquido novo sobre uma linha com o desconto velho — sem erro nenhum.
describe('reconciliação carrega o desconto da linha — sync-reprocess × migration 20260914180104', () => {
  const REPROCESS = 'supabase/functions/sync-reprocess/index.ts';
  const MIG_RECONC = 'supabase/migrations/20260914180104_reconciliar_carrega_desconto_e_isola_coerencia.sql';

  it('o item leva desconto_valor pela régua, sobre a MESMA qty·preço que vai para a linha', () => {
    const fonte = removerComentarios(read(REPROCESS));
    expect(fonte).toContain('const qty = quantidadeSabidaOmie(prod.quantidade);');
    expect(fonte).toContain('const preco = precoUnitarioOmie(prod.valor_unitario);');
    // a FIAÇÃO: a linha grava exatamente a base sobre a qual o desconto foi apurado
    expect(fonte).toMatch(/\n\s+quantity: qty,\n/);
    expect(fonte).toMatch(/\n\s+unit_price: preco,\n/);
    expect(fonte).toContain('desconto_valor: descontoItemOmie(prod, preco === null ? null : qty * preco),');
  });

  it('pedido com item sem código utilizável é recusado INTEIRO, antes do subtotal', () => {
    const fonte = removerComentarios(read(REPROCESS));
    const iGuard = fonte.indexOf('normalizarCodigoItemOmie(it.produto?.codigo_produto) === null');
    const iTotal = fonte.indexOf('const total = subtotalPedidoComDesconto(itens);');
    expect(iGuard, 'guard de item sem código não encontrado').toBeGreaterThan(-1);
    expect(iGuard).toBeLessThan(iTotal);
    expect(fonte.slice(iGuard, iGuard + 300)).toContain('continue;');
  });

  it('o sensor AUSENTE da RPC vira null, nunca 0 — e chega ao metadata do log', () => {
    // A soma e o metadata moram em `./apuracao-pedidos.ts` (P2 Codex 2026-09-27); o index só os usa.
    const fonte = removerComentarios(read('supabase/functions/sync-reprocess/apuracao-pedidos.ts'));
    const index = removerComentarios(read(REPROCESS));
    expect(count(index + fonte, 'r.desconto_apurado || 0')).toBe(0);
    expect(count(index + fonte, 'r.desconto_corrigido || 0')).toBe(0);
    expect(fonte).toContain('typeof r.desconto_apurado === "number"');
    expect(fonte).toContain('typeof r.desconto_corrigido === "number"');
    expect(fonte).toContain('desconto_apurado: f2(ap.descontoApurado),');
    expect(fonte).toContain('desconto_corrigido: f2(ap.descontoCorrigido),');
    expect(fonte).toContain('const fails = somarRespostaRpc(ap, r);');
    expect(index).toContain('await reconciliarPagina(ap, pedidosRpc.length,');
  });

  it('a migration carrega as defesas (o efeito é provado executando, no PG17)', () => {
    const mig = read(MIG_RECONC);
    expect(mig).toContain("(it -> 'desconto_valor') IS NOT NULL");
    expect(mig).toContain('desconto_valor = d.desconto_valor,');
    expect(mig).toContain('omie_codigo_produto = d.cod,');
    expect(mig).toContain('PERFORM public.pedido_venda_exigir_coerencia(v_order_id);');
    expect(mig).toContain('FALHOU A3: coalesce(desconto_valor, 0)');
    // a pré-condição ancora no corpo MEDIDO em prod — sem ela, aplicar por cima de outra entrega a apagaria
    expect(mig).toContain("'136b40ad30ac7bec2a8105907b1e9fa6'");
  });

  it('CALIBRAÇÃO: a forma pré-fix (item sem a chave) é reprovada, e a prosa que a cita não conta', () => {
    const preFix = removerComentarios(
      'return {\n  quantity: prod.quantidade || 1,\n  unit_price: precoUnitarioOmie(prod.valor_unitario),\n  discount: prod.desconto || 0,\n};',
    );
    expect(preFix).not.toContain('desconto_valor: descontoItemOmie(');
    const soComentario = removerComentarios(
      '// desconto_valor: descontoItemOmie(prod, preco === null ? null : qty * preco),\nconst x = 1;',
    );
    expect(soComentario).not.toContain('desconto_valor: descontoItemOmie(');
    expect(soComentario).toContain('const x = 1');
  });
});

// ── L2-a (leva 3 /sales): quantidade ausente/ilegível do Omie NUNCA vira 1 ──────────────────────
// A régua (`quantidadeOmie`) e o fail-closed por pedido são provados EXECUTANDO em
// supabase/functions/_shared/omie-pedido_test.ts e sync-reprocess/apuracao-pedidos_test.ts. Aqui
// se pega a FIAÇÃO dos escritores, que só a leitura do texto alcança: sem o guard ANTES de montar
// os itens, `quantidadeSabidaOmie` lançaria no meio do laço — ou, pior, alguém "conserta" com `?? 1`.
describe('L2-a — escritores de pedido Omie não fabricam quantidade', () => {
  const SYNC = 'supabase/functions/omie-vendas-sync/index.ts';
  const REPROCESS = 'supabase/functions/sync-reprocess/index.ts';
  const ESCRITORES = [SYNC, REPROCESS, 'supabase/functions/_shared/omie-pedido.ts', 'supabase/functions/_shared/edicao-desconto-omie.ts'];
  // Classe, não só a forma antiga: `prod.quantidade || 1`, `Number(prod.quantidade) || 1`, `qtd ?? 1`…
  const FABRICA = /\b(quantidade|qtd|qty|qtdItem)\b\)?\s*(\|\||\?\?)\s*1\b/;

  it('nenhum escritor troca quantidade ausente/0 por 1', () => {
    for (const f of ESCRITORES) expect(removerComentarios(read(f)), f).not.toMatch(FABRICA);
  });

  it('sync e reparo: o guard de quantidade vem ANTES do de desconto e dos itens, e pula o pedido', () => {
    const fonte = removerComentarios(read(SYNC));
    const guards = [...fonte.matchAll(/if \(apurado\.itensQuantidadeIlegivel > 0\) \{/g)].map((m) => m.index ?? -1);
    expect(guards.length, 'os DOIS caminhos (sync_pedidos e reparar_orfaos) têm o guard').toBe(2);
    const sabidas = [...fonte.matchAll(/quantidadeSabidaOmie\(prod\.quantidade\)/g)].map((m) => m.index ?? -1);
    expect(sabidas.length).toBe(2);
    for (let i = 0; i < 2; i++) {
      expect(guards[i]).toBeLessThan(sabidas[i]);
      const bloco = fonte.slice(guards[i], guards[i] + 260);
      expect(bloco).toContain('continue;');
      expect(fonte.indexOf('if (apurado.subtotal === null) {', guards[i])).toBeGreaterThan(guards[i]);
    }
    expect(fonte).toContain('pedidosQuantidadeIlegivel, amostraQuantidadeIlegivel,');
    expect(fonte).toContain('quantidadeIlegivel, quantidadeIlegivelAmostra, total: pedidoIds.length');
  });

  it('reprocess: o guard de quantidade vem antes do subtotal e registra o motivo próprio', () => {
    const fonte = removerComentarios(read(REPROCESS));
    const iGuard = fonte.indexOf('if (contarItensSemQuantidade(itens) > 0) {');
    const iTotal = fonte.indexOf('const total = subtotalPedidoComDesconto(itens);');
    expect(iGuard, 'guard de quantidade não encontrado').toBeGreaterThan(-1);
    expect(iGuard).toBeLessThan(iTotal);
    expect(fonte.slice(iGuard, iGuard + 200)).toContain('registrarQuantidadeIlegivel(pg, codigoPedido);');
  });

  it('CALIBRAÇÃO: a forma pré-fix é pega pelo padrão, e a prosa que a cita não conta', () => {
    expect('const qty = prod.quantidade || 1;').toMatch(FABRICA);
    expect('quantidade: prod.quantidade ?? 1,').toMatch(FABRICA);
    expect('Number(prod.quantidade || 1) * preco').toMatch(FABRICA);
    expect('const base = Number(prod.quantidade) || 1;').toMatch(FABRICA);
    expect('const x = qtd ?? 1;').toMatch(FABRICA);
    expect('const y = qtd ?? 10;').not.toMatch(FABRICA);
    expect(removerComentarios('// o `quantidade || 1` antigo\nconst x = 1;')).not.toMatch(FABRICA);
  });
});

// ── omie-financeiro: desconto/juros/multa do TÍTULO não existem no Omie ──────────────────────
// Medido em 2026-09-08. `ListarContasPagar`/`ListarContasReceber` devolvem a entidade
// `conta_pagar_cadastro`/`conta_receber_cadastro`, cujo NÍVEL RAIZ não tem desconto/juros/multa.
// Esses campos existem só na sub-tag da BAIXA (`pagamento`/`recebimento`), que a doc declara ser
// usada apenas nos métodos de inclusão/alteração — e o nome `valor_desconto` tem ZERO ocorrências
// nas duas docs oficiais. O `|| 0` que estava aqui gravava "não houve desconto" (afirmação) onde o
// correto é "não sei": 0 em 60.607/60.607 títulos, com `valor_documento` 100% preenchido na MESMA
// linha de código como controle positivo.
//
// Por que o assert é a AUSÊNCIA da chave no payload, e não `: null`: o sync roda em ciclo, então
// escrever `null` explícito faria dele um writer destrutivo sobre uma futura ingestão de baixas.
// E por que NÃO basta proibir a string `|| 0` (apontado pela revisão Codex de 2026-09-08):
// `?? 0`, um helper ou qualquer outra expressão reproduziriam o defeito passando pelo gate. O
// invariante forte é POSITIVO — a chave não é escrita, em nenhuma forma.
const FINANCEIRO = 'supabase/functions/omie-financeiro/index.ts';
const CAMPOS_BAIXA = ['valor_desconto', 'valor_juros', 'valor_multa'] as const;

describe('guardrail money-path: omie-financeiro não fabrica desconto/juros/multa de título', () => {
  const bruto = read(FINANCEIRO);
  const src = removerComentarios(bruto);

  it('sentinela: leu o edge real, e o stripper não comeu nem deixou de limpar o arquivo', () => {
    expect(bruto.length, 'arquivo vazio/inexistente').toBeGreaterThan(10_000);
    expect(src).toContain('ListarContasReceber');
    expect(src).toContain('ListarContasPagar');
    // Sobre-limpeza (comeu código) e SUB-limpeza (não tirou comentário nenhum) — os dois lados.
    expect(src.length).toBeGreaterThan(bruto.length * 0.5);
    expect(src.length).toBeLessThan(bruto.length);
  });

  it('controle positivo: os DOIS mapeamentos de título existem e são os alvos medidos', () => {
    // Sem isto, um arquivo renomeado/refatorado deixaria os asserts negativos abaixo passando
    // por vacuidade — verde por não ter olhado nada.
    expect(count(src, 'valor_documento:'), 'os 2 upserts de título sumiram do arquivo').toBe(2);
    expect(count(src, 'valor_pago:')).toBe(1);
    expect(count(src, 'valor_recebido:')).toBe(1);
  });

  it('nenhum dos três campos é ESCRITO no payload — em forma nenhuma', () => {
    for (const campo of CAMPOS_BAIXA) {
      expect(count(src, `${campo}:`), `${campo} voltou a ser escrito no upsert`).toBe(0);
    }
  });

  it('as interfaces de entrada NÃO declaram os campos (o tipo é que dava aparência de legítimo)', () => {
    // Enquanto `valor_desconto?: number` existir em OmieContaPagar/OmieContaReceber, ler
    // `t.valor_desconto` type-checa e o defeito volta sem ninguém notar.
    for (const campo of CAMPOS_BAIXA) {
      expect(src, `${campo} voltou ao tipo de entrada do Omie`).not.toContain(`${campo}?: number`);
      expect(src, `${campo} voltou a ser lido do payload do Omie`).not.toContain(`t.${campo}`);
    }
  });
});

describe('guardrail: omie-nfe-recebimento-sync não conta NF-e como importada quando os itens falham', () => {
  // Medido em 2026-09-26: 47 cabeçalhos e 0 itens em prod. O NCM pontuado do Omie estourava
  // `varchar(8)` (22001 no lote inteiro) e a edge só fazia console.error, contava a NF-e como
  // importada e respondia success:true — a run "verde" escondia 100% de falha.
  // Desde 2026-10-05 o laço do cron mora em rodada.ts, com o Omie e o banco injetados, e o
  // COMPORTAMENTO dele é provado no Deno (rodada_test.ts); aqui fica a FIAÇÃO, que o Deno não vê.
  // Desde 2026-10-18 (#3147) NÃO há mais insert de itens nas edges: cabeçalho + itens entram numa
  // transação pela RPC `importar_nfe_recebimento`, chamada por `importarViaRpc` (_shared) — 1 writer
  // para cron, botão E webhook. A falha de dado/impedimento vai ao ledger `nfe_importacao_falhas`.
  const bruto = read('supabase/functions/omie-nfe-recebimento-sync/index.ts');
  const src = removerComentarios(bruto);
  const rodadaBruta = read('supabase/functions/omie-nfe-recebimento-sync/rodada.ts');
  const rodada = removerComentarios(rodadaBruta);
  const compartilhado = removerComentarios(read('supabase/functions/_shared/nfe-importacao.ts'));
  const webhook = removerComentarios(read('supabase/functions/omie-nfe-webhook/index.ts'));
  const fatiaDe = (texto: string, de: string, ate: string) => {
    const i = texto.indexOf(de);
    const f = i >= 0 ? texto.indexOf(ate, i) : -1;
    return i >= 0 && f > i ? texto.slice(i, f) : '';
  };
  const fatia = (de: string, ate: string) => fatiaDe(src, de, ate);
  const rpc = fatiaDe(compartilhado, 'export async function importarViaRpc(', '\n}\n');
  const manual = fatia('async function importarPorChave(', '\n}\n');
  const handler = fatia('Deno.serve(', '\n});');
  const deps = fatia('function depsDaConta(', '\n}\n');
  const omie = fatia('async function chamadaOmie(', '\n}\n');
  const gravacao = fatiaDe(rodada, 'async function gravar(', '\n}\n');

  it('sentinela: leu a edge real e a rodada, e o stripper não comeu nem deixou de limpar os arquivos', () => {
    expect(bruto.length, 'index.ts vazio/inexistente').toBeGreaterThan(5_000);
    expect(rodadaBruta.length, 'rodada.ts vazio/inexistente').toBeGreaterThan(3_000);
    expect(src).toContain('ConsultarRecebimento');
    expect(src.length).toBeGreaterThan(bruto.length * 0.5);
    expect(src.length).toBeLessThan(bruto.length);
    expect(rodada.length).toBeLessThan(rodadaBruta.length);
    expect(compartilhado).toContain('importar_nfe_recebimento');
    for (const [nome, trecho] of Object.entries({ rpc, manual, handler, deps, omie, gravacao })) {
      expect(trecho.length, `fatia "${nome}" vazia — a função mudou de nome ou de forma`).toBeGreaterThan(0);
    }
  });

  it('controle positivo: UM writer — a RPC transacional, pelos dois caminhos da sync e pelo webhook; nenhuma edge insere itens direto', () => {
    expect(count(src, '.from("nfe_recebimento_itens")'), 'a sync voltou a inserir itens fora da transação').toBe(0);
    expect(count(webhook, '.from("nfe_recebimento_itens")'), 'o webhook voltou a inserir itens fora da transação').toBe(0);
    expect(count(src, '.from("nfe_recebimentos").insert('), 'a sync voltou a inserir cabeçalho fora da transação').toBe(0);
    expect(count(webhook, '.from("nfe_recebimentos").insert('), 'o webhook voltou a inserir cabeçalho fora da transação').toBe(0);
    expect(count(rodada, 'nfe_recebimento_itens'), 'a rodada não grava itens por conta própria').toBe(0);
    expect(rpc, 'a RPC é chamada pelo nome LITERAL (o extrator de pré-condição do deploy não vê constante)').toContain('cliente.rpc("importar_nfe_recebimento"');
    expect(compartilhado).toContain('cliente.rpc("nfe_importacao_falha_registrar"');
    expect(deps, 'o cron grava pela RPC, com a origem certa').toMatch(/importar:\s*\(cabecalho, itens\)\s*=>\s*importarViaRpc\(/);
    expect(deps).toContain('origem: "sync"');
    expect(manual, 'o botão grava pela RPC, com a origem certa').toContain('importarViaRpc(');
    expect(manual).toContain('origem: "importacao_chave"');
    expect(count(webhook, 'importarViaRpc('), 'o webhook grava pela RPC, uma vez').toBe(1);
    expect(webhook).toContain('origem: "webhook"');
    expect(gravacao, 'o NCM tem de passar pelo mapeamento que o normaliza').toContain('mapearItensRecebimento(');
    expect(manual).toContain('mapearItensRecebimento(');
  });

  it('cron: falha de dado, bloqueada e divergente saem em erros E no ledger durável; nunca contam como importada; o lote é validado ANTES da RPC', () => {
    const depois = gravacao.slice(gravacao.indexOf('deps.importar('));
    expect(depois, 'console.error sozinho é success:true sobre NF-e sem itens').toContain('erros.push(');
    for (const desfecho of ['"falha_dado"', '"bloqueada"', '"divergente"']) {
      expect(depois, `${desfecho} sumiu do laço`).toContain(desfecho);
    }
    expect(gravacao, 'o impedimento/erro de dado tem de ir ao ledger (sem isso o conflito disputa a consulta para sempre)').toContain('registravel(d)');
    expect(gravacao).toContain('deps.registrarFalha(');
    expect(gravacao.indexOf('validarLote('), 'o lote é validado antes de gastar a RPC').toBeLessThan(gravacao.indexOf('deps.importar('));
    expect(gravacao.indexOf('validarLote(')).toBeGreaterThan(-1);
    expect(rodada, 'a rodada do cron não apaga cabeçalho (a fila de 1 consulta travaria)').not.toMatch(/\.delete\(/);
  });

  it('manual: sem DELETE de compensação (apagava em cascata itens de outro writer); erro de dado é 422 registrado; nunca "importada" por boa vontade', () => {
    expect(manual, 'o DELETE de compensação voltou').not.toMatch(/\.delete\(/);
    const depois = manual.slice(manual.indexOf('importarViaRpc('));
    const ateSucesso = depois.slice(0, depois.indexOf('status: "importada"'));
    expect(ateSucesso.length, 'o sucesso veio antes do tratamento').toBeGreaterThan(0);
    expect(ateSucesso, 'impedimento/erro de dado vai ao ledger antes de responder').toContain('registravel(d)');
    expect(depois).toContain('d.classe === "dado"');
    expect(depois).toContain('422');
    expect(depois, 'RPC ausente tem de nomear a migration').toContain('2026-10-18-importar-nfe-recebimento-rpc.sql');
    expect(manual, 'cabeçalho vazio NÃO reparável não é "já importada" — é 409 bloqueada').toContain('status: "bloqueada"');
  });

  it('CT-e (modelo 57, frete, sem itens) fora da fila nos três pontos: botão recusa pela chave ANTES do banco e do Omie; o detalhe dá `cte` antes da RPC; a triagem usa os DOIS sinais', () => {
    // 2026-10-20: o ListarRecebimentos mistura NF-e e CT-e; 28 CT-e viraram cabeçalho sem itens em prod e a
    // única consulta da rodada era gasta neles. O comportamento está provado no Deno (listagem_test/rodada_test);
    // aqui fica a FIAÇÃO do botão (index.ts não é testável no Deno) e a ordem no gravar.
    const recusa = manual.indexOf('ehCte(chave)');
    expect(recusa, 'o botão deixou de recusar o CT-e pela chave').toBeGreaterThan(-1);
    expect(recusa, 'a recusa veio DEPOIS de ler o banco').toBeLessThan(manual.indexOf('.from("nfe_recebimentos")'));
    expect(recusa, 'a recusa veio DEPOIS de consultar o Omie').toBeLessThan(manual.indexOf('enviarOmie('));
    const depoisDaRecusa = manual.slice(recusa, manual.indexOf('.from("nfe_recebimentos")'));
    expect(depoisDaRecusa, 'a recusa tem de responder 400 entrada_invalida').toContain('status: "entrada_invalida"');
    expect(depoisDaRecusa).toContain('400');
    expect(src, 'o helper compartilhado é o único juiz do modelo').toContain('from "../_shared/modelo-documento-fiscal.ts"');
    const cteNoDetalhe = gravacao.indexOf('ehCteNoCabecalho(cabec)');
    expect(cteNoDetalhe, 'o detalhe deixou de reconhecer o CT-e').toBeGreaterThan(-1);
    expect(cteNoDetalhe, 'o CT-e tem de sair antes de gastar a RPC').toBeLessThan(gravacao.indexOf('deps.importar('));
    expect(gravacao.slice(cteNoDetalhe, gravacao.indexOf('estadoNoOmie(')), 'o impedimento CTE tem de ir ao ledger (senão a CT-e disputa a consulta para sempre)').toContain('"CTE"');
    const listagem = removerComentarios(read('supabase/functions/omie-nfe-recebimento-sync/listagem.ts'));
    expect(listagem, 'a triagem tem de usar os DOIS sinais (classificarModeloRecebimento), não a chave só').toContain('classificarModeloRecebimento(cabec).tipo === "cte"');
    expect(listagem, 'o contador do sensor sumiu').toContain('cte: "ctes"');
    // Parecer adversarial do Codex (2026-10-20): o id de uma estacionada só vale na conta que a registrou.
    expect(deps, 'o leitor de estacionadas tem de passar pelo helper testado (id restrito ao armazém)').toContain('acrescentarEstacionadas(');
    expect(count(deps, '.select("chave_acesso, omie_id_receb, warehouse_id")'), 'sem warehouse_id no select o helper descarta TODO id (ou o leitor volta a misturar contas)').toBe(2);
  });

  it('o caminho por chave só roda DEPOIS do gate de staff/cron', () => {
    // O botão é do browser: sem o gate na frente, qualquer anon importaria NF-e via service role.
    const gate = handler.indexOf('authorizeCronOrStaff(req)');
    const despacho = handler.indexOf('importarPorChave(');
    expect(gate, 'o gate sumiu do handler').toBeGreaterThan(-1);
    expect(despacho, 'o despacho por chave veio antes do gate').toBeGreaterThan(gate);
  });

  it('o NCM cru não volta ao index.ts', () => {
    expect(src).not.toMatch(/ncm:\s*iCabec\.cNCM/);
  });

  it('cron: o handler entrega cada conta à rodada com o Omie e o banco REAIS, e a resposta leva o sensor', () => {
    // 2026-10-01: a Oben teve 70 recebimentos no Omie desde 14/08 e a sync importou 0 — a NF-e
    // recebida direto no Omie, no topo da listagem magra, gastava a consulta de TODA rodada.
    expect(handler, 'o cron deixou de passar pela rodada testada').toContain('rodadaDaConta(depsDaConta(');
    expect(handler, 'o sensor saiu da resposta').toContain('por_armazem: porArmazem');
    expect(handler).toContain('porArmazem[cred.warehouseCode] = rodada.resumo');
    expect(deps, 'a listagem tem de repassar INTACTOS os parâmetros da rodada (cExibirDetalhes)').toMatch(
      /listar:\s*\(params\)\s*=>\s*chamadaOmie\([^)]*"ListarRecebimentos",\s*params\)/,
    );
  });

  it('cron: a fiação do index.ts — erros e somas da rodada propagam, a vez chega, a consulta vai ao id escolhido, o banco é lido por conta e em lotes', () => {
    // Sabotagens que a 2ª rodada do Codex (2026-10-05) comprovou passarem com o Deno verde.
    expect(handler, 'os erros da rodada não chegam ao success').toContain('errors.push(...rodada.erros)');
    expect(handler).toContain('totalImported += rodada.importadas');
    expect(handler).toContain('totalSkipped += rodada.puladas');
    expect(handler, 'a vez do rodízio não chega à rodada').toMatch(/rodadaDaConta\([^;]*,\s*dtDe,\s*vez\)/);
    expect(deps, 'a consulta tem de ir ao id que a rodada escolheu').toMatch(
      /consultar:\s*\(nIdReceb\)\s*=>\s*chamadaOmie\([^)]*"ConsultarRecebimento",\s*\{ nIdReceb \}\)/,
    );
    expect(deps, 'o id é por CONTA do Omie: sem o filtro de armazém, o de outra conta vira "já importada"').toContain(
      '.eq("warehouse_id", warehouseId)',
    );
    expect(deps, 'o bigint pode vir como texto: sem Number(), o Set nunca casa').toContain('idsJa.add(Number(r.omie_id_receb))');
    expect(deps, 'as chaves vão em lotes (URL)').toContain('chaves.slice(i, i + LOTE_CHAVES)');
  });

  it('cron: o adaptador real não cala falha nem esvazia o que grava', () => {
    // Sabotagens que a 3ª rodada do Codex (2026-10-05) comprovou passarem: o Deno usa falsos, não este adaptador.
    expect(handler, 'success tem de refletir os erros da rodada').toContain('success: errors.length === 0');
    expect(src, 'a vez do sorteio tem de vir do relógio, não de uma constante').toMatch(/const vez = Math\.floor\(Date\.now\(\) \/ 60_000\);/);
    expect(rpc, 'o erro da RPC tem de voltar classificado ao chamador, nunca engolido').toContain('if (resposta.error) return erroDe(resposta.error);');
    expect(count(deps, 'if (error) throw new Error(error.message);'), 'leitura do banco que falha não pode virar "nada importado"').toBe(2);
    expect(count(deps, 'throw new Error(`nfe_importacao_falhas:'), 'leitura do ledger que falha não pode virar "nada estacionado"').toBe(2);
    // 4ª revisão do Codex (2026-10-05): mais três sabotagens que passavam.
    expect(gravacao, 'o mapeador tem de receber os itens do detalhe').toContain('mapearItensRecebimento(detalhe.itensRecebimento ?? [])');
    expect(deps, 'o que já está no banco tem de voltar à triagem').toContain('return { ids: idsJa, chaves: chavesJa };');
    // Adversarial 2026-10-18: o reparável NÃO é "já importado" (a consulta o completa); id de outra conta não contamina a triagem.
    expect(deps, 'o cabeçalho reparável tem de seguir para a consulta').toContain('if (t.tipo === "reparavel") continue;');
    expect(deps, 'omie_id_receb só vale dentro da conta').toContain('r.warehouse_id === warehouseId) idsJa.add(');
    expect(deps, 'o ledger por id é filtrado por armazém').toMatch(/from\("nfe_importacao_falhas"\)[\s\S]{0,120}\.eq\("warehouse_id", warehouseId\)[\s\S]{0,80}\.in\("omie_id_receb", ids\)/);
  });

  it('o Omie devolve o corpo de falha mesmo com HTTP 500 — quem classifica é o chamador', () => {
    // 2026-10-05, conta CC: "não existem registros para a página" vinha com HTTP 500, virava erro e
    // success:false em toda rodada de lista vazia.
    const naoOk = omie.slice(omie.indexOf('if (!res.ok)'));
    const leitura = naoOk.indexOf('corpoDeFalhaOmie(');
    const lancamento = naoOk.indexOf('throw new Error(');
    expect(leitura, 'o corpo de falha deixou de ser lido').toBeGreaterThan(-1);
    expect(leitura, 'o throw voltou a vir antes de ler o corpo').toBeLessThan(lancamento);
    expect(naoOk.slice(leitura, lancamento), 'o corpo de falha é lido mas não volta ao chamador').toMatch(/return corpoDeFalha;/);
  });
});

// ── CT-e (modelo 57) fora do rastreio: a FONTE e o casamento de frete (parte B, OBEN 2026-10-05) ──
// A lista do `ListarRecebimentos` traz NF-e e CT-e juntos. O `omie-sync-nfes-recebidas` gastava sleep
// + `ConsultarRecebimento` em cada CT-e a cada ciclo de 2h e o gravava como órfã do rastreio (135
// linhas, 0 com leadtime); o `omie-sync-ctes-recebidos` aceitava essa órfã como candidata e casou 13
// dos 82 fretes numa linha 57. A decisão é pura e testada em Deno (`_shared/modelo-documento-fiscal.ts`
// e `omie-sync-ctes-recebidos/candidatas.ts`); aqui se prova que ela CHEGA ao fluxo, e no lugar certo.
// Tudo sobre o código SEM comentários: a linha certa comentada passava num assert sobre o fonte cru
// (revisão adversarial da parte A).
const CTES_RECEBIDOS = 'supabase/functions/omie-sync-ctes-recebidos/index.ts';

/** O corpo do laço POR DOCUMENTO do `syncEmpresa` — sem o backfill e sem o sono entre páginas. */
function lacoPorDocumento(fonte: string): string {
  const ini = fonte.indexOf('for (const nfe of nfes)');
  const fim = fonte.indexOf('if (interrompidoPorTempo) break;', ini);
  expect(ini, 'o laço por documento do syncEmpresa sumiu — renomeado? os asserts ficariam cegos').toBeGreaterThan(-1);
  expect(fim, 'o fim do laço por documento sumiu').toBeGreaterThan(ini);
  return fonte.slice(ini, fim);
}

describe('guardrail money-path: CT-e (modelo 57) fora do rastreio — fonte e casamento de frete', () => {
  const nfes = removerComentarios(read(POT_NFES));
  const ctes = removerComentarios(read(CTES_RECEBIDOS));

  it('fonte: o documento é classificado pelo cabeçalho CRU da lista, e o CT-e pula com contador', () => {
    const laco = lacoPorDocumento(nfes);
    expect(nfes, 'a decisão tem de vir do módulo compartilhado (a mesma da fila do leadtime)')
      .toMatch(/import \{[^}]*\bclassificarModeloRecebimento\b[^}]*\} from "\.\.\/_shared\/modelo-documento-fiscal\.ts";/);
    expect(
      vereditoFronteira(laco, 'classificarModeloRecebimento'),
      'REGRESSÃO: a classificação roda e é DESCARTADA — o CT-e volta a gastar consulta e a virar órfã',
    ).toBe('ok');
    // O argumento é o cabeçalho que a Omie mandou, não o `m` do mapNFe: a chave dele já passou pelo
    // `replace(/\D/g, "").slice(0, 44)`, e uma chave formatada viraria evidência que ela não é.
    expect(laco, 'REGRESSÃO: a classificação deixou de ler o cabeçalho CRU da lista')
      .toMatch(/const modelo = classificarModeloRecebimento\(nfe\?\.cabec\);/);
    expect(laco, 'REGRESSÃO: o CT-e não pula mais o resto do laço, ou pula sem ficar contado')
      .toMatch(/if \(modelo\.tipo === "cte"\) \{[^{}]*summary\.ctes_ignorados\+\+;[^{}]*continue;\s*\}/);
    expect(laco, 'a divergência entre chave e cabeçalho tem de ficar VISÍVEL').toMatch(/summary\.modelo_divergente\+\+/);
    expect(laco, 'o sinal ilegível ou faltando tem de ficar VISÍVEL').toMatch(/summary\.modelo_ausente\+\+/);
  });

  it('fonte: a POSIÇÃO — depois do nIdReceb e do dedup, antes de mapNFe, do sono, da consulta e de toda escrita', () => {
    const laco = lacoPorDocumento(nfes);
    const etapas: Array<[string, number]> = [
      ['nIdReceb validado', laco.indexOf('if (!nIdReceb)')],
      ['dedup do run', laco.indexOf('processadasNoRun.add(nIdReceb)')],
      // o denominador: nIdReceb válido e distinto, CT-e incluído (revisão adversarial, P2-4)
      ['documento listado', laco.indexOf('summary.documentos_listados++')],
      ['classificação', laco.indexOf('classificarModeloRecebimento(')],
      ['ramo do CT-e', laco.indexOf('modelo.tipo === "cte"')],
      ['mapNFe', laco.indexOf('mapNFe(nfe)')],
      ['sono antes da consulta', laco.indexOf('await sleep(RATE_LIMIT_DELAY_MS)')],
      ['ConsultarRecebimento', laco.indexOf('"ConsultarRecebimento"')],
      ['updateLinhasDoPedido (escreve)', laco.indexOf('updateLinhasDoPedido(')],
      ['insertOrfa (escreve)', laco.indexOf('insertOrfa(')],
    ];
    for (const [nome, pos] of etapas) {
      expect(pos, `etapa "${nome}" não encontrada no laço — renomeada? o assert de ordem ficaria cego`).toBeGreaterThan(-1);
    }
    for (let k = 1; k < etapas.length; k++) {
      expect(etapas[k - 1][1], `"${etapas[k - 1][0]}" tem de vir ANTES de "${etapas[k][0]}"`).toBeLessThan(etapas[k][1]);
    }
  });

  it('fonte: os contadores do modelo nascem no resumo do run que MEDE, e só nele (ausente ≠ zero)', () => {
    const ini = nfes.indexOf('const summary: EmpresaSummary & ContagemModelo = {');
    const fim = nfes.indexOf('};', ini);
    expect(ini, 'o resumo do syncEmpresa sumiu').toBeGreaterThan(-1);
    const resumo = nfes.slice(ini, fim);
    for (const campo of ['documentos_listados', 'ctes_ignorados', 'modelo_divergente', 'modelo_ausente']) {
      expect(resumo, `${campo} tem de nascer zerado no resumo do run que mede`).toMatch(new RegExp(`\\b${campo}: 0,`));
      // `apenas_backfill` e o erro fatal NÃO listaram documento nenhum: lá o contador fica AUSENTE do
      // results, nunca um 0 que afirma "medi e não havia" (revisão adversarial, P3-1).
      expect(count(nfes, `${campo}: 0`), `${campo} zerado fora do resumo do syncEmpresa — fabrica um zero no fin_sync_log`).toBe(1);
    }
  });

  it('fonte: a fault canônica de fim encerra a listagem sem virar erro (janela vazia ≠ falha)', () => {
    // "Não existem registros para a página" caía no `erros++`: a janela de 3 dias sem documento fechava
    // o run `error` e o watchdog disparava alerta crítico falso (07-05, 07-20, 08-04, 09-08, 10-06).
    expect(nfes, 'a decisão de fim tem de vir de listagem.ts (o que o Deno testa)')
      .toMatch(/import \{[^}]*\behFimDaListagem\b[^}]*\} from "\.\/listagem\.ts";/);
    // Janela LIMITADA e não `[^{}]*`: o log do ramo interpola `${empresa}`, e a chave dele cortaria o match.
    expect(nfes, 'REGRESSÃO: o fim da listagem deixou de passar pela decisão testada')
      .toMatch(/if \(ehFimDaListagem\(fs, pagina\)\) \{[\s\S]{0,200}?break;\s*\}/);
    expect(nfes, 'REGRESSÃO: voltou um regex de fim local, fora do teste').not.toMatch(/nenhum\\s\*registro/);
  });

  it('casamento: as candidatas vêm do módulo testado, sem cópia local, e o retorno chega ao matcher e ao resumo', () => {
    expect(ctes, 'buscarCandidatas tem de vir de candidatas.ts (o que o Deno testa)')
      .toMatch(/import \{[^}]*\bbuscarCandidatas\b[^}]*\} from "\.\/candidatas\.ts";/);
    expect(ctes, 'REGRESSÃO: voltou uma cópia local de buscarCandidatas, fora do teste').not.toMatch(/function buscarCandidatas\s*\(/);
    expect(vereditoFronteira(ctes, 'buscarCandidatas'), 'a busca de candidatas roda e é descartada').toBe('ok');
    // `vereditoFronteira` não enxerga desestruturação: as âncoras abaixo provam que as DUAS metades
    // do retorno chegam a alguém — a lista filtrada aos matchers, a contagem ao resumo.
    expect(ctes).toMatch(/const \{ candidatas, ctesExcluidas \} = await buscarCandidatas\(/);
    expect(ctes, 'a defesa tem de ficar VISÍVEL no resumo do run').toMatch(/summary\.candidatas_cte_excluidas \+= ctesExcluidas;/);
    expect(ctes, 'o SP Minas tem de receber a lista filtrada').toMatch(/matchSpMinas\(cte, candidatas\)/);
    expect(ctes, 'o CONECT tem de receber a lista filtrada').toMatch(/matchConect\(cte, candidatas\)/);
  });

  it('casamento: a busca vem ANTES do matcher, e o matcher ANTES da escrita do vínculo', () => {
    const etapas: Array<[string, number]> = [
      ['buscarCandidatas', ctes.indexOf('await buscarCandidatas(')],
      ['matchSpMinas', ctes.indexOf('matchSpMinas(cte, candidatas)')],
      ['matchConect', ctes.indexOf('matchConect(cte, candidatas)')],
      ['escrita do vínculo', ctes.indexOf('t3_data_cte: cte.data_emissao_iso')],
    ];
    for (const [nome, pos] of etapas) {
      expect(pos, `etapa "${nome}" não encontrada — renomeada? o assert de ordem ficaria cego`).toBeGreaterThan(-1);
    }
    for (let k = 1; k < etapas.length; k++) {
      expect(etapas[k - 1][1], `"${etapas[k - 1][0]}" tem de vir ANTES de "${etapas[k][0]}"`).toBeLessThan(etapas[k][1]);
    }
  });
});

// ── ATP fase 3.1 (2026-10-09): o write-back do PV é ATÔMICO com o carimbo da reserva ──
// O `.update()` solto em sales_orders deixava o estado intermediário "PV criado + reserva por
// transicionar" e, no DELETE da push (`excluir_pedido`), a reserva perdia o elo com o pedido. A RPC
// `atp_confirmar_pv` grava o PV E o par (omie_account, omie_pedido_id) da reserva na MESMA transação.
// Prova de comportamento da RPC: db/test-atp-reconciliacao-fase3.sh (zona 9). Aqui, a FORMA da edge
// (o deploy pelo chat do Lovable pode reverter o fix e commitar a reversão).
describe('guardrail money-path: write-back do PV pela RPC atômica (ATP fase 3.1)', () => {
  const src = read('supabase/functions/omie-vendas-sync/index.ts');
  const ini = src.indexOf('async function criarPedidoVenda(');
  const fim = src.indexOf('\n}\n', ini);
  const fn = removerComentarios(ini >= 0 && fim > ini ? src.slice(ini, fim) : '');

  it('sentinela: extraiu o corpo REAL do criarPedidoVenda', () => {
    expect(fn).toContain('"IncluirPedido"');
    expect(fn.length, 'recorte vazio ou o stripper comeu o miolo').toBeGreaterThan(1500);
  });

  it('o write-back chama atp_confirmar_pv DEPOIS do IncluirPedido, com conta e PID', () => {
    const rpc = fn.indexOf('.rpc("atp_confirmar_pv"');
    expect(rpc, 'REGRESSÃO: o write-back voltou a não carimbar a reserva (sumiu a RPC atômica)').toBeGreaterThan(-1);
    expect(rpc, 'a RPC tem de vir DEPOIS de o PV existir no Omie').toBeGreaterThan(fn.indexOf('"IncluirPedido"'));
    const args = fn.slice(rpc, rpc + 400);
    expect(args).toMatch(/p_sales_order_id:\s*salesOrderId/);
    expect(args).toMatch(/p_account:\s*account/);
    expect(args).toMatch(/p_omie_pedido_id:\s*omie_pedido_id/);
  });

  it('o update legado em sales_orders só existe no ramo PGRST202 (RPC ausente)', () => {
    expect(count(fn, '.from("sales_orders")'), 'um 2º write-back solto reabriria o estado intermediário').toBe(1);
    const ramo = fn.indexOf('wbError?.code === "PGRST202"');
    const legado = fn.indexOf('.from("sales_orders")');
    const p0002 = fn.indexOf('wbError?.code === "P0002"');
    expect(ramo, 'sumiu o ramo PGRST202').toBeGreaterThan(-1);
    expect(legado, 'o update legado tem de estar DENTRO do ramo PGRST202').toBeGreaterThan(ramo);
    expect(legado, 'o update legado vazou para fora do ramo PGRST202').toBeLessThan(p0002);
  });

  it('qualquer outro erro da RPC LANÇA (PV no Omie sem write-back nunca é sucesso)', () => {
    expect(fn).toMatch(/if \(wbError\?\.code === "P0002"\) \{\s*throw new Error\(/);
    expect(fn).toMatch(/if \(wbError\) \{\s*throw new Error\(/);
    expect(fn).toMatch(/\?\.ok !== true\) \{\s*throw new Error\(/);
  });
});

// ── ATP fase 3.2 (2026-10-09): erro SEM override do gate interrompe também o caller antigo ──
// Achado P0 do challenge Codex da 3.2: no modo advisory (atp_capaz ausente) a edge registrava a
// falha do gate e criava o PV mesmo assim — com o reservar_estoque recusando (22023) substituir a
// reserva firme de um pedido anterior do mesmo checkout, o PV novo nascia SEM reserva.
describe('guardrail money-path: erro sem override do gate ATP nunca segue para o Omie (ATP 3.2)', () => {
  const bloco = removerComentarios(blocoCriarPedido(read('supabase/functions/omie-vendas-sync/index.ts')));
  const ramo = bloco.slice(bloco.indexOf('if (atpCls.acao === "falha_verificacao") {'), bloco.indexOf('criarPedidoVenda('));

  it('sentinela: recortou o ramo da falha de verificação até a criação do PV', () => {
    expect(ramo).toContain('if (atpCapaz) {');
    expect(ramo.length).toBeGreaterThan(300);
  });

  it('semOverride LANÇA antes de criarPedidoVenda, fora do condicional do atpCapaz', () => {
    const capaz = ramo.indexOf('if (atpCapaz) {');
    const sem = ramo.indexOf('if (atpCls.semOverride) {');
    expect(sem, 'REGRESSÃO: caller antigo segue para o Omie mesmo com recusa por contrato').toBeGreaterThan(capaz);
    expect(ramo.slice(sem, sem + 200), 'a recusa sem override tem de ser throw').toMatch(/throw new Error\(/);
  });
});

// ── ATP fase 3.3 (2026-10-10): PV reconciliado e exclusão sem PID ──
// #1: o reenvio reconciliado por duplicidade vincula o PV ANTIGO; a RPC ajusta a reserva a ele e a
// edge LANÇA quando o PV não é o carrinho (o vendedor não pode achar que o carrinho atual foi).
// A edição de pedido reconciliado divergente é recusada (Codex 3.3 P1).
// #3: excluir pedido Oben sem PID consulta o Omie pela chave PV_<id> ANTES do DELETE; PV achado ⇒
// vínculo recuperado e exclusão RECUSADA (nenhuma mutação nova no Omie). Comportamento puro:
// _shared/atp-pv-omie_test.ts; RPC: zona 11 do harness PG17.
// ── PR 2.5 (rodada 3, "reenvio honesto"): endereço/turno no reenvio que reconcilia a OS ──
// O upsert de `orders` é ignoreDuplicates. O reenvio reconciliado só AVISA que o endereço/turno deste
// envio não entrou — NÃO regrava (2 rodadas do Codex no #4174 acharam P0 na regravação: null do front
// antigo/consulta falha apagava o endereço, e reenvios concorrentes se desfaziam). Endereço/turno seguem
// FORA da assinatura da OS (o id da OS não muda).
describe('guardrail money-path: reenvio da OS só avisa endereço/turno, sem regravar (PR 2.5)', () => {
  const src = removerComentarios(read(OMIE_SYNC));
  const chave = removerComentarios(read('supabase/functions/omie-sync/chave-os.ts'));
  const ini = src.indexOf('if (osResult.reconciliada) {');
  const passo = src.slice(ini, src.indexOf('if (osResult.primeiro)', ini));

  it('sentinela: recortou o passo 3b', () => {
    expect(ini).toBeGreaterThan(0);
    expect(passo).toContain('avisoEnderecoTurnoOs(');
  });
  it('o passo 3b NÃO escreve em orders', () => {
    expect(passo, 'REGRESSÃO: o reenvio volta a regravar orders (P0s do Codex no #4174)').not.toMatch(/\.(update|upsert|insert|delete)\(/);
  });
  it('só compara com a modalidade DECLARADA, lida junto da linha', () => {
    expect(passo).toMatch(/modalidade\.valor === MODALIDADE_LEGADA \? null : modalidade\.valor,/);
    expect(passo).toContain('.select("address, time_slot, delivery_option")');
  });
  it('o aviso volta no resultado de sucesso', () => {
    expect(src).toContain('aviso_local: avisoLocal,');
  });
  it('endereço/turno NÃO entram na assinatura da OS (o id da OS do #4138 não muda)', () => {
    expect(chave, 'REGRESSÃO: endereço/turno na assinatura mudariam o id da OS').not.toMatch(/address|time_slot|endereco|turno/i);
  });
});

describe('guardrail money-path: PV reconciliado e exclusão sem PID (ATP 3.3)', () => {
  const src = read('supabase/functions/omie-vendas-sync/index.ts');
  const ini = src.indexOf('async function criarPedidoVenda(');
  const fn = removerComentarios(src.slice(ini, src.indexOf('\n}\n', ini)));
  const ex = src.indexOf('case "excluir_pedido": {');
  const exclusao = removerComentarios(src.slice(ex, src.indexOf('case "sync_pedidos": {', ex)));
  const ed = src.indexOf('case "alterar_pedido": {');
  const edicao = removerComentarios(src.slice(ed, src.indexOf('deltaEdicaoOben(', ed)));

  it('sentinela: recortou o criarPedidoVenda, o excluir_pedido e a edição', () => {
    expect(fn).toContain('"IncluirPedido"');
    expect(exclusao).toContain('.rpc("sales_order_excluir_conferido"');
    expect(exclusao.length).toBeGreaterThan(1500);
    expect(edicao).toContain('existingOrder');
  });

  it('o aviso do PV reconciliado compara carrinho × PV e LANÇA depois da RPC atômica', () => {
    const rpc = fn.indexOf('.rpc("atp_confirmar_pv"');
    const aviso = fn.indexOf('avisoPvReconciliado(comparacaoPv, wb, omie_pedido_id)');
    expect(aviso, 'REGRESSÃO: PV reconciliado divergente volta a ser sucesso silencioso').toBeGreaterThan(rpc);
    expect(fn.slice(aviso, aviso + 120)).toMatch(/if \(aviso\) throw new Error\(aviso\)/);
    expect(fn).toMatch(/reconciled: true, consulta \};\s*comparacaoPv = compararCarrinhoPv\(items, consulta\);/);
  });

  // PR 2.5 (rodada 3, "reenvio honesto"): a data prometida do PV reconciliado é conferida, e o
  // `omie_payload` local grava o PV que o Omie TEM — não o payload que ele recusou como duplicata.
  it('o PV reconciliado confere a previsão de entrega e grava o PV do Omie como payload', () => {
    expect(fn, 'REGRESSÃO: data prometida trocada no reenvio volta a ser sucesso calado')
      .toMatch(/comparacaoPv = compararCarrinhoPv\(items, consulta\);\s*comparacaoPrevisao = compararPrevisaoEntregaPv\(previsaoEntrega, consulta\);\s*payloadGravado = payloadDoPvReconciliado\(consulta\);/);
    expect(fn, 'REGRESSÃO: o write-back atômico volta a gravar o payload recusado').toContain('p_omie_payload: payloadGravado,');
    expect(fn, 'REGRESSÃO: o write-back legado volta a gravar o payload recusado').toContain('omie_payload: payloadGravado,');
    expect(fn).not.toMatch(/omie_payload: payload,|p_omie_payload: payload,/);
  });
  it('a data divergente só AVISA (não lança: lançar pulava a OP da Colacor) e o aviso sai nos 2 retornos', () => {
    expect(fn).toContain('const avisoPrevisao = avisoPrevisaoEntregaPv(comparacaoPrevisao, omie_pedido_id);');
    expect(fn, 'REGRESSÃO: data divergente volta a lançar e pular a OP').not.toMatch(/throw new Error\(avisoPrevisao\)/);
    expect(fn.match(/return \{ omie_pedido_id, omie_numero_pedido, aviso_previsao: avisoPrevisao \};/g) ?? []).toHaveLength(2);
  });

  it('a edição de pedido reconciliado divergente é recusada antes do gate de aumento', () => {
    expect(edicao, 'REGRESSÃO: editar pedido com PV divergente compara carrinho × pedido e solta a reserva')
      .toMatch(/if \(edicaoBloqueadaPorPvDivergente\([\s\S]*?\)\) \{\s*throw new Error\(/);
  });

  it('a exclusão sem PID consulta a chave PV_<id> ANTES do DELETE e recusa quando o PV existe', () => {
    const consulta = exclusao.indexOf('"ConsultarPedido", { codigo_pedido_integracao: cCodIntPed }');
    const del = exclusao.indexOf('.rpc("sales_order_excluir_conferido"');
    expect(consulta, 'REGRESSÃO: excluir sem PID voltou a apagar sem consultar o Omie').toBeGreaterThan(-1);
    expect(consulta).toBeLessThan(del);
    const existe = exclusao.indexOf('consulta.tipo === "existe"');
    expect(existe).toBeGreaterThan(consulta);
    expect(exclusao.slice(existe, del), 'PV achado: recupera o vínculo e LANÇA (não apaga)').toMatch(/\.rpc\("atp_confirmar_pv"[\s\S]*throw new Error\(/);
    expect(exclusao, 'a janela de envio em curso precede a consulta').toMatch(/JANELA_ENVIO_EM_CURSO_MS[\s\S]*"ConsultarPedido"/);
  });

  // Codex 2026-11-20 (P1, corrida envio × exclusão): o DELETE físico é o da RPC condicionada ao claim
  // do envio, e o envio reivindica o pedido (RECUSANDO sem o claim) ANTES do IncluirPedido.
  it('exclusão só apaga pela RPC condicionada; o envio reivindica o pedido antes de criar no Omie', () => {
    expect(exclusao, 'REGRESSÃO: DELETE solto de sales_orders voltou ao excluir_pedido').not.toMatch(/\.delete\(\)/);
    const rpcDel = exclusao.slice(exclusao.indexOf('.rpc("sales_order_excluir_conferido"'));
    // v1.55: o veredito do desfecho mora em ./edicao-omie.ts `recusaDaExclusao` (testado no Deno, desfecho a
    // desfecho); aqui, que a edge o aplica e LANÇA, e que a identidade provada chega à RPC.
    expect(rpcDel, 'desfecho da exclusão sem veredito estrito').toMatch(/recusaDaExclusao\(desfechoDel\)[\s\S]{0,60}throw new Error\(recusaDel\)/);
    expect(rpcDel, 'a intenção de orçamento chega à RPC').toMatch(/p_somente_orcamento: somenteOrcamento/);
    expect(rpcDel, 'a identidade provada (conta, PV) chega à RPC').toMatch(/p_account: orderData\.account[\s\S]{0,80}p_omie_pedido_id: orderData\.omie_pedido_id/);
    const criar = removerComentarios(src.slice(src.indexOf('case "criar_pedido": {'), src.indexOf('case "excluir_pedido": {')));
    // v1.53: o claim é o CONFERIDO pelos itens (migration 20261126190127); o antigo fica só para a v1.51.
    const claim = criar.indexOf('.rpc("sales_order_reivindicar_envio_conferido"');
    const envio = criar.indexOf('await criarPedidoVenda(');
    expect(claim, 'REGRESSÃO: criar_pedido sem claim do envio').toBeGreaterThan(-1);
    expect(claim, 'o claim precede o envio ao Omie').toBeLessThan(envio);
    const entre = criar.slice(claim, envio);
    expect(entre, 'falha da RPC de claim RECUSA').toMatch(/if \(claimErr\) \{\s*throw new Error\(/);
    expect(entre, 'o claim confere os itens QUE VÃO ao Omie (itensEnvio), não os do body cru').toMatch(/p_itens: itensEnvio\.map\(/);
    expect(entre, 'pedido alterado LANÇA (caller antigo lê blocked desconhecido como sucesso)').toMatch(
      /if \(claimVeredito === "pedido_alterado"\) \{\s*throw new Error\(mensagemPedidoAlterado\(sales_order_id\)\);\s*\}/,
    );
    expect(entre, 'o claim exige a versão lida ANTES do gate ATP').toMatch(/p_versao: versaoLida,/);
    expect(entre, 'a cor da tinta entra na conferência').toMatch(/tint_cor_id: \(it as \{ tint_cor_id\?: unknown \}\)\.tint_cor_id \?\? null,/);
    // A versão e a pré-checagem vêm ANTES do gate ATP (que reserva sobre a linha) — Codex, achado 1.
    const versao = criar.indexOf('const versaoLida = ');
    const preCheca = criar.indexOf('if (!mesmosItensDeEnvio(');
    const atp = criar.indexOf('"atp_gate_pedido"');
    expect(versao, 'a versão é lida no criar_pedido').toBeGreaterThan(-1);
    expect(atp, 'sentinela: achei o gate ATP').toBeGreaterThan(-1);
    expect(versao, 'a versão é lida ANTES do gate ATP').toBeLessThan(atp);
    expect(preCheca, 'a pré-checagem recusa ANTES de reservar estoque').toBeGreaterThan(versao);
    expect(preCheca, 'a pré-checagem recusa ANTES de reservar estoque').toBeLessThan(atp);
    expect(criar.slice(preCheca, preCheca + 160), 'pré-checagem divergente LANÇA').toMatch(/throw new Error\(mensagemPedidoAlterado\(sales_order_id\)\)/);
    expect(entre, 'qualquer outro veredito que não "reivindicado" RECUSA').toMatch(/if \(claimVeredito !== "reivindicado"\) \{\s*throw new Error\(/);
    expect(criar, 'REGRESSÃO: a v1.53 voltou ao claim sem conferência').not.toMatch(/\.rpc\("sales_order_reivindicar_envio",/);
  });

  // Claim conferido (v1.53), Codex r2 #2: a recusa `[pedido_alterado]` é ANTES do IncluirPedido — o
  // pedido programado não pode marcá-la como [OMIE-INCERTO] (travaria o "Cancelar"), mas também não
  // pode apagar a incerteza HERDADA de uma tentativa anterior.
  it('pedido programado: recusa [pedido_alterado] não marca incerteza nova e preserva a herdada', () => {
    const pp = readFileSync(resolve(__dirname, '../../supabase/functions/pedido-programado-enviar/index.ts'), 'utf-8');
    const claimTs = readFileSync(resolve(__dirname, '../../supabase/functions/omie-vendas-sync/claim-conferido.ts'), 'utf-8');
    const marcaPp = pp.match(/export const PEDIDO_ALTERADO_MARK = '([^']+)';/)?.[1];
    const marcaVendas = claimTs.match(/export const MARCA_PEDIDO_ALTERADO = "([^"]+)";/)?.[1];
    expect(marcaPp, 'PARIDADE: a marca do programado é a mesma que a omie-vendas-sync lança').toBe(marcaVendas);
    expect(marcaPp).toBe('[pedido_alterado]');
    const codigo = removerComentarios(pp);
    // Codex r3: a incerteza herdada é lida NO claim (a listagem pode estar velha) e toda saída de
    // erro pós-claim a preserva.
    expect(codigo, 'o claim devolve o erro_motivo fresco').toMatch(/\.in\("status", \["agendado", "erro"\]\)\s*\.select\("sales_orders_map, erro_motivo"\)/);
    expect(codigo, 'a incerteza herdada vem do claim').toMatch(
      /const incertoHerdado = \(envioFresco\.erro_motivo \?\? ""\)\.includes\(OMIE_INCERTO_MARK\);/,
    );
    expect(codigo).toMatch(/let tentouOmie = incertoHerdado;/);
    expect(codigo, 'nenhuma leitura da listagem decide a incerteza').not.toMatch(/envio\.erro_motivo/);
    const inicioClaim = codigo.indexOf('const incertoHerdado');
    const inicioLaco = codigo.indexOf('for (const [account, itensGrupo]');
    expect(inicioClaim).toBeGreaterThan(-1);
    expect(inicioLaco).toBeGreaterThan(inicioClaim);
    expect(codigo.slice(inicioClaim, inicioLaco), 'toda saída de erro pós-claim passa pelo falha() que preserva a marca').not.toMatch(/return \{ ok: false/);
    expect(codigo.slice(inicioClaim, inicioLaco).match(/return falha\(/g)?.length, 'as 5 saídas pós-claim').toBe(5);
    const ramo = codigo.indexOf('String(body?.error ?? "").includes(PEDIDO_ALTERADO_MARK)');
    const generico = codigo.indexOf('if (!resp.ok || body?.error) throw new Error(`criar_pedido ${account} falhou');
    expect(ramo, 'o ramo da recusa conferida existe').toBeGreaterThan(-1);
    expect(ramo, 'o ramo vem ANTES do throw genérico').toBeLessThan(generico);
    expect(codigo.slice(ramo, generico), 'a recusa restaura a incerteza de ANTES desta chamada').toMatch(/tentouOmie = tentouAntes;\s*throw new Error\(/);
  });

  // Codex 2026-11-20 (P1): sem rastro ATP a consulta indeterminada SEGUIA para o DELETE físico.
  it('consulta indeterminada RECUSA sempre — com ou sem rastro ATP (só a ausência afirmada apaga)', () => {
    const ini = exclusao.indexOf('if (consulta.tipo === "indeterminado") {');
    expect(ini, 'sentinela: achei o ramo indeterminado').toBeGreaterThan(-1);
    const fim = exclusao.indexOf('if (consulta.tipo === "existe")', ini);
    const ramo = exclusao.slice(ini, fim);
    expect(ramo, 'REGRESSÃO: o ramo indeterminado não lança').toMatch(/throw new Error\(/);
    // o throw não pode ficar condicionado ao rastro: tira os `if (...) { ... }` aninhados (contando
    // chaves — o corpo tem `${...}`) e exige que o throw SOBREVIVA no nível do ramo
    const semIfs = (() => {
      let corpo = ramo.slice('if (consulta.tipo === "indeterminado") {'.length);
      for (let i = corpo.search(/\bif\s*\(/); i > -1; i = corpo.search(/\bif\s*\(/)) {
        let j = corpo.indexOf('{', i);
        // `if` sem chaves (ex.: `if (x) throw ...`) não é removível: sobra e reprova abaixo
        if (j === -1 || corpo.slice(i, j).includes(';')) break;
        let prof = 1;
        while (prof > 0 && ++j < corpo.length) prof += corpo[j] === '{' ? 1 : corpo[j] === '}' ? -1 : 0;
        corpo = corpo.slice(0, i) + corpo.slice(j + 1);
      }
      return corpo;
    })();
    expect(semIfs, 'REGRESSÃO: a recusa voltou a depender do rastro ATP').toMatch(/throw new Error\(/);
    // nada condicional sobra no nível do ramo: `if` sem chaves, ternário ou `&&` antes do throw
    expect(semIfs, 'REGRESSÃO: condicional sem chaves no ramo indeterminado').not.toMatch(/\bif\s*\(|\?[^.]|&&/);
    expect(ramo, 'REGRESSÃO: o ramo voltou a "seguir" para o DELETE').not.toMatch(/seguindo/);
  });
});

// ── Exclusão de pedido no Omie (2026-10-11, founder + Codex): o app NÃO cancela no ERP ──
// `produtos/pedido/` não tem CancelarPedido: a edge chamava um método inexistente, caía no catch e
// apagava só o registro do app com o PV vivo. O cancelamento documentado cancela NF-e/contas a receber
// de pedido faturado, sem proteção contra o faturamento concorrente. Comportamento: atp-pv-omie_test.ts.
describe('guardrail money-path: excluir pedido não finge cancelar no Omie', () => {
  const src = read('supabase/functions/omie-vendas-sync/index.ts');
  const ex = src.indexOf('case "excluir_pedido": {');
  const exclusao = removerComentarios(src.slice(ex, src.indexOf('case "sync_pedidos": {', ex)));

  it('sentinela: recortou o excluir_pedido', () => {
    expect(exclusao).toContain('.rpc("sales_order_excluir_conferido"');
  });

  it('nenhuma chamada de cancelamento/exclusão no Omie dentro do excluir_pedido', () => {
    expect(exclusao, 'REGRESSÃO: voltou a chamar método de cancelamento/exclusão no Omie')
      .not.toMatch(/"(CancelarPedido|CancelarPedidoVenda|ExcluirPedido)"/);
  });

  it('pedido com PID só sai com o veredito (canônica cancelada; importado nunca), ANTES do DELETE', () => {
    const v = exclusao.indexOf('vereditoExclusaoNoOmie(');
    expect(v).toBeGreaterThan(-1);
    expect(v).toBeLessThan(exclusao.indexOf('.rpc("sales_order_excluir_conferido"'));
    expect(exclusao).toMatch(/if \(!veredito\.permitido\) throw new Error\(/);
  });

  it('a identidade vem do banco: leitura que falha RECUSA (sem default de conta)', () => {
    expect(exclusao).toMatch(/if \(orderErr\) throw new Error\(/);
    expect(exclusao, 'o default "oben" por omissão voltou').not.toMatch(/=== "colacor"\) \? "colacor" : "oben"/);
  });
});

describe('guardrail money-path: `reprocess_operational_orders` (cron da Colacor) é SÓ pedidos', () => {
  // O status dos pedidos da Colacor ficou congelado de jun a out/2026 porque o reconciliador só
  // rodava para a Oben (docs/historico/status-pedidos-colacor-congelado.md). O cron dela usa esta
  // ação, e não `reprocess_operational`, porque esta NÃO pode tocar estoque nem custo: o
  // `reprocessInventory` faz upsert em product_costs, e para a Colacor seria um escritor a mais do
  // CMC (o dono é o syncInventory). Se alguém "simplificar" a ação chamando o inventário, o CMC da
  // Colacor ganha um segundo escritor sem alarme nenhum.
  const src = removerComentarios(read('supabase/functions/sync-reprocess/index.ts'));
  const ini = src.indexOf('case "reprocess_operational_orders"');
  const corpo = src.slice(ini, src.indexOf('case "', ini + 10));

  it('existe, e roda só reprocessOrders gravando como operational', () => {
    expect(ini, 'a ação reprocess_operational_orders sumiu da edge').toBeGreaterThan(-1);
    expect(corpo).toMatch(/reprocessOrders\(\s*supabaseAdmin,\s*account as Account,\s*windowDays,\s*"operational"\s*\)/);
  });

  it('NUNCA chama inventário nem produtos (escritores de product_costs)', () => {
    expect(corpo).not.toContain('reprocessInventory');
    expect(corpo).not.toContain('reprocessProducts');
  });

  it('respeita o mesmo kill switch do operacional', () => {
    expect(corpo).toContain('cfg.operational_enabled');
  });
});

// ── A4 (fin-next-best-action): caixa desconhecido não vira R$0 (plano v6 C1) ─────────────────────────
// A edge fazia `dias_cobertura ?? 0` / `saldo_tesouraria ?? 0` no transporte da A1 e `disponivel ?? 0`
// na fila: cobertura null ("sem base de saída") com saldo 10.000 virava "R$0 disponível, confiança
// alta". O helper (fila + transporte) mora num bloco MIRROR copiado VERBATIM para ./fila.ts — a
// paridade pega a reversão do Lovable e a cópia que deriva; o wiring prova que o handler USA o
// transporte (o produto de `caixaDaA1` chega ao mapa de caixa) e não reabre o `?? 0` cru.
describe('guardrail money-path: A4 sem caixa fabricado (fin-next-best-action, plano v6 C1)', () => {
  const NBA_SRC = 'src/lib/financeiro/next-best-action-helpers.ts';
  const NBA_FILA = 'supabase/functions/fin-next-best-action/fila.ts';
  const NBA_INDEX = 'supabase/functions/fin-next-best-action/index.ts';
  const NBA_ORQ = 'supabase/functions/fin-next-best-action/orquestracao.ts';

  it('PARIDADE: o bloco a4-fila é idêntico em src × edge', () => {
    const fonte = mirrorBlockNamed(read(NBA_SRC), 'a4-fila');
    expect(fonte.length, 'sentinela: bloco da fonte vazio').toBeGreaterThan(2_000);
    expect(fonte, 'sentinela: o bloco não contém o transporte').toContain('function caixaDaA1(');
    expect(mirrorBlockNamed(read(NBA_FILA), 'a4-fila'), 'fila.ts divergiu do helper de src/ — recopie o bloco inteiro').toBe(fonte);
  });

  it('WIRING: o handler entrega as respostas cruas à orquestração, que passa a A1 por caixaDaA1', () => {
    const handler = removerComentarios(read(NBA_INDEX));
    expect(vereditoFronteira(handler, 'montarRespostaA4')).toBe('ok');
    expect(handler).toMatch(/const result = montarRespostaA4\(\{[^}]*cashResults[^}]*\}\);\s*return jsonResponse\(result, 200\)/);
    const orq = removerComentarios(read(NBA_ORQ));
    expect(vereditoFronteira(orq, 'caixaDaA1')).toBe('ok');
    expect(orq).toMatch(/caixaPorEmpresa\[empresa\] = caixaDaA1\(cash, input\.reservaDiasMin\)/);
  });

  it('REGRESSÃO: nenhum `?? 0` sobre saldo/cobertura/disponível no handler nem no helper', () => {
    for (const f of [NBA_INDEX, NBA_ORQ, NBA_FILA]) {
      const codigo = removerComentarios(read(f));
      expect(codigo, `${f}: voltou a fabricar caixa com ?? 0`).not.toMatch(/(dias_cobertura|saldo_tesouraria|disponivel)\s*\?\?\s*0\b/);
    }
  });
});

// ── Crédito-IA 6b: gate v2 EFETIVO dormente nas 2 vias de pedido (2026-11-26) ──
// Com o flag desligado a RPC devolve `desligado` e o envio segue o caminho de hoje (gate-v2_test.ts).
// Aqui a ORDEM: em cada `case`, depois do piso (e de tint/ATP na criação) e ANTES da 1ª mutação
// (claim/IncluirPedido na criação; ExcluirItemPedido na edição). Segura = throw, nunca `blocked` novo.
describe('omie-vendas-sync — gate v2 efetivo (6b)', () => {
  const src = removerComentarios(read(VENDAS));
  const criar = blocoCriarPedido(src);
  const alterar = src.match(/case "alterar_pedido": \{[\s\S]*?\n {6}case "/)?.[0] ?? '';

  it('criar_pedido: v2 depois de piso, tint e ATP; antes do claim e do IncluirPedido', () => {
    const v2 = criar.indexOf('await gateV2Efetivo(');
    expect(v2, 'gateV2Efetivo sumiu do criar_pedido').toBeGreaterThan(-1);
    for (const antes of ['await gateCredito(', 'await gateTintPreco(', '"atp_gate_pedido"', 'await registrarRevisao(']) {
      const i = criar.indexOf(antes);
      expect(i, `${antes} sumiu do criar_pedido`).toBeGreaterThan(-1);
      expect(i, `o v2 roda antes de ${antes}`).toBeLessThan(v2);
    }
    // O que importa é o THROW, não só a chamada (Codex diff P2: mover o throw para depois do claim
    // passava verde): a recusa tem de sair antes do claim e do IncluirPedido.
    const parada = criar.indexOf('if (!creditoV2.segue) throw new Error(creditoV2.mensagem);');
    expect(parada, 'a parada do v2 sumiu do criar_pedido').toBeGreaterThan(v2);
    for (const depois of ['"sales_order_reivindicar_envio_conferido"', 'await criarPedidoVenda(']) {
      const i = criar.indexOf(depois);
      expect(i, `${depois} sumiu do criar_pedido`).toBeGreaterThan(-1);
      expect(parada, `a parada do v2 vem depois de ${depois} — chegaria tarde`).toBeLessThan(i);
    }
    expect(criar).toMatch(/revisao: revisaoCriacao\?\.revisao \?\? null/);
    expect(criar, 'o v2 que segura tem de LANÇAR (blocked novo é lido como sucesso por bundle antigo)')
      .toMatch(/if \(!creditoV2\.segue\) throw new Error\(creditoV2\.mensagem\);/);
  });

  it('alterar_pedido: v2 FORA do edicaoExigeGate, depois do piso e antes da fase destrutiva', () => {
    expect(alterar, 'bloco do alterar_pedido não encontrado').not.toBe('');
    const v2 = alterar.indexOf('await gateV2Efetivo(');
    expect(v2, 'gateV2Efetivo sumiu do alterar_pedido').toBeGreaterThan(-1);
    const piso = alterar.indexOf('await gateCredito(');
    expect(piso).toBeGreaterThan(-1);
    expect(piso, 'o v2 roda antes do piso').toBeLessThan(v2);
    const parada = alterar.indexOf('if (!creditoV2Edit.segue) throw new Error(creditoV2Edit.mensagem);');
    expect(parada, 'a parada do v2 sumiu do alterar_pedido').toBeGreaterThan(v2);
    for (const depois of ['"ExcluirItemPedido"', '"IncluirItemPedido"', '"AlterarPedidoVenda"']) {
      const i = alterar.indexOf(depois);
      expect(i, `${depois} sumiu do alterar_pedido`).toBeGreaterThan(-1);
      expect(parada, `a parada do v2 vem depois de ${depois} — o Omie já teria mudado`).toBeLessThan(i);
    }
    // Fora do `if (edicaoExigeGate(...)) { ... }`: o bloco do if fecha antes do v2.
    const ifGate = alterar.indexOf('if (edicaoExigeGate(');
    const trecho = alterar.slice(ifGate, v2);
    const abre = (trecho.match(/\{/g) ?? []).length;
    const fecha = (trecho.match(/\}/g) ?? []).length;
    expect(abre, 'o v2 ficou DENTRO do if edicaoExigeGate (Codex Q3)').toBe(fecha);
    expect(alterar).toMatch(/revisao: revisaoEdicao\?\.revisao \?\? null/);
    expect(alterar).toMatch(/if \(!creditoV2Edit\.segue\) throw new Error\(creditoV2Edit\.mensagem\);/);
  });
});

// ── omie-financeiro v1.31: passada por DATA DE INCLUSÃO no fim do ciclo de movimentos ──────────────
// Baixa lançada hoje com pagamento > 3 meses atrás caía fora do filtro de data_movimento do incremental, para
// sempre (3 baixas de agosto incluídas em 29/11–02/12/2026; conferência N1 de ago/26). A lógica é provada em
// Deno (inclusao-movimentos_test.ts); aqui, a fiação que o módulo puro não enxerga.
describe('guardrail money-path: passada por inclusão (omie-financeiro v1.31)', () => {
  const src = () => removerComentarios(read('supabase/functions/omie-financeiro/index.ts'));
  it('roda só com o ciclo incremental FECHADO, depois do cursor e ANTES da re-foto', () => {
    const s = src();
    const caso = s.slice(s.indexOf('case "sync_movimentacoes":'), s.indexOf('case "calcular_dre":'));
    expect(count(caso, 'inclusaoMovimentosDaEmpresa('), 'uma chamada só').toBe(1);
    const cursor = caso.indexOf('await writeCursor(supabase, co, "movimentacoes"');
    const inclusao = caso.indexOf('inclusaoMovimentosDaEmpresa(');
    const refoto = caso.indexOf('refotoPagtoParcialDaEmpresa(');
    expect(inclusao, 'depois do cursor').toBeGreaterThan(cursor);
    expect(refoto, 'antes da re-foto').toBeGreaterThan(inclusao);
    expect(caso.slice(cursor, inclusao)).toMatch(/const fechouIncremental = r\.complete === true && !backfillDesde && !filtro_data_ate;/);
    expect(caso.slice(cursor, inclusao + 80)).toMatch(/fechouIncremental \? await inclusaoMovimentosDaEmpresa\(supabase, co\) : null/);
  });
  it('filtra no OMIE por inclusão, grava pelo caminho do incremental, nunca marca ausência', () => {
    const s = src();
    const fn = s.slice(s.indexOf('async function inclusaoMovimentosDaEmpresa('), s.indexOf('async function refotoPagtoParcialDaEmpresa('));
    expect(fn.length, 'inclusaoMovimentosDaEmpresa não encontrada').toBeGreaterThan(100);
    expect(fn).toMatch(/dDtIncDe: paraDataOmie\(janela\.de\), dDtIncAte: paraDataOmie\(janela\.ate\)/);
    expect(fn).toMatch(/resfriamentoPendenteMs\([\s\S]*?if \(orcamentoRestanteMs\(\) - pendente < REFOTO_RESERVA_PAGINA_MS\) return SEM_TEMPO;[\s\S]*?await callOmie\(/);
    expect(fn).toMatch(/await gravarItensMovimento\(db, company, itens, sensorColapso, `inclusão p\$\{pagina\}`\)/);
    expect(fn, 'sem corte por data_movimento').not.toMatch(/data_movimento/);
    expect(fn, 'nunca marca ausência').not.toMatch(/marcarAusencia|ausente_omie_desde/);
  });
});

// ── omie-financeiro v1.29: a re-foto dos PAGTO PARCIAL roda no FIM do ciclo de movimentos ──────────
// No início (v1.26) a trava do Omie depois das páginas vazias da re-foto derrubou a 1ª chamada do
// incremental (REDUNDANT, colacor_sc 02/12/2026 03:36Z). docs/historico/pagto-parcial-pago-atestado-no-sync.md.
describe('guardrail money-path: re-foto PAGTO PARCIAL depois do incremental (omie-financeiro)', () => {
  it('a chamada vem DEPOIS de syncMovimentacoes + writeCursor e só com o ciclo fechado', () => {
    const src = removerComentarios(read('supabase/functions/omie-financeiro/index.ts'));
    const caso = src.slice(src.indexOf('case "sync_movimentacoes":'), src.indexOf('case "calcular_dre":'));
    expect(caso.length, 'case sync_movimentacoes não encontrado').toBeGreaterThan(100);
    expect(count(caso, 'refotoPagtoParcialDaEmpresa('), 'uma chamada só').toBe(1);
    const refoto = caso.indexOf('refotoPagtoParcialDaEmpresa(');
    const sync = caso.indexOf('await syncMovimentacoes(');
    const cursor = caso.indexOf('await writeCursor(supabase, co, "movimentacoes"');
    expect(sync, 'syncMovimentacoes').toBeGreaterThan(-1);
    expect(cursor, 'writeCursor').toBeGreaterThan(sync);
    expect(refoto, 'a re-foto antecede o incremental (trava do Omie derruba a 1ª chamada)').toBeGreaterThan(cursor);
    expect(caso.slice(cursor, refoto)).toMatch(/r\.complete === true && !backfillDesde && !filtro_data_ate/);
  });

  // v1.30 (Codex P1/P2): o que o módulo puro não enxerga — a fiação no index.ts.
  it('v1.30: budget por PÁGINA, CP segurado pelo CR interrompido, pausa por resfriamento não vira erro', () => {
    const src = removerComentarios(read('supabase/functions/omie-financeiro/index.ts'));
    const fn = src.slice(src.indexOf('async function refotoPagtoParcialDaEmpresa('), src.indexOf('async function syncMovimentacoes('));
    expect(fn.length, 'refotoPagtoParcialDaEmpresa não encontrada').toBeGreaterThan(100);
    // v1.32: a leitura por título saiu do closure para `listarPaginaPorTitulo` (re-foto + confirmação de ausência).
    expect(fn.slice(fn.indexOf('listarPagina:'), fn.indexOf('gravar:')), 'a re-foto lê pela leitura dirigida comum').toMatch(
      /listarPagina: \(codigo, pagina\) => listarPaginaPorTitulo\(company, codigo, pagina, "Refoto"\)/,
    );
    const listar = src.slice(src.indexOf('async function listarPaginaPorTitulo('), src.indexOf('async function refotoPagtoParcialDaEmpresa('));
    expect(listar.length, 'listarPaginaPorTitulo não encontrada').toBeGreaterThan(100);
    expect(listar, 'confere o budget (com o resfriamento pendente) ANTES do callOmie').toMatch(
      /resfriamentoPendenteMs\([\s\S]*?if \(orcamentoRestanteMs\(\) - pendente < REFOTO_RESERVA_PAGINA_MS\) return SEM_TEMPO;[\s\S]*?await callOmie\(/,
    );
    expect(fn, 'uma ótica interrompida segura a outra (trava da conta)').toMatch(/saida\.CR\?\.interrompido === true \|\| saida\.CP\?\.interrompido === true/);
    expect(fn, 'ótica que vai primeiro é sorteada').toMatch(/sementeAleatoria\(\) % 2 === 0 \? oticas : \[oticas\[1\], oticas\[0\]\]/);
    expect(fn, 'foto renovada medida no que FOI ao upsert').toMatch(/gravarItensMovimento\([^;]*, enviadas\);[\s\S]*?renovouFotoDoTitulo\(tipo, codigo, linhas, enviadas\)/);
    expect(listar, 'só a re-foto corta tentativa após o budget; null com budget esgotado = adiado').toMatch(
      /\{ cortarTentativaAposBudget: true \},[\s\S]*?if \(!r\) return isTimeBudgetExhausted\(\) \? SEM_TEMPO : null;/,
    );
    // v1.31: o 2º chamador é a passada por inclusão (mesma política de budget por página) — e só ele.
    expect(count(src, 'cortarTentativaAposBudget: true'), 'só a leitura por título e a passada por inclusão ligam a opção').toBe(2);
    const inclusao = src.slice(src.indexOf('async function inclusaoMovimentosDaEmpresa('), src.indexOf('async function listarPaginaPorTitulo('));
    expect(inclusao.length, 'inclusaoMovimentosDaEmpresa precede listarPaginaPorTitulo').toBeGreaterThan(100);
    expect(count(inclusao, 'cortarTentativaAposBudget: true'), 'o 2º chamador é a passada por inclusão').toBe(1);
    expect(fn, 'fila rotacionada por semente aleatória').toMatch(/rotacionar\(codigosComFotoVencendo\([^;]*\), sementeAleatoria\(\)\)/);
    const mov = src.slice(src.indexOf('async function syncMovimentacoes('));
    expect(mov.slice(0, mov.indexOf('listaOmie<OmieMovimento>(result')), 'null por resfriamento = pausa (break), não throw').toMatch(
      /if \(!result\) \{\s*if \(isTimeBudgetExhausted\(\) \|\| resfriamentoPendenteMs\(`\$\{company\}:financas\/mf\/:ListarMovimentos`, ultimaRespostaVaziaOmie, Date\.now\(\)\) > 0\) break;/,
    );
  });
});

describe('guardrail money-path: parcela irmã só na RE-FOTO, nunca na confirmação de ausência (omie-financeiro v1.33, Codex P0/P2)', () => {
  it('index.ts confirma ausência com lerTitulo ESTRITO e a re-foto passa aceitarIrmas: true uma vez só', () => {
    const idx = readFileSync('supabase/functions/omie-financeiro/index.ts', 'utf8');
    const refoto = readFileSync('supabase/functions/omie-financeiro/refoto-pagto-parcial.ts', 'utf8');
    expect(idx, 'nenhum chamador do index aceita irmã — a ausência perderia prova de vida').not.toMatch(/aceitarIrmas/);
    expect(idx, 'confirmação chama lerTitulo sem opções').toMatch(/lerTitulo: \(codigo\) => lerTitulo\(codigo, \{ listarPagina: [^}]*\}\)\s*,/);
    expect(refoto.split('aceitarIrmas: true').length - 1, 'só a re-foto aceita irmã').toBe(1);
    expect(refoto, 'a re-foto lê com irmãs').toMatch(/await lerTitulo\(codigo, deps, \{ aceitarIrmas: true \}\)/);
  });
});

describe('guardrail money-path: foto sem nCodBaixa do título/previsão fora da eleição de ausência (omie-financeiro v1.34)', () => {
  it('index.ts seleciona omie_ncodbaixa e filtra por elegivelParaAusencia ANTES de montar a candidata', () => {
    const idx = removerComentarios(read('supabase/functions/omie-financeiro/index.ts'));
    expect(idx, 'a seleção lê o nCodBaixa como texto').toMatch(/ncodbaixa:omie_ncodbaixa::text/);
    const laco = idx.slice(idx.indexOf('const candidatas: Candidata[] = [];'), idx.indexOf('const confirmacao = await confirmarAusencias'));
    expect(laco.length, 'o laço das candidatas existe').toBeGreaterThan(0);
    const filtro = laco.indexOf('if (!elegivelParaAusencia(l))');
    expect(filtro, 'a foto sai antes do push').toBeGreaterThan(-1);
    expect(filtro, 'o filtro vem antes do push da candidata').toBeLessThan(laco.indexOf('candidatas.push('));
    expect(count(idx, 'fotos_fora_da_eleicao'), 'a contagem sai nos dois resultados e no log').toBe(3);
  });
});

// B7 (P3-c da revisão do B6, 2.2 recibo por conta): a COLA entre o index.ts e o classificador. O `recibo-pv_test.ts`
// prova o `ehRecusaDefinitivaOmie` isolado, mas o index.ts é quem o liga ao `enviarPvPorRecibo` dentro do
// `depsReciboPv` — e trocá-lo por `() => true` (todo erro vira `recusado`, o resolver perde a espera do PV tardio) ou
// `() => false` (recusa de negócio prende o vendedor 10 min) não deixava nada vermelho. A Deno não importa o index.ts
// (sobe o serve), então o assert é textual sobre o código SEM comentários.
describe('guardrail money-path: recibo por conta — depsReciboPv liga o classificador de recusa real', () => {
  const codigo = removerComentarios(read(VENDAS));
  const inicio = codigo.indexOf('function depsReciboPv(');
  const fim = inicio >= 0 ? codigo.indexOf('\n}\n', inicio) : -1;
  const corpo = inicio >= 0 && fim > inicio ? codigo.slice(inicio, fim) : '';

  it('sentinela: achou o corpo do depsReciboPv (com os deps do despacho)', () => {
    expect(inicio).toBeGreaterThanOrEqual(0);
    expect(corpo).toContain('registrarDespacho');
    expect(corpo).toContain('incluirPedido');
  });

  it('ehRecusaDefinitiva é EXATAMENTE o ehRecusaDefinitivaOmie importado do recibo-pv.ts (uma ligação, sem lambda)', () => {
    expect(count(corpo, 'ehRecusaDefinitiva')).toBe(2); // a chave e o valor
    expect(corpo).toMatch(/\behRecusaDefinitiva:\s*ehRecusaDefinitivaOmie\s*,/);
    expect(codigo).toMatch(/import\s*\{[^}]*\behRecusaDefinitivaOmie\b[^}]*\}\s*from\s*["']\.\/recibo-pv\.ts["']/);
    // Ninguém reatribui o nome nem liga outro classificador em outro ponto do index.
    expect(codigo).not.toMatch(/\b(const|let|var|function)\s+ehRecusaDefinitivaOmie\b/);
    expect(count(codigo, 'ehRecusaDefinitiva:')).toBe(1);
    // Revisão Fable do B7 (P3-3): sem atribuição posterior, shorthand/spread, chave computada ou alias no import —
    // no index inteiro o nome aparece SÓ 3× (o import, a chave e o valor).
    expect(count(codigo, 'ehRecusaDefinitiva')).toBe(3);
    expect(codigo).not.toMatch(/\bas\s+ehRecusaDefinitivaOmie\b/);
  });
});
