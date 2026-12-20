import { describe, expect, it } from 'vitest';

import { classificar, planejar, separarComandos } from './db-atestar-poscondicao';

describe('separarComandos — comentário, string e dollar-quote não partem comando', () => {
  it('ponto-e-vírgula dentro de string, de $tag$ e de comentário não separa', () => {
    const c = separarComandos(`-- a; b
SELECT 'x; y'; CREATE FUNCTION f() RETURNS int AS $f$ BEGIN RETURN 1; END $f$ LANGUAGE plpgsql; /* z; */ SELECT 2`);
    expect(c).toEqual(["SELECT 'x; y'", 'CREATE FUNCTION f() RETURNS int AS $f$ BEGIN RETURN 1; END $f$ LANGUAGE plpgsql', 'SELECT 2']);
  });
  it('dollar-quote sem fechamento é MECÂNICA (lança), nunca um comando truncado', () => {
    expect(() => separarComandos('DO $x$ BEGIN')).toThrow(/dollar-quote \$x\$ sem fechamento/);
  });
});

describe('classificar — fail-closed: o que não casa padrão conhecido é NAO_PROVAVEL', () => {
  it.each(['UPDATE t SET a = 1', "SELECT cron.schedule('x', '* * * * *', 'select 1')", 'GRANT USAGE ON SCHEMA s TO anon', 'ALTER TABLE public.t DROP COLUMN a', 'INSERT INTO t VALUES (1)', 'DO $d$ BEGIN PERFORM 1; END $d$'])(
    '%s → nao_provavel',
    (cmd) => expect(classificar(cmd).tipo).toBe('nao_provavel'),
  );
  it('envelope, COMMENT, NOTIFY pgrst são ignorados (sem estado a provar)', () => {
    for (const c of ['BEGIN', 'COMMIT', "COMMENT ON TABLE t IS 'x'", "NOTIFY pgrst, 'reload schema'"]) expect(classificar(c).tipo).toBe('ignorado');
  });
  it('função: a checagem é pelo md5 do CORPO, não pela existência', () => {
    const c = classificar('CREATE OR REPLACE FUNCTION public.f(a int) RETURNS int LANGUAGE sql AS $q$ SELECT 1 $q$');
    expect(c.tipo).toBe('checagens');
    if (c.tipo === 'checagens') expect(c.checagens[0].sql).toMatch(/md5\(p\.prosrc\) = '[0-9a-f]{32}'/);
  });
  it('função com corpo em string simples (sem dollar-quote) → nao_provavel', () => {
    expect(classificar("CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'select 1'").tipo).toBe('nao_provavel');
  });
  it('view → NAO_PROVAVEL (a query não normaliza no servidor read-only)', () => {
    expect(classificar('CREATE OR REPLACE VIEW public.v WITH (security_invoker = on) AS SELECT 1').tipo).toBe('nao_provavel');
  });
  it('identificador sem aspas vai a minúsculo; com aspas preserva', () => {
    const c = classificar('CREATE TABLE "Esq".Tab (id int)');
    expect(c.tipo === 'checagens' && c.checagens[0].objeto).toBe('tabela Esq.tab');
  });
});

describe('assinaturas — o texto que o to_regprocedure entende', () => {
  it('tira nome de parâmetro e DEFAULT; tipo de várias palavras sem nome continua tipo', () => {
    expect(provaDe("CREATE FUNCTION Public.F(p_a numeric, p_c timestamptz DEFAULT now()) RETURNS int LANGUAGE sql AS $q$ SELECT 1 $q$")).toMatch(/to_regprocedure\('public\.f\(numeric, timestamptz\)'\)/);
    expect(provaDe('DROP FUNCTION public.f(double precision, character varying);')).toMatch(/to_regprocedure\('public\.f\(double precision, character varying\)'\)/);
  });
});

describe('planejar — DROP recriado e ACL no estado FINAL', () => {
  it('DROP TRIGGER seguido do CREATE do mesmo trigger não vira checagem de ausência', () => {
    const p = planejar('DROP TRIGGER IF EXISTS g ON public.t; CREATE TRIGGER g BEFORE INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.f();');
    expect(p.sql).not.toMatch(/ausente/);
    expect(p.sql).toMatch(/trigger g em public\.t/);
  });
  it('DROP sem recriação vira checagem de AUSÊNCIA', () => {
    expect(planejar('DROP VIEW IF EXISTS public.velha;').sql).toMatch(/view public\.velha ausente/);
  });
  it('REVOKE ALL FROM PUBLIC e depois GRANT ao service_role: PUBLIC=nao, service_role=sim', () => {
    const p = planejar('REVOKE ALL ON FUNCTION public.f(uuid) FROM PUBLIC, anon; GRANT EXECUTE ON FUNCTION public.f(uuid) TO service_role;');
    expect(p.sql).toMatch(/PUBLIC EXECUTE=nao/);
    expect(p.sql).toMatch(/anon EXECUTE=nao/);
    expect(p.sql).toMatch(/service_role EXECUTE=sim/);
  });
  it('GRANT depois REVOKE do mesmo papel: vale o ÚLTIMO', () => {
    const p = planejar('GRANT SELECT ON TABLE public.t TO anon; REVOKE SELECT ON TABLE public.t FROM anon;');
    expect(p.sql).toMatch(/anon SELECT=nao/);
    expect(p.sql).not.toMatch(/anon SELECT=sim/);
  });
  it('CREATE depois DROP do mesmo objeto: vale o ÚLTIMO (ausência)', () => {
    const p = planejar('CREATE INDEX i ON public.t (a); DROP INDEX public.i;');
    expect(p.sql).toMatch(/index public\.i ausente/);
    expect(p.sql).not.toMatch(/pg_get_indexdef/);
  });
  it('DROP TABLE + CREATE TABLE → NAO_PROVAVEL (os dados não estão no catálogo)', () => {
    expect(planejar('DROP TABLE IF EXISTS public.t; CREATE TABLE public.t (id int);').naoProvaveis.length).toBe(1);
  });
  it('DROP … CASCADE → NAO_PROVAVEL', () => {
    expect(planejar('DROP FUNCTION public.f(int) CASCADE;').naoProvaveis.length).toBe(1);
  });
  it('nome sem schema explícito → NAO_PROVAVEL', () => {
    expect(planejar('CREATE TABLE t (id int);').naoProvaveis.length).toBe(1);
  });
  it('REVOKE de privilégio de tabela confere também o attacl (privilégio por coluna)', () => {
    expect(provaDe('REVOKE SELECT ON TABLE public.t FROM anon;')).toMatch(/aclexplode\(at\.attacl\)/);
  });
  it('SECURITY DEFINER prova o dono', () => {
    expect(provaDe('CREATE FUNCTION public.f() RETURNS int LANGUAGE sql SECURITY DEFINER AS $q$ SELECT 1 $q$;')).toMatch(/p\.prosecdef AND p\.proowner = \(SELECT oid FROM pg_roles WHERE rolname = 'postgres'\)/);
  });
});

// ── Endurecimento (Codex, 2026-12-05): pares DIVERGENTES que geravam SQL de prova idêntico ──────────────
// Cada par é "a migration diz A, o banco pode ter B": ou a prova muda com a diferença, ou a forma é NAO_PROVAVEL.
const provavel = (sql: string) => planejar(sql).naoProvaveis.length === 0;
const provaDe = (sql: string) => planejar(sql).sql;
/** os DOIS lados são prováveis (senão o par não testa nada) e a prova muda com a diferença */
function distingue(a: string, b: string) {
  // compara só os PREDICADOS: o rótulo (o texto depois de OK/FALTA) mudar não prova nada
  const pred = (x: string) => provaDe(x).replace(/ \|\| ' ' \|\| '(?:[^']|'')*';$/gm, ';');
  return provavel(a) && provavel(b) && pred(a) !== pred(b);
}

describe('P0-1 função: assinatura exata + prosecdef/proconfig/provolatile', () => {
  const corpo = 'AS $f$ SELECT 1 $f$';
  it.each([
    ['overload (assinatura)', `CREATE FUNCTION public.f(a int) RETURNS int LANGUAGE sql ${corpo}`, `CREATE FUNCTION public.f(a int, b int) RETURNS int LANGUAGE sql ${corpo}`],
    ['SECURITY DEFINER', `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql ${corpo}`, `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql SECURITY DEFINER ${corpo}`],
    ['search_path', `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql SET search_path = public ${corpo}`, `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql SET search_path = '' ${corpo}`],
    ['volatilidade', `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql STABLE ${corpo}`, `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql ${corpo}`],
    ['tipo de retorno', `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql ${corpo}`, `CREATE FUNCTION public.f() RETURNS bigint LANGUAGE sql ${corpo}`],
    ['nome de parâmetro', `CREATE FUNCTION public.f(p_a int) RETURNS int LANGUAGE sql ${corpo}`, `CREATE FUNCTION public.f(p_b int) RETURNS int LANGUAGE sql ${corpo}`],
    ['DEFAULT de parâmetro', `CREATE FUNCTION public.f(p_a int DEFAULT 1) RETURNS int LANGUAGE sql ${corpo}`, `CREATE FUNCTION public.f(p_a int DEFAULT 2) RETURNS int LANGUAGE sql ${corpo}`],
  ])('%s', (_n, a, b) => expect(distingue(a, b)).toBe(true));
  it('a prova usa to_regprocedure da assinatura exata, não o nome', () => {
    expect(provaDe(`CREATE FUNCTION public.f(a int, b text) RETURNS int LANGUAGE sql ${corpo}`)).toMatch(/to_regprocedure\('public\.f\(int, text\)'\)/);
  });
  it.each([
    ['OUT', `CREATE FUNCTION public.f(OUT a int) LANGUAGE sql ${corpo}`],
    ['SET de outro GUC', `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql SET statement_timeout = '5s' ${corpo}`],
    ['cláusula desconhecida', `CREATE FUNCTION public.f() RETURNS int LANGUAGE sql SUPPORT x ${corpo}`],
    ['DEFAULT fora da lista branca', `CREATE FUNCTION public.f(a int DEFAULT 1 + 1) RETURNS int LANGUAGE sql ${corpo}`],
  ])('%s → NAO_PROVAVEL', (_n, sql) => expect(provavel(sql)).toBe(false));
  it('ALTER FUNCTION posterior sobrescreve o atributo (último vence)', () => {
    const p = provaDe(`CREATE FUNCTION public.f() RETURNS int LANGUAGE sql ${corpo}; ALTER FUNCTION public.f() STABLE;`);
    expect(p).toMatch(/provolatile = 's'/);
    expect(p).not.toMatch(/provolatile = 'v'/);
  });
});

describe('P0-2 tabela/view/índice: definição, não nome', () => {
  it.each([
    ['IF NOT EXISTS sobre colunas divergentes', 'CREATE TABLE IF NOT EXISTS public.t (id bigint PRIMARY KEY, v numeric)', 'CREATE TABLE IF NOT EXISTS public.t (id bigint PRIMARY KEY, v text)'],
    ['NOT NULL', 'CREATE TABLE public.t (id bigint, v text NOT NULL)', 'CREATE TABLE public.t (id bigint, v text)'],
    ['DEFAULT', "CREATE TABLE public.t (id bigint, v text DEFAULT 'a')", "CREATE TABLE public.t (id bigint, v text DEFAULT 'b')"],
    ['typmod', 'CREATE TABLE public.t (v varchar(10))', 'CREATE TABLE public.t (v varchar(20))'],
    ['FK ON DELETE', 'CREATE TABLE public.t (u bigint REFERENCES public.o(id) ON DELETE CASCADE)', 'CREATE TABLE public.t (u bigint REFERENCES public.o(id))'],
    ['índice homônimo em outra tabela', 'CREATE INDEX IF NOT EXISTS i ON public.a (x)', 'CREATE INDEX IF NOT EXISTS i ON public.b (x)'],
    ['colunas do índice', 'CREATE INDEX i ON public.a (x)', 'CREATE INDEX i ON public.a (x, y)'],
    ['índice único', 'CREATE INDEX i ON public.a (x)', 'CREATE UNIQUE INDEX i ON public.a (x)'],
  ])('%s', (_n, a, b) => expect(distingue(a, b)).toBe(true));
  it('índice prova pela definição inteira (pg_get_indexdef) e pela tabela', () => {
    expect(provaDe('CREATE INDEX i ON public.a (x)')).toMatch(/pg_get_indexdef/);
  });
  it.each([
    ['view (a query não normaliza em read-only)', 'CREATE OR REPLACE VIEW public.v AS SELECT 1'],
    ['CHECK', 'CREATE TABLE public.t (v int CHECK (v > 0))'],
    ['serial', 'CREATE TABLE public.t (id serial)'],
    ['índice por expressão', 'CREATE INDEX i ON public.a (lower(x))'],
    ['índice parcial', 'CREATE INDEX i ON public.a (x) WHERE x > 0'],
  ])('%s → NAO_PROVAVEL', (_n, sql) => expect(provavel(sql)).toBe(false));
  it('tabela recusa coluna EXTRA no banco (a contagem entra na prova), descontando o ADD COLUMN do mesmo arquivo', () => {
    const p = provaDe('CREATE TABLE IF NOT EXISTS public.t (id bigint); ALTER TABLE public.t ADD COLUMN IF NOT EXISTS obs text;');
    expect(p).toMatch(/colunas public\.t = \(id, obs\)/);
    expect(p).toMatch(/ARRAY\['id', 'obs'\]::text\[\]/);
  });
});

describe('P0-3 policy e trigger: predicado, papéis, comando; ligado, função, evento', () => {
  it.each([
    ['comando', 'CREATE POLICY p ON public.t FOR SELECT TO authenticated USING (true)', 'CREATE POLICY p ON public.t FOR ALL TO authenticated USING (true)'],
    ['papéis', 'CREATE POLICY p ON public.t FOR SELECT TO authenticated USING (true)', 'CREATE POLICY p ON public.t FOR SELECT TO anon USING (true)'],
    ['permissiva', 'CREATE POLICY p ON public.t FOR SELECT USING (true)', 'CREATE POLICY p ON public.t AS RESTRICTIVE FOR SELECT USING (true)'],
    ['evento do trigger', 'CREATE TRIGGER g BEFORE INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()', 'CREATE TRIGGER g BEFORE UPDATE ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()'],
    ['função do trigger', 'CREATE TRIGGER g BEFORE INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()', 'CREATE TRIGGER g BEFORE INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.h()'],
    ['AFTER x BEFORE', 'CREATE TRIGGER g BEFORE INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()', 'CREATE TRIGGER g AFTER INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()'],
  ])('%s', (_n, a, b) => expect(distingue(a, b)).toBe(true));
  it('trigger confere tgenabled', () => {
    expect(provaDe('CREATE TRIGGER g BEFORE INSERT ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()')).toMatch(/tgenabled = 'O'/);
  });
  it.each([
    ['predicado não trivial', 'CREATE POLICY p ON public.t USING (auth.uid() = user_id)'],
    ['WITH CHECK não trivial', 'CREATE POLICY p ON public.t FOR INSERT WITH CHECK (x > 0)'],
    ['trigger com WHEN', 'CREATE TRIGGER g BEFORE UPDATE ON public.t FOR EACH ROW WHEN (OLD.x IS DISTINCT FROM NEW.x) EXECUTE FUNCTION public.f()'],
    ['trigger UPDATE OF', 'CREATE TRIGGER g BEFORE UPDATE OF x ON public.t FOR EACH ROW EXECUTE FUNCTION public.f()'],
  ])('%s → NAO_PROVAVEL', (_n, sql) => expect(provavel(sql)).toBe(false));
  it('DROP + CREATE com o CREATE não provável não some com a recusa', () => {
    expect(provavel('DROP POLICY IF EXISTS p ON public.t; CREATE POLICY p ON public.t USING (auth.uid() = user_id);')).toBe(false);
  });
  // #4663 (fispq_por_sku, 2026-12-14): o CREATE não provável deixava viva a checagem de AUSÊNCIA do DROP
  // anterior — FALTA num banco certo (a policy existe porque o CREATE rodou), recibo recusado mesmo com --pos.
  it.each([
    ['policy', 'DROP POLICY IF EXISTS p ON public.t; CREATE POLICY p ON public.t FOR SELECT USING (public.has_role(auth.uid(), \'master\'));', /policy p em public\.t ausente/],
    ['trigger', 'DROP TRIGGER IF EXISTS g ON public.t; CREATE TRIGGER g BEFORE UPDATE ON public.t FOR EACH ROW WHEN (OLD.x IS DISTINCT FROM NEW.x) EXECUTE FUNCTION public.f();', /trigger g em public\.t ausente/],
  ])('DROP + CREATE não provável de %s: a ausência do DROP sai do plano (o --pos cobre o objeto)', (_n, sql, ausencia) => {
    const p = planejar(sql);
    expect(p.sql).not.toMatch(ausencia);
    expect(p.naoProvaveis).toHaveLength(1);
  });
  it('CREATE não provável e DEPOIS DROP do mesmo objeto: vale o último (ausência)', () => {
    const p = planejar('CREATE POLICY p ON public.t USING (auth.uid() = user_id); DROP POLICY p ON public.t;');
    expect(p.sql).toMatch(/policy p em public\.t ausente/);
  });
  it('o CREATE não provável só apaga o MESMO objeto: o DROP de outra policy segue pedindo ausência', () => {
    const p = planejar('DROP POLICY IF EXISTS velha ON public.t; CREATE POLICY p ON public.t USING (auth.uid() = user_id);');
    expect(p.sql).toMatch(/policy velha em public\.t ausente/);
  });
});

describe('P0-4 ALTER TABLE ADD COLUMN / ADD CONSTRAINT', () => {
  it.each([
    ['tipo', 'ALTER TABLE public.t ADD COLUMN IF NOT EXISTS c text', 'ALTER TABLE public.t ADD COLUMN IF NOT EXISTS c integer'],
    ['nullable', 'ALTER TABLE public.t ADD COLUMN c text NOT NULL', 'ALTER TABLE public.t ADD COLUMN c text'],
    ['typmod', 'ALTER TABLE public.t ADD COLUMN c numeric(12,2)', 'ALTER TABLE public.t ADD COLUMN c numeric(14,4)'],
    ['tipo de constraint', 'ALTER TABLE public.t ADD CONSTRAINT k UNIQUE (a)', 'ALTER TABLE public.t ADD CONSTRAINT k PRIMARY KEY (a)'],
    ['colunas da constraint', 'ALTER TABLE public.t ADD CONSTRAINT k UNIQUE (a)', 'ALTER TABLE public.t ADD CONSTRAINT k UNIQUE (a, b)'],
  ])('%s', (_n, a, b) => expect(distingue(a, b)).toBe(true));
  it('coluna exige attnum > 0 (não casa coluna de sistema)', () => {
    expect(provaDe('ALTER TABLE public.t ADD COLUMN c text')).toMatch(/attnum > 0/);
  });
  it.each([
    ['CHECK', 'ALTER TABLE public.t ADD CONSTRAINT k CHECK (a > 0)'],
    ['ADD COLUMN com DEFAULT (linhas antigas)', 'ALTER TABLE public.t ADD COLUMN c integer NOT NULL DEFAULT 0'],
    ['NOT VALID', 'ALTER TABLE public.t ADD CONSTRAINT k FOREIGN KEY (a) REFERENCES public.o(id) NOT VALID'],
  ])('%s → NAO_PROVAVEL', (_n, sql) => expect(provavel(sql)).toBe(false));
});

describe('P0-5 GRANT/REVOKE', () => {
  it('ON TABLE a, b vira DUAS tabelas (antes: "public"."public")', () => {
    const p = provaDe('GRANT SELECT ON TABLE public.a, public.b TO anon;');
    expect(p).toMatch(/acl tabela public\.a anon SELECT=sim/);
    expect(p).toMatch(/acl tabela public\.b anon SELECT=sim/);
  });
  it.each([
    ['WITH GRANT OPTION', 'GRANT SELECT ON TABLE public.a TO anon WITH GRANT OPTION'],
    ['GRANT OPTION FOR', 'REVOKE GRANT OPTION FOR SELECT ON TABLE public.a FROM anon'],
    ['GRANTED BY', 'GRANT SELECT ON TABLE public.a TO anon GRANTED BY postgres'],
  ])('%s → NAO_PROVAVEL', (_n, sql) => expect(provavel(sql)).toBe(false));
  it('REVOKE ALL de tabela inclui MAINTAIN (PG17)', () => {
    expect(provaDe('REVOKE ALL ON TABLE public.a FROM anon;')).toMatch(/anon MAINTAIN=nao/);
  });
  it('papel inexistente é FALTA, não "=nao" vácuo', () => {
    expect(provaDe('REVOKE SELECT ON TABLE public.a FROM anon;')).toMatch(/NOT EXISTS \(SELECT 1 FROM pg_roles WHERE rolname = 'anon'\) THEN 'FALTA'/);
  });
});

describe('P0-6 DO nunca é prova', () => {
  it('DO com guarda → NAO_PROVAVEL (não há mais --dos)', () => {
    const p = planejar("DO $d$ BEGIN IF current_setting('x', true) = 'y' THEN PERFORM 1; END IF; END $d$;");
    expect(p.naoProvaveis.length).toBe(1);
  });
});

describe('P0-7 separador, normalização e comandos ignorados', () => {
  it('SET search_path de topo → NAO_PROVAVEL', () => {
    expect(provavel('SET search_path = app; CREATE TABLE t (id int);')).toBe(false);
  });
  it('identificador citado não colapsa espaço', () => {
    expect(distingue('CREATE TABLE public."a  b" (id int)', 'CREATE TABLE public."a b" (id int)')).toBe(true);
  });
  it("E'' com \\' não parte o comando", () => {
    expect(separarComandos("COMMENT ON TABLE t IS E'a\\'; DROP TABLE x; --'; SELECT 1")).toEqual(["COMMENT ON TABLE t IS E'a\\'; DROP TABLE x; --'", 'SELECT 1']);
  });
  it('comentário de linha termina em CR isolado (não engole o comando seguinte)', () => {
    expect(separarComandos('SELECT 1; -- nota\rUPDATE t SET a = 1;')).toEqual(['SELECT 1', 'UPDATE t SET a = 1']);
  });
  it('UNIQUE composta: coluna ausente não some da comparação (LEFT JOIN)', () => {
    expect(provaDe('ALTER TABLE public.t ADD CONSTRAINT k UNIQUE (a, b);')).toMatch(/LEFT JOIN pg_attribute/);
  });
  it('ADD COLUMN exige que o alvo seja TABELA (view homônima não satisfaz)', () => {
    expect(provaDe('ALTER TABLE public.t ADD COLUMN c text;')).toMatch(/relkind FROM pg_class c WHERE c\.oid = at\.attrelid\) = 'r'/);
  });
  it('comentário de bloco não fechado é MECÂNICA', () => {
    expect(() => separarComandos('SELECT 1; /* sem fim')).toThrow(/coment/);
  });
  it('string não fechada é MECÂNICA', () => {
    expect(() => separarComandos("SELECT 'sem fim")).toThrow(/string/);
  });
  it('COMMENT ON que tem algo além do literal → NAO_PROVAVEL (não engole o resto)', () => {
    expect(classificar("COMMENT ON TABLE t IS 'x' DROP TABLE y").tipo).toBe('nao_provavel');
  });
  it('nome com 3 partes → NAO_PROVAVEL', () => {
    expect(provavel('CREATE TABLE db.public.t (id int)')).toBe(false);
  });
});
