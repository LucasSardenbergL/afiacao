/**
 * migration-objects.test.ts — o extrator de objetos do audit de migrations.
 * =========================================================================
 *
 * Motivação (medida em 2026-08-21, `docs/historico/audit-migrations-falso-vermelho.md`):
 * a classe `[^\s"]+` do policyRe parava no PRIMEIRO espaço, então TODA policy de nome
 * citado com espaço — `CREATE POLICY "Staff can read association rules" ON ...` — não
 * casava nada. No corpus custom real: 449 `CREATE POLICY`, 400 casadas, **49 perdidas
 * (11%) em 20 arquivos**. E o buraco não vira vermelho: vira AUSÊNCIA (a migration cai
 * no bucket ⚪ "sem objeto rastreável"), que é o pior modo de falha para um audit.
 *
 * O teste de corpus ao fim é o SENSOR que faltava: varre as migrations custom reais e
 * exige que toda ocorrência de `CREATE POLICY` vire objeto — migration futura com
 * sintaxe exótica falha AQUI, não silenciosamente no inventário.
 */
import { describe, it, expect } from 'vitest';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { declaracoesDeFuncao, extractObjects, funcoesRemovidas, md5Exato, objectKey } from './migration-objects';
import { removerComentariosSql } from './sql-comentarios';

/** só as policies — os demais kinds têm bloco próprio abaixo (migrado da órfã, 2026-08-23) */
const policies = (sql: string) => extractObjects(sql).filter((o) => o.kind === 'rls_policy');

describe('extractObjects — CREATE POLICY', () => {
  it('extrai nome CITADO com espaço (o buraco de 11% do corpus)', () => {
    // real: 20260820225840_farmer_assoc_rules_escritor_unico.sql
    const sql = `CREATE POLICY "Staff can read association rules" ON public.farmer_association_rules FOR SELECT USING (true);`;
    expect(policies(sql)).toEqual([
      {
        kind: 'rls_policy',
        schema: 'public',
        name: 'Staff can read association rules',
        parent: 'farmer_association_rules',
      },
    ]);
  });

  it('extrai nome NÃO-citado (regressão do comportamento que já funcionava)', () => {
    const sql = `CREATE POLICY staff_le_execucoes ON public.acoes_execucoes FOR SELECT USING (true);`;
    expect(policies(sql)).toEqual([
      { kind: 'rls_policy', schema: 'public', name: 'staff_le_execucoes', parent: 'acoes_execucoes' },
    ]);
  });

  it('respeita schema EXPLÍCITO não-public', () => {
    // real: 20260627180200_seg_onda2_revoke_secdef_storage.sql
    const sql = `CREATE POLICY "Public can view avatars" ON storage.objects FOR SELECT TO public USING (bucket_id = 'avatars');`;
    expect(policies(sql)).toEqual([
      { kind: 'rls_policy', schema: 'storage', name: 'Public can view avatars', parent: 'objects' },
    ]);
  });

  it('assume public quando o schema é IMPLÍCITO', () => {
    // real: 20260328200400_fix_cron_sync.sql
    const sql = `CREATE POLICY "fin_sync_log_select" ON fin_sync_log FOR SELECT USING (true);`;
    expect(policies(sql)).toEqual([
      { kind: 'rls_policy', schema: 'public', name: 'fin_sync_log_select', parent: 'fin_sync_log' },
    ]);
  });

  it('atravessa quebra de linha entre o nome e o ON', () => {
    // real: 20260718100000_filas_recalc_rls_master_only.sql
    const sql = `CREATE POLICY "Master can view recalc queue"\n  ON public.score_recalc_queue\n  FOR SELECT\n  USING (true);`;
    expect(policies(sql)).toEqual([
      { kind: 'rls_policy', schema: 'public', name: 'Master can view recalc queue', parent: 'score_recalc_queue' },
    ]);
  });

  it('aceita o IF NOT EXISTS que o corpus tem (mesmo não sendo sintaxe do PG)', () => {
    // real: 20260328200400_fix_cron_sync.sql — o extrator inventaria o que a migration
    // DIZ criar; se não aplicou, o vermelho do audit é o achado LEGÍTIMO.
    const sql = `CREATE POLICY IF NOT EXISTS "fin_sync_log_service" ON fin_sync_log FOR ALL USING (auth.role() = 'service_role');`;
    expect(policies(sql)).toEqual([
      { kind: 'rls_policy', schema: 'public', name: 'fin_sync_log_service', parent: 'fin_sync_log' },
    ]);
  });

  it('casa minúsculas e preserva acento no nome', () => {
    // real: 20260615210000_reposicao_auto_aprovacao_v2.sql + 20260722100000_acoes_execucoes_ultima_execucao.sql
    const sql = `create policy "Staff lê log de auto-aprovação" on public.reposicao_auto_aprovacao_log for select using (true);`;
    expect(policies(sql)).toEqual([
      {
        kind: 'rls_policy',
        schema: 'public',
        name: 'Staff lê log de auto-aprovação',
        parent: 'reposicao_auto_aprovacao_log',
      },
    ]);
  });

  it('extrai TODAS as policies de um arquivo com várias', () => {
    const sql = [
      `CREATE POLICY "call_log own select" ON public.call_log FOR SELECT USING (farmer_id = auth.uid());`,
      `CREATE POLICY "call_log own update" ON public.call_log FOR UPDATE USING (farmer_id = auth.uid());`,
    ].join('\n');
    expect(policies(sql).map((p) => p.name)).toEqual(['call_log own select', 'call_log own update']);
  });

  it('a chave de colisão distingue nomes citados na MESMA tabela', () => {
    const a = policies(`CREATE POLICY "Staff can read association rules" ON public.farmer_association_rules FOR SELECT USING (true);`)[0];
    const b = policies(`CREATE POLICY "Staff can write association rules" ON public.farmer_association_rules FOR ALL USING (true);`)[0];
    expect(objectKey(a)).toBe('rls_policy:public.farmer_association_rules.Staff can read association rules');
    expect(objectKey(a)).not.toBe(objectKey(b));
  });
});

describe('extractObjects — DDL dinâmica não vira objeto esperado', () => {
  it('DESCARTA policy cujo NOME é um placeholder %I (vermelho eterno)', () => {
    // real: 20260720160000_authz_cap_compras_ler_alertas_auto_aprovacao_fu4h.sql
    const sql = `EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (true)', p_policy, p_tabela);`;
    expect(policies(sql)).toEqual([]);
  });

  it('DESCARTA nome PARCIALMENTE dinâmico (%I_select_master)', () => {
    // real: 20260704160000_fin_dividas.sql
    const sql = `EXECUTE format($p$CREATE POLICY %I_select_master ON public.%I FOR SELECT USING (true)$p$, t, t);`;
    expect(policies(sql)).toEqual([]);
  });

  it('DESCARTA quando só a TABELA é dinâmica (nome fixo, alvo inverificável)', () => {
    const sql = `EXECUTE format('CREATE POLICY leitura_staff ON public.%I FOR SELECT USING (true)', p_tabela);`;
    expect(policies(sql)).toEqual([]);
  });

  it('não descarta policy legítima só porque o CORPO tem % (LIKE)', () => {
    const sql = `CREATE POLICY "Staff filtra prefixo" ON public.t FOR SELECT USING (codigo LIKE 'AF%');`;
    expect(policies(sql).map((p) => p.name)).toEqual(['Staff filtra prefixo']);
  });
});

describe('extractObjects — comentário é o do POSTGRES, não `--` até o fim da linha', () => {
  it('DDL dentro de bloco /* */ NÃO vira objeto (o inventário diz o que a migration CRIA)', () => {
    const sql = [
      `/* rollback da tentativa anterior — não aplicar:`,
      `CREATE POLICY "desativada" ON public.t FOR SELECT USING (true);`,
      `*/`,
      `CREATE POLICY "ativa" ON public.u FOR SELECT USING (true);`,
    ].join('\n');
    expect(policies(sql).map((p) => p.name)).toEqual(['ativa']);
  });

  it('`--` dentro de LITERAL não trunca a DDL seguinte da mesma linha', () => {
    const sql = `CREATE POLICY "filtra marcador" ON public.t FOR SELECT USING (obs = 'a -- b'); CREATE POLICY "sobrevivente" ON public.u FOR SELECT USING (true);`;
    expect(policies(sql).map((p) => p.name)).toEqual(['filtra marcador', 'sobrevivente']);
  });

  it('`--` dentro do NOME CITADO não engole a própria DDL', () => {
    const sql = `CREATE POLICY "Staff le -- log" ON public.t FOR SELECT USING (true);`;
    expect(policies(sql)).toEqual([
      { kind: 'rls_policy', schema: 'public', name: 'Staff le -- log', parent: 't' },
    ]);
  });

  it('comentário de LINHA de verdade segue fora do inventário (regressão)', () => {
    const sql = [
      `-- CREATE POLICY "comentada" ON public.t FOR SELECT USING (true);`,
      `CREATE POLICY "ativa" ON public.u FOR SELECT USING (true);`,
    ].join('\n');
    expect(policies(sql).map((p) => p.name)).toEqual(['ativa']);
  });
});
/**
 * Os DEMAIS kinds do extrator — migrados de `scripts/test-migration-objects.ts` em 2026-08-23.
 *
 * Aquele arquivo era uma suíte ÓRFÃ: nasceu no #922 como `bun scripts/test-migration-objects.ts`,
 * verde, com as únicas asserções que este repo tinha sobre `view`/`function`/`table`/`index`/
 * `trigger`/`cron_job`/`enum_value` — e NINGUÉM a rodava. Não casava o `scripts/**` + `*.test.ts`
 * do vitest (`vitest.config.ts:11`) nem os laços do `test:hooks`, e nenhum workflow a citava.
 * Mesma classe do #1902 (`docs/historico/vigia-de-cobertura-parcial.md`), outro eixo: lá `.sh`,
 * aqui `.ts`.
 *
 * O detalhe que fecha o círculo: o helper `policies()` acima dizia *"o resto do extrator tem
 * cobertura própria via corpus"*. Tinha cobertura — na órfã. O teste de corpus abaixo só varre
 * `CREATE POLICY`. O comentário AFIRMAVA uma cobertura que existia e não rodava, que é
 * exatamente como a classe se esconde.
 */
describe('extractObjects — CREATE VIEW (o gap que o audit não cobria)', () => {
  it('extrai view com schema EXPLÍCITO (views v_grupo_* ficavam cegas)', () => {
    expect(extractObjects('CREATE OR REPLACE VIEW public.v_grupo_x AS SELECT 1;')).toContainEqual(
      expect.objectContaining({ kind: 'view', schema: 'public', name: 'v_grupo_x' }),
    );
  });

  it('assume public quando o schema é IMPLÍCITO', () => {
    expect(extractObjects('CREATE VIEW v_simple AS SELECT 1;')).toContainEqual(
      expect.objectContaining({ kind: 'view', schema: 'public', name: 'v_simple' }),
    );
  });

  it('a chave IGNORA o schema implícito x explícito — as duas colidem entre si', () => {
    const explicito = extractObjects('CREATE OR REPLACE VIEW public.v_grupo_x AS SELECT 1;')[0];
    const implicito = extractObjects('CREATE OR REPLACE VIEW v_grupo_x AS SELECT 2;')[0];
    expect(objectKey(implicito)).toBe(objectKey(explicito));
  });
});

describe('extractObjects — FUNCTION: identidade do PG é nome + tipos de arg', () => {
  const fInt = extractObjects('CREATE OR REPLACE FUNCTION foo(x integer) RETURNS void AS $$ $$ LANGUAGE sql;');
  const fTxt = extractObjects('CREATE OR REPLACE FUNCTION foo(x text) RETURNS void AS $$ $$ LANGUAGE sql;');
  const fIntOutroCorpo = extractObjects('CREATE OR REPLACE FUNCTION foo(x integer) RETURNS int AS $$ select 1 $$ LANGUAGE sql;');

  it('extrai a function', () => {
    expect(fInt).toContainEqual(expect.objectContaining({ kind: 'function', schema: 'public', name: 'foo' }));
  });

  it('overload NÃO colide: foo(integer) e foo(text) são objetos distintos', () => {
    expect(objectKey(fTxt[0])).not.toBe(objectKey(fInt[0]));
  });

  it('mesma assinatura COLIDE, mesmo com corpo diferente — é o caso que o preflight existe pra pegar', () => {
    expect(objectKey(fIntOutroCorpo[0])).toBe(objectKey(fInt[0]));
  });
});

describe('extractObjects — paridade de kinds com o audit original', () => {
  it('table', () => {
    expect(extractObjects('CREATE TABLE IF NOT EXISTS public.t (id int);')).toContainEqual(
      expect.objectContaining({ kind: 'table', schema: 'public', name: 't' }),
    );
  });

  it('index (com a tabela como parent)', () => {
    expect(extractObjects('CREATE UNIQUE INDEX idx_x ON public.t (id);')).toContainEqual(
      expect.objectContaining({ kind: 'index', name: 'idx_x', parent: 't' }),
    );
  });

  it('trigger (com a tabela como parent)', () => {
    const sql = 'CREATE TRIGGER trg AFTER INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION f();';
    expect(extractObjects(sql)).toContainEqual(expect.objectContaining({ kind: 'trigger', name: 'trg', parent: 't' }));
  });

  it('cron_job', () => {
    expect(extractObjects("SELECT cron.schedule('job_x','* * * * *',$$ select 1 $$);")).toContainEqual(
      expect.objectContaining({ kind: 'cron_job', name: 'job_x' }),
    );
  });

  it('enum_value (com o enum como parent)', () => {
    expect(extractObjects("ALTER TYPE public.my_enum ADD VALUE IF NOT EXISTS 'val';")).toContainEqual(
      expect.objectContaining({ kind: 'enum_value', name: 'val', parent: 'my_enum' }),
    );
  });

  it('rls_policy', () => {
    expect(extractObjects('CREATE POLICY "p_sel" ON public.t FOR SELECT USING (true);')).toContainEqual(
      expect.objectContaining({ kind: 'rls_policy', name: 'p_sel', parent: 't' }),
    );
  });
});

describe('corpus real — nenhuma CREATE POLICY custom fica fora do inventário', () => {
  const DIR = join(process.cwd(), 'supabase', 'migrations');
  const UUID = /_[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\.sql$/;

  it('toda ocorrência de CREATE POLICY é extraída ou é DDL dinâmica declarada', () => {
    const arquivos = readdirSync(DIR).filter((f) => f.endsWith('.sql') && !UUID.test(f));
    expect(arquivos.length).toBeGreaterThan(400); // sanidade: o corpus foi lido de fato

    const buracos: string[] = [];
    let ocorrencias = 0;
    let dinamicas = 0;

    for (const arquivo of arquivos) {
      const sql = removerComentariosSql(readFileSync(join(DIR, arquivo), 'utf8'));
      const idxs = [...sql.matchAll(/CREATE\s+POLICY/gi)].map((m) => m.index!);
      for (let i = 0; i < idxs.length; i++) {
        ocorrencias++;
        const fim = Math.min(idxs[i] + 400, idxs[i + 1] ?? sql.length);
        const trecho = sql.slice(idxs[i], fim);
        const achadas = policies(trecho);
        if (achadas.length > 0) continue;
        // só a CABEÇA (`CREATE POLICY <nome> ON <schema>.<tabela>`) decide se é DDL
        // dinâmica — `%` no CORPO é LIKE, não placeholder.
        if (/%/.test(trecho.slice(0, 120))) {
          dinamicas++;
          continue;
        }
        buracos.push(`${arquivo}: ${trecho.replace(/\s+/g, ' ').slice(0, 100)}`);
      }
    }

    expect(buracos).toEqual([]);
    expect(ocorrencias).toBeGreaterThan(400); // sanidade: as policies foram vistas
    // as 5 EXECUTE format conhecidas — mudou? revise o descarte. 4ª e 5ª:
    // 20261113120000_seg_scanner_politicas_select_abertas.sql (laços *_select_staff ×11 e
    // *_select_aprovados ×4; já aplicada, imutável — a validação dela é a query do PR #3879).
    // 6ª: 20261121160000_credito_limite_reserva_decisao.sql (laço *_select_gestor ×6 — a
    // leitura por papel é provada sob SET ROLE authenticated em db/test-credito-limite-reserva.sh).
    // 7ª: 20261121180000_credito_prazo_revisao.sql (laço *_select_gestor ×2 — provada sob SET ROLE
    // authenticated em db/test-credito-prazo-revisao.sh, P4.27–P4.29).
    // 8ª: 20261125200000_credito_gate_v2_sombra.sql (laço *_select_gestor ×6 — gestor lê e vendedor
    // lê 0 sob SET ROLE authenticated em db/test-credito-sombra.sh, S6.5–S6.6).
    // 9ª: 20261125230000_credito_fila_enforcement_dormente.sql (laço *_select_gestor ×4 — provada
    // sob SET ROLE authenticated em db/test-credito-fila.sh, E4.7 e a leitura da fila por gestor).
    // 10ª: 20261202120000_credito_alerta_omie.sql (laço *_select_gestor ×5 — gestor lê e vendedor
    // lê 0 sob SET ROLE authenticated em db/test-credito-alerta-omie.sh, P5).
    // 11ª: 20261202210000_credito_alerta_omie_codex.sql (o MESMO laço ×5 recriado pelo helper private —
    // gestor lê sob a ACL de prod e vendedor lê 0 em db/test-credito-alerta-omie-codex.sh, P5 e PR0).
    // 12ª: 20261226233915_agente_pedido_fundacao.sql (laço *_equipe_le ×8 — equipe lê e cliente final lê 0 sob
    // SET ROLE authenticated em db/test-agente-pedido-fundacao.sh, F6a e F6b; a PÓS confere a definição de cada uma).
    expect(dinamicas).toBe(12);
  });
});

describe('corpo da função — a DELIMITAÇÃO decide, e ela sai do texto mascarado (#2428)', () => {
  /** md5 exato de ' SELECT 1; ' — o corpo que só existe DENTRO do comentário de rollback.
   *  Digitado, conferível com `printf ' SELECT 1; ' | md5`; um valor inventado aqui faria o
   *  `not.toBe` abaixo passar por acidente, provando nada. */
  const CORPO_COMENTADO = '30fe9eea032a2e0ddb7230da6d418d44';
  const corpoDe = (sql: string, nome: string) =>
    extractObjects(sql).find((o) => o.kind === 'function' && o.name === nome)?.bodyMd5Exato;

  it('rollback COMENTADO não sequestra o corpo da função real', () => {
    // O regex antigo varria o CRU e a ÚLTIMA ocorrência vencia: `f` ficava com `SELECT 1`, o corpo
    // que existe só dentro do comentário. Um gate de deploy compararia prod contra um corpo que
    // migration nenhuma declara — e chamaria de "atrasado" quem está em dia (ou vice-versa).
    const sql = `
CREATE OR REPLACE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;
-- rollback:
-- CREATE OR REPLACE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$ SELECT 1; $$;
`;
    const so = `CREATE OR REPLACE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;`;
    expect(corpoDe(sql, 'f')).toBe(corpoDe(so, 'f'));
    expect(corpoDe(sql, 'f')).not.toBe(CORPO_COMENTADO);
    // E o positivo: o corpo comentado é MESMO este md5 — senão a asserção acima é vazia.
    expect(corpoDe(`CREATE FUNCTION public.z() RETURNS int LANGUAGE sql AS $$ SELECT 1; $$;`, 'z')).toBe(CORPO_COMENTADO);
  });

  it('função SEM corpo dollar-quoted não rouba o corpo da PRÓXIMA', () => {
    const sql = `
CREATE OR REPLACE FUNCTION public.f() RETURNS int LANGUAGE sql RETURN 1;
CREATE OR REPLACE FUNCTION public.g() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;
`;
    // `f` sem corpo extraível é a resposta CERTA: ausência, que o consumidor chama de indecidível.
    expect(corpoDe(sql, 'f')).toBeUndefined();
    expect(corpoDe(sql, 'g')).toBeDefined();
  });

  it('tag dollar-quote com DÍGITO ($v1$) é reconhecida — senão o corpo migra para a vizinha', () => {
    const sql = `
CREATE OR REPLACE FUNCTION public.f() RETURNS int LANGUAGE sql AS $v1$ SELECT 1; $v1$;
CREATE OR REPLACE FUNCTION public.g() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;
`;
    expect(corpoDe(sql, 'f')).not.toBe(corpoDe(sql, 'g'));
    expect(corpoDe(sql, 'f')).toBeDefined();
    expect(corpoDe(sql, 'g')).toBeDefined();
  });

  it('a receita EXATA separa corpos que a normalizada iguala', () => {
    const a = `CREATE FUNCTION public.f() RETURNS text LANGUAGE sql AS $$ SELECT 'a  b'; $$;`;
    const b = `CREATE FUNCTION public.f() RETURNS text LANGUAGE sql AS $$ SELECT 'a b'; $$;`;
    const um = extractObjects(a)[0];
    const dois = extractObjects(b)[0];
    expect(um.bodyMd5).toBe(dois.bodyMd5); // a normalizada COLIDE — o defeito que o Codex achou
    expect(um.bodyMd5Exato).not.toBe(dois.bodyMd5Exato); // a estrita, não
  });

  it('comentário DENTRO do corpo entra no hash — é o que o banco guarda em prosrc', () => {
    const com = `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$ -- nota
 SELECT 1; $$;`;
    const sem = `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$
 SELECT 1; $$;`;
    expect(extractObjects(com)[0].bodyMd5Exato).not.toBe(extractObjects(sem)[0].bodyMd5Exato);
  });

  it('o corpo CRU sai junto do md5 exato, da MESMA fonte — é o texto do re-teste por tokens do gate', () => {
    // O eixo 5 re-testa por TOKENS o que o md5 exato chamou de DERIVA (deriva-so-de-comentario-no-
    // corpo.md). Se o texto viesse de outro caminho que o hash, o gate compararia tokens de um corpo
    // e afirmaria sobre outro.
    const [f] = extractObjects(`CREATE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$ -- nota
 SELECT 1; $$;`);
    expect(f.bodyExato).toBe(' -- nota\n SELECT 1; ');
    expect(md5Exato(f.bodyExato ?? '')).toBe(f.bodyMd5Exato);
    // Overload no mesmo arquivo: o "último vence" do md5 vale para o texto — os dois andam juntos.
    const duas = extractObjects(`
CREATE FUNCTION public.g(a int) RETURNS int LANGUAGE sql AS $a$ SELECT 3; $a$;
CREATE FUNCTION public.g() RETURNS int LANGUAGE sql AS $b$ SELECT 4; $b$;
`).filter((o) => o.kind === 'function');
    expect(duas.map((o) => o.bodyExato)).toEqual([' SELECT 4; ', ' SELECT 4; ']);
    // Sem corpo dollar-quoted, sem texto — ausência, nunca string vazia que "bateria" com algo.
    expect(extractObjects('CREATE FUNCTION public.h() RETURNS int LANGUAGE sql RETURN 1;')[0].bodyExato).toBeUndefined();
  });
});

describe('declaracoesDeFuncao — uma entrada POR DECLARAÇÃO, sem colapsar overload (deriva:corpo:prod)', () => {
  // O mapa por nome do `extractObjects` guarda só o ÚLTIMO corpo de cada arquivo. Medido em prod
  // (2026-09-26): `aprovar_pedido_sugerido` tem 2 assinaturas, as duas declaradas na MESMA
  // migration — o mapa esquecia a 1ª e a varredura a chamava de indecidível sem ser.
  const DUAS = `
CREATE OR REPLACE FUNCTION public.aprovar(p_id bigint, p_extra jsonb) RETURNS int LANGUAGE sql AS $a$ SELECT 3; $a$;
CREATE OR REPLACE FUNCTION public.aprovar(p_id bigint) RETURNS int LANGUAGE sql AS $b$ SELECT public.aprovar(p_id, '{}'); $b$;
`;

  it('overload no MESMO arquivo: as duas declarações, cada uma com o SEU corpo e a SUA assinatura', () => {
    const d = declaracoesDeFuncao(DUAS);
    expect(d.map((x) => x.assinatura)).toEqual(['p_id bigint,p_extra jsonb', 'p_id bigint']);
    expect(d.map((x) => x.corpo)).toEqual([' SELECT 3; ', " SELECT public.aprovar(p_id, '{}'); "]);
    expect(d[0].md5Exato).toBe(md5Exato(' SELECT 3; '));
  });

  it('o último corpo por nome continua sendo o que o extractObjects já reportava (mapa "último vence")', () => {
    const porNome = extractObjects(DUAS).filter((o) => o.kind === 'function').map((o) => o.bodyMd5Exato);
    const ultimo = declaracoesDeFuncao(DUAS).at(-1)?.md5Exato;
    expect(porNome).toEqual([ultimo, ultimo]);
  });

  it('declaração SEM corpo dollar-quoted fica sem corpo e não rouba o da PRÓXIMA', () => {
    const sql = `
CREATE FUNCTION public.f() RETURNS int LANGUAGE sql RETURN 1;
CREATE FUNCTION public.g() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;`;
    const d = declaracoesDeFuncao(sql);
    expect(d.map((x) => [x.nome, x.corpo])).toEqual([['f', undefined], ['g', ' SELECT 2; ']]);
  });

  it('CREATE dentro de comentário não é declaração', () => {
    const sql = `-- CREATE FUNCTION public.velha() RETURNS int LANGUAGE sql AS $$ SELECT 0; $$;
CREATE FUNCTION public.nova() RETURNS int LANGUAGE sql AS $$ SELECT 1; $$;`;
    expect(declaracoesDeFuncao(sql).map((x) => x.nome)).toEqual(['nova']);
  });

  it('traz a POSIÇÃO de cada declaração (ordem de CREATE × DROP no MESMO arquivo) e os argumentos CRUS', () => {
    const sql = "DROP FUNCTION public.f(int);\nCREATE FUNCTION public.f(p_a text[] DEFAULT ARRAY['x','y']) RETURNS int LANGUAGE sql AS $$ SELECT 1; $$;";
    const [d] = declaracoesDeFuncao(sql);
    expect(d.posicao).toBe(sql.indexOf('CREATE'));
    expect(d.argumentos).toBe("p_a text[] DEFAULT ARRAY['x','y']");
  });

  it('`CREATE FUNCTION` DENTRO do corpo de outra (texto de DDL gerada) não vira declaração nem rouba o corpo', () => {
    // Reproduzido pelo Codex: a declaração fantasma dentro do literal encerrava a janela da função de
    // fora, que ficava SEM corpo — e aí uma versão ANTERIOR assumia o posto de "última" em silêncio.
    const sql = `CREATE FUNCTION public.gera() RETURNS text LANGUAGE sql AS $body$ SELECT 'CREATE FUNCTION public.fantasma() RETURNS int AS $f$ SELECT 1 $f$'; $body$;
CREATE FUNCTION public.depois() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;`;
    const d = declaracoesDeFuncao(sql);
    expect(d.map((x) => x.nome)).toEqual(['gera', 'depois']);
    expect(d[0].corpo).toBe(" SELECT 'CREATE FUNCTION public.fantasma() RETURNS int AS $f$ SELECT 1 $f$'; ");
  });

  it('`)` e `,` dentro de literal no DEFAULT não cortam os argumentos crus (Codex, código P1-6)', () => {
    const [d] = declaracoesDeFuncao("CREATE FUNCTION public.f(p text DEFAULT ')', q integer DEFAULT 0) RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;");
    expect(d.argumentos).toBe("p text DEFAULT ')', q integer DEFAULT 0");
  });

  it('schema implícito é public; nome e schema em minúscula', () => {
    const d = declaracoesDeFuncao('CREATE FUNCTION Private.X() RETURNS int LANGUAGE sql AS $$ SELECT 1; $$;\nCREATE FUNCTION y() RETURNS int LANGUAGE sql AS $$ SELECT 2; $$;');
    expect(d.map((x) => `${x.schema}.${x.nome}`)).toEqual(['private.x', 'public.y']);
  });
});

describe('funcoesRemovidas — a Seção 3 do audit passa a enxergar remoção (2026-10-08)', () => {
  it('DROP com IF EXISTS, args aninhados e CASCADE', () => {
    expect(funcoesRemovidas('DROP FUNCTION IF EXISTS public.f(int, numeric(10,2)) CASCADE;')).toEqual(['public.f']);
  });
  it('DROP de várias funções no mesmo statement, com e sem schema', () => {
    expect(funcoesRemovidas('DROP FUNCTION a(int), private.b(text);').sort()).toEqual(['private.b', 'public.a']);
  });
  it('rollback COMENTADO não é remoção — seria verde falso', () => {
    expect(funcoesRemovidas('-- DROP FUNCTION public.x(int);\n/* DROP FUNCTION public.y(); */\nSELECT 1;')).toEqual([]);
  });
  it('SET SCHEMA tira a função do schema de origem', () => {
    expect(funcoesRemovidas('ALTER FUNCTION public.carteira_visivel_para(uuid, uuid) SET SCHEMA private;'))
      .toEqual(['public.carteira_visivel_para']);
  });
  it('RENAME TO tira o nome antigo', () => {
    expect(funcoesRemovidas('ALTER FUNCTION f(int) RENAME TO g;')).toEqual(['public.f']);
  });
  it('preso ao statement: OWNER TO seguido de ALTER TABLE … RENAME não é remoção', () => {
    expect(funcoesRemovidas('ALTER FUNCTION public.f(int) OWNER TO postgres;\nALTER TABLE t RENAME TO u;')).toEqual([]);
  });
  it('corpus REAL: as 4 remoções que deixavam ❌ AUSENTE eterno são achadas no arquivo certo', () => {
    const dir = join(__dirname, '..', '..', 'supabase', 'migrations');
    const achou = (arquivo: string) => funcoesRemovidas(readFileSync(join(dir, arquivo), 'utf8'));
    expect(achou('20260801120000_drop_calcular_gatilhos_reposicao.sql')).toContain('public.calcular_gatilhos_reposicao');
    expect(achou('20260806223407_drop_import_tint_formulas.sql')).toContain('public.import_tint_formulas');
    expect(achou('20260718093248_drop_estimar_impacto_exclusao_outlier_orfa.sql')).toContain('public.estimar_impacto_exclusao_outlier');
    expect(achou('20260718150000_fu7_helpers_rls_schema_privado.sql')).toContain('public.carteira_visivel_para');
  });
});
