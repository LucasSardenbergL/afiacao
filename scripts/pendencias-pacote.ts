#!/usr/bin/env bun
/**
 * pendencias-pacote.ts — o PACOTE DE ENTREGA de uma leva, com a ordem entre camadas como GATE.
 *
 * ## Por que existe
 *
 * `docs/historico/ordem-entre-camadas-do-mesmo-pr.md` (#2285) mediu o buraco e nomeou os três donos
 * que não o cobrem:
 *
 *   · `pendencias:deploy`  compara bundle servido × main — **não abre `supabase/migrations/`**;
 *   · `audit:migrations`   inventaria migrations — **não sabe que uma edge foi ao ar dependendo de uma**;
 *   · o cabeçalho da migration declara a ordem — **em prosa, para um humano que talvez não a abra**.
 *
 * O resultado medido: a edge do #2285 serviu **≥2h25** chamando uma RPC que não existia. Ninguém
 * desobedeceu à ordem — ninguém foi perguntado. O doc fechou pedindo o que falta aqui:
 *
 *   > a dependência tem de existir como ARTEFATO VERIFICÁVEL, não como parágrafo.
 *
 * ## O que este script acrescenta ao que já existia
 *
 * `preflight:rpcs` já sabe QUAIS RPCs uma edge chama e já EMITE a query de cruzamento com prod.
 * Mas emitir a query é a mesma prosa executável do cabeçalho: alguém tem de rodá-la, e no #2285
 * ninguém rodou. Este script **roda** (leitura é minha, via `psql-ro`), **julga** fail-closed
 * (`lib/precondicao-banco.ts`) e **recusa emitir a colagem da edge** enquanto o banco não estiver
 * pronto — que é a única forma da ordem virar gate em vez de recomendação.
 *
 * A ordem que ele impõe é a do desenho: **DDL primeiro, edge depois, Publish por último.**
 *
 * ## O que ele deliberadamente NÃO faz
 *
 * · **Não decide se a edge precisa de deploy.** Quem decide é o ledger (`pendencias:deploy`), e
 *   "o mapa mudou" não é motivo (`deploy-redundante-ledger-e-cron-de-sonda.md`). Este script recebe
 *   a leva pronta e só responde "PODE AGORA?".
 * · **Não concatena migrations.** A medida de 2026-09-07 (74 migrations/30d, **1,16 por PR**, 115/115
 *   objetos já em prod) mostra que a fila pendente é ~1: não há lote a juntar, e juntar histórico
 *   reaplicaria DDL sobre hardening posterior — `REVOKE`/ACL aplicado depois some num replay ingênuo.
 * · **Não escreve no banco.** O founder continua aplicando pelo SQL Editor; o ganho é ordem e
 *   conferência, não automação de escrita.
 *
 * ## A ordem ENTRE edges (#2469)
 *
 * O gate acima é banco → edge. Entre duas edges a ordem mora em `supabase/functions/<B>/deploy-ordem.json`,
 * e quem julga é `lib/ordem-entre-edges.ts`: a edge cuja predecessora não está PROVADA em prod — o par
 * da REF observado no ledger, com idade entre o assentamento e o frescor — não entra na colagem. O
 * pacote vira uma ONDA, e a próxima execução emite a seguinte.
 *
 * ## Exit codes
 *   0  pacote INTEGRAL emitido — pré-condição de banco medida e satisfeita, nenhuma edge retida.
 *      Não é deploy concluído: a prova é o ledger depois
 *   1  nada pendente na leva — não há pacote a emitir
 *   2  MECÂNICA não confiável: psql falhou, edge inexistente, JSON de outro formato, manifesto de
 *      ordem ilegível ou em ciclo
 *   3  **BLOQUEADO** — nenhuma colagem executável: a pré-condição de banco está ausente
 *      (`BLOQUEADA`) ou não pôde ser medida (`INCERTA`), ou toda edge da leva está retida pela ordem
 *      entre edges. O pacote sai com o que falta e **sem** colagem: emiti-la aqui seria reencenar o
 *      #2285 (ou o #2469) com a ferramenta que existe para evitá-lo.
 *   4  ONDA PARCIAL — a colagem traz só as edges liberadas; as retidas saem numa próxima execução,
 *      depois que o ledger provar as predecessoras. Entre ondas o `pendencias:deploy` sai 1: esperado.
 *   5  **RECUSADO** — o mapa de fingerprints da ref não descreve a fonte da ref para alguma edge da
 *      leva ou predecessora (ver abaixo). Nenhum pacote é escrito.
 *
 * ## O mapa da ref tem de descrever a fonte da ref (#2611)
 *
 * O par esperado `(VERSAO, fonte)` sai do mapa COMMITADO, e a sonda serve esse mesmo valor ESTÁTICO.
 * O bot do Lovable edita corpo de edge direto na `main` sem regravar o mapa: um pacote montado dali
 * poria no ar o corpo do bot, prod responderia o par canônico e o ledger daria CONFERE. Por isso,
 * antes de qualquer colagem, `lib/mapa-coerente-na-ref.ts` recalcula o fecho de cada edge NA REF
 * (régua do `sonda:fingerprint`) e recusa quando diverge. As predecessoras entram junto: o par delas
 * é a prova da ordem entre edges, e par tirado de mapa incoerente não prova nada.
 *
 * ## Pela NUVEM (2026-09-27)
 *
 * Sem `psql-ro`, a sonda de pré-condição passa pelo transporte de `lib/transporte-nuvem.ts`, em duas
 * rodadas com a MESMA entrada: `--sql-nuvem` imprime o SQL (e sai 0, sem escrever pacote); o modelo o
 * roda VERBATIM pelo `query_database` do conector Lovable; `--dados-nuvem=<arquivo>` entrega a
 * resposta validada ao mesmo `julgarPrecondicao`. Leva sem RPC literal não consulta o banco: o
 * `--sql-nuvem` diz isso no stderr e sai 0 com o stdout VAZIO — rode então sem as flags.
 *
 * As consultas são as DUAS de `consultasDeriva`, as mesmas do `deriva:corpo:prod`: a de pré-condição
 * e o detalhe com o `prosrc` em hex, que o eixo 5 re-testa por TOKENS no que o md5 exato chama de
 * DERIVA (`docs/historico/deriva-so-de-comentario-no-corpo.md`). Local, numa transação só.
 */

import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';

import { mensagemDeErro } from '@/lib/erro-mensagem';

import { historicoDeCorpos } from './lib/corpo-esperado';
import { migrationsDaRef } from './lib/migrations-da-ref';
import { coletarDaEdge } from './lib/edge-rpcs';
import {
  agruparAlvos,
  alvosDeCorpo,
  type CorposEsperados,
  julgarPrecondicao,
  relatarPrecondicao,
  type VereditoPrecondicao,
} from './lib/precondicao-banco';
import { FORMATO_ACEITO, type Procedencia, selecionarParaDeploy } from './lib/prompt-deploy';
import {
  arvoreDaRef,
  type ExecutorGitBytes,
  conferirMapaDaRef,
  fatiaDeDeploy,
  gitBytes,
  inventarioDaRef,
  lerManifestosDaRef,
  REF_DEPLOYADA,
  sincronizarRef,
} from './pendencias-prompt';
import { type ConferenciaMapa, recusa, relatarForaDoRegime, relatarRecusa } from './lib/mapa-coerente-na-ref';
import {
  consultasDeriva,
  modelarRepo,
  montarSondaDeriva,
  parsearSondaDeriva,
  saidaDerivaComoPsql,
  textosDaLeitura,
  vigenciaPorNome,
} from './lib/deriva-corpo';
import { colagemDaOnda, montarPacote, type PacoteFonte } from './lib/pacote-entrega';
import {
  caminhoDoManifesto,
  ondaSemOrdemDeclarada,
  type ParAlvo,
  planejarOndas,
  type PlanoDeOndas,
} from './lib/ordem-entre-edges';
import { ARQ_MAPA, parsearMapa, RAIZ_EDGES } from './sonda-fingerprint';
import { extrairVersao } from './sonda-versao-sql';
import {
  gerarSqlNuvem,
  lerArquivoDadosNuvem,
  lerDadosNuvem,
  separarFlagsNuvem,
} from './lib/transporte-nuvem';

const PSQL_RO = process.env.PSQL_RO ?? join(homedir(), '.config', 'afiacao', 'psql-ro');

/** Quem consome a resposta da nuvem — a do `pendencias:deploy` não serve aqui, e vice-versa. */
export const CONSUMIDOR_NUVEM = 'pendencias-pacote';

/** O `--json` do `pendencias:deploy` lido por inteiro: a leva, os vereditos CRUS e o instante da medição. */
interface RelatorioLido {
  nomes: string[];
  /** `NUNCA_ATESTADA` do ledger — candidatas só quando a REF tem `deploy-ordem.json` para elas (ver `incluirNovasComOrdem`). */
  nuncaAtestadas: string[];
  vereditos: unknown[];
  geradoEm: Date | null;
}

/** O ISO do `toISOString()` do produtor, e só ele: `Date.parse` aceita "2026-09-14" e hora local. */
const ISO_INSTANTE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{3})?Z$/;

/** Lê o `--json` do `pendencias:deploy`. Mesmo contrato do `pendencias:prompt` — um só dono. */
export function lerRelatorio(bruto: string): RelatorioLido {
  let obj: unknown;
  try {
    obj = JSON.parse(bruto);
  } catch (e) {
    throw new Error(`stdin não é JSON: ${mensagemDeErro(e) ?? 'ilegível'}`);
  }
  const rel = obj as { formato?: unknown; vereditos?: unknown; geradoEm?: unknown };
  if (rel.formato !== FORMATO_ACEITO) {
    throw new Error(
      `formato inesperado: ${String(rel.formato)} (esperado ${FORMATO_ACEITO}) — ` +
        'o contrato do pendencias:deploy mudou, NÃO adivinhe a leva',
    );
  }
  if (!Array.isArray(rel.vereditos)) throw new Error('JSON sem `vereditos` — ausente ≠ leva vazia');
  // `geradoEm` nasceu com a ordem entre edges. AUSENTE é produtor anterior e não é erro aqui — a leva
  // sem ordem não depende dele, e o planejador bloqueia a onda que dependeria. PRESENTE e torto lança.
  let geradoEm: Date | null = null;
  if (rel.geradoEm !== undefined) {
    const t =
      typeof rel.geradoEm === 'string' && ISO_INSTANTE.test(rel.geradoEm) ? Date.parse(rel.geradoEm) : Number.NaN;
    if (!Number.isFinite(t)) {
      throw new Error(`\`geradoEm\` ilegível: ${JSON.stringify(rel.geradoEm)} — instante inventado não data prova nenhuma`);
    }
    geradoEm = new Date(t);
  }
  const nuncaAtestadas = (rel.vereditos as { edge?: unknown; estado?: unknown }[])
    .filter((v) => v && v.estado === 'NUNCA_ATESTADA' && typeof v.edge === 'string')
    .map((v) => v.edge as string);
  return { nomes: selecionarParaDeploy(rel.vereditos), nuncaAtestadas, vereditos: rel.vereditos, geradoEm };
}

/**
 * Edge NOVA com ordem declarada (#3075, 2026-10-14): `sayerlack-importar-pedido-portal` nunca subiu (404 em prod) e
 * tem `deploy-ordem.json` esperando `disparar-pedidos-aprovados`. Pelo ledger ela é `NUNCA_ATESTADA` — fora de
 * `ESTADOS_DE_DEPLOY`, porque em geral ausência de dado pede SONDA, não deploy; pelo NOME o planejador a retém, porque
 * sem ledger não há como provar a predecessora. Nenhum dos dois caminhos emitia a onda dela, com a predecessora
 * PROVADA (CONFERE há 0,2 h). A régua: `NUNCA_ATESTADA` entra na leva do ledger SÓ com manifesto na REF — o único
 * caso que o caminho por nome não cobre; a prova da predecessora segue com o `planejarOndas`, sem afrouxar nada.
 * Sem manifesto continua fora (1ª sonda, não deploy). Pura: quem lê a REF é o chamador.
 */
export function incluirNovasComOrdem(
  nomes: readonly string[],
  nuncaAtestadas: readonly string[],
  temManifestoNaRef: (edge: string) => boolean,
): string[] {
  const extra = nuncaAtestadas.filter((e) => !nomes.includes(e) && temManifestoNaRef(e));
  return [...new Set([...nomes, ...extra])].sort((a, b) => a.localeCompare(b, 'en'));
}

/**
 * Roda a sonda pelo wrapper read-only. `-c` (não `-f`) porque só `-c` sai 1 em ERROR; `-q` cala o
 * `BEGIN`/`COMMIT` e os `SET` do psqlrc. As flags são as do `deriva:corpo:prod`, que roda a MESMA
 * sonda. O `maxBuffer` explícito é do detalhe: o `prosrc` em hex dobra o tamanho de cada corpo, e
 * estourar o buffer seria "a sonda não rodou" (exit 2) numa leva legítima.
 */
export function medirEmProd(sql: string): string {
  return execFileSync(PSQL_RO, ['-q', '-v', 'ON_ERROR_STOP=1', '-tA', '-F', '|', '-c', sql], {
    encoding: 'utf8',
    timeout: 60_000,
    maxBuffer: 64 * 1024 * 1024,
  });
}

/**
 * Separa `--saida <arquivo>` dos alvos. Pura, e exportada porque a expressão que ela substitui
 * fabricava VEREDITO VERDE: com `--saida` ausente, `args.indexOf('--saida')` é `-1`, logo
 * `iSaida + 1` é **0**, e o `filter` descartava o argumento de índice 0 — o `-` do pipe canônico
 * impresso no próprio `uso:`, ou a única edge nomeada. A leva chegava vazia e o CLI anunciava
 * "✓ nada pendente de deploy" sobre uma leva que nunca leu. Medido em 2026-09-08:
 * `pendencias:pacote copilot-analyze` dizia "nada pendente" enquanto `pendencias:deploy` a
 * acusava `DIVERGE_P1` — o gate de ordem do #2369 nasceu cego no caminho que ele existe para
 * gatear.
 */
export function separarSaida(args: readonly string[]): { nomes: string[]; saida?: string } {
  const iSaida = args.indexOf('--saida');
  if (iSaida < 0) return { nomes: [...args] };
  return { nomes: args.filter((_, i) => i !== iSaida && i !== iSaida + 1), saida: args[iSaida + 1] };
}


/**
 * O par (versao, fonte) que a REF@sha espera de cada predecessora — a régua da prova.
 *
 * O `fonte` sai do mapa commitado e a `VERSAO` do `versao.ts`, pelos MESMOS leitores do ledger
 * (`parsearMapa` e o `extrairVersao` de `sonda-versao-sql`): duas noções de "par esperado" divergiriam
 * em silêncio. Predecessora fora do mapa, sem `versao.ts` ou com `VERSAO` ilegível fica SEM par — e o
 * planejador a bloqueia dizendo por quê. Arquivo LISTADO e ilegível lança: é mecânica, não ausência.
 */
function lerAlvosDaRef(git: ExecutorGitBytes, sha: string, predecessoras: readonly string[]): Map<string, ParAlvo> {
  const mapaLido = git(['show', `${sha}:${ARQ_MAPA}`]);
  if (!mapaLido.ok) throw new Error(`${ARQ_MAPA} ilegível em ${sha.slice(0, 9)} — sem o mapa não há par a exigir`);
  const mapa = parsearMapa(mapaLido.bytes.toString('utf8'));
  if (Object.keys(mapa).length === 0) {
    throw new Error(`${ARQ_MAPA} em ${sha.slice(0, 9)} parseou VAZIO — é o parser ou o arquivo, não um repo sem sondas`);
  }
  const inventario = inventarioDaRef(git, sha, predecessoras);
  const alvos = new Map<string, ParAlvo>();
  for (const edge of predecessoras) {
    const fonte = mapa[edge];
    const caminho = `${RAIZ_EDGES}/${edge}/versao.ts`;
    if (fonte === undefined || !inventario.has(caminho)) continue;
    const r = git(['show', `${sha}:${caminho}`]);
    if (!r.ok) {
      throw new Error(`${caminho} está no commit ${sha.slice(0, 9)} e não foi lido: ${r.erro.trim() || 'sem stderr'}`);
    }
    const versao = extrairVersao(r.bytes.toString('utf8'));
    if (versao !== null) alvos.set(edge, { fonte, versao });
  }
  return alvos;
}

export function main(
  argv: string[],
  raiz = process.cwd(),
  git = gitBytes(raiz),
  medir = medirEmProd,
  lerEntrada = (): string => readFileSync(0, 'utf8'),
  agora = (): Date => new Date(),
): number {
  const todos = argv.filter((a) => a !== '');
  const semRede = todos.includes('--sem-rede');
  let nuvem: ReturnType<typeof separarFlagsNuvem>;
  try {
    nuvem = separarFlagsNuvem(todos.filter((a) => a !== '--sem-rede'));
  } catch (e) {
    process.stderr.write(`⛔ mecânica: ${mensagemDeErro(e) ?? 'flags da nuvem ilegíveis'}\n`);
    return 2;
  }
  // `--colagem <arq>` (M5 do vigia): sai do argv ANTES do `separarSaida`, que não o conhece.
  const iCol = nuvem.resto.indexOf('--colagem');
  const colagemDestino = iCol < 0 ? null : (nuvem.resto[iCol + 1] ?? '');
  if (colagemDestino !== null && (colagemDestino === '' || colagemDestino.startsWith('--'))) {
    process.stderr.write('⛔ mecânica: --colagem sem caminho\n');
    return 2;
  }
  const args = iCol < 0 ? nuvem.resto : nuvem.resto.filter((_, i) => i !== iCol && i !== iCol + 1);
  if (args.length === 0 || args.includes('--help') || args.includes('-h')) {
    process.stderr.write(
      'uso: bun run pendencias:pacote <edge> [edge...] [--saida <arquivo.md>] [--sem-rede]\n' +
        '     bun run pendencias:deploy --json | bun run pendencias:pacote - [--colagem <arquivo.json>]\n' +
        '     nuvem: [--sql-nuvem | --dados-nuvem=<arquivo>]  (mesma entrada nas duas rodadas)\n',
    );
    return 2;
  }
  // A sonda é a de DETALHE (`consultasDeriva`, a mesma do `deriva:corpo:prod`): a de pré-condição
  // e o `prosrc` em hex, que o eixo 5 re-testa por tokens no que o md5 exato chama de DERIVA. Local:
  // as duas numa transação REPEATABLE READ (`montarSondaDeriva`). Nuvem: a 2ª metade do transporte
  // substitui o `medir`, e a resposta é validada CONTRA as consultas que esta execução montou — se a
  // leva mudou entre as rodadas, o `sql_md5` não fecha e a sonda "não rodou".
  const caminhoNuvem = nuvem.dadosNuvem;
  const medirSonda = (nomesSonda: readonly string[]): string => {
    if (caminhoNuvem === null) return medir(montarSondaDeriva(nomesSonda));
    const dados = lerDadosNuvem(
      lerArquivoDadosNuvem(caminhoNuvem),
      { consultas: consultasDeriva(nomesSonda), consumidor: CONSUMIDOR_NUVEM },
      agora(),
    );
    return saidaDerivaComoPsql(dados.linhas);
  };

  const { nomes: nomesArg, saida: saidaExplicita } = separarSaida(args);
  if (args.includes('--saida') && saidaExplicita === undefined) {
    process.stderr.write('⛔ mecânica: --saida sem caminho\n');
    return 2;
  }

  let nomes: string[];
  let relatorio: RelatorioLido | null = null;
  // A REF resolvida UMA vez: quando o ledger traz edge nunca atestada, o manifesto dela é lido no MESMO sha que
  // o pacote vai fatiar — duas resoluções de `origin/main` podiam falar de commits diferentes (Codex, #2428).
  let procCedo: Procedencia | null = null;
  try {
    if (nomesArg.length === 1 && nomesArg[0] === '-') {
      relatorio = lerRelatorio(lerEntrada());
      nomes = relatorio.nomes;
      if (relatorio.nuncaAtestadas.length > 0) {
        const pc: Procedencia = { ref: REF_DEPLOYADA, sha: sincronizarRef(git, semRede) };
        procCedo = pc;
        nomes = incluirNovasComOrdem(nomes, relatorio.nuncaAtestadas, (edge) =>
          // `show`, o mesmo leitor do `lerManifestosDaRef`. Falha do git = sem manifesto = edge FORA da leva (o lado seguro).
          git(['show', `${pc.sha}:${caminhoDoManifesto(edge)}`]).ok,
        );
      }
    } else {
      nomes = nomesArg;
    }
  } catch (e) {
    process.stderr.write(`⛔ mecânica: ${mensagemDeErro(e) ?? 'stdin ilegível'}\n`);
    return 2;
  }

  if (nomes.length === 0) {
    // Leva vazia só é NOTÍCIA quando veio do veredito (`-`). Com alvos NOMEADOS, lista vazia é
    // mecânica quebrada — foi exatamente assim que o bug de índice se escondeu por um dia.
    if (nomesArg.length === 1 && nomesArg[0] === '-') {
      process.stderr.write('✓ nada pendente de deploy — nenhum pacote a emitir\n');
      return 1;
    }
    process.stderr.write(
      '⛔ mecânica: alvos nomeados sumiram no parsing de argumentos — leva NÃO consultada\n',
    );
    return 2;
  }

  // ── camada 1: o que a leva EXIGE do banco ──────────────────────────────────────────────────
  const pares: { edge: string; rpc: string }[] = [];
  let indirecoes = 0;
  let fatias: PacoteFonte['edges'];
  let proc: Procedencia;
  try {
    // A fatia sai da MESMA ref que o Lovable deploya, não do disco: é o contrato do #2362, e o
    // pacote herda dele o sha256 por arquivo — hash que o outro lado consegue refazer.
    proc = procCedo ?? { ref: REF_DEPLOYADA, sha: sincronizarRef(git, semRede) };
    // A árvore sai do SHA, não do NOME da ref: `origin/main` é mutável e outra worktree pode
    // movê-la no meio desta execução — o pacote sairia com a fatia de um commit, o hash de outro e
    // as migrations de um terceiro. O `proc.sha` já foi resolvido; é ele que manda (Codex, #2428).
    const arvore = arvoreDaRef(proc.sha, git);
    fatias = nomes.map((edge) => {
      // A MESMA `arvore` das duas metades: a fatia da colagem e a descoberta das RPCs que a
      // liberam têm de falar do MESMO arquivo. Ler as RPCs do disco enquanto a colagem sai da ref
      // era o gate medindo um `index.ts` que ninguém vai deployar.
      const achado = coletarDaEdge(edge, arvore, raiz);
      for (const r of achado.rpcs) pares.push({ edge, rpc: r.nome });
      indirecoes += achado.indirecoes.length;
      return { ...fatiaDeDeploy(edge, raiz, arvore), rpcs: achado.rpcs.map((r) => r.nome).sort() };
    });
  } catch (e) {
    process.stderr.write(`⛔ mecânica: ${mensagemDeErro(e) ?? 'falha ao ler a leva'}\n`);
    return 2;
  }

  const alvos = agruparAlvos(pares);

  // ── camada 1b: o que o REPO diz que essas RPCs devem ser ───────────────────────────────────
  // O eixo 5 do #2428. Vem antes da sonda porque é ele que decide QUAIS nomes medir: além das RPCs
  // da leva, as irmãs da mesma migration — o conjunto acoplado que sobe num `BEGIN; … COMMIT;`.
  let corpos: CorposEsperados;
  let nomesParaSonda: string[];
  try {
    const lidas = migrationsDaRef(git, proc.sha);
    const historico = historicoDeCorpos(lidas);
    corpos = {
      historico,
      inventarioDaRef: lidas.length,
      migrationsLidas: lidas.length,
      funcoesConhecidas: historico.size,
      // O `historico` só modela CREATE; o `modelarRepo` modela também DROP/SET SCHEMA/RENAME. É a vigência
      // que separa a irmã AUSENTE que a migration não criou da que uma posterior aposentou (Codex, #2757 r3).
      vigencia: vigenciaPorNome(modelarRepo(lidas)),
    };
    nomesParaSonda = alvosDeCorpo(alvos, historico);
  } catch (e) {
    process.stderr.write(
      `⛔ mecânica: não consegui ler as migrations da ref (${mensagemDeErro(e) ?? 'git falhou'})\n` +
        '   sem o histórico de corpos o gate voltaria a medir só EXISTÊNCIA, que é o #2428\n',
    );
    return 2;
  }

  // ── camada 1c: a ordem ENTRE edges da leva (#2469) ──────────────────────────────────────────
  // Antes da sonda de banco, de propósito: é leitura de git, decide a partição, e manifesto ilegível
  // é mecânica que não precisa gastar a sonda para aparecer.
  let ordem: PlanoDeOndas;
  let predecessoras: string[];
  try {
    const manifestos = lerManifestosDaRef(git, proc.sha, nomes);
    predecessoras = [
      ...new Set([...manifestos.values()].flatMap((m) => m.depoisDe.map((x) => x.edge))),
    ].sort();
    ordem = planejarOndas({
      leva: nomes,
      manifestos,
      ledger: relatorio === null ? null : { vereditos: relatorio.vereditos, geradoEm: relatorio.geradoEm },
      alvos: predecessoras.length === 0 ? new Map() : lerAlvosDaRef(git, proc.sha, predecessoras),
      agora: agora(),
    });
  } catch (e) {
    process.stderr.write(
      `⛔ mecânica: a ordem entre edges não pôde ser julgada (${mensagemDeErro(e) ?? 'falha nos manifestos'})\n` +
        '   manifesto que não se lê não é "sem ordem" — conserte e rode de novo\n',
    );
    return 2;
  }

  // ── camada 1d: o mapa da REF descreve a fonte da REF? (#2611) ───────────────────────────────
  // Antes de medir prod e antes do SQL da nuvem: ref com mapa incoerente não vira pacote nenhum, e
  // perguntar ao banco sobre ela seria gastar a sonda num pacote que não vai sair.
  let mapa: ConferenciaMapa;
  try {
    mapa = conferirMapaDaRef(git, proc.sha, [...nomes, ...predecessoras], raiz);
  } catch (e) {
    process.stderr.write(
      `⛔ mecânica: não consegui conferir o mapa de fingerprints da ref (${mensagemDeErro(e) ?? 'git falhou'})\n` +
        '   "não consegui conferir" não é "o mapa bate" — conserte e rode de novo\n',
    );
    return 2;
  }
  if (recusa(mapa)) {
    process.stderr.write(`${relatarRecusa(mapa, proc.sha)}\n`);
    return 5;
  }
  const foraDoRegime = relatarForaDoRegime(mapa);
  if (foraDoRegime !== null) process.stderr.write(`${foraDoRegime}\n`);

  // ── camada 2: MEDIR em prod (o passo que o #2285 não teve) ─────────────────────────────────
  // Pela nuvem, a 1ª rodada para AQUI: imprime o SQL da sonda e sai sem escrever pacote nenhum.
  if (nuvem.sqlNuvem) {
    if (alvos.length === 0) {
      process.stderr.write(
        '⏭️ nada a medir no banco nesta leva (nenhuma RPC literal) — rode o pacote SEM --sql-nuvem/--dados-nuvem\n',
      );
      return 0;
    }
    try {
      process.stdout.write(`${gerarSqlNuvem(consultasDeriva(nomesParaSonda), CONSUMIDOR_NUVEM)}\n`);
    } catch (e) {
      process.stderr.write(`⛔ mecânica: ${mensagemDeErro(e) ?? 'SQL da nuvem não montou'}\n`);
      return 2;
    }
    return 0;
  }

  let veredito: VereditoPrecondicao;
  if (alvos.length === 0) {
    if (caminhoNuvem !== null) {
      // Arquivo pedido e não lido tem de ser DITO: calado, parece que a resposta foi conferida.
      process.stderr.write(
        '⏭️ --dados-nuvem ignorado: nesta leva não há o que medir no banco (nenhuma RPC literal)\n',
      );
    }
    // Nenhuma RPC literal na leva. Isso NÃO é "pré-condição satisfeita" quando há indireção:
    // o extrator já disse que não enxerga tudo, e uma lista vazia por cegueira é o falso verde.
    const vazio = { ausentes: [], naoMedidos: [], desatualizadas: [], cosmeticas: [], naoConferidas: [] };
    veredito =
      indirecoes > 0
        ? { ...vazio, estado: 'INCERTA', motivos: [
            `${indirecoes} chamada(s) de RPC por indireção e NENHUMA literal — a leva pode depender ` +
              'do banco sem que isto consiga dizer de quê',
          ] }
        : { ...vazio, estado: 'LIBERADA', motivos: [] };
  } else {
    let saida: string;
    try {
      saida = medirSonda(nomesParaSonda);
    } catch (e) {
      process.stderr.write(
        `⛔ mecânica: a sonda de pré-condição não rodou (${mensagemDeErro(e) ?? 'psql falhou'})\n` +
          `   sem medir, "pode subir" seria opinião — corrija o acesso e rode de novo\n`,
      );
      return 2;
    }
    const leitura = parsearSondaDeriva(saida);
    veredito = julgarPrecondicao(alvos, leitura.sonda, indirecoes, corpos, textosDaLeitura(leitura));
  }

  // ── camada 3: emitir o pacote NA ORDEM, com o gate aplicado ────────────────────────────────
  const fonte: PacoteFonte = { edges: fatias, alvos, veredito, proc, ordem };
  const { texto, sha } = montarPacote(fonte);
  const destino = saidaExplicita ?? join(tmpdir(), `pacote-deploy-${sha}.md`);
  try {
    writeFileSync(destino, `${texto}\n`, 'utf8');
  } catch (e) {
    process.stderr.write(`⛔ mecânica: não consegui escrever ${destino}: ${mensagemDeErro(e) ?? '?'}\n`);
    return 2;
  }

  process.stderr.write(`${relatarPrecondicao(veredito)}\n\n`);
  process.stderr.write(
    `📦 pacote \`${sha}\` · ${fatias.length} edge(s) · ${alvos.length} RPC(s) de pré-condição\n` +
      `   ${proc.ref}@${proc.sha.slice(0, 9)}${semRede ? ' (--sem-rede: ref NÃO buscada)' : ''}\n` +
      `   ${destino}\n`,
  );
  if (ordem.regras.length > 0) {
    process.stderr.write(
      `⏸️ ordem entre edges: ${ordem.liberadas.length} liberada(s) · ${ordem.retidas.length} retida(s)\n` +
        ordem.retidas.map((r) => `   · ${r.edge} ${r.tipo} — espera ${r.espera.join(', ')}\n`).join(''),
    );
  }
  // O silêncio do #2469 no terminal, não só no arquivo: quem roda o comando vê antes de abrir o
  // pacote. Aviso — não muda exit code (ver `ondaSemOrdemDeclarada`).
  const mudas = ondaSemOrdemDeclarada(ordem);
  if (mudas.length > 0) {
    process.stderr.write(
      `⚠️ ordem entre edges NÃO declarada: ${mudas.length} edges numa colagem só (${mudas.join(', ')})\n` +
        '   pode não haver dependência — mas se houver, declare em supabase/functions/<dependente>/deploy-ordem.json\n' +
        '   e rode o pacote de novo ANTES de colar (#2469)\n',
    );
  }

  if (veredito.estado !== 'LIBERADA') {
    // INCERTA é "não medi", não "falta DDL" (Codex, parecer de código 2026-10-05): mandar aplicar migration
    // sobre ausência de dado provocaria reaplicação — inclusive de backfill — sem razão.
    process.stderr.write(
      veredito.estado === 'INCERTA'
        ? '\n⛔ a colagem da edge NÃO foi emitida — a pré-condição NÃO foi medida (motivos acima).\n' +
            '   Não aplique DDL sobre ausência de dado: corrija a medição (acesso, canal, sonda) e rode de novo.\n'
        : '\n⛔ a colagem da edge NÃO foi emitida — o pacote traz só o passo de banco.\n' +
            '   Aplique a DDL, depois rode este comando de novo: o gate reabre sozinho quando prod tiver as RPCs.\n',
    );
    return 3;
  }
  if (ordem.liberadas.length === 0) {
    process.stderr.write(
      '\n⛔ nenhuma colagem emitida — toda edge da leva está retida pela ordem entre edges (veja o pacote).\n' +
        '   Faça o que as retidas pedem e rode de novo; juntar as edges numa mensagem à mão é o #2469.\n',
    );
    return 3;
  }
  if (ordem.retidas.length > 0) {
    process.stderr.write(
      '\n⏸️ ONDA PARCIAL — cole só o Passo 2, prove a onda, meça o ledger e rode o pacote de novo: as\n' +
        '   retidas saem na próxima execução. Entre ondas o pendencias:deploy sai 1, e está certo.\n',
    );
    return 4;
  }
  // `--colagem`: SÓ no exit 0 (leva inteira liberada, banco pronto). É o que o vigia do Publish envia pelo
  // MCP sem humano (M5) — qualquer outro desfecho acima já saiu sem gravar, e o vigia lê "sem arquivo" como
  // "não envia". O texto é o MESMO `colagemDaOnda` do Passo 2: o vigia nunca monta colagem própria.
  if (colagemDestino !== null) {
    const corpo = { formato: 'colagem/1', ref: proc.ref, sha: proc.sha, edges: [...ordem.liberadas].sort(), texto: colagemDaOnda(fonte) };
    try {
      writeFileSync(colagemDestino, `${JSON.stringify(corpo)}\n`, 'utf8');
    } catch (e) {
      process.stderr.write(`⛔ mecânica: não consegui escrever ${colagemDestino}: ${mensagemDeErro(e) ?? '?'}\n`);
      return 2;
    }
  }
  return 0;
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
