import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

import { describe, expect, it, vi } from 'vitest';

import { md5Exato } from './lib/corpo-esperado';
import { consultasDeriva } from './lib/deriva-corpo';
import { FORMATO_TRANSPORTE, gerarSqlNuvem, TETO_TRANSPORTE } from './lib/transporte-nuvem';
import {
  AMOSTRA_CORPO_JS,
  FORMATO_SONDA,
  TOKEN_NAO,
  TOKEN_SEM_CORPO,
  TOKEN_SIM,
} from './lib/precondicao-banco';
import { CONSUMIDOR_NUVEM, incluirNovasComOrdem, lerRelatorio, main, separarSaida } from './pendencias-pacote';
import { type ExecutorGitBytes } from './pendencias-prompt';
import { ARQ_MAPA, fingerprintDaEdge, RAIZ_EDGES, renderizarMapa } from './sonda-fingerprint';

// ═══════════════════════════════════════════════════════════════════════════════════════════
// Por que este arquivo existe
// ═══════════════════════════════════════════════════════════════════════════════════════════
// O `pendencias:pacote` é o GATE de ordem entre camadas (#2369): ele recusa a colagem da edge
// enquanto o banco de prod não tem a RPC que ela chama. Um gate que não lê a leva não gateia
// nada — e era o caso. `args.indexOf('--saida')` devolve `-1` quando a flag está ausente, então
// `iSaida + 1` valia **0** e o `filter` comia o argumento de índice 0: o `-` do pipe canônico
// impresso no próprio `uso:`, ou a única edge nomeada.
//
// O modo de falha não era um erro: era um VERDE. O CLI escrevia "✓ nada pendente de deploy" e
// saía 1 — a mesma saída de uma leva legitimamente vazia. Medido em 2026-09-08 com a
// `copilot-analyze` em `DIVERGE_P1`: `pendencias:pacote copilot-analyze` dizia "nada pendente",
// e `pendencias:pacote copilot-analyze --saida x.md` emitia o pacote. Um dia de gate cego.
//
// Estes testes cobrem a função PURA que passou a fazer a separação, e o par que falsifica:
// a asserção sem `--saida` fica VERMELHA se alguém restaurar o filtro de índice.

describe('separarSaida — o argumento de índice 0 sobrevive', () => {
  it('sem --saida, TODOS os alvos sobrevivem (o `-` do pipe canônico inclusive)', () => {
    expect(separarSaida(['-'])).toEqual({ nomes: ['-'] });
    expect(separarSaida(['copilot-analyze'])).toEqual({ nomes: ['copilot-analyze'] });
    expect(separarSaida(['a', 'b', 'c'])).toEqual({ nomes: ['a', 'b', 'c'] });
  });

  it('com --saida no fim, o alvo de índice 0 sobrevive e o caminho é extraído', () => {
    expect(separarSaida(['copilot-analyze', '--saida', 'p.md'])).toEqual({
      nomes: ['copilot-analyze'],
      saida: 'p.md',
    });
  });

  it('com --saida no começo, o alvo depois dela sobrevive', () => {
    expect(separarSaida(['--saida', 'p.md', 'copilot-analyze'])).toEqual({
      nomes: ['copilot-analyze'],
      saida: 'p.md',
    });
  });

  it('--saida sem caminho devolve `saida` indefinido — quem decide o exit 2 é o `main`', () => {
    expect(separarSaida(['edge-a', '--saida'])).toEqual({ nomes: ['edge-a'], saida: undefined });
  });

  it('sem argumento nenhum, leva vazia — e nada de `saida`', () => {
    expect(separarSaida([])).toEqual({ nomes: [] });
  });
});

describe('lerRelatorio — o contrato com o pendencias:deploy --json', () => {
  const veredito = (estado: string, edge = 'copilot-analyze', extra: Record<string, unknown> = {}) => ({
    formato: 'pendencias-deploy/1',
    vereditos: [{ edge, estado }],
    ...extra,
  });
  const nomes = (bruto: string) => lerRelatorio(bruto).nomes;

  it('DIVERGE_P1 entra na leva — é o estado que a `copilot-analyze` tinha', () => {
    expect(nomes(JSON.stringify(veredito('DIVERGE_P1')))).toEqual(['copilot-analyze']);
  });

  it('CONFERE não entra', () => {
    expect(nomes(JSON.stringify(veredito('CONFERE')))).toEqual([]);
  });

  it('NUNCA_ATESTADA não entra — ausência de dado pede SONDA, não deploy', () => {
    expect(nomes(JSON.stringify(veredito('NUNCA_ATESTADA')))).toEqual([]);
  });

  it('NUNCA_ATESTADA vem à parte em `nuncaAtestadas` — candidata, não leva', () => {
    const r = lerRelatorio(JSON.stringify({
      formato: 'pendencias-deploy/1',
      vereditos: [
        { edge: 'nova-com-ordem', estado: 'NUNCA_ATESTADA' },
        { edge: 'copilot-analyze', estado: 'DIVERGE_P1' },
        { edge: 'ok', estado: 'CONFERE' },
      ],
    }));
    expect([r.nomes, r.nuncaAtestadas]).toEqual([['copilot-analyze'], ['nova-com-ordem']]);
  });

  it('formato desconhecido LANÇA — não adivinha a leva', () => {
    expect(() => lerRelatorio('{"formato":"outro/9","vereditos":[]}')).toThrow(/formato inesperado/);
  });

  it('JSON sem `vereditos` LANÇA — ausente ≠ leva vazia', () => {
    expect(() => lerRelatorio('{"formato":"pendencias-deploy/1"}')).toThrow(/sem `vereditos`/);
  });

  it('stdin que não é JSON LANÇA', () => {
    expect(() => lerRelatorio('nada disso')).toThrow(/não é JSON/);
  });

  it('[RELATORIO_GERADO_EM_LIDO] `geradoEm` vira Date — é a régua da idade real das provas', () => {
    const r = lerRelatorio(JSON.stringify(veredito('CONFERE', 'x', { geradoEm: '2026-09-14T20:00:00.000Z' })));
    expect(r.geradoEm?.toISOString()).toBe('2026-09-14T20:00:00.000Z');
  });

  it('[RELATORIO_SEM_GERADO_EM_E_NULL] produtor anterior não é erro aqui — quem recusa a onda é o planejador', () => {
    expect(lerRelatorio(JSON.stringify(veredito('CONFERE'))).geradoEm).toBeNull();
  });

  it('[RELATORIO_GERADO_EM_ILEGIVEL_LANCA] instante fora do ISO do produtor não data prova', () => {
    for (const ruim of ['ontem', '2026-09-14', 1757880000000]) {
      expect(() => lerRelatorio(JSON.stringify(veredito('CONFERE', 'x', { geradoEm: ruim })))).toThrow(
        /`geradoEm` ilegível/,
      );
    }
  });

  it('os vereditos voltam CRUS e inteiros — o planejador valida só os que lê', () => {
    expect(lerRelatorio(JSON.stringify(veredito('DIVERGE_P1'))).vereditos).toEqual([
      { edge: 'copilot-analyze', estado: 'DIVERGE_P1' },
    ]);
  });
});

// ═══════════════════════════════════════════════════════════════════════════════════════════
// A PROCEDÊNCIA das duas metades do gate
// ═══════════════════════════════════════════════════════════════════════════════════════════
// Achado do Codex em 2026-09-08, confirmado por leitura: as duas metades do gate liam FONTES
// DIFERENTES.
//
//   · a FATIA da colagem sai de `origin/main` (`fatiaDeDeploy(edge, raiz, arvore)`) — deliberado,
//     medido no #2123: o Lovable deploya a MAIN, não este checkout;
//   · a DESCOBERTA das RPCs saía do WORKING TREE (`coletarDaEdge` com `existsSync`/`readFileSync`).
//
// Numa worktree atrasada — o normal aqui, com ~30 em paralelo — a edge da main pode chamar uma RPC
// que este checkout desconhece. O gate então lia o `index.ts` VELHO, media em prod só as RPCs
// velhas (que existem), respondia `✅ pré-condição satisfeita` e EMITIA a colagem: o #2285
// reencenado pela ferramenta criada para evitá-lo. Ausente ≠ zero — a RPC que o disco não vê não
// é uma RPC que a edge não chama.
//
// O eixo destes testes é a DIVERGÊNCIA entre disco e ref, não "o gate bloqueia": por isso o
// controle positivo mora no mesmo `describe` — um harness sempre-vermelho aprovaria qualquer
// correção.
describe('pendencias:pacote — a leitura da edge sai da REF, não do disco', () => {
  const EDGE = 'edge-de-teste';
  const ENTRADA = `${RAIZ_EDGES}/${EDGE}/index.ts`;
  const SHA_REF = 'c0ffee1234567890c0ffee1234567890c0ffee12';
  const MAPA = 'export const FINGERPRINTS = {};\n';

  function escrever(raiz: string, rel: string, conteudo: string): void {
    const abs = join(raiz, rel);
    mkdirSync(dirname(abs), { recursive: true });
    writeFileSync(abs, conteudo, 'utf8');
  }

  /**
   * Working tree e ref com conteúdos INDEPENDENTES — é a divergência que estes testes medem.
   *
   * `migrations` alimenta o eixo 5 (#2428): o histórico de corpos sai das migrations da REF, lidas
   * por `ls-tree` + `cat-file --batch`. O fake reproduz o protocolo do `--batch`
   * (`<oid> SP blob SP <size> LF <bytes> LF`) em vez de devolver um formato inventado — o parser
   * fatia por TAMANHO, e um fixture "parecido" validaria a si mesmo.
   *
   * Sem migration nenhuma, `main` teria de morrer no controle positivo do inventário; por isso o
   * default traz uma, e os testes que querem o inventário vazio pedem `[]` explicitamente.
   */
  function montarRepo(
    noDisco: string | null,
    naRef: string | null,
    migrations: readonly { nome: string; sql: string }[] = [MIGRATION_BASE],
  ) {
    const raiz = mkdtempSync(join(tmpdir(), 'pacote-procedencia-'));
    escrever(raiz, ARQ_MAPA, MAPA);
    if (noDisco !== null) escrever(raiz, ENTRADA, noDisco);

    const naArvore = new Map<string, string>([[ARQ_MAPA, MAPA]]);
    if (naRef !== null) naArvore.set(ENTRADA, naRef);

    // oid falso de 40 hex, e o mapa de volta — `parseInt` sobre um oid alfanumérico dá NaN, e um
    // fake que erra o caminho de volta reprova o código certo.
    const porOid = new Map(migrations.map((m, i) => [`${'0'.repeat(39)}${i.toString(16)}`, m]));
    const oidDe = (i: number) => `${'0'.repeat(39)}${i.toString(16)}`;

    const git: ExecutorGitBytes = (args, entrada) => {
      const ok = (bytes: Buffer) => ({ ok: true, bytes, erro: '' });
      if (args[0] === 'rev-parse') return ok(Buffer.from(`${SHA_REF}\n`));
      if (args[0] === 'show') {
        // O prefixo é o SHA RESOLVIDO, não o nome da ref: `origin/main` é mutável e outra worktree
        // pode movê-la no meio da execução (#2428). Um fake que aceitasse os dois esconderia isso.
        const rel = String(args[1]).slice(`${SHA_REF}:`.length);
        const c = naArvore.get(rel);
        return c === undefined
          ? { ok: false, bytes: Buffer.alloc(0), erro: `path '${rel}' does not exist` }
          : ok(Buffer.from(c, 'utf8'));
      }
      if (args[0] === 'ls-tree' && args[2] === '--name-only') {
        // O inventário dos diretórios das edges (manifesto de ordem, #2469): os nomes da MESMA
        // `naArvore` que o `show` lê, sob os diretórios pedidos depois do `--`.
        if (args[3] !== SHA_REF) {
          return { ok: false, bytes: Buffer.alloc(0), erro: `ls-tree fora do sha: ${args[3]}` };
        }
        const dirs = args.slice(args.indexOf('--') + 1);
        const nomes = [...naArvore.keys()].filter((c) => dirs.some((d) => c.startsWith(d))).sort();
        return ok(Buffer.from(nomes.map((n) => `${n}\n`).join(''), 'utf8'));
      }
      if (args[0] === 'ls-tree') {
        if (args[2] !== SHA_REF) {
          return { ok: false, bytes: Buffer.alloc(0), erro: `ls-tree fora do sha: ${args[2]}` };
        }
        return ok(Buffer.from(
          migrations
            .map((m, i) => `100644 blob ${oidDe(i)}\tsupabase/migrations/${m.nome}`)
            .join('\n') + (migrations.length > 0 ? '\n' : ''),
          'utf8',
        ));
      }
      if (args[0] === 'cat-file') {
        const pedidos = (entrada ?? '').split('\n').filter(Boolean);
        const partes: Buffer[] = [];
        for (const oid of pedidos) {
          const m = porOid.get(oid);
          if (m === undefined) return { ok: false, bytes: Buffer.alloc(0), erro: `oid ${oid} ?` };
          const corpo = Buffer.from(m.sql, 'utf8');
          partes.push(Buffer.from(`${oid} blob ${corpo.length}\n`, 'utf8'), corpo, Buffer.from('\n'));
        }
        return ok(Buffer.concat(partes));
      }
      return { ok: false, bytes: Buffer.alloc(0), erro: `git não esperado: ${args.join(' ')}` };
    };
    return { raiz, git, saida: join(raiz, 'pacote.md') };
  }

  /** Os nomes que o SQL da sonda PEDE — cada um aparece nas duas consultas, então sem repetição. */
  const pedidasNo = (sql: string) => [...new Set([...sql.matchAll(/\('([a-z0-9_]+)'\)/g)].map((m) => m[1]))];
  const hex = (t: string) => Buffer.from(t, 'utf8').toString('hex');

  /**
   * O BANCO falso: responde às DUAS consultas da sonda (`consultasDeriva` — a de pré-condição e o
   * detalhe com o `prosrc` em hex) para os nomes PEDIDOS, com os tokens do PRÓPRIO módulo.
   *
   * O formato não sai da memória: `TOKEN_SIM`/`TOKEN_NAO`/`FORMATO_SONDA` são importados, que é a
   * regra que o `precondicao-de-banco-como-gate.md` §3 fixou depois de um fixture inventado de
   * cabeça custar um ciclo inteiro. `corposEmProd` é o TEXTO do `prosrc`: o md5 sai dele pela
   * receita do banco (`md5Exato`), como o Postgres calcularia — o valor digitado à mão fica em
   * `precondicao-banco.test.ts`, que é onde a paridade com prod é a asserção.
   */
  function bancoFalso(existentesEmProd: readonly string[], corposEmProd: Record<string, string> = {}) {
    return (pedidas: readonly string[]) => {
      const vivas = pedidas.filter((r) => existentesEmProd.includes(r));
      const corpo = (r: string) => corposEmProd[r];
      const sonda = [
        ...pedidas.map((r) => (vivas.includes(r) ? `rpc|${r}|${TOKEN_SIM}|7` : `rpc|${r}|${TOKEN_NAO}|0`)),
        ...vivas.map((r) => `corpo|${r}|${corpo(r) === undefined ? TOKEN_SEM_CORPO : md5Exato(corpo(r))}|1`),
        'controle|funcoes_public|479|',
        `autoteste|presente|${TOKEN_SIM}|`,
        `autoteste|ausente|${TOKEN_NAO}|`,
        `autoteste|md5corpo|${md5Exato(AMOSTRA_CORPO_JS)}|`,
        `fim|${FORMATO_SONDA}||`,
      ];
      const detalhe = [
        ...pedidas.map((r) => `n|${r}|${vivas.includes(r) ? 1 : 0}|||`),
        ...vivas.map((r) =>
          corpo(r) === undefined
            ? `fn|${r}||9106714|${TOKEN_SEM_CORPO}|`
            : `fn|${r}||9106714|${md5Exato(corpo(r))}|${hex(corpo(r))}`,
        ),
        `autoteste-hex|${hex(AMOSTRA_CORPO_JS)}||||`,
        'autoteste-id|integer,text,timestamp with time zone,character varying||||',
        'agora|2026-09-27 11:59:00||||',
        'fim-deriva|deriva-corpo/1||||',
      ];
      return { sonda, detalhe };
    };
  }

  /** A sonda LOCAL: o SQL de `montarSondaDeriva` → o que o psql imprime (as duas consultas em sequência). */
  function sondaFalsa(existentesEmProd: readonly string[], corposEmProd: Record<string, string> = {}) {
    const banco = bancoFalso(existentesEmProd, corposEmProd);
    return (sql: string): string => {
      const { sonda, detalhe } = banco(pedidasNo(sql));
      return [...sonda, ...detalhe].join('\n');
    };
  }

  /**
   * Uma migration com função DE VERDADE é o default porque o eixo 5 tem um controle positivo que
   * acusa "arquivos lidos e ZERO funções extraídas" como extrator quebrado. Um fixture de migration
   * vazia dispara esse controle — e ele está certo: no repo real, 721 migrations sem função nenhuma
   * só acontece se a extração morreu.
   */
  const CORPO_VELHO = ` SELECT 1; `;
  const CORPO_NOVO = ` SELECT 2; `;
  const MIGRATION_BASE = {
    nome: '20260101000000_base.sql',
    sql: `CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS int LANGUAGE sql AS $$${CORPO_VELHO}$$;\n`,
  };
  /** A segunda versão da MESMA função — o cenário do #2428 quando prod ficou na primeira. */
  const MIGRATION_NOVA = {
    nome: '20260202000000_recria.sql',
    sql: `CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS int LANGUAGE sql AS $$${CORPO_NOVO}$$;\n`,
  };

  const CHAMA_VELHA = `await db.rpc('rpc_velha', {});\n`;
  const CHAMA_AS_DUAS = `await db.rpc('rpc_velha', {});\nawait db.rpc('rpc_nova_da_main', {});\n`;

  it('BLOQUEIA (3) quando a REF chama uma RPC ausente em prod que o disco não conhece', () => {
    // O caso que estava passando: disco atrasado (só a velha), main à frente (velha + nova).
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_AS_DUAS);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha']));

    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('rpc_nova_da_main');
    expect(pacote).toContain('BLOQUEADO no passo 1');
  });

  // ── controle positivo, na MESMA invocação ────────────────────────────────────────────────
  // Sem estes dois, o teste acima seria satisfeito por um gate que bloqueia SEMPRE.
  it('LIBERA (0) quando disco e ref concordam e a RPC existe em prod', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha']));

    expect(codigo).toBe(0);
  });

  it('LIBERA (0) quando a ref chama a RPC nova e ela JÁ está em prod — divergir do disco não é o crime', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_AS_DUAS);

    const codigo = main(
      [EDGE, '--saida', saida, '--sem-rede'],
      raiz,
      git,
      sondaFalsa(['rpc_velha', 'rpc_nova_da_main']),
    );

    expect(codigo).toBe(0);
  });

  // ── `--colagem` (M5 do vigia): só no exit 0, e é BYTE A BYTE o bloco do Passo 2 ─────────────
  it('[COLAGEM_SO_NO_ZERO] exit 0 grava o colagem.json com o texto idêntico ao Passo 2', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA);
    const col = `${saida}.colagem.json`;

    const codigo = main([EDGE, '--saida', saida, '--colagem', col, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha']));

    expect(codigo).toBe(0);
    const c = JSON.parse(readFileSync(col, 'utf8'));
    expect(c.formato).toBe('colagem/1');
    expect(c.edges).toEqual([EDGE]);
    expect(c.sha).toMatch(/^[0-9a-f]{40}$/);
    const pacote = readFileSync(saida, 'utf8');
    const passo2 = pacote.slice(pacote.indexOf('## Passo 2'), pacote.indexOf('## Passo 3'));
    const ini = passo2.indexOf('~~~\n') + 4;
    expect(passo2.slice(ini, passo2.indexOf('\n~~~', ini))).toBe(c.texto);
  });

  it('[COLAGEM_SO_NO_ZERO] exit 3 (banco não pronto) NÃO grava o colagem.json', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_AS_DUAS);
    const col = `${saida}.colagem.json`;

    const codigo = main([EDGE, '--saida', saida, '--colagem', col, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha']));

    expect(codigo).toBe(3);
    expect(existsSync(col)).toBe(false);
  });

  it('[COLAGEM_SO_NO_ZERO] --colagem sem caminho é mecânica (2), não um pacote sem colagem', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA);

    expect(main([EDGE, '--saida', saida, '--sem-rede', '--colagem'], raiz, git, sondaFalsa(['rpc_velha']))).toBe(2);
  });

  // ── o fail-closed, do lado da REF ────────────────────────────────────────────────────────
  it('MECÂNICA (2) quando a edge existe no disco mas NÃO na ref — lista vazia não é "sem dependência"', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, null);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha']));

    expect(codigo).toBe(2);
  });

  // ── eixo 5 (#2428): existir não basta, e divergir não basta para bloquear ────────────────
  it('BLOQUEIA (3) quando a RPC EXISTE mas prod roda o corpo da migration ANTERIOR', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_NOVA]);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(
      ['rpc_velha'],
      { rpc_velha: CORPO_VELHO }, // prod ficou na PRIMEIRA versão
    ));

    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('20260202000000_recria.sql');
    expect(pacote).toContain('DESCARTA o campo em silêncio');
    // E a colagem NÃO sai — emiti-la aqui é o incidente inteiro.
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  // ── controle positivo, na MESMA invocação: sem estes dois o teste acima seria satisfeito
  //    por um gate que bloqueia qualquer divergência — que travaria 17 das 65 RPCs deste repo.
  it('LIBERA (0) quando prod roda o corpo da ÚLTIMA migration', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_NOVA]);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(
      ['rpc_velha'],
      { rpc_velha: CORPO_NOVO },
    ));

    expect(codigo).toBe(0);
  });

  it('LIBERA (0) em DERIVA — corpo que migration nenhuma declara é edição manual, não atraso', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_NOVA]);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(
      ['rpc_velha'],
      { rpc_velha: ' SELECT 3; ' }, // corpo que migration nenhuma commitou
    ));

    expect(codigo).toBe(0);
    // Mas o pacote DECLARA que não afirmou sobre ela — verde estreito, não verde largo.
    expect(readFileSync(saida, 'utf8')).toContain('fora do alcance do eixo de corpo');
  });

  // ── eixo 5, 2ª pergunta: o que o md5 exato chama de DERIVA é re-testado por TOKENS ─────────
  // (deriva-so-de-comentario-no-corpo.md) — o caso da `reposicao_persistir_qtde_inteira`, que saía
  // "edição manual" a cada leva da `disparar-pedidos-aprovados` sendo o corpo commitado menos 3
  // linhas de comentário.
  const MIGRATION_COMENTADA = {
    nome: '20260303000000_comenta.sql',
    sql: 'CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS int LANGUAGE sql AS $$\n  -- nota\n  SELECT 2;\n$$;\n',
  };

  it('a sonda LOCAL é a de detalhe, numa transação só — o texto do prosrc vem no MESMO retrato', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_NOVA]);
    const pedidos: string[] = [];
    const sonda = sondaFalsa(['rpc_velha'], { rpc_velha: CORPO_NOVO });
    main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, (sql) => {
      pedidos.push(sql);
      return sonda(sql);
    });
    expect(pedidos).toHaveLength(1);
    expect(pedidos[0].startsWith('BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;')).toBe(true);
    expect(pedidos[0]).toContain("encode(convert_to(p.prosrc, 'UTF8'), 'hex')");
    expect(pedidos[0]).toContain('deriva-corpo/1');
  });

  it('LIBERA (0) e diz VARIANTE_COSMETICA quando prod roda a última versão a menos de comentário — não "edição manual"', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_COMENTADA]);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(
      ['rpc_velha'],
      { rpc_velha: '\n  SELECT 2;\n' }, // o corpo da COMENTADA sem a linha `-- nota`
    ));

    expect(codigo).toBe(0);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('VARIANTE_COSMETICA');
    expect(pacote).toContain('20260303000000_comenta.sql');
    expect(pacote).not.toContain('edição manual');
  });

  it('BLOQUEIA (3) quando prod roda a versão ANTERIOR a menos de comentário — CORPO_ANTERIOR por tokens', () => {
    const anteriorComentada = {
      nome: '20260101000000_base.sql',
      sql: 'CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS int LANGUAGE sql AS $$\n  -- antes\n  SELECT 1;\n$$;\n',
    };
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [anteriorComentada, MIGRATION_NOVA]);

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(
      ['rpc_velha'],
      { rpc_velha: '\n  SELECT 1;\n' }, // a ANTERIOR sem a linha `-- antes`
    ));

    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('casou por TOKENS');
    expect(pacote).toContain('reaplicar o ARQUIVO inteiro re-executa');
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  it('INCERTA (3) quando o detalhe não traz o texto para a DERIVA — nem "edição manual", nem cosmética', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_COMENTADA]);
    const banco = bancoFalso(['rpc_velha'], { rpc_velha: '\n  SELECT 2;\n' });
    // O psql devolveu só o 1º result set: a sonda inteira, e o detalhe nenhum.
    const soASonda = (sql: string) => banco(pedidasNo(sql)).sonda.join('\n');

    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, soASonda);

    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    // O detalhe não veio: o canal não é íntegro, e o recado nomeia a função cujo re-teste ficou suspenso.
    expect(pacote).toContain('re-teste suspenso para `rpc_velha`');
    expect(pacote).not.toContain('VARIANTE_COSMETICA');
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  it('INCERTA (3) com o detalhe SEM marcador de fim, mesmo com o texto válido — e o recado é medir de novo, não aplicar DDL', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [MIGRATION_BASE, MIGRATION_COMENTADA]);
    const banco = bancoFalso(['rpc_velha'], { rpc_velha: '\n  SELECT 2;\n' });
    const semFim = (sql: string) => {
      const { sonda, detalhe } = banco(pedidasNo(sql));
      return [...sonda, ...detalhe.filter((l) => !l.startsWith('fim-deriva|'))].join('\n');
    };
    const erros: string[] = [];
    const espiao = vi.spyOn(process.stderr, 'write').mockImplementation((t) => {
      erros.push(String(t));
      return true;
    });
    let codigo: number;
    try {
      codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, semFim);
    } finally {
      espiao.mockRestore();
    }
    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).not.toContain('VARIANTE_COSMETICA');
    expect(pacote).not.toContain('Cole no chat do Lovable');
    // Codex P2: "Aplique a DDL" sobre ausência de dado provocaria reaplicação desnecessária.
    expect(erros.join('')).not.toContain('Aplique a DDL');
    expect(erros.join('')).toContain('corrija a medição');
    // E o pacote .md, que é o que o operador lê depois: nada de "aplique a migration" sobre ausência de dado.
    expect(pacote).not.toContain('Aplique a migration');
    expect(pacote).toContain('corrija a medição');
  });

  it('leva MISTA (Codex, rodada 3): RPC ausente + corpo com veredito dependente de scs ⇒ exit 3, sem colagem, os dois diagnósticos', () => {
    const v1 = {
      nome: '20260101000000_base.sql',
      sql: "CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS text LANGUAGE sql AS $$SELECT '\\'::text; -- anterior\n$$;\n",
    };
    const v2 = {
      nome: '20260202000000_recria.sql',
      sql: "CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS text LANGUAGE sql AS $$SELECT 'novo'::text;$$;\n",
    };
    const { raiz, git, saida } = montarRepo(CHAMA_AS_DUAS, CHAMA_AS_DUAS, [v1, v2]);
    // rpc_nova_da_main ausente; rpc_velha = a v1 sem o comentário — casa a ANTERIOR em scs=on e nada em off.
    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha'], { rpc_velha: "SELECT '\\'::text;" }));
    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('rpc_nova_da_main');
    expect(pacote).toContain('standard_conforming_strings');
    expect(pacote).not.toContain('VARIANTE_COSMETICA');
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  it('MECÂNICA (2) quando a ref não tem migration nenhuma — inventário vazio é git quebrado', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA, []);

    expect(main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['rpc_velha']))).toBe(2);
  });

  // ── Codex, rodada 3 do #2757: a irmã AUSENTE da migration da leva ──────────────────────────
  // `f` e `g` nascem na MESMA migration e só funcionam juntas (o corpo de `f` chama `g`; plpgsql é
  // late-bound, então nada falha no CREATE). A leva chama só `f`. O teste que BLOQUEIA está no bloco da
  // nuvem, nos dois transportes; aqui fica o controle que prova que a vigência CHEGA ao gate.
  const CORPO_F = ' BEGIN RETURN public.g_irma(); END; ';
  const MIGRATION_PAR = {
    nome: '20260303000000_par_acoplado.sql',
    sql:
      `CREATE OR REPLACE FUNCTION public.f_chama_g() RETURNS int LANGUAGE plpgsql AS $$${CORPO_F}$$;\n` +
      'CREATE OR REPLACE FUNCTION public.g_irma() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN 7; END; $$;\n',
  };
  const MIGRATION_APOSENTA_G = { nome: '20260404000000_aposenta_g.sql', sql: 'DROP FUNCTION IF EXISTS public.g_irma();\n' };
  const CHAMA_F = `await db.rpc('f_chama_g', {});\n`;

  it('controle: a irmã APOSENTADA por migration posterior e ausente em prod NÃO bloqueia — LIBERA (0) com a colagem', () => {
    // Sem a vigência do repo, esta ausência seria indistinguível da migration aplicada pela metade.
    const { raiz, git, saida } = montarRepo(CHAMA_F, CHAMA_F, [MIGRATION_PAR, MIGRATION_APOSENTA_G]);
    let sqlSonda = '';
    const sonda = sondaFalsa(['f_chama_g'], { f_chama_g: CORPO_F });
    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, (sql) => {
      sqlSonda = sql;
      return sonda(sql);
    });

    // A irmã foi PEDIDA e respondida ausente — sem isto o verde não teria exercido a regra.
    expect(pedidasNo(sqlSonda)).toContain('g_irma');
    expect(codigo).toBe(0);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('Cole no chat do Lovable');
    expect(pacote).toContain(MIGRATION_APOSENTA_G.nome);
  });

  // Adversarial do Codex sobre o fix: M1 cria `g` (1); a PAR cria `f`, que chama `g`, e redefine `g` (7); M3 só CITA o
  // DROP num literal. O modelo aposentava `g` pelo TEXTO — e o gate dispensava a irmã: saía 0 COM a colagem.
  const M1_G = {
    nome: '20260101000000_cria_g.sql',
    sql: 'CREATE OR REPLACE FUNCTION public.g_irma() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN 1; END; $$;\n',
  };
  const M3_NOTA = { nome: '20260505000000_so_cita.sql', sql: 'SELECT $nota$DROP FUNCTION public.g_irma();$nota$;\n' };

  it('Codex P1 (adversarial do fix): DROP como TEXTO não aposenta — prod com o corpo ANTERIOR da irmã BLOQUEIA (3)', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_F, CHAMA_F, [M1_G, MIGRATION_PAR, M3_NOTA]);
    const prod = { f_chama_g: CORPO_F, g_irma: ' BEGIN RETURN 1; END; ' };
    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['f_chama_g', 'g_irma'], prod));
    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain(`EXISTE em prod, mas rodando o corpo de \`${M1_G.nome}\``);
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  it('Codex P1 (adversarial do fix): DROP como TEXTO não aposenta — a irmã AUSENTE segue VIGENTE e BLOQUEIA (3)', () => {
    const { raiz, git, saida } = montarRepo(CHAMA_F, CHAMA_F, [M1_G, MIGRATION_PAR, M3_NOTA]);
    const codigo = main([EDGE, '--saida', saida, '--sem-rede'], raiz, git, sondaFalsa(['f_chama_g'], { f_chama_g: CORPO_F }));
    expect(codigo).toBe(3);
    const pacote = readFileSync(saida, 'utf8');
    expect(pacote).toContain('APLIQUE essa migration');
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  // ── pela NUVEM (2026-09-27): as duas rodadas do transporte chegam ao MESMO pacote ──────────
  // Sem `psql-ro`, a sonda de pré-condição sai por `--sql-nuvem` e volta por `--dados-nuvem`. O
  // que se prova aqui é a FIAÇÃO: o SQL emitido é o da sonda local, a resposta validada chega ao
  // mesmo juízo, e o bloqueio do #2285 sobrevive ao transporte.
  describe('pela nuvem (--sql-nuvem / --dados-nuvem)', () => {
    const AGORA = new Date('2026-09-27T12:00:00Z');
    const agora = () => AGORA;
    const semEntrada = () => '';
    const psqlProibido = (sql: string): string => {
      throw new Error(`o psql não pode ser chamado pela nuvem: ${sql.slice(0, 40)}`);
    };

    /**
     * A resposta como o BANCO a montaria — a conta de `lib/transporte-nuvem.test.ts`, refeita à
     * parte. Cada linha do psql vira literal de registro; campo vazio sai sem aspas (NULL, que o
     * psql imprime vazio), os outros entre aspas com `"` e `\` dobrados, como o `record_out`.
     */
    function respostaDoBanco(
      consultas: Record<string, string>,
      linhasPorConsulta: Record<string, readonly string[]>,
    ): string {
      const md5 = (s: string) => createHash('md5').update(s, 'utf8').digest('hex');
      const sql = gerarSqlNuvem(consultas, CONSUMIDOR_NUVEM);
      const campo = (c: string) => (c === '' ? '' : `"${c.replace(/["\\]/g, (x) => x + x)}"`);
      const registros = (ls: readonly string[]) => ls.map((l) => `(${l.split('|').map(campo).join(',')})`);
      const sqlMd5 = md5(sql.slice(0, sql.indexOf('sql-nuvem:fim') + 'sql-nuvem:fim'.length));
      const medidoEm = '2026-09-27T11:59:00Z';
      // O transporte valida as consultas por nome ORDENADO (`validarNomes`): o canônico segue a ordem.
      const nomes = Object.keys(consultas).sort();
      const canonico = [FORMATO_TRANSPORTE, CONSUMIDOR_NUVEM, medidoEm, 'on', TETO_TRANSPORTE, sqlMd5, '1/1'];
      for (const n of nomes) {
        const r = registros(linhasPorConsulta[n] ?? []);
        canonico.push(n, String(r.length), r.join('\n'));
      }
      const dados = {
        formato: FORMATO_TRANSPORTE,
        consumidor: CONSUMIDOR_NUVEM,
        medido_em: medidoEm,
        somente_leitura: 'on',
        teto: TETO_TRANSPORTE,
        sql_md5: sqlMd5,
        marcas: '1/1',
        consultas: Object.fromEntries(nomes.map((n) => [n, registros(linhasPorConsulta[n] ?? [])])),
        md5: md5(canonico.join('\n')),
      };
      return JSON.stringify({ rows: [{ dados_nuvem: dados }] });
    }

    /** A resposta da nuvem para o que a rodada local pediu: as MESMAS duas consultas, o MESMO banco. */
    function respostaPara(sqlLocal: string, banco: ReturnType<typeof bancoFalso>): string {
      const nomes = pedidasNo(sqlLocal);
      const { sonda, detalhe } = banco(nomes);
      return respostaDoBanco(consultasDeriva(nomes), { sonda, detalhe });
    }

    it('--sql-nuvem imprime o SQL da sonda, não chama o psql e não escreve pacote', () => {
      const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA);
      const escrito: string[] = [];
      const espiao = vi.spyOn(process.stdout, 'write').mockImplementation((t) => {
        escrito.push(String(t));
        return true;
      });
      let codigo: number;
      try {
        codigo = main([EDGE, '--saida', saida, '--sem-rede', '--sql-nuvem'], raiz, git, psqlProibido, semEntrada, agora);
      } finally {
        espiao.mockRestore();
      }
      expect(codigo).toBe(0);
      expect(escrito.join('')).toContain('SET TRANSACTION READ ONLY;');
      expect(escrito.join('')).toContain("('rpc_velha')");
      // O detalhe vai junto: sem o texto do prosrc, o re-teste por tokens do eixo 5 não roda.
      expect(escrito.join('')).toContain('deriva-corpo/1');
      expect(existsSync(saida)).toBe(false);
    });

    it('--dados-nuvem chega ao MESMO pacote que a sonda local — e o bloqueio sobrevive', () => {
      // A rodada LOCAL, com a sonda gravando o SQL que recebeu: é ele que a nuvem executaria.
      const local = montarRepo(CHAMA_VELHA, CHAMA_AS_DUAS);
      const sonda = sondaFalsa(['rpc_velha']);
      let sqlSonda = '';
      const codigoLocal = main([EDGE, '--saida', local.saida, '--sem-rede'], local.raiz, local.git, (sql) => {
        sqlSonda = sql;
        return sonda(sql);
      }, semEntrada, agora);

      const nuvem = montarRepo(CHAMA_VELHA, CHAMA_AS_DUAS);
      const arquivo = join(nuvem.raiz, 'resposta-nuvem.json');
      writeFileSync(arquivo, respostaPara(sqlSonda, bancoFalso(['rpc_velha'])), 'utf8');
      const codigoNuvem = main(
        [EDGE, '--saida', nuvem.saida, '--sem-rede', `--dados-nuvem=${arquivo}`],
        nuvem.raiz,
        nuvem.git,
        psqlProibido,
        semEntrada,
        agora,
      );

      expect(codigoLocal).toBe(3); // a RPC nova não está em prod
      expect(codigoNuvem).toBe(codigoLocal);
      expect(readFileSync(nuvem.saida, 'utf8')).toBe(readFileSync(local.saida, 'utf8'));
    });

    it('--dados-nuvem leva o TEXTO do prosrc: a variante cosmética chega ao MESMO pacote que a local', () => {
      const migrations = [MIGRATION_BASE, MIGRATION_COMENTADA];
      const prod = { rpc_velha: '\n  SELECT 2;\n' };
      const local = montarRepo(CHAMA_VELHA, CHAMA_VELHA, migrations);
      const sonda = sondaFalsa(['rpc_velha'], prod);
      let sqlSonda = '';
      const codigoLocal = main([EDGE, '--saida', local.saida, '--sem-rede'], local.raiz, local.git, (sql) => {
        sqlSonda = sql;
        return sonda(sql);
      }, semEntrada, agora);

      const nuvem = montarRepo(CHAMA_VELHA, CHAMA_VELHA, migrations);
      const arquivo = join(nuvem.raiz, 'resposta-nuvem.json');
      writeFileSync(arquivo, respostaPara(sqlSonda, bancoFalso(['rpc_velha'], prod)), 'utf8');
      const codigoNuvem = main(
        [EDGE, '--saida', nuvem.saida, '--sem-rede', `--dados-nuvem=${arquivo}`],
        nuvem.raiz,
        nuvem.git,
        psqlProibido,
        semEntrada,
        agora,
      );

      expect(codigoLocal).toBe(0);
      expect(codigoNuvem).toBe(codigoLocal);
      const pacote = readFileSync(nuvem.saida, 'utf8');
      expect(pacote).toBe(readFileSync(local.saida, 'utf8'));
      expect(pacote).toContain('VARIANTE_COSMETICA');
    });

    it('Codex P1 (código), nos DOIS transportes: prod = a anterior sem comentário (`1e1 _0` × `1e1_0`) BLOQUEIA (3), sem colagem', () => {
      const v1 = {
        nome: '20260101000000_base.sql',
        sql: 'CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS numeric LANGUAGE sql AS $$\n-- anterior\nSELECT 1e1 _0;\n$$;\n',
      };
      const v2 = {
        nome: '20260202000000_recria.sql',
        sql: 'CREATE OR REPLACE FUNCTION public.rpc_velha() RETURNS numeric LANGUAGE sql AS $$\nSELECT 1e1_0;\n$$;\n',
      };
      const prod = { rpc_velha: '\nSELECT 1e1 _0;\n' }; // a v1 sem o comentário: 10, não 10¹⁰
      const local = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [v1, v2]);
      const sonda = sondaFalsa(['rpc_velha'], prod);
      let sqlSonda = '';
      const codigoLocal = main([EDGE, '--saida', local.saida, '--sem-rede'], local.raiz, local.git, (sql) => {
        sqlSonda = sql;
        return sonda(sql);
      }, semEntrada, agora);

      const nuvem = montarRepo(CHAMA_VELHA, CHAMA_VELHA, [v1, v2]);
      const arquivo = join(nuvem.raiz, 'resposta-nuvem.json');
      writeFileSync(arquivo, respostaPara(sqlSonda, bancoFalso(['rpc_velha'], prod)), 'utf8');
      const codigoNuvem = main(
        [EDGE, '--saida', nuvem.saida, '--sem-rede', `--dados-nuvem=${arquivo}`],
        nuvem.raiz,
        nuvem.git,
        psqlProibido,
        semEntrada,
        agora,
      );

      for (const [codigo, caminho] of [[codigoLocal, local.saida], [codigoNuvem, nuvem.saida]] as const) {
        expect(codigo).toBe(3);
        const pacote = readFileSync(caminho, 'utf8');
        expect(pacote).toContain('casou por TOKENS');
        expect(pacote).not.toContain('VARIANTE_COSMETICA');
        expect(pacote).not.toContain('Cole no chat do Lovable');
      }
    });

    it('Codex P1 (rodada 3 do #2757), nos DOIS transportes: `f` em dia e a irmã `g` da MESMA migration AUSENTE ⇒ BLOQUEIA (3), sem colagem', () => {
      // O reprodutor do Codex: prod tem `f` (corpo da última) e não tem `g` — `rpc|g|NAO|…`, `n|g|0`. Antes,
      // `main` saía 0 COM a colagem: a edge ia ao ar e `f` falhava em runtime.
      const prod = { f_chama_g: CORPO_F };
      const local = montarRepo(CHAMA_F, CHAMA_F, [MIGRATION_PAR]);
      const sonda = sondaFalsa(['f_chama_g'], prod);
      let sqlSonda = '';
      const codigoLocal = main([EDGE, '--saida', local.saida, '--sem-rede'], local.raiz, local.git, (sql) => {
        sqlSonda = sql;
        return sonda(sql);
      }, semEntrada, agora);
      // A sonda PEDIU a irmã — é isso que leva a medição `rpc|g_irma|NAO` ao gate.
      expect(pedidasNo(sqlSonda)).toContain('g_irma');

      const nuvem = montarRepo(CHAMA_F, CHAMA_F, [MIGRATION_PAR]);
      const arquivo = join(nuvem.raiz, 'resposta-nuvem.json');
      writeFileSync(arquivo, respostaPara(sqlSonda, bancoFalso(['f_chama_g'], prod)), 'utf8');
      const codigoNuvem = main(
        [EDGE, '--saida', nuvem.saida, '--sem-rede', `--dados-nuvem=${arquivo}`],
        nuvem.raiz,
        nuvem.git,
        psqlProibido,
        semEntrada,
        agora,
      );

      for (const [codigo, caminho] of [[codigoLocal, local.saida], [codigoNuvem, nuvem.saida]] as const) {
        expect(codigo).toBe(3);
        const pacote = readFileSync(caminho, 'utf8');
        expect(pacote).toContain('`g_irma`');
        expect(pacote).toContain('APLIQUE essa migration');
        expect(pacote).toContain(MIGRATION_PAR.nome);
        expect(pacote).toContain('BLOQUEADO no passo 1');
        expect(pacote).not.toContain('Cole no chat do Lovable');
      }
      expect(readFileSync(nuvem.saida, 'utf8')).toBe(readFileSync(local.saida, 'utf8'));
    });

    it('MECÂNICA (2) quando a resposta é de OUTRA leva — o sql_md5 não fecha', () => {
      const { raiz, git, saida } = montarRepo(CHAMA_VELHA, CHAMA_VELHA);
      const arquivo = join(raiz, 'resposta-nuvem.json');
      writeFileSync(
        arquivo,
        respostaDoBanco(
          { sonda: "SELECT 'rpc|rpc_outra|x|0'", detalhe: "SELECT 'n|rpc_outra|0|||'" },
          { sonda: ['rpc|rpc_outra|x|0'], detalhe: ['n|rpc_outra|0|||'] },
        ),
        'utf8',
      );
      const erros: string[] = [];
      const espiao = vi.spyOn(process.stderr, 'write').mockImplementation((t) => {
        erros.push(String(t));
        return true;
      });
      let codigo: number;
      try {
        codigo = main([EDGE, '--saida', saida, '--sem-rede', `--dados-nuvem=${arquivo}`], raiz, git, psqlProibido, semEntrada, agora);
      } finally {
        espiao.mockRestore();
      }
      expect(codigo).toBe(2);
      expect(erros.join('')).toContain('TRANSPORTE_SQL_DIVERGENTE');
    });

    it('leva sem RPC: o --dados-nuvem não é lido, e isso é DITO (arquivo calado parece conferido)', () => {
      const SEM_RPC = 'export const x = 1;\n';
      const semFlag = montarRepo(SEM_RPC, SEM_RPC);
      const codigoSemFlag = main([EDGE, '--saida', semFlag.saida, '--sem-rede'], semFlag.raiz, semFlag.git, psqlProibido, semEntrada, agora);

      const { raiz, git, saida } = montarRepo(SEM_RPC, SEM_RPC);
      const arquivo = join(raiz, 'resposta-nuvem.json');
      writeFileSync(arquivo, '{}', 'utf8');
      const erros: string[] = [];
      const espiao = vi.spyOn(process.stderr, 'write').mockImplementation((t) => {
        erros.push(String(t));
        return true;
      });
      let codigo: number;
      try {
        codigo = main([EDGE, '--saida', saida, '--sem-rede', `--dados-nuvem=${arquivo}`], raiz, git, psqlProibido, semEntrada, agora);
      } finally {
        espiao.mockRestore();
      }
      expect(codigoSemFlag).toBe(0);
      expect(codigo).toBe(codigoSemFlag);
      expect(erros.join('')).toContain('--dados-nuvem ignorado');
      expect(readFileSync(saida, 'utf8')).toBe(readFileSync(semFlag.saida, 'utf8'));
    });
  });
});

// ═══════════════════════════════════════════════════════════════════════════════════════════
// A ordem ENTRE edges (#2469) — o pacote de ponta a ponta
// ═══════════════════════════════════════════════════════════════════════════════════════════
// O planejador puro tem a suíte dele (`lib/ordem-entre-edges.test.ts`). Aqui se prova a FIAÇÃO: o
// manifesto sai da REF@sha por um inventário (e não do `null` ambíguo do `show`), a régua da prova
// sai do mapa e do `versao.ts` da MESMA ref, o JSON do ledger chega inteiro pelo stdin, e exit e
// pacote obedecem à partição. As marcas entre colchetes são as que o falsificador exige.
describe('pendencias:pacote — a ordem entre edges vira ONDA', () => {
  const SHA = 'feedface1234567890feedface1234567890feed';
  const A = 'edge-a';
  const B = 'edge-b';
  const VERSAO_A = 'v2.0-a';
  const INDEX_A = 'import "./versao.ts";\nexport default {};\n';
  const VERSAO_TS_A = `export const VERSAO = "${VERSAO_A}";\n`;
  // A é instrumentada, então o mapa TEM de descrever a fonte dela (#2611: senão o pacote recusa com
  // exit 5). B não tem `versao.ts` e fica FORA do mapa — listada sem marcador, o pacote recusaria
  // (regra do marcador) — e o mapa sai do `renderizarMapa`, a forma byte a byte que o `--write` grava.
  const FONTE_A = fingerprintDaEdge(A, '/fixture', {
    rotulo: 'fixture',
    ler: (rel) =>
      rel === `${RAIZ_EDGES}/${A}/index.ts` ? Buffer.from(INDEX_A)
        : rel === `${RAIZ_EDGES}/${A}/versao.ts` ? Buffer.from(VERSAO_TS_A)
          : null,
  });
  const MAPA_DA_REF = renderizarMapa({ [A]: FONTE_A });
  const MANIFESTO_B = JSON.stringify({
    formato: 'deploy-ordem/1',
    depoisDe: [{ edge: A, motivo: 'na ordem inversa a predecessora velha desfaz o que a nova grava', pr: 2469 }],
  });
  const MIGRATION = {
    nome: '20260101000000_base.sql',
    sql: 'CREATE OR REPLACE FUNCTION public.rpc_qualquer() RETURNS int LANGUAGE sql AS $$ SELECT 1; $$;\n',
  };

  /**
   * O commit com as duas edges e, por default, o manifesto de B. `quebrar` injeta a falha de git que
   * o inventário tem de separar de ausência: manifesto LISTADO e ilegível, ou listagem cega.
   */
  function repo(opcoes: { manifesto?: string | null; quebrar?: 'show-manifesto' | 'ls-tree-cego' } = {}) {
    const raiz = mkdtempSync(join(tmpdir(), 'pacote-ordem-'));
    const arvore = new Map<string, string>([
      [ARQ_MAPA, MAPA_DA_REF],
      [`${RAIZ_EDGES}/${A}/index.ts`, INDEX_A],
      [`${RAIZ_EDGES}/${A}/versao.ts`, VERSAO_TS_A],
      [`${RAIZ_EDGES}/${B}/index.ts`, 'export default {};\n'],
    ]);
    const manifesto = opcoes.manifesto === undefined ? MANIFESTO_B : opcoes.manifesto;
    if (manifesto !== null) arvore.set(`${RAIZ_EDGES}/${B}/deploy-ordem.json`, manifesto);

    const git: ExecutorGitBytes = (args, entrada) => {
      const ok = (bytes: Buffer) => ({ ok: true, bytes, erro: '' });
      const nao = (erro: string) => ({ ok: false, bytes: Buffer.alloc(0), erro });
      if (args[0] === 'rev-parse') return ok(Buffer.from(`${SHA}\n`));
      if (args[0] === 'show') {
        const alvo = String(args[1]);
        const rev = alvo.slice(0, alvo.indexOf(':'));
        const rel = alvo.slice(alvo.indexOf(':') + 1);
        if (rev !== SHA) return nao(`show fora do sha: ${rev}`);
        if (opcoes.quebrar === 'show-manifesto' && rel.endsWith('/deploy-ordem.json')) return nao('fatal: bad object');
        const c = arvore.get(rel);
        return c === undefined ? nao(`path '${rel}' does not exist`) : ok(Buffer.from(c, 'utf8'));
      }
      if (args[0] === 'ls-tree' && args[2] === '--name-only') {
        if (args[3] !== SHA) return nao(`ls-tree fora do sha: ${args[3]}`);
        if (opcoes.quebrar === 'ls-tree-cego') return ok(Buffer.alloc(0));
        const dirs = args.slice(args.indexOf('--') + 1);
        const nomes = [...arvore.keys()].filter((c) => dirs.some((d) => c.startsWith(d))).sort();
        return ok(Buffer.from(nomes.map((n) => `${n}\n`).join(''), 'utf8'));
      }
      if (args[0] === 'ls-tree') {
        if (args[2] !== SHA) return nao(`ls-tree fora do sha: ${args[2]}`);
        return ok(Buffer.from(`100644 blob ${'0'.repeat(40)}\tsupabase/migrations/${MIGRATION.nome}\n`, 'utf8'));
      }
      if (args[0] === 'cat-file') {
        const corpo = Buffer.from(MIGRATION.sql, 'utf8');
        const oid = (entrada ?? '').trim();
        return ok(Buffer.concat([Buffer.from(`${oid} blob ${corpo.length}\n`, 'utf8'), corpo, Buffer.from('\n')]));
      }
      return nao(`git não esperado: ${args.join(' ')}`);
    };
    return { raiz, git, saida: join(raiz, 'pacote.md') };
  }

  const AGORA = new Date('2026-09-14T21:00:00.000Z');
  const veredito = (edge: string, over: Record<string, unknown> = {}) => ({
    edge,
    estado: 'CONFERE',
    esperado: FONTE_A,
    observado: FONTE_A,
    versaoEsperada: VERSAO_A,
    versao: VERSAO_A,
    via: 'sonda',
    criado: '2026-09-14 20:30:00+00',
    idadeHoras: 0.5,
    diasPendente: null,
    escalada: false,
    ...over,
  });
  const divergente = (edge: string) =>
    veredito(edge, { estado: 'DIVERGE_P1', esperado: 'e'.repeat(64), observado: 'd'.repeat(64), versao: 'v0-velha' });
  const ledger = (...vereditos: object[]) => (): string =>
    JSON.stringify({ formato: 'pendencias-deploy/1', ref: 'origin/main', geradoEm: '2026-09-14T20:59:00.000Z', vereditos });
  const semStdin = (): string => {
    throw new Error('o stdin não devia ser lido: a leva veio por nome');
  };
  const naoMede = (): string => {
    throw new Error('a sonda de banco não devia rodar: a leva não chama RPC');
  };

  function rodar(r: ReturnType<typeof repo>, entrada: () => string, alvos: string[] = ['-']) {
    const codigo = main([...alvos, '--saida', r.saida, '--sem-rede'], r.raiz, r.git, naoMede, entrada, () => AGORA);
    let pacote = '';
    try {
      pacote = readFileSync(r.saida, 'utf8');
    } catch {
      /* exit 2 não escreve pacote — e o teste diz se esperava isso */
    }
    const passo2 = pacote.slice(pacote.indexOf('## Passo 2'), pacote.indexOf('## Passo 3'));
    const ini = passo2.indexOf('~~~');
    const colagem = ini < 0 ? '' : passo2.slice(ini + 3, passo2.indexOf('~~~', ini + 3));
    return { codigo, pacote, colagem };
  }

  it('[PACOTE_ONDA_PARCIAL_EXIT_4] A e B pendentes: a colagem leva só A, e B fica retida', () => {
    const { codigo, pacote, colagem } = rodar(repo(), ledger(divergente(A), divergente(B)));
    expect(codigo).toBe(4);
    expect(colagem).toContain(`\`${A}\``);
    expect(colagem).not.toContain(B);
    expect(pacote).toMatch(/`edge-b`\*\* — ADIADA/);
  });

  it('[PACOTE_B_NOVA_COM_ORDEM_LIBERADA_EXIT_0] B NUNCA_ATESTADA com manifesto + A provada: B sai pelo ledger (#3075)', () => {
    const novaB = veredito(B, { estado: 'NUNCA_ATESTADA', observado: null, versao: null, via: null, idadeHoras: null });
    const { codigo, colagem } = rodar(repo(), ledger(veredito(A), novaB));
    expect(codigo).toBe(0);
    expect(colagem).toContain(`\`${B}\``);
  });

  it('[PACOTE_B_NOVA_COM_ORDEM_A_NAO_PROVADA_EXIT_3] B nova com manifesto e A também nunca atestada: retida', () => {
    const nunca = (e: string) => veredito(e, { estado: 'NUNCA_ATESTADA', observado: null, versao: null, via: null, idadeHoras: null });
    const { codigo, colagem } = rodar(repo(), ledger(nunca(A), nunca(B)));
    expect(codigo).toBe(3);
    expect(colagem).toBe('');
  });

  it('[PACOTE_B_NOVA_SEM_MANIFESTO_FICA_FORA] B NUNCA_ATESTADA sem manifesto: nada a emitir (1ª sonda, não deploy)', () => {
    const novaB = veredito(B, { estado: 'NUNCA_ATESTADA', observado: null, versao: null, via: null, idadeHoras: null });
    const { codigo, colagem } = rodar(repo({ manifesto: null }), ledger(veredito(A), novaB));
    expect(codigo).toBe(1);
    expect(colagem).toBe('');
  });

  it('[PACOTE_A_PROVADA_LIBERA_B_EXIT_0] controle: A servindo o par da REF há 31 min libera B', () => {
    const { codigo, colagem } = rodar(repo(), ledger(veredito(A), divergente(B)));
    expect(codigo).toBe(0);
    expect(colagem).toContain(`\`${B}\``);
  });

  // O estado REAL do repo hoje: zero `deploy-ordem.json`, logo TODA leva cai neste caminho. Era aqui
  // que o gerador seguia calado — e foi este silêncio, não uma declaração errada, que montou a
  // colagem proibida do #2469.
  it('[PACOTE_CLI_ONDA_MUDA_AVISA] sem manifesto nenhum as 2 saem juntas, e o silêncio é nomeado', () => {
    const logs: string[] = [];
    const espiao = vi.spyOn(process.stderr, 'write').mockImplementation((t) => {
      logs.push(String(t));
      return true;
    });
    let r: ReturnType<typeof rodar>;
    try {
      r = rodar(repo({ manifesto: null }), ledger(divergente(A), divergente(B)));
    } finally {
      espiao.mockRestore();
    }
    expect(r.codigo).toBe(0);
    expect(r.colagem).toContain(`\`${A}\``);
    expect(r.colagem).toContain(`\`${B}\``);
    expect(r.pacote).toContain('Ordem entre edges: NÃO DECLARADA');
    // E no terminal, não só no arquivo: quem roda o comando vê sem abrir o pacote.
    expect(logs.join('')).toMatch(/ordem entre edges NÃO declarada/);
  });

  it('[PACOTE_TUDO_RETIDO_EXIT_3] só B pendente e A nunca atestada: nenhuma colagem', () => {
    const nunca = veredito(A, { estado: 'NUNCA_ATESTADA', observado: null, versao: null, via: null, idadeHoras: null });
    const { codigo, pacote, colagem } = rodar(repo(), ledger(nunca, divergente(B)));
    expect(codigo).toBe(3);
    expect(colagem).toBe('');
    expect(pacote).not.toContain('Cole no chat do Lovable');
  });

  it('[PACOTE_POR_NOME_COM_ORDEM_EXIT_3] leva nomeada não tem ledger com que provar a predecessora', () => {
    const { codigo, colagem } = rodar(repo(), semStdin, [B]);
    expect(codigo).toBe(3);
    expect(colagem).toBe('');
  });

  it('[PACOTE_MANIFESTO_ILEGIVEL_MECANICA] manifesto listado e ilegível é exit 2, não "sem ordem"', () => {
    expect(rodar(repo({ quebrar: 'show-manifesto' }), ledger(veredito(A), divergente(B))).codigo).toBe(2);
  });

  it('[PACOTE_MANIFESTO_MALFORMADO_MECANICA] manifesto fora do contrato é exit 2', () => {
    expect(rodar(repo({ manifesto: '{ nao e json' }), ledger(veredito(A), divergente(B))).codigo).toBe(2);
  });

  it('[PACOTE_INVENTARIO_CEGO_MECANICA] listagem que não vê a própria edge é exit 2', () => {
    const logs: string[] = [];
    const espiao = vi.spyOn(process.stderr, 'write').mockImplementation((t) => {
      logs.push(String(t));
      return true;
    });
    let codigo: number;
    try {
      codigo = rodar(repo({ quebrar: 'ls-tree-cego' }), ledger(veredito(A), divergente(B))).codigo;
    } finally {
      espiao.mockRestore();
    }
    expect(codigo).toBe(2);
    // Exit 2 sozinho não isola o ramo, e nem o texto do erro: a MESMA frase ("não lista o index.ts
    // de") sai de DUAS camadas — `lerManifestosDaRef` (1c) e `mapa-coerente-na-ref` (1d). Com a 1c
    // desligada, a 1d lançava a frase idêntica e o teste passava pelo motivo errado (verde-falso
    // medido em 2026-10-06, S24). O dente é o rótulo de QUEM converteu em exit 2.
    expect(logs.join('')).toMatch(/ordem entre edges não pôde ser julgada/);
    expect(logs.join('')).toMatch(/não lista o index\.ts de/);
  });

  it('[PACOTE_SEM_MANIFESTO_SEGUE_INTEIRO] controle: sem manifesto, A e B saem juntas como sempre', () => {
    const { codigo, colagem } = rodar(repo({ manifesto: null }), ledger(divergente(A), divergente(B)));
    expect(codigo).toBe(0);
    expect(colagem).toContain(`\`${A}\``);
    expect(colagem).toContain(`\`${B}\``);
  });
});

describe('[EDGE_NOVA_COM_ORDEM] incluirNovasComOrdem — a edge nova que nenhum caminho emitia (#3075)', () => {
  const comManifesto = new Set(['sayerlack-importar-pedido-portal']);
  const tem = (e: string) => comManifesto.has(e);

  it('NUNCA_ATESTADA com deploy-ordem.json na REF entra na leva (a prova da predecessora segue com o planejador)', () => {
    expect(incluirNovasComOrdem([], ['sayerlack-importar-pedido-portal'], tem)).toEqual(['sayerlack-importar-pedido-portal']);
  });

  it('NUNCA_ATESTADA SEM manifesto continua fora — ausência de dado pede sonda, não deploy', () => {
    expect(incluirNovasComOrdem(['copilot-analyze'], ['sem-manifesto'], tem)).toEqual(['copilot-analyze']);
  });

  it('junta com a leva pendente, sem duplicar, em ordem estável', () => {
    expect(incluirNovasComOrdem(['z-pendente', 'sayerlack-importar-pedido-portal'], ['sayerlack-importar-pedido-portal'], tem))
      .toEqual(['sayerlack-importar-pedido-portal', 'z-pendente']);
  });

  it('não consulta a REF para quem já está na leva', () => {
    const consultadas: string[] = [];
    incluirNovasComOrdem(['a'], ['a'], (e) => { consultadas.push(e); return true; });
    expect(consultadas).toEqual([]);
  });
});
