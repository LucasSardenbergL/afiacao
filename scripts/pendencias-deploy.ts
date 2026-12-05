#!/usr/bin/env bun
/**
 * pendencias-deploy.ts — CLI da varredura PASSIVA de deploy divergente.
 *
 * Lê o LEDGER `public.deploy_atestacoes` (∪ a janela viva de `net._http_response`) pelo wrapper
 * read-only e julga contra o que a main espera. Não dispara sonda, não escreve, não precisa de
 * secret: só do `psql-ro` e do git. Feito para virar cron e só falar quando algo diverge.
 *
 * O julgamento puro vive em `lib/pendencias-deploy.ts` (testável sem rede). Aqui fica só a borda:
 * shell, git, o esperado lido do repo e os códigos de saída.
 *
 * EXIT CODES — e o 2 é o que impede este script de virar teatro:
 *   0  nada pendente
 *   1  há pendência: P1 (deploy no PR) · P2 (leva agrupada; escalada após 7 d) · bundle incoerente ·
 *      bundle sem mapa · edge fora do mapa · eco sem fonte · NUNCA atestada — o relatório nomeia
 *      cada classe e imprime o comando da sonda para as que precisam dela
 *   2  MECÂNICA não confiável: psql falhou, ledger inexistente (migration não aplicada), coletor
 *      sem execução bem-sucedida nos últimos 45 min, mapa vazio ou desatualizado em relação à
 *      fonte, `versao.ts` ilegível, linha da saída que não casou o formato, ZERO observações,
 *      resposta da nuvem que não passou no transporte (`--dados-nuvem`).
 *      Zero aqui NÃO é "tudo limpo" — um cron que devolvesse 0 ensinaria o operador a ler
 *      silêncio como aprovação, que é exatamente o hábito que a varredura existe para desfazer.
 *
 * O QUE ELE NÃO ALCANÇA, e passou a DIZER (2026-10-06, #2824): o universo deste instrumento é o
 * MAPA de fingerprints, e o mapa é derivado da presença de `versao.ts`. Edge sem marcador não
 * tinha veredito — e, pior, não entrava no denominador: o relatório fechava com
 * `cobertura: 62/62 edges mapeadas`, um número verdadeiro que se lia como cobertura total, de 97
 * pastas de edge na main. Medido: o `f55523513` tirou `estoque: prod.quantidade_estoque || 0` de
 * CINCO edges; quatro viraram P1 aqui e a quinta, `tint-omie-sync` (money-path do tintométrico),
 * não apareceu em seção nenhuma — nem pendente, nem confere. A ausência do marcador comprava
 * silêncio no relatório inteiro, e silêncio assim é verde por AUSÊNCIA de dado.
 * Agora: `lerUniverso()` conta as pastas da ref, a seção ⚫ FORA DO ALCANCE as NOMEIA com a classe
 * de escrita, e a cobertura imprime também `alcance: <mapeadas>/<existentes>`. É AVISO, não
 * pendência — quem COBRA a decisão é o `sonda:nova`, no PR que mexer no corpo de uma delas.
 *
 * `--sql-nuvem` / `--dados-nuvem=<arquivo>` (2026-09-27): a MESMA varredura numa sessão da NUVEM,
 * que não tem `psql-ro`. O `--sql-nuvem` imprime UM SQL com as 8 consultas deste arquivo; o modelo
 * o roda VERBATIM pelo `query_database` do conector Lovable e grava a resposta; o `--dados-nuvem`
 * a valida (read-only atestado pelo banco, SQL executado = emitido, md5, frescor — ver
 * `lib/transporte-nuvem.ts`) e entrega ao juízo as mesmas linhas que o psql daria. Relatório,
 * `--json` e exit codes são os de sempre; só o `geradoEm` passa a ser o relógio do BANCO.
 * `--json` (2026-09-06): a MESMA varredura, serializada para outro programa ler — o Passo 3 do
 * `/fecho` (`.claude/skills/fecho/scripts/edges-pendentes.sh`) consulta o ledger por aqui antes de
 * classificar uma edge como SEM_PROVA, porque a janela viva de 6 h evaporava prova que o ledger
 * guarda. O contrato é a marca `FORMATO_JSON`: exit 0/1 SEM ela é "presente-porém-quebrado" para o
 * consumidor, que trata como não consultado (fail-closed). Os exit codes são os mesmos do modo
 * humano — inclusive o 2 de flag desconhecida, que para o consumidor já significa não consultado.
 *
 * POR QUE O LEDGER, E NÃO SÓ A JANELA (2026-09-05): `pg_net.ttl = 6h`. Antes, cada sessão via
 * 47/54 edges "sem sonda na janela" e o relatório mandava o founder colar o SQL de sonda DE NOVO —
 * a prova de ontem valia zero hoje. O ledger é alimentado por cron (`deploy-atestacoes-colher`,
 * 15/15 min); a sonda humana passa a ser UMA por deploy (e a 1ª de edge nova), nunca por sessão.
 *
 * A 2ª LEITURA (`SQL_SEM_IDENTIDADE`, 2026-09-05): `deploy_atestacoes_janela_viva()` exige `edge`
 * string — é o que impede corpo alheio de virar veredito, e é o que torna a sonda de bundle
 * pré-28/08 INVISÍVEL: ela responde `{"ok":true,"probe":true,"versao":"…"}` e mais nada. Medido no
 * bootstrap do ledger: das 30 sondas do founder, 6 vieram assim, ficaram fora do ledger e saíram no
 * relatório como `NUNCA_ATESTADA — precisa da 1ª sonda`. O founder sondava de novo e recebia a
 * mesma resposta. Então o CLI faz uma segunda consulta, barata, sobre a MESMA janela: 200 +
 * `probe` booleano true + SEM a chave `edge`. O produto dela é a classe `SONDA_SEM_IDENTIDADE`.
 *
 * ATRIBUIR É OPCIONAL, E SÓ POR `request_id` (`--ids`). `v1.0-sensor-inicial` é a `VERSAO` de 13
 * edges da main; duas respostas de edges diferentes são idênticas byte a byte, e nem a URL, nem a
 * fila, nem os headers, nem o `created` desempatam (§7 de `verificar-sonda-versao.md`). A única
 * identidade forte é o id que o PASSO 1 do `sonda:sql` devolve. Sem `--ids`, o relatório dá a
 * CONTAGEM, as versões e os ids — nunca a edge. Casar por posição seria fabricar.
 *
 * POR QUE ELAS NÃO ENTRAM NO LEDGER COM `edge = 'desconhecida'` (pedido explicitamente, e a
 * resposta é não): (a) o `DISTINCT ON (edge)` passaria a ver uma edge chamada `desconhecida`, que a
 * main não mapeia ⇒ 🟠 FORA_DO_MAPA urgente — uma edge INVENTADA no relatório de deploy, e o slug
 * casa o regex da janela viva, então nada no banco a barraria; (b) o ledger é ETERNO e a janela do
 * pg_net dura 6h: a chance de atribuir morre com a janela, e a linha ficaria para sempre
 * impossível de reinterpretar; (c) este CLI lê pelo `psql-ro` — gravar exigiria sair pelo envelope
 * (`.sql` commitado em `db/` + `bun run db:aplicar`), custo por um dado que não conclui nada.
 * A prova não se perde: ela vira CLASSE no relatório (exit 1), e veredito por edge quando
 * houver `--ids`.
 *
 * POR QUE NÃO HÁ CRON DE SONDA ATIVA: o desenho inicial tinha um (6/6h, allowlist das edges que
 * já responderam `probe:true`). O Codex derrubou: rollback pelo Lovable, restauração de projeto
 * ou recriação manual devolvem um bundle PRÉ-sensor, que ignora `probe` e roda o fluxo real — a
 * `monthly-report` mandaria e-mail para a base inteira, autorizada por uma linha histórica do
 * ledger. Sondar para descobrir se o sensor existe é executar o request que o bundle velho lê
 * como fluxo real; só um mecanismo que o bundle velho REJEITE antes de qualquer efeito (p.ex.
 * atestação por `OPTIONS`) tornaria a automação segura. Fica registrado como follow-up.
 */
import { execFileSync } from 'node:child_process';
import { homedir } from 'node:os';
import { join } from 'node:path';

import {
  atribuirSondasSemIdentidade,
  contarEscrita,
  DATA_ECO_COM_IDENTIDADE,
  decidirExit,
  edgesParaSondar,
  julgar,
  lerTolerancia,
  parsearIds,
  parsearObservacoes,
  parsearSondasSemIdentidade,
  resumirSemIdentidade,
  type Contexto,
  type Esperado,
  type Estado,
  type EdgeSemMarcador,
  type Observacao,
  type Relatorio,
  type Universo,
  type Veredito,
} from './lib/pendencias-deploy';
import {
  ARQ_ALLOWLIST,
  descreverDivergencia,
  diagnosticoWorktree,
  extrairAlvosDaAllowlist,
  parsearEstadoWorktree,
  type EstadoWorktree,
} from './lib/sonda-cron-allowlist';
import {
  alvosForaDoRepo,
  classificarSemPergunta,
  cronSondaParado,
  DISPAROS_QUE_JULGAM,
  type AtestacaoAtribuida,
  type Disparo,
  julgarSondaCron,
  toleranciaDoCronMin,
} from './lib/sonda-cron-testemunha';
import {
  type Consultas,
  gerarSqlNuvem,
  leitorNuvem,
  lerArquivoDadosNuvem,
  lerDadosNuvem,
  separarFlagsNuvem,
} from './lib/transporte-nuvem';
import { SONDA_CRON_ALVOS } from '../supabase/functions/_shared/sonda-cron-alvos';
import { detectarMutacao, detectarRpcs } from './sonda-edge-nova-gate';
import { ARQ_MAPA, parsearMapa, RAIZ_EDGES } from './sonda-fingerprint';
import { git, lerNaRev } from './sonda-versao-bump-gate';
import { extrairVersao } from './sonda-versao-sql';

const PSQL_RO = process.env.PSQL_RO ?? join(homedir(), '.config', 'afiacao', 'psql-ro');

/**
 * A ref que define o ESPERADO. O Lovable deploya a MAIN — não a worktree de quem roda o script.
 *
 * Medido no primeiro veredito real (2026-09-05): a worktree estava 3 commits atrás, o `versao.ts`
 * local dizia v1.6 e prod já servia a v1.7 da main — saiu um P1 FALSO de uma edge em dia. Minutos
 * depois de um rebase, a main já tinha andado de novo (5 arquivos em `supabase/functions/`). Com
 * ~30 sessões mergeando, "sincronize antes de medir" não é disciplina que se sustente: o
 * instrumento lê a ref, não a árvore. É o eixo TEMPO/ÁRVORE de `fatia-de-deploy-envelhece.md`,
 * fechado no lugar certo.
 */
export const REF_MAIN = 'origin/main';

/** A migration que cria o ledger — citada no erro quando a tabela não existe em prod. */
export const MIGRATION_LEDGER = '20260905183314_deploy_atestacoes_ledger_e_sonda_cron.sql';

/** Nome do cron do coletor (o mesmo da migration). */
export const CRON_COLETOR = 'deploy-atestacoes-colher';

/** O coletor roda de 15 em 15 min; 3 passagens perdidas é cron parado, não atraso. */
export const COLETOR_TOLERANCIA_MIN = 45;

/**
 * Marca de FORMA da saída `--json`. O consumidor (`edges-pendentes.sh`, Passo 3 do /fecho) exige
 * esta string literal ANTES de ler qualquer veredito: exit 0/1 sem ela é "presente-porém-quebrado"
 * (bun que imprimiu outra coisa, contrato que mudou) e cai no fail-closed dele — a resposta tem de
 * ser POSITIVA, não só "não deu erro". Mudança incompatível no JSON = bump aqui, e o shell velho
 * passa a RECUSAR em vez de ler errado. A paridade das duas pontas é testada como texto.
 */
export const FORMATO_JSON = 'pendencias-deploy/1';

/**
 * `--json` está presente no argv? Quem RECUSA argumento desconhecido continua sendo o `lerArgIds`
 * (⇒ exit 2, "mecânica"): um validador só, e a recusa dele já é o que o consumidor trata como
 * ledger não consultado. Esta função apenas LÊ a flag — por isso `lerArgIds` precisa conhecê-la.
 */
export function lerArgJson(argv: string[]): boolean {
  return argv.includes('--json');
}

/**
 * O relatório inteiro como JSON, com a marca de formato na frente. Os vereditos vão INTEIROS
 * (`Veredito`, campo a campo): o consumidor decide o que ler, e `observado: null` na NUNCA_ATESTADA
 * continua sendo null — ausente ≠ zero, então o shell recebe a ausência e não um `""` que pudesse
 * casar com um esperado vazio.
 */
export function serializarRelatorio(
  rel: Relatorio,
  meta: { ref: string; tolerarNunca: boolean; geradoEm: string; sha?: string | null },
  universo: Universo,
): string {
  return JSON.stringify({
    formato: FORMATO_JSON,
    ref: meta.ref,
    // ACRESCENTADO no M5 do vigia (2026-12): o commit que a `ref` resolvia NA MEDIÇÃO. O vigia só envia a
    // colagem se ledger.sha == colagem.sha == a main que ele julgou — `ref: "origin/main"` sozinho não diz
    // qual main foi medida. `null` = não resolvi (o consumidor trata como ausente, nunca como "bate").
    sha: meta.sha ?? null,
    // O instante da MEDIÇÃO. A `idadeHoras` de cada observação é relativa a ele, não a quem lê: o
    // `pendencias:pacote` soma os dois para julgar a prova de uma predecessora, e recusa liberar
    // onda de ordem entre edges sobre veredito velho (`lib/ordem-entre-edges.ts`).
    geradoEm: meta.geradoEm,
    tolerarNunca: meta.tolerarNunca,
    totalMapeadas: rel.totalMapeadas,
    totalObservadas: rel.totalObservadas,
    totalPendentes: rel.totalPendentes,
    totalUrgentes: rel.totalUrgentes,
    // ACRESCENTADOS em 2026-10-06 (#2824), sem bump do `FORMATO_JSON`: campo novo não quebra
    // consumidor que lê por nome, e o `/fecho` lê `vereditos`/`totalPendentes`. O que eles
    // permitem é o consumidor distinguir "esta edge CONFERE" de "esta edge não é julgável" —
    // antes as duas chegavam como ausência da chave, indistinguíveis.
    totalExistentes: universo.totalExistentes,
    semMarcador: universo.semMarcador,
    foraDoMapaHistoricas: rel.foraDoMapaHistoricas,
    vereditos: rel.vereditos,
  });
}

/**
 * O que prod já disse sobre cada edge — a linha MAIS RECENTE por edge, de duas fontes:
 *
 * 1. o LEDGER (`public.deploy_atestacoes`), que guarda tudo que o coletor já copiou;
 * 2. a JANELA VIVA (`public.deploy_atestacoes_janela_viva()`), para o que respondeu nos últimos
 *    minutos e o coletor ainda não copiou (ele passa de 15 em 15 min).
 *
 * A definição de "observação válida" mora na função do banco — a MESMA que o coletor usa. Duas
 * cópias do filtro divergiriam em silêncio (o #2103 documentou o ponto cego do eco passivo, e o
 * script ficou cego por dias porque a query dele não acompanhou a doc).
 *
 * `DISTINCT ON (edge) ... ORDER BY observado_em DESC, request_id DESC`: o desempate por id é
 * obrigatório — em prod há respostas com `created` idêntico ao microssegundo (64031/64032), e sem
 * ele a escolha fica com o plano, não com o dado.
 *
 * A idade vem calculada pelo banco (`now() - observado_em`): o parse de timestamptz no cliente é
 * o tipo de detalhe que quebra por locale/offset, e a lib só precisa de um número.
 */
export const SQL = `
WITH tudo AS (
  SELECT request_id, edge, versao, fonte, via, observado_em
  FROM public.deploy_atestacoes
  UNION ALL
  SELECT request_id, edge, versao, fonte, via, observado_em
  FROM public.deploy_atestacoes_janela_viva()
)
SELECT DISTINCT ON (edge)
       edge, versao, fonte, via,
       to_char(observado_em AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"'),
       round((extract(epoch FROM (now() - observado_em)) / 3600.0)::numeric, 2)
FROM tudo
ORDER BY edge, observado_em DESC, request_id DESC;
`.trim();

/**
 * Saúde do coletor: minutos desde a última execução BEM-SUCEDIDA do cron. `cron.job_run_details`
 * é a única testemunha de que o ledger está sendo alimentado — o ledger cheio de ontem e o
 * coletor morto hoje têm a mesma cara vistos só pela tabela.
 */
export const SQL_SAUDE_COLETOR = `
SELECT coalesce(
  round((extract(epoch FROM (now() - max(d.end_time))) / 60.0)::numeric, 1)::text,
  'nunca')
FROM cron.job j
LEFT JOIN cron.job_run_details d ON d.jobid = j.jobid AND d.status = 'succeeded'
WHERE j.jobname = '${CRON_COLETOR}';
`.trim();

/**
 * A 2ª leitura: sondas que responderam e NÃO disseram quem são.
 *
 * Sobre `net._http_response` direto, porque a janela viva as exclui por construção (exige `edge`).
 * Afrouxar a janela seria deixar entrar no LEDGER — que é eterno — linha sem edge; esta consulta
 * não escreve nada e roda no mesmo wrapper read-only.
 *
 * Os guards são os mesmos da janela viva, pela mesma razão: `LIKE` textual e `left(ltrim(...))`
 * ANTES do cast, com o cast dentro de um `CASE` (ordem de avaliação é da linguagem, não do plano) —
 * sem isso, um corpo truncado que começa com `{` aborta a varredura inteira.
 *
 * `NOT (r.c ? 'edge')` e não `(r.c ->> 'edge') IS NULL`: a ausência se testa pela CHAVE. E
 * `probe` tem de ser o BOOLEANO true — sem essa assinatura, qualquer corpo de terceiro sem `edge`
 * entraria na classe.
 *
 * LIMITE conhecido: `probe:true` sem `versao` string fica de fora. Não é forma que este repo já
 * emitiu (`respostaSonda` sempre recebeu a `VERSAO`), e sem `versao` não há o que comparar com a
 * main — a linha entraria só para inflar um contador.
 */
export const SQL_SEM_IDENTIDADE = `
SELECT r.id,
       r.c ->> 'versao',
       to_char(r.created AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"'),
       round((extract(epoch FROM (now() - r.created)) / 3600.0)::numeric, 2)
FROM (
  SELECT id, created,
         CASE WHEN content IS JSON OBJECT THEN content::jsonb END AS c
  FROM net._http_response
  WHERE status_code = 200
    AND id IS NOT NULL
    AND created IS NOT NULL
    AND content IS NOT NULL
    AND left(ltrim(content), 1) = '{'
    AND content LIKE '%"probe"%'
    AND content LIKE '%"versao"%'
) r
WHERE r.c IS NOT NULL
  AND (r.c -> 'probe') = to_jsonb(true)
  AND NOT (r.c ? 'edge')
  AND jsonb_typeof(r.c -> 'versao') = 'string'
  AND length(r.c ->> 'versao') BETWEEN 1 AND 120
ORDER BY r.created DESC, r.id DESC;
`.trim();

export const MIGRATION_SONDA_CRON = '20260906151204_deploy_sonda_cron_fail_closed.sql';
export const CRON_SONDA = 'deploy-sonda-cron';

/**
 * ── A sonda por CRON como testemunha (F3) ────────────────────────────────────────────────────
 *
 * As três leituras abaixo respondem juntas a única pergunta que a matriz do par NÃO responde: *o
 * bundle que o ledger jura estar no ar continua lá?* A ligação é sempre por `request_id` — a
 * atribuição gravada na mesma transação do disparo — porque atribuir por TEMPO deixa uma resposta
 * atrasada mascarar dois ticks silenciosos logo depois de um rollback.
 *
 * Se as tabelas ainda não existem (F2 não aplicada), a seção inteira sai como AVISO e o resto do
 * relatório continua valendo: fazer o CLI reprovar por uma migration pendente transformaria uma
 * entrega em voo num bloqueio para todo mundo.
 */
export const SQL_SONDA_CRON_ALVOS = `
SELECT edge FROM public.deploy_sonda_alvos WHERE ativo ORDER BY edge;
`.trim();

/**
 * A janela de VOLUME da leitura dos disparos — 7 dias — e deliberadamente **não** o teto do
 * julgamento, que é do juiz (`toleranciaDoCronMin()`, 255 min no cron de 2 h) e vale ~40× menos.
 *
 * Existe só para o `row_number()` não varrer um ledger que cresce sem limite (medido em 2026-10-09:
 * 5 909 disparos em 33 dias, ~180/dia). Por ser 40× o teto, não participa do veredito: todo disparo
 * que ela corta o juiz já teria descartado por idade. Afrouxá-la não acusa ninguém a mais; apertá-la
 * abaixo do teto tiraria disparos do exame, e é por isso que ela está nomeada e não inline.
 */
const JANELA_VOLUME_DISPAROS = '7 days';

/**
 * Os `DISPAROS_QUE_JULGAM` disparos mais recentes de CADA edge: (tick, edge, request_id, idade_min).
 *
 * A janela é POR EDGE, não os 2 ticks globais mais recentes. Com a janela global, um tick PARCIAL
 * legítimo — o one-liner `deploy_sonda_disparar(ARRAY['<edge>'])` que o `sonda:sql` oferece — consumia
 * uma das duas vagas de TODAS as outras edges. Medido em prod (âncora 2026-09-10 23:20Z, logo após o
 * tick parcial de 1 disparo das 23:14:15Z): janela global → 1 edge com 2 disparos e **14 com 1**;
 * janela por edge → **15 com 2**, nenhuma com 1.
 *
 * A `idade_min` vem do relógio do BANCO porque o juiz aplica o teto sobre ela: comparar `now()` local
 * com `enfileirado_em` do servidor introduziria skew de relógio num veredito.
 */
export const SQL_SONDA_CRON_DISPAROS = `
WITH recorte AS (
  SELECT d.tick_id, d.edge, d.request_id, d.enfileirado_em,
         row_number() OVER (PARTITION BY d.edge ORDER BY d.enfileirado_em DESC, d.request_id DESC) AS n
  FROM public.deploy_sonda_disparos d
  WHERE d.enfileirado_em > now() - interval '${JANELA_VOLUME_DISPAROS}'
)
SELECT tick_id::text, edge, request_id,
       round((extract(epoch FROM (now() - enfileirado_em)) / 60.0)::numeric, 1)::text
FROM recorte
WHERE n <= ${DISPAROS_QUE_JULGAM}
ORDER BY edge, n;
`.trim();

/**
 * Quais desses `request_id` viraram atestação, e com que identidade no CORPO.
 *
 * Lê o LEDGER e a janela viva — a mesma união do veredito principal. Uma atestação que só existe
 * na janela ainda não foi colhida, e ignorá-la faria o CLI acusar silêncio nos 15 minutos entre a
 * resposta e a passagem do coletor.
 *
 * O recorte é o MESMO de `SQL_SONDA_CRON_DISPAROS` — por edge, não por tick global. As duas leituras
 * têm de concordar sobre o conjunto examinado: um disparo que o juiz julga e cuja atestação não foi
 * perguntada aqui viraria silêncio fabricado.
 *
 * **O `request_id` NÃO é único no tempo.** É `net._http_response.id`, que sai de uma sequência que
 * o pg_net REINICIA (4 vezes entre 2026-10-29 e 2026-11-25: 136392→4, 1193→3, 2183→1, 36397→2). Sem
 * o corte `observado_em >= enfileirado_em`, o disparo 570 de 2026-11-26 casava também com a eco do
 * `analytics-outbox-drain` de 2026-10-29 de mesmo id — 🔴 IDENTIDADE_INCOERENTE falso em 10 edges, e
 * o `pendencias:deploy` saindo 1. O corte não é atribuição por tempo: uma resposta anterior ao
 * disparo não pode ser dele. A ligação continua sendo o `request_id`.
 */
export const SQL_SONDA_CRON_ATESTACOES = `
WITH recorte AS (
  SELECT d.request_id, d.enfileirado_em,
         row_number() OVER (PARTITION BY d.edge ORDER BY d.enfileirado_em DESC, d.request_id DESC) AS n
  FROM public.deploy_sonda_disparos d
  WHERE d.enfileirado_em > now() - interval '${JANELA_VOLUME_DISPAROS}'
), pedidos AS (
  SELECT request_id, enfileirado_em FROM recorte WHERE n <= ${DISPAROS_QUE_JULGAM}
), tudo AS (
  SELECT request_id, edge, observado_em FROM public.deploy_atestacoes
  UNION ALL
  SELECT request_id, edge, observado_em FROM public.deploy_atestacoes_janela_viva()
)
SELECT DISTINCT tudo.request_id, tudo.edge
FROM tudo JOIN pedidos p ON p.request_id = tudo.request_id
                        AND tudo.observado_em >= p.enfileirado_em
ORDER BY 1;
`.trim();

/** Minutos desde o último sucesso do cron de SONDA (não o do ledger). `nunca` = recém-aplicado. */
/**
 * A CLASSE que o relé declarou por `request_id`, enquanto a janela do pg_net a preserva.
 *
 * Sem isso o achado especula três hipóteses de rollback mesmo quando a causa está escrita no corpo
 * (`sem-chave`, `timeout`, `cors-sem-sonda`). Guards de forma idênticos aos da janela viva: filtro
 * textual ANTES do cast, e o cast dentro de um `CASE` — ordem de avaliação é da LINGUAGEM, não do
 * plano, e um corpo truncado que comece com `{` abortaria a consulta inteira.
 */
export const SQL_SONDA_CRON_MOTIVOS = `
SELECT r.id, r.c ->> 'classe'
FROM (
  SELECT d.request_id AS id,
         CASE WHEN x.content IS JSON OBJECT THEN x.content::jsonb END AS c
  FROM public.deploy_sonda_disparos d
  JOIN net._http_response x ON x.id = d.request_id
                           AND x.created >= d.enfileirado_em  -- o id é reciclado (ver ATESTACOES)
  WHERE d.enfileirado_em > now() - interval '48 hours'
    AND x.content IS NOT NULL
    AND left(ltrim(x.content), 1) = '{'
    AND x.content LIKE '%"classe"%'
) r
WHERE r.c IS NOT NULL
  AND jsonb_typeof(r.c -> 'classe') = 'string'
ORDER BY r.id;
`.trim();

/**
 * Há quantos minutos cada edge ATIVA espera por uma pergunta: desde o último disparo para ELA — em
 * qualquer tick, inclusive o manual que o `sonda:sql` oferece — ou desde `habilitado_em`, o que for
 * MAIS RECENTE. É o que dá TETO à espera: sem medida, "sem pergunta" descreveria para sempre tanto a
 * edge que acabou de entrar quanto a que o dispatcher parou de perguntar.
 *
 * O `greatest` com o último disparo é o que mede a espera pelo que de fato aconteceu com ELA, e não
 * pela data de cadastro: `habilitado_em` sozinho faria toda edge antiga parecer esquecida. (Até
 * 2026-10-09 havia uma segunda razão — um tick parcial deslocava o tick do cron da janela GLOBAL de 2 e
 * as outras edges pareceriam esquecidas. Essa causa morreu com a janela por edge; a régua segue certa
 * pela primeira.) O kill switch é o avesso: o `UPDATE … SET ativo` NÃO mexe em `habilitado_em`, então
 * uma edge recém-reativada conta a espera desde antes de ser desligada — é por isso que o teto gera
 * AVISO (que nomeia as duas causas), nunca achado.
 *
 * Lida só quando alguma ativa ficou fora dos ticks que julgam: no caso comum não custa round-trip.
 */
export const SQL_SONDA_CRON_ESPERA = `
SELECT a.edge,
       round((extract(epoch FROM (now() - greatest(a.habilitado_em, max(d.enfileirado_em)))) / 60.0)::numeric, 1)::text
FROM public.deploy_sonda_alvos a
LEFT JOIN public.deploy_sonda_disparos d ON d.edge = a.edge
WHERE a.ativo
GROUP BY a.edge, a.habilitado_em
ORDER BY a.edge;
`.trim();

export const SQL_SAUDE_CRON_SONDA = `
SELECT coalesce(
  round((extract(epoch FROM (now() - max(d.end_time))) / 60.0)::numeric, 1)::text,
  'nunca')
FROM cron.job j
LEFT JOIN cron.job_run_details d ON d.jobid = j.jobid AND d.status = 'succeeded'
WHERE j.jobname = '${CRON_SONDA}';
`.trim();

/**
 * TODAS as leituras de prod deste CLI, com nome — o pacote do transporte da nuvem. Consulta nova
 * que não entrar aqui não "some" na nuvem: o leitor LANÇA `TRANSPORTE_FORA_DO_PACOTE` (exit 2), e
 * o teste de cobertura em `pendencias-deploy.test.ts` reprova antes, no CI.
 */
export const CONSULTAS_NUVEM: Consultas = {
  observacoes: SQL,
  saude_coletor: SQL_SAUDE_COLETOR,
  sem_identidade: SQL_SEM_IDENTIDADE,
  sonda_alvos: SQL_SONDA_CRON_ALVOS,
  sonda_disparos: SQL_SONDA_CRON_DISPAROS,
  sonda_atestacoes: SQL_SONDA_CRON_ATESTACOES,
  sonda_motivos: SQL_SONDA_CRON_MOTIVOS,
  sonda_saude: SQL_SAUDE_CRON_SONDA,
  sonda_espera: SQL_SONDA_CRON_ESPERA,
};

/** Quem consome a resposta — resposta gerada para outro CLI é recusada como "arquivo de outra leitura". */
export const CONSUMIDOR_NUVEM = 'pendencias-deploy';

/**
 * Lê o `--ids` do argv, ou LANÇA (⇒ exit 2). A flag é opcional; o que não é opcional é ela ser
 * inequívoca — argumento digitado errado que caísse em "sem atribuição" devolveria o relatório
 * ANTIGO com cara de novo, e o founder concluiria que a atribuição não funciona.
 */
export function lerArgIds(argv: string[]): string | null {
  const USO =
    'Uso: bun run pendencias:deploy [--json] [--ids=\'{"<edge>": <request_id>, …}\'] [--sql-nuvem | --dados-nuvem=<arquivo>]';
  let ids: string | null = null;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    let valor: string | undefined;

    if (arg === '--ids') {
      valor = argv[i + 1];
      i += 1;
    } else if (arg.startsWith('--ids=')) {
      valor = arg.slice('--ids='.length);
    } else if (arg === '--json') {
      // conhecida aqui, LIDA em `lerArgJson`: um validador só para todo o argv, senão a flag nova
      // cairia em "argumento desconhecido" e o `--json` nasceria recusado pelo próprio CLI.
      continue;
    } else if (arg === '--sql-nuvem' || arg.startsWith('--dados-nuvem=')) {
      // idem: conhecidas aqui, LIDAS por `separarFlagsNuvem` (lib/transporte-nuvem.ts).
      continue;
    } else if (arg === '--dados-nuvem') {
      i += 1; // o valor é do `separarFlagsNuvem`, não um argumento solto
      continue;
    } else {
      throw new Error(`argumento desconhecido: ${arg}. ${USO}`);
    }

    if (valor === undefined || valor.trim() === '') {
      throw new Error(`--ids veio sem valor. Cole o JSON do PASSO 1 do \`sonda:sql\`. ${USO}`);
    }
    if (ids !== null) {
      throw new Error('--ids repetido: dois JSONs são duas levas, e escolher um deles é escolher por ordem.');
    }
    ids = valor;
  }

  return ids;
}

/** A seção da classe. Sem resposta sem identidade não há seção — silêncio aqui é o certo. */
export function formatarSemIdentidade(resumo: ReturnType<typeof resumirSemIdentidade>): string[] {
  if (resumo.total === 0) return [];
  return [
    `\n🔴 SONDA_SEM_IDENTIDADE — ${resumo.total} resposta(s) \`probe:true\` SEM \`edge\` no corpo`,
    `   versao respondida: ${resumo.porVersao.map((v) => `${v.versao} × ${v.n}`).join(' · ')}`,
    `   request_id: ${resumo.requestIds.join(', ')}`,
    `   Bundle anterior a ${DATA_ECO_COM_IDENTIDADE}, quando o eco passou a trazer edge+fonte (069540905).`,
    '   Isto é DEPLOY PENDENTE por closure, não ausência de dado: NÃO RE-SONDE — a resposta seria a mesma.',
    '   Para virar veredito POR EDGE, cole o JSON do PASSO 1:',
    `     bun run sonda:sql --so-disparo <edge>…   →   bun run pendencias:deploy --ids='<json do passo 1>'`,
  ];
}

function psql(sql: string): string {
  return execFileSync(PSQL_RO, ['-A', '-F', '|', '-t', '-c', sql], {
    encoding: 'utf8',
    timeout: 60_000,
  });
}

function semChatter(saida: string): string[] {
  return saida
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l !== '' && l !== 'SET');
}

/**
 * O esperado por edge, lido da MAIN (`origin/main` recém-buscada): `fonte` do mapa commitado +
 * `VERSAO` do `versao.ts` — os dois pela ref, nunca pela árvore de trabalho.
 *
 * Não recalcula o fingerprint aqui: quem garante que o mapa da main bate com a fonte da main é o
 * gate `sonda:fingerprint` do CI, que todo commit da main já passou — recalcular exigiria ler o
 * closure inteiro por `git show` (centenas de blobs) para provar o que o CI provou.
 *
 * LANÇA (⇒ exit 2) se o fetch falhar, se o mapa não existir na ref, ou se algum `versao.ts` está
 * ausente/ilegível: esperado indeterminável não é "sem divergência" (achado do Codex — validar o
 * universo antes de julgar).
 */
export function lerEsperados(): Record<string, Esperado> {
  const fetch = git(['fetch', '--quiet', 'origin', 'main']);
  if (!fetch.ok) {
    throw new Error(
      '`git fetch origin main` falhou — sem a main ATUAL não sei o que prod deveria servir (ref velha fabricaria veredito)',
    );
  }
  const textoMapa = lerNaRev(REF_MAIN, ARQ_MAPA);
  if (textoMapa === null) throw new Error(`${ARQ_MAPA} não existe em ${REF_MAIN}`);
  const mapa = parsearMapa(textoMapa);

  const esperados: Record<string, Esperado> = {};
  const ilegiveis: string[] = [];
  for (const [edge, fonte] of Object.entries(mapa)) {
    const texto = lerNaRev(REF_MAIN, `${RAIZ_EDGES}/${edge}/versao.ts`);
    const versao = texto === null ? null : extrairVersao(texto);
    if (versao === null) {
      ilegiveis.push(edge);
      continue;
    }
    esperados[edge] = { fonte, versao };
  }
  if (ilegiveis.length > 0) {
    throw new Error(
      `\`export const VERSAO\` ilegível ou ausente em ${REF_MAIN} para: ${ilegiveis.join(', ')}. ` +
        'Sem os dois marcadores o par (versao, fonte) não se julga.',
    );
  }
  return esperados;
}

/**
 * O universo REAL de edges da ref — e quais delas este instrumento NÃO alcança.
 *
 * FAIL-CLOSED: `git ls-tree` que falha vira exceção, e o `main` a converte em exit 2 (mecânica).
 * Degradar para lista vazia aqui imprimiria `0 fora do alcance` — o mesmo silêncio que esta função
 * existe para desfazer, agora com cara de boa notícia. Universo que não se lê não é universo limpo.
 *
 * A classificação de escrita usa `detectarMutacao`/`detectarRpcs` do `sonda-edge-nova-gate.ts`,
 * que limpam comentário com o stripper COMPARTILHADO (`removerComentarios`). Regex local aqui
 * contaria `.insert(` dentro de comentário ou de string como escrita — verde/vermelho por
 * cegueira, a armadilha dos gates textuais do `docs/agent/maquinas-meta.md`.
 *
 * LIMITE declarado: lê o `index.ts` da pasta, não o fecho transitivo de `_shared/` — mesmo alcance
 * dos detectores no gate irmão. A classe é um ROTEIRO de prioridade, não um alvará: `nenhuma` diz
 * "o index.ts não escreve", não "a edge é inerte".
 */
export function lerUniverso(ref: string = REF_MAIN): Universo {
  const { ok, saida } = git(['ls-tree', '--name-only', '-d', ref, `${RAIZ_EDGES}/`]);
  if (!ok) {
    throw new Error(
      `\`git ls-tree -d ${ref} ${RAIZ_EDGES}/\` falhou — sem o universo de edges da ref o ` +
        'denominador da cobertura seria inventado, e foi um denominador inventado que escondeu a ' +
        '`tint-omie-sync` no #2824.',
    );
  }

  const pastas = saida
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l !== '')
    .map((l) => l.slice(`${RAIZ_EDGES}/`.length))
    .filter((n) => n !== '' && n !== '_shared');

  return montarUniverso(pastas, (caminho) => lerNaRev(ref, caminho));
}

/**
 * O miolo PURO do universo — sem git, com o leitor injetado.
 *
 * Separado por motivo medido, não por estética: a UNIÃO das duas réguas abaixo nasceu SEM sensor.
 * Na árvore real toda edge com `versao.ts` também tem `index.ts`, então um teste contra o repo
 * fica VERDE mesmo com a régua errada — verde por vacuidade. A falsificação pegou isso (sabotar a
 * união não derrubou nada) e a resposta foi este seam, o mesmo que `montarEstadoNovas` tem no
 * gate irmão e pelo mesmo motivo: o caso que distingue as réguas não existe na árvore, só em
 * fixture.
 */
export function montarUniverso(pastas: string[], ler: (caminho: string) => string | null): Universo {
  const existentes: string[] = [];
  const semMarcador: EdgeSemMarcador[] = [];
  for (const edge of [...pastas].sort()) {
    // A pasta conta como edge quando tem `index.ts` (é servida — a régua do `sonda:nova`) OU
    // `versao.ts` (o mapa a mapeia — a régua do `sonda:fingerprint`). A UNIÃO, e não só a
    // primeira, porque as duas réguas são de gates diferentes e usar uma só deixa o denominador
    // MENOR que o mapa quando elas divergem — e `totalExistentes < totalMapeadas` imprimiria
    // cobertura acima de 100%, que é o defeito deste relatório ao contrário. Pasta sem nenhum
    // dos dois não é edge e segue fora do denominador.
    const temEntrada = ler(`${RAIZ_EDGES}/${edge}/index.ts`) !== null;
    const temMarcador = ler(`${RAIZ_EDGES}/${edge}/versao.ts`) !== null;
    if (!temEntrada && !temMarcador) continue;
    existentes.push(edge);
    if (temMarcador) continue;

    const corpo = ler(`${RAIZ_EDGES}/${edge}/index.ts`) ?? '';
    const escrita: EdgeSemMarcador['escrita'] =
      detectarMutacao(corpo) !== null ? 'postgrest' : detectarRpcs(corpo).length > 0 ? 'rpc' : 'nenhuma';
    semMarcador.push({ edge, escrita });
  }

  return { totalExistentes: existentes.length, semMarcador };
}

/**
 * ── A allowlist do cron de sonda, lida NA REF ─────────────────────────────────────────────────
 *
 * Incidente de 2026-09-10: o guard de intrusos comparava o banco com o `import` de
 * `SONDA_CRON_ALVOS` — o DISCO — enquanto o resto deste CLI julga contra a ref. Num worktree 10
 * commits atrás, `omie-desconto-backfill` estava na main e ativa no banco (migration da onda 5
 * aplicada), mas não no disco: virou "intrusa", e o relatório imprimiu o remédio pronto para colar
 * — `UPDATE … SET ativo = false`, desfazendo a migration e tirando do cron uma edge provada. Duas
 * fontes de verdade no mesmo sensor; a mais frequente das causas (worktree defasado, ~30 no repo)
 * recebia o remédio mais destrutivo. O disco agora só NOMEIA a defasagem; quem julga é a ref.
 *
 * O parser da allowlist e o diagnóstico da defasagem moram em `scripts/lib/sonda-cron-allowlist.ts`,
 * compartilhados com o `sonda:sql` — o outro sensor que decidia por esta allowlist do disco.
 */

/** Só `ref` julga. `disco` (o import desta árvore) existe para NOMEAR a defasagem, nunca para decidir. */
export interface Allowlists {
  ref: string[];
  disco: string[];
  worktree: EstadoWorktree | null;
}

/**
 * Quantos commits separam o worktree da ref. `null` quando o git não responde ou responde fora do
 * formato — ausente ≠ zero: o diagnóstico diz "não consegui contar", nunca "0 atrás".
 */
export function estadoDoWorktree(gitFn: typeof git = git): EstadoWorktree | null {
  const r = gitFn(['rev-list', '--left-right', '--count', `HEAD...${REF_MAIN}`]);
  if (!r.ok) return null;
  return parsearEstadoWorktree(r.saida);
}

/**
 * A allowlist da REF (que julga) e a do disco (que só nomeia a defasagem). Chame DEPOIS de
 * `lerEsperados()`, que faz o fetch: a ref lida aqui é a recém-buscada.
 *
 * LANÇA (⇒ exit 2) se o `git show` falhar: sem a allowlist da main não se sabe o que o banco pode
 * sondar, e tratar a falha como lista vazia transformaria TODA edge ativa em intrusa com UPDATE.
 *
 * Duas árvores, uma suposição: o `disco` é o import da árvore do SCRIPT; o git (ref, `rev-list`)
 * roda no cwd. No uso real (raiz da worktree, como o /fecho chama) são a mesma; rodando o CLI de
 * outro repo, só o diagnóstico da defasagem mistura as duas — o julgamento continua sendo da ref.
 */
export function lerAllowlists(
  ler: (rev: string, caminho: string) => string | null = lerNaRev,
  disco: readonly { edge: string }[] = SONDA_CRON_ALVOS,
  gitFn: typeof git = git,
): Allowlists {
  const texto = ler(REF_MAIN, ARQ_ALLOWLIST);
  if (texto === null) {
    throw new Error(
      `ALLOWLIST_ILEGIVEL: \`git show ${REF_MAIN}:${ARQ_ALLOWLIST}\` falhou — sem a allowlist da main ` +
        'não sei o que o banco pode sondar (ausente ≠ vazia).',
    );
  }
  return { ref: extrairAlvosDaAllowlist(texto), disco: disco.map((a) => a.edge), worktree: estadoDoWorktree(gitFn) };
}

/**
 * O remédio depende de ONDE a edge intrusa falta. Só a que falta na ref E no disco recebe o
 * UPDATE: nada que este worktree veja a aprova. A que o disco aprova e a main não é ambígua — sua
 * entrega ainda não mergeada (banco adiantado) ou uma remoção na main que o worktree não viu — e
 * desativar às cegas pode desfazer o que está a um merge de ser certo. Sincronizar desempata: se a
 * main removeu, o disco perde a edge e a próxima leitura já imprime o UPDATE.
 */
function mecanicaDosIntrusos(intrusos: string[], a: Allowlists): string {
  const noDisco = new Set(a.disco);
  const semAprovacao = intrusos.filter((e) => !noDisco.has(e));
  const soNoWorktree = intrusos.filter((e) => noDisco.has(e));
  const partes: string[] = [];
  if (semAprovacao.length > 0) {
    partes.push(
      `ALVO_SEM_APROVACAO — o banco sonda edge(s) que ${REF_MAIN} NÃO aprovou: ${semAprovacao.join(', ')}. ` +
        'Só a allowlist da main teve todos os closures históricos executados (`bun run sonda:cron-prova`). ' +
        `Desative no banco: UPDATE public.deploy_sonda_alvos SET ativo = false WHERE edge IN ('${semAprovacao.join("','")}');`,
    );
  }
  if (soNoWorktree.length > 0) {
    partes.push(
      `ALVO_SO_NO_WORKTREE — o banco sonda edge(s) que o SEU worktree aprova e ${REF_MAIN} NÃO: ` +
        `${soNoWorktree.join(', ')} (${diagnosticoWorktree(a.worktree, REF_MAIN)}). NÃO desative a partir desta leitura: ` +
        `rode de novo depois de sincronizar com ${REF_MAIN} — se a main REMOVEU a edge, o sensor passa a imprimir ` +
        'o UPDATE; se a aprovação é entrega ainda não mergeada, o banco foi adiantado antes do merge, e o ' +
        'default-deny vale pela main até lá.',
    );
  }
  return partes.join('\n   ');
}

/** Aviso (não reprova): a allowlist do disco difere da da ref. Igual → null — silêncio é o certo. */
function avisoAllowlistDefasada(a: Allowlists): string | null {
  const diferencas = descreverDivergencia(a.ref, a.disco);
  if (diferencas === null) return null;
  return (
    `   ⚠️  ALLOWLIST_DEFASADA — a allowlist do seu worktree difere da de ${REF_MAIN} (${diferencas}); ` +
    `${diagnosticoWorktree(a.worktree, REF_MAIN)}. Este julgamento usou a de ${REF_MAIN}; o código do sensor é o do seu worktree.`
  );
}

/**
 * O contexto que só o git responde.
 *
 * `parCoerente`: o commit mais ANTIGO em que a entrada `"edge": "fonte"` aparece no mapa é onde
 * esse `fonte` ENTROU na main; o `versao.ts` naquele commit é a versão que coexistiu com ele —
 * `versao.ts` está no closure, então enquanto o `fonte` não mudar a versão também não muda. Se o
 * `fonte` observado nunca esteve no mapa, o bundle não veio de commit nenhum da main.
 *
 * `diasPendente`: o commit mais RECENTE em que a entrada esperada aparece é onde ela entrou (ela é
 * a atual, logo nunca saiu); a idade dele é há quanto tempo a pendência existe.
 */
export function contextoGit(): Contexto {
  const agulha = (edge: string, fonte: string) => `-S"${edge}": "${fonte}"`;
  return {
    parCoerente(edge, versao, fonte) {
      const r = git(['log', REF_MAIN, '--format=%H', agulha(edge, fonte), '--', ARQ_MAPA]);
      if (!r.ok) throw new Error(`git log -S falhou para ${edge} — sem git não há coerência a provar`);
      const commits = r.saida.split('\n').filter((c) => c !== '');
      if (commits.length === 0) return false;
      const entrou = commits[commits.length - 1];
      const texto = lerNaRev(entrou, `${RAIZ_EDGES}/${edge}/versao.ts`);
      return texto !== null && extrairVersao(texto) === versao;
    },
    diasPendente(edge, fonteEsperado) {
      const r = git(['log', REF_MAIN, '-1', '--format=%ct', agulha(edge, fonteEsperado), '--', ARQ_MAPA]);
      if (!r.ok || r.saida === '') return null;
      const ct = Number(r.saida);
      if (!Number.isFinite(ct)) return null;
      return Math.floor((Date.now() / 1000 - ct) / 86_400);
    },
  };
}

function idade(v: Veredito): string {
  if (v.idadeHoras === null) return '';
  if (v.idadeHoras < 1) return `há ${Math.round(v.idadeHoras * 60)} min`;
  if (v.idadeHoras < 48) return `há ${Math.round(v.idadeHoras)} h`;
  return `há ${Math.round(v.idadeHoras / 24)} d`;
}

/**
 * A seção que faltava: as edges que o julgamento NÃO ALCANÇA, nomeadas uma a uma.
 *
 * Não é pendência e não muda exit code — é AVISO, e de propósito. Elas não estão reprovadas: não
 * há prova a cobrar de quem não tem sensor, e reprovar o passivo quebraria toda sessão por
 * condição pré-existente. O que a seção faz é tirar o silêncio do acidente: 35 nomes na tela são
 * uma dívida declarada, e a dívida declarada é a que alguém escolhe pagar.
 *
 * Quem COBRA a decisão é o `sonda:nova`, no PR que mexer no corpo de uma delas — lá a decisão tem
 * contexto e dono. Aqui só se declara.
 */
export function linhasSemMarcador(u: Universo): string[] {
  if (u.semMarcador.length === 0) return [];
  const n = contarEscrita(u.semMarcador);
  // Escritoras primeiro: a classe é um roteiro de prioridade, e `tint-omie-sync` — a edge do
  // #2824 — está nessa primeira linha. Dentro da classe, ordem alfabética (saída estável).
  const peso: Record<EdgeSemMarcador['escrita'], number> = { postgrest: 0, rpc: 1, nenhuma: 2 };
  const marca: Record<EdgeSemMarcador['escrita'], string> = {
    postgrest: '✍️  escreve',
    rpc: '❔ rpc',
    nenhuma: '·  —',
  };
  return [
    `\n⚫ FORA DO ALCANCE deste instrumento — ${u.semMarcador.length} edge(s) sem \`versao.ts\`` +
      '\n   Não têm marcador ⇒ não entram no mapa de fingerprints ⇒ não têm (versao, fonte) a julgar.' +
      '\n   Deploy pendente nelas é INVISÍVEL aqui, hoje e sempre, até que sejam instrumentadas.' +
      `\n   ${n.postgrest} escrevem no banco por PostgREST · ${n.rpc} só por \`.rpc()\` (opaco) · ${n.nenhuma} nem um nem outro`,
    ...[...u.semMarcador]
      .sort((a, b) => peso[a.escrita] - peso[b.escrita] || a.edge.localeCompare(b.edge))
      .map((e) => `   ${e.edge.padEnd(34)}${marca[e.escrita]}`),
    '   → decidir por edge, no PR que mexer nela: instrumentar (`versao.ts` + `sonda:fingerprint --write`)' +
      '\n     ou dispensar em `DISPENSAS` (scripts/sonda-edge-nova-gate.ts) com `porque` assinado.',
  ];
}

/**
 * Os TRÊS números, nesta ordem, porque dois deles sozinhos mentem:
 *   · observadas/mapeadas  — o que ele julgou (era a linha ANTIGA, lida como cobertura total)
 *   · mapeadas/existentes  — o que ele ALCANÇA do que existe (62/97 = 64%, não 100%)
 *
 * Imprimir só o 1º par foi o que escondeu a `tint-omie-sync` no #2824: `62/62` não estava errado,
 * estava incompleto, e incompleto com cara de completo é o que se lê como aprovação.
 */
export function linhaCobertura(rel: Relatorio, u: Universo): string {
  const alcance =
    u.totalExistentes > 0
      ? ` · alcance: ${rel.totalMapeadas}/${u.totalExistentes} edges da ref instrumentadas` +
        (u.semMarcador.length > 0 ? ` (${u.semMarcador.length} fora do alcance, acima)` : '')
      : '';
  return `\n─── cobertura: ${rel.totalObservadas}/${rel.totalMapeadas} edges mapeadas com atestação (ledger ∪ janela viva)${alcance}`;
}

function imprimir(rel: Relatorio, linhasSemIdentidade: string[], universo: Universo): void {
  // Tipados como `Estado` de propósito: um estado novo na lib sem rótulo aqui — ou um nome
  // digitado errado — vira erro de compilação, não seção que some calada do relatório.
  const ordem: Estado[] = [
    'DIVERGE_P1',
    'INCOERENTE',
    'SEM_MAPA_NO_BUNDLE',
    'FORA_DO_MAPA',
    'DIVERGE_P2',
    'SEM_FONTE_NO_ECO',
    'NUNCA_ATESTADA',
    'CONFERE',
  ];
  const rotulo: Record<Estado, string> = {
    DIVERGE_P1: '🔴 P1 — DEPLOY PENDENTE declarado (versao bumpou): deploy no PR',
    INCOERENTE: '🔴 bundle INCOERENTE (par versao/fonte nunca existiu na main): deploy PARCIAL ou bundle de fora da main',
    SEM_MAPA_NO_BUNDLE: '🔴 BUNDLE SEM O MAPA (_shared/sonda-fingerprints.ts ficou para trás no deploy)',
    FORA_DO_MAPA: '🟠 prod serve edge que a main não mapeia',
    DIVERGE_P2: '🟡 P2 — DEPLOY PENDENTE não declarado (closure mudou sem bump): política = leva agrupada, escala após 7 d',
    SEM_FONTE_NO_ECO: '⚪ eco sem `fonte` — não prova o closure: sonde-a',
    NUNCA_ATESTADA: '⚪ NUNCA atestada (ausência de dado, NÃO é ok): precisa da 1ª sonda',
    CONFERE: '✅ confere',
  };

  for (const estado of ordem) {
    const grupo: Veredito[] = rel.vereditos.filter((v) => v.estado === estado);
    if (grupo.length === 0) continue;
    console.log(`\n${rotulo[estado]} — ${grupo.length}`);
    for (const v of grupo) {
      let det = '';
      switch (v.estado) {
        case 'DIVERGE_P1':
          det = `  prod ${v.versao} → main ${v.versaoEsperada} · pendente há ${v.diasPendente ?? '?'} d`;
          break;
        case 'DIVERGE_P2':
          det = `  ${v.versao} · fonte ${v.observado?.slice(0, 10)}… → ${v.esperado?.slice(0, 10)}… · pendente há ${v.diasPendente ?? '?'} d${v.escalada ? ' · ⚠️ ESCALADA' : ''}`;
          break;
        case 'INCOERENTE':
          det = `  prod (${v.versao}, ${v.observado?.slice(0, 10)}…) · main (${v.versaoEsperada}, ${v.esperado?.slice(0, 10)}…)`;
          break;
        case 'NUNCA_ATESTADA':
          det = '';
          break;
        default:
          det = `  ${v.versao ?? ''} · visto ${idade(v)} via ${v.via}`;
      }
      console.log(`   ${v.edge.padEnd(34)}${det}`);
    }
  }

  for (const linha of linhasSemIdentidade) console.log(linha);

  const sondar = edgesParaSondar(rel);
  if (sondar.length > 0) {
    console.log(
      `\n   → sonda: bun run sonda:sql ${sondar.join(' ')}` +
        '\n     O PASSO 1 escreve (vault + INSERT): commite o .sql em db/ e rode `bun run db:aplicar` — ou' +
        '\n     cole no SQL Editor. O PASSO 2 é SELECT puro e roda no psql-ro.' +
        '\n     A resposta entra no ledger em até 15 min (cron deploy-atestacoes-colher) e vale até o fonte da main mudar.',
    );
    // Sem `--ids` não dá para saber QUAIS destas já responderam — mas dá para não deixar as duas
    // instruções se contradizerem na mesma tela. A ressalva é o que impede a re-sonda inútil.
    if (linhasSemIdentidade.length > 0) {
      console.log(
        '     ⚠️  Há resposta(s) SEM IDENTIDADE na janela (acima): parte desta lista pode já ter respondido.',
      );
      console.log('        Se você acabou de sondar, ATRIBUA com --ids em vez de sondar de novo.');
    }
  }

  for (const linha of linhasSemMarcador(universo)) console.log(linha);

  console.log(linhaCobertura(rel, universo));
  if (rel.foraDoMapaHistoricas.length > 0) {
    console.log(
      `    ${rel.foraDoMapaHistoricas.length} edge(s) só no histórico do ledger, sem observação fresca (main não mapeia): ${rel.foraDoMapaHistoricas.join(', ')}`,
    );
  }
}

/** Minutos, como o psql devolve: `34.0`. Vazio NÃO casa — `Number('')` é 0, e 0 min mentiria "perguntada agora". */
/** Minutos em `edge|minutos` e na `idade_min` do disparo — o `round(...,1)::text` do PG. */
const MINUTOS = /^\d+(\.\d+)?$/;

/** `edge|minutos` por linha. Linha fora do formato LANÇA: espera ilegível é ausência de medida. */
function parsearEspera(saida: string): Map<string, number> {
  const espera = new Map<string, number>();
  for (const linha of semChatter(saida)) {
    const [edge, min] = linha.split('|');
    if (!edge || min === undefined || !MINUTOS.test(min)) {
      throw new Error(`linha de espera fora do formato: ${linha}`);
    }
    espera.set(edge, Number(min));
  }
  return espera;
}

/**
 * Lê e julga a sonda por CRON. Devolve as linhas a imprimir e quantos ACHADOS houve (pendências).
 *
 * Degrada com AVISO — nunca com exit 2 — quando as tabelas da F2 não existem: a F3 pode chegar ao
 * repo antes de o founder colar a migration, e reprovar por isso transformaria uma entrega em voo
 * num bloqueio para todas as sessões. A mecânica de verdade (cron parado, banco fora do repo) só
 * se aplica quando a F2 JÁ está no ar, porque só aí o silêncio significa alguma coisa.
 *
 * "O repo", aqui, é a allowlist de `origin/main` (`allowlists.ref`) — a mesma ref do resto do CLI.
 * O disco só entra para escolher o remédio e nomear a defasagem (ver `lerAllowlists`).
 */
export function secaoSondaCron(
  estadoPorEdge: Map<string, string>,
  ler: (sql: string) => string,
  allowlists: Allowlists,
): { linhas: string[]; achados: number; mecanica: string | null } {
  const linhas: string[] = [];
  let ativos: string[];
  try {
    ativos = semChatter(ler(SQL_SONDA_CRON_ALVOS));
  } catch (e) {
    const stderr = String((e as Error & { stderr?: string | Buffer }).stderr ?? '');
    // ASCII em caixa fixa: `exist` casa "does not exist" E "nao existe" sem depender de acento.
    if (stderr.includes('deploy_sonda_alvos') && stderr.includes('exist')) {
      return {
        linhas: [
          `\n🕒 SONDA POR CRON: ainda não instalada — a migration ${MIGRATION_SONDA_CRON} não foi aplicada.`,
          '   Enquanto isso, a atestação continua dependendo da sonda humana (`bun run sonda:sql`).',
        ],
        achados: 0,
        mecanica: null,
      };
    }
    return { linhas: [], achados: 0, mecanica: `leitura da sonda por cron falhou — ${(e as Error).message}` };
  }

  const intrusos = alvosForaDoRepo(ativos, allowlists.ref);
  if (intrusos.length > 0) {
    return { linhas: [], achados: 0, mecanica: mecanicaDosIntrusos(intrusos, allowlists) };
  }

  const saude = semChatter(ler(SQL_SAUDE_CRON_SONDA));
  const minutos = saude.length === 1 && saude[0] !== 'nunca' ? Number(saude[0]) : null;
  if (saude.length !== 1) {
    return { linhas: [], achados: 0, mecanica: `o cron '${CRON_SONDA}' não existe em prod — a migration ${MIGRATION_SONDA_CRON} não foi aplicada inteira.` };
  }
  if (minutos !== null && !Number.isFinite(minutos)) {
    return { linhas: [], achados: 0, mecanica: `a saúde do cron '${CRON_SONDA}' veio ilegível: ${saude[0]}` };
  }
  if (cronSondaParado(minutos)) {
    return {
      linhas: [],
      achados: 0,
      mecanica:
        `o cron '${CRON_SONDA}' não tem execução bem-sucedida há ${saude[0]} min. ` +
        'Sem ele o silêncio das edges não significa nada — confira cron.job_run_details.',
    };
  }

  // A idade é recusada com a MESMA régua da espera: idade ilegível é ausência de medida, e um
  // disparo sem idade não pode entrar num exame cujo teto se mede em minutos.
  const disparos: Disparo[] = [];
  for (const linha of semChatter(ler(SQL_SONDA_CRON_DISPAROS))) {
    const [tickId, edge, req, idade] = linha.split('|');
    const requestId = Number(req);
    if (!tickId || !edge || !Number.isFinite(requestId) || idade === undefined || !MINUTOS.test(idade)) {
      return { linhas: [], achados: 0, mecanica: `linha de disparo fora do formato: ${linha}` };
    }
    disparos.push({ tickId, edge, requestId, idadeMin: Number(idade) });
  }

  const atestacoes: AtestacaoAtribuida[] = [];
  for (const linha of semChatter(ler(SQL_SONDA_CRON_ATESTACOES))) {
    const [req, edge] = linha.split('|');
    const requestId = Number(req);
    if (!edge || !Number.isFinite(requestId)) {
      return { linhas: [], achados: 0, mecanica: `linha de atestação fora do formato: ${linha}` };
    }
    atestacoes.push({ requestId, edgeDoCorpo: edge });
  }

  // A causa que o relé declarou, quando a janela ainda a preserva. Falha aqui NÃO é mecânica: o
  // veredito não depende dela, só a qualidade da explicação — degradar para "não sei" é honesto,
  // reprovar seria trocar um diagnóstico melhor por nenhum relatório.
  const motivos: Array<{ requestId: number; classe: string }> = [];
  try {
    for (const linha of semChatter(ler(SQL_SONDA_CRON_MOTIVOS))) {
      const [req, classe] = linha.split('|');
      const requestId = Number(req);
      if (classe && Number.isFinite(requestId)) motivos.push({ requestId, classe });
    }
  } catch {
    // segue sem os motivos
  }

  const r = julgarSondaCron({
    ativosNoBanco: ativos,
    allowlistDoRepo: allowlists.ref,
    disparos,
    atestacoes,
    estadoPorEdge,
    motivos,
  });

  // Quem nenhum tick perguntou não foi EXAMINADO, e a espera decide se é só a vez dela (⏳) ou se o
  // dispatcher parou de perguntar (⚠️). Falhar nesta leitura NÃO é mecânica: o veredito não depende
  // dela, só a classificação da linha — reprovar trocaria o relatório inteiro por nenhum. Mas o ramo
  // "não consegui medir" tem de APARECER, senão a degradação vira silêncio aprovador.
  let espera = new Map<string, number>();
  let falhaDaEspera: string | null = null;
  if (r.semPergunta.length > 0) {
    try {
      espera = parsearEspera(ler(SQL_SONDA_CRON_ESPERA));
    } catch (err) {
      falhaDaEspera = (err as Error).message;
    }
  }
  const { aguardando, atrasadas } = classificarSemPergunta(r.semPergunta, espera);

  // "N tick(s) recente(s)" morreu com a janela global: os ticks eram a população examinada e agora
  // não são — a janela é por edge. Os dois números vêm do EXAME que o juiz devolve, nunca da
  // contagem crua da leitura, que inclui disparos acima do teto (resumo-universal-herda-o-pulo-do-juiz).
  const perguntadas = ativos.length - r.semPergunta.length;
  linhas.push(
    `\n🕒 SONDA POR CRON — ${perguntadas}/${ativos.length} edge(s) ativa(s) perguntada(s) nos ` +
      `${DISPAROS_QUE_JULGAM} últimos disparos de CADA uma (teto ${toleranciaDoCronMin()} min), ` +
      `${r.exame.atestados}/${r.exame.disparos} disparo(s) examinado(s) atestado(s)`,
  );
  const defasagem = avisoAllowlistDefasada(allowlists);
  if (defasagem) linhas.push(defasagem);
  for (const a of r.achados) linhas.push(`   🔴 ${a.classe} · ${a.edge}: ${a.detalhe}`);
  for (const aviso of r.avisos) linhas.push(`   ⚠️  ${aviso}`);
  for (const a of atrasadas) {
    linhas.push(
      `   ⚠️  ${a.edge}: ativa e sem pergunta há ${a.minutos} min, acima da tolerância de ` +
        `${toleranciaDoCronMin()} min (2 períodos do cron + 15) — ou o dispatcher parou de perguntar por ` +
        `ela (confira o job '${CRON_SONDA}' e public.deploy_sonda_disparar()), ou ela acabou de voltar ` +
        `pelo kill switch (o UPDATE em ativo não mexe em habilitado_em).`,
    );
  }
  if (aguardando.length > 0) {
    const lista = aguardando
      .map((a) => `${a.edge} (${a.minutos === null ? 'sem medida da espera' : `espera ${a.minutos} min`})`)
      .join(', ');
    linhas.push(
      `   ⏳ ${aguardando.length} edge(s) ativa(s) sem pergunta na janela de cada uma, FORA do exame — ` +
        `não contam como atestadas: ${lista}`,
    );
    if (aguardando.some((a) => a.minutos === null)) {
      linhas.push(
        '      sem a espera não dá para separar edge recém-habilitada de dispatcher que parou de perguntar' +
          (falhaDaEspera === null ? '' : ` — a leitura falhou: ${falhaDaEspera}`),
      );
    }
  }
  if (r.silencioEsperado.length > 0) {
    const lista = r.silencioEsperado
      .map((edge) => `${edge} (${estadoPorEdge.get(edge) ?? 'sem veredito'})`)
      .join(', ');
    linhas.push(
      `   ·  ${r.silencioEsperado.length} edge(s) perguntada(s) sem resposta, e esperado — o ledger não diz ` +
        `CONFERE, o ramo não está no ar: ${lista}`,
    );
  }
  // O ✅ é um ∀ sobre as ATIVAS: sai só quando toda uma delas foi perguntada E atestada. Derivá-lo da
  // AUSÊNCIA de achado herdava todo `continue` do juiz (edge sem pergunta, silêncio esperado) — e com
  // zero ativa afirmaria sobre o conjunto vazio, que é ausência de dado, não aprovação.
  const todaAtivaAtestada =
    ativos.length > 0 && r.semPergunta.length === 0 && r.silencioEsperado.length === 0;
  if (r.achados.length === 0 && r.avisos.length === 0 && todaAtivaAtestada) {
    linhas.push('   ✅ toda edge ativa foi atestada na janela de cada uma — o bundle do ledger continua no ar');
  }
  return { linhas, achados: r.achados.length, mecanica: null };
}

export function main(argv: string[] = []): number {
  let tolerarNunca: boolean;
  let idsBruto: string | null;
  let json: boolean;
  let sqlNuvem: boolean;
  let dadosNuvem: string | null;
  try {
    tolerarNunca = lerTolerancia(process.env.PENDENCIAS_TOLERAR_NUNCA_ATESTADA);
    idsBruto = lerArgIds(argv);
    json = lerArgJson(argv);
    ({ sqlNuvem, dadosNuvem } = separarFlagsNuvem(argv));
  } catch (e) {
    console.error(`❌ MECÂNICA: ${(e as Error).message}`);
    return 2;
  }

  // A 1ª metade do transporte: só o texto, sem git nem banco — quem o executa é o modelo, pelo
  // `query_database`, VERBATIM. O `--dados-nuvem` refaz este mesmo texto e confere o `sql_md5`.
  if (sqlNuvem) {
    console.log(gerarSqlNuvem(CONSULTAS_NUVEM, CONSUMIDOR_NUVEM));
    return 0;
  }

  let esperados: Record<string, Esperado>;
  try {
    esperados = lerEsperados();
  } catch (e) {
    console.error(`❌ MECÂNICA: esperado indeterminável — ${(e as Error).message}`);
    return 2;
  }
  if (Object.keys(esperados).length === 0) {
    console.error('❌ MECÂNICA: mapa de fingerprints VAZIO. Rode `bun run sonda:fingerprint`.');
    return 2;
  }
  // M5 do vigia: o commit da ref logo depois do fetch do `lerEsperados` — vai ao JSON como `sha`.
  const shaInicio = git(['rev-parse', REF_MAIN]);

  // Depois do `lerEsperados` porque ele faz o fetch: o universo lido é o da ref recém-buscada, a
  // MESMA contra a qual o mapa e a allowlist são julgados. Mecânica, não aviso — um denominador
  // que não se lê é a classe de falha deste bloco inteiro (ver o exit 2 no topo do arquivo).
  let universo: Universo;
  try {
    universo = lerUniverso();
  } catch (e) {
    console.error(`❌ MECÂNICA: universo de edges indeterminável — ${(e as Error).message}`);
    return 2;
  }
  if (universo.totalExistentes < Object.keys(esperados).length) {
    console.error(
      `❌ MECÂNICA: o universo (${universo.totalExistentes}) é MENOR que o mapa ` +
        `(${Object.keys(esperados).length}) em ${REF_MAIN} — o mapa nomeia edge que a ref não tem, ou ` +
        'o `ls-tree` leu a árvore errada. Denominador menor que o numerador imprimiria uma ' +
        'cobertura acima de 100%, que é o defeito deste relatório ao contrário.',
    );
    return 2;
  }

  // Depois do fetch de `lerEsperados`: a allowlist que julga o banco é a da MESMA ref do mapa.
  let allowlists: Allowlists;
  try {
    allowlists = lerAllowlists();
  } catch (e) {
    // formato que ESTE parser não conhece costuma ser worktree velho lendo main nova
    console.error(`❌ MECÂNICA: ${(e as Error).message}\n   (${diagnosticoWorktree(estadoDoWorktree(), REF_MAIN)})`);
    return 2;
  }

  // O `--ids` se valida contra o mapa da MAIN, então só aqui: edge fora do mapa é fail-closed.
  let idParaEdge = new Map<number, string>();
  if (idsBruto !== null) {
    try {
      idParaEdge = parsearIds(idsBruto, esperados);
    } catch (e) {
      console.error(`❌ MECÂNICA: ${(e as Error).message}`);
      return 2;
    }
  }

  // A leitura de prod: o `psql-ro` no Mac, ou a resposta da nuvem já validada. Daqui para baixo o
  // juízo não sabe de onde veio a linha — é o ponto: o transporte não pode virar outro juiz.
  let ler: (sql: string) => string = psql;
  let medidoEm: Date | null = null;
  if (dadosNuvem !== null) {
    try {
      const dados = lerDadosNuvem(
        lerArquivoDadosNuvem(dadosNuvem),
        { consultas: CONSULTAS_NUVEM, consumidor: CONSUMIDOR_NUVEM },
        new Date(),
      );
      ler = leitorNuvem(dados, CONSULTAS_NUVEM);
      medidoEm = dados.medidoEm;
    } catch (e) {
      console.error(`❌ MECÂNICA: ${(e as Error).message}`);
      console.error('   Sem leitura de prod NÃO existe veredito. Isto não é "tudo limpo".');
      return 2;
    }
  }

  let saudeBruta: string;
  let saida: string;
  let saidaSemIdentidade: string;
  try {
    saudeBruta = ler(SQL_SAUDE_COLETOR);
    saida = ler(SQL);
    saidaSemIdentidade = ler(SQL_SEM_IDENTIDADE);
  } catch (e) {
    const err = e as Error & { stderr?: string | Buffer };
    const stderr = String(err.stderr ?? '');
    // ASCII em caixa fixa de propósito: `exist` casa "does not exist" E "não existe" (o psql de
    // prod fala português) sem depender de acento nem de `-i` (lição #1483).
    if (stderr.includes('deploy_atestacoes') && stderr.includes('exist')) {
      console.error(
        `❌ MECÂNICA: o ledger public.deploy_atestacoes NÃO existe em prod — a migration\n` +
          `   supabase/migrations/${MIGRATION_LEDGER} ainda não foi aplicada (SQL Editor do Lovable).`,
      );
      return 2;
    }
    const via = dadosNuvem === null ? `'${PSQL_RO}'` : 'o transporte da nuvem';
    console.error(`❌ MECÂNICA: ${via} falhou — ${err.message}`);
    console.error('   Sem leitura de prod NÃO existe veredito. Isto não é "tudo limpo".');
    return 2;
  }

  const saude = semChatter(saudeBruta);
  const minutos = saude.length === 1 && saude[0] !== 'nunca' ? Number(saude[0]) : NaN;
  if (saude.length !== 1) {
    console.error(
      `❌ MECÂNICA: o cron '${CRON_COLETOR}' não existe em prod — a migration ${MIGRATION_LEDGER} não foi aplicada inteira.`,
    );
    return 2;
  }
  if (!Number.isFinite(minutos) || minutos > COLETOR_TOLERANCIA_MIN) {
    console.error(
      `❌ MECÂNICA: o coletor '${CRON_COLETOR}' não tem execução bem-sucedida há ${saude[0]} min` +
        ` (tolerância ${COLETOR_TOLERANCIA_MIN}). O ledger pode estar desatualizado — confira cron.job_run_details.`,
    );
    return 2;
  }

  const { observacoes, linhasIgnoradas } = parsearObservacoes(saida);
  const { sondas, linhasIgnoradas: ignoradasSemIdentidade } = parsearSondasSemIdentidade(saidaSemIdentidade);
  const ignoradas = linhasIgnoradas + ignoradasSemIdentidade;
  if (ignoradas > 0) {
    console.error(
      `❌ MECÂNICA: ${ignoradas} linha(s) da saída do psql não casaram o formato — a linha descartada pode ser a divergência.`,
    );
    return 2;
  }

  // A atribuída vira observação de primeira classe (id é identidade mais forte que o eco do slug);
  // a não atribuída continua sendo SINAL, sem virar veredito por edge.
  const { observacoes: atribuidas, naoAtribuidas } = atribuirSondasSemIdentidade(sondas, idParaEdge);
  const todas: Observacao[] = [...observacoes, ...atribuidas];
  const linhasSemIdentidade = formatarSemIdentidade(resumirSemIdentidade(naoAtribuidas));

  let rel: Relatorio;
  try {
    rel = julgar(esperados, todas, contextoGit(), ignoradas);
  } catch (e) {
    console.error(`❌ MECÂNICA: ${(e as Error).message}`);
    return 2;
  }

  if (rel.totalObservadas === 0) {
    // A classe sai ANTES do erro: sem ela, "dispare a 1ª leva" mandaria sondar de novo justamente
    // quem já respondeu — o laço que esta correção existe para cortar.
    for (const linha of linhasSemIdentidade) console.error(linha);
    console.error(
      `❌ MECÂNICA: ZERO das ${rel.totalMapeadas} edges mapeadas tem atestação (ledger vazio E janela vazia).`,
    );
    console.error('   Isto é ausência de dado, não aprovação — dispare a 1ª leva com `bun run sonda:sql`.');
    return 2;
  }

  // A sonda por cron (F3): lê os 2 últimos ticks e liga cada resposta ao disparo por `request_id`.
  const estadoPorEdge = new Map(rel.vereditos.map((v) => [v.edge, v.estado as string]));
  const secao = secaoSondaCron(estadoPorEdge, ler, allowlists);
  if (secao.mecanica !== null) {
    console.error(`❌ MECÂNICA: ${secao.mecanica}`);
    return 2;
  }

  // No modo `--json` o stdout é SÓ o JSON: qualquer outra linha ali quebraria o parse do
  // consumidor, que trataria como não consultado. Avisos vão para o stderr.
  // Pela nuvem, o instante da medição é o `now()` do BANCO — o mesmo a que cada `idadeHoras` é relativa.
  const geradoEm = (medidoEm ?? new Date()).toISOString();
  // O sha da ref resolvido AGORA e conferido contra o de logo depois do fetch: se divergir, alguma leitura
  // desta execução pode ter sido de outra main — mecânica, não um JSON com sha que não descreve a medição.
  const shaFim = git(['rev-parse', REF_MAIN]);
  const shaMedido = shaInicio.ok && shaFim.ok && shaInicio.saida === shaFim.saida ? shaInicio.saida : null;
  if (json && shaInicio.ok && shaFim.ok && shaInicio.saida !== shaFim.saida) {
    console.error(`❌ MECÂNICA: ${REF_MAIN} andou durante a medição (${shaInicio.saida.slice(0, 9)} → ${shaFim.saida.slice(0, 9)})`);
    return 2;
  }
  if (json) console.log(serializarRelatorio(rel, { ref: REF_MAIN, tolerarNunca, geradoEm, sha: shaMedido }, universo));
  else imprimir(rel, linhasSemIdentidade, universo);
  for (const linha of secao.linhas) {
    if (json) console.error(linha);
    else console.log(linha);
  }

  const nunca = rel.vereditos.filter((v) => v.estado === 'NUNCA_ATESTADA').length;
  if (tolerarNunca && nunca > 0) {
    const aviso = `\n⚠️  PENDENCIAS_TOLERAR_NUNCA_ATESTADA=1: ${nunca} nunca atestada(s) NÃO contam como pendência nesta execução.`;
    if (json) console.error(aviso);
    else console.log(aviso);
  }
  const exit = decidirExit({
    totalPendentes: rel.totalPendentes,
    nuncaAtestadas: nunca,
    tolerarNunca,
    semIdentidade: naoAtribuidas.length,
  });
  // Achado da sonda por cron é PENDÊNCIA: um silêncio de 2 ticks numa edge que o ledger diz
  // CONFERE é a assinatura de rollback, e sair 0 com isso na tela é o silêncio virando aprovação
  // uma camada acima. Nunca rebaixa um exit 2 de mecânica (que já retornou antes daqui).
  return secao.achados > 0 ? Math.max(exit, 1) : exit;
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
