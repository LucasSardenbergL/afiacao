#!/usr/bin/env bash
# Prova PG17 das migrations 20261223190000 (dados do motor de compras) e 20261223190100 (bucket portal_screenshots).
#   bash db/test-seg-insumos-compras.sh > log 2>&1; echo $?          (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-seg-insumos-compras.sh
# Base: schema-snapshot + corpos vivos de produção (db/fixtures/seg-insumos-prod-antes.sql) → migrations.
# Ordem: ANTES (o furo existe em cada tabela) → migrations → suíte verde → reaplicação → uma sabotagem por
# policy de escrita, por policy de leitura nova e por função. Cada sabotagem exige vermelho SÓ no alvo dela.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}"
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
RODADA="$(mktemp -d /tmp/seg-insumos.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5497}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prova
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prova -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261223190000_seg_insumos_compras_so_master.sql"
MIG_ST="$REPO_ROOT/supabase/migrations/20261223190100_seg_portal_screenshots_so_master_grava.sql"
ANTES="$REPO_ROOT/db/fixtures/seg-insumos-prod-antes.sql"

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$RODADA/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
P -q --single-transaction -f "$RODADA/snap.sql" >/dev/null
P -q -f "$ANTES" >/dev/null

P -q <<'SQL' >/dev/null
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
SET session_replication_role = replica;
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-0000000000a1'),('00000000-0000-0000-0000-0000000000f1'),('00000000-0000-0000-0000-0000000000c1');
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-0000000000a1','master'),
  ('00000000-0000-0000-0000-0000000000f1','employee'),('00000000-0000-0000-0000-0000000000c1','customer');

-- O stub de auth.role() devolve sempre NULL, e `NOT (NULL OR false)` não barra ninguém: lê a claim, como em produção.
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role' $$;

-- Bucket: o snapshot não traz o schema storage. Policies copiadas de produção (2026-12-23).
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.objects(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text, name text);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
GRANT ALL ON storage.objects TO anon, authenticated, service_role;
CREATE POLICY portal_screenshots_select_staff ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='portal_screenshots' AND (has_role(auth.uid(),'master'::app_role) OR has_role(auth.uid(),'employee'::app_role)));
CREATE POLICY "Staff can upload portal_screenshots" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='portal_screenshots' AND (has_role(auth.uid(),'master'::app_role) OR has_role(auth.uid(),'employee'::app_role)));
CREATE POLICY "Staff can update portal_screenshots" ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id='portal_screenshots' AND (has_role(auth.uid(),'master'::app_role) OR has_role(auth.uid(),'employee'::app_role)))
  WITH CHECK (bucket_id='portal_screenshots' AND (has_role(auth.uid(),'master'::app_role) OR has_role(auth.uid(),'employee'::app_role)));
CREATE POLICY "Staff can delete portal_screenshots" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='portal_screenshots' AND (has_role(auth.uid(),'master'::app_role) OR has_role(auth.uid(),'employee'::app_role)));
INSERT INTO storage.objects(bucket_id,name) VALUES ('portal_screenshots','pedido_1.png');

-- As 18 tabelas, cada uma com UMA linha. Constraints e gatilhos saem: a prova é de RLS, e um CHECK recusando a
-- linha sintética daria um "negado" que não é da policy.
CREATE SCHEMA prova;
GRANT USAGE ON SCHEMA prova TO authenticated;
CREATE TABLE prova.alvo(t text PRIMARY KEY, col text);
INSERT INTO prova.alvo(t) SELECT unnest(ARRAY['empresa_configuracao_custos','fornecedor_cadeia_logistica','fornecedor_calendario_operacao',
 'fornecedor_condicao_pagamento_padrao','fornecedor_grupo_producao','fornecedor_habilitado_reposicao','fornecedor_promocao','familia_nao_comprada',
 'sku_embalagem_equivalencia','sku_estoque_atual','sku_fornecedor_externo','sku_grupo_producao','sku_leadtime_history','sku_parametros',
 'sku_preco_fornecedor_capturado','sku_status_omie','sku_substituicao','purchase_orders_tracking']);
DO $$
DECLARE a record; c record; cols text; vals text;
BEGIN
  FOR a IN SELECT t FROM prova.alvo LOOP
    FOR c IN SELECT conname FROM pg_constraint WHERE conrelid = ('public.'||a.t)::regclass AND contype <> 'n' LOOP
      EXECUTE format('ALTER TABLE public.%I DROP CONSTRAINT IF EXISTS %I CASCADE', a.t, c.conname);
    END LOOP;
    FOR c IN SELECT i.indexrelid::regclass::text ix FROM pg_index i WHERE i.indrelid = ('public.'||a.t)::regclass AND i.indisunique LOOP
      EXECUTE 'DROP INDEX '||c.ix;
    END LOOP;
    EXECUTE format('ALTER TABLE public.%I DISABLE TRIGGER USER', a.t);
    SELECT string_agg(quote_ident(attname), ','),
           string_agg(CASE WHEN ty.typtype='e' THEN (SELECT quote_literal(enumlabel) FROM pg_enum WHERE enumtypid=ty.oid ORDER BY enumsortorder LIMIT 1)
                           WHEN ty.typcategory='N' THEN '1' WHEN ty.typcategory='B' THEN 'true' WHEN ty.typcategory='D' THEN 'now()'
                           WHEN ty.typname='uuid' THEN 'gen_random_uuid()' WHEN ty.typname LIKE 'json%' THEN '''{}''' WHEN ty.typcategory='A' THEN '''{}''' ELSE '''OBEN''' END, ',')
      INTO cols, vals
      FROM pg_attribute at JOIN pg_type ty ON ty.oid=at.atttypid
     WHERE attrelid=('public.'||a.t)::regclass AND attnum>0 AND NOT attisdropped AND attnotnull AND attgenerated='';
    EXECUTE format('CREATE TABLE prova.%I AS SELECT %L::text AS cols, %L::text AS vals', 's_'||a.t, cols, vals);
    EXECUTE format('INSERT INTO public.%I(%s) OVERRIDING SYSTEM VALUE VALUES (%s)', a.t, cols, vals);
    UPDATE prova.alvo SET col=(SELECT column_name FROM information_schema.columns WHERE table_schema='public' AND table_name=a.t AND column_name='empresa') WHERE t=a.t;
  END LOOP;
END $$;

-- Executa um comando sob o papel e devolve linhas afetadas ou ERR:<sqlstate>. Sempre desfaz.
CREATE FUNCTION prova.como(p_uid text, p_role text, p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n bigint; e text;
BEGIN
  BEGIN
    PERFORM set_config('request.jwt.claims', CASE WHEN p_uid='' THEN json_build_object('role',p_role)::text ELSE json_build_object('sub',p_uid,'role',p_role)::text END, true);
    PERFORM set_config('role', p_role, true);
    EXECUTE p_sql;
    GET DIAGNOSTICS n = ROW_COUNT;
    RAISE EXCEPTION USING ERRCODE='ZZ999', MESSAGE=n::text;
  EXCEPTION WHEN SQLSTATE 'ZZ999' THEN e := SQLERRM;
    WHEN OTHERS THEN e := 'ERR:'||SQLSTATE;
  END;
  RETURN e;
END $f$;

CREATE FUNCTION prova.suite() RETURNS TABLE(caso text, veio text, quero text) LANGUAGE plpgsql AS $f$
DECLARE a record; s record; u text; m constant text:='00000000-0000-0000-0000-0000000000a1'; f constant text:='00000000-0000-0000-0000-0000000000f1';
  c constant text:='00000000-0000-0000-0000-0000000000c1'; ins text; upd text; del text; sel text;
BEGIN
  FOR a IN SELECT 'public.'||quote_ident(t) q, t, col FROM prova.alvo ORDER BY t LOOP
    EXECUTE format('SELECT cols, vals FROM prova.%I','s_'||a.t) INTO s;
    ins := format('INSERT INTO %s(%s) OVERRIDING SYSTEM VALUE VALUES (%s)', a.q, s.cols, s.vals);
    upd := format('UPDATE %s SET %I=%I', a.q, a.col, a.col); del := 'DELETE FROM '||a.q; sel := 'SELECT 1 FROM '||a.q;
    IF a.t <> 'sku_parametros' THEN
      RETURN QUERY SELECT a.t||' INSERT employee', prova.como(f,'authenticated',ins), 'ERR:42501'::text;
      RETURN QUERY SELECT a.t||' INSERT master',   prova.como(m,'authenticated',ins), '1'::text;
      RETURN QUERY SELECT a.t||' DELETE employee', prova.como(f,'authenticated',del), '0'::text;
      RETURN QUERY SELECT a.t||' DELETE master',   prova.como(m,'authenticated',del), '1'::text;
    END IF;
    RETURN QUERY SELECT a.t||' UPDATE employee', prova.como(f,'authenticated',upd), '0'::text;
    RETURN QUERY SELECT a.t||' UPDATE master',   prova.como(m,'authenticated',upd), '1'::text;
    RETURN QUERY SELECT a.t||' SELECT employee', prova.como(f,'authenticated',sel), '1'::text;
    RETURN QUERY SELECT a.t||' SELECT customer', prova.como(c,'authenticated',sel), '0'::text;
    RETURN QUERY SELECT a.t||' UPDATE service_role', prova.como('','service_role',upd), '1'::text;
  END LOOP;
  FOR a IN SELECT * FROM (VALUES
    ('consolidar_demanda_sku','SELECT public.consolidar_demanda_sku(''OBEN'',''x'',''y'')','ERR:ZR003'),
    ('converter_sugestao_em_campanha_flat','SELECT public.converter_sugestao_em_campanha_flat(1::bigint,1::numeric,1::numeric,''GL'',''2099-01-01''::date,'''',''r'',''c'',''o'')','ERR:22023'),
    ('promover_candidato_primeira_compra','SELECT public.promover_candidato_primeira_compra(''OBEN'',1::bigint)','1'),
    ('reposicao_sincronizar_embalagem_wp','SELECT public.reposicao_sincronizar_embalagem_wp(''oben'')','1')) v(fn,cmd,passa) LOOP
    RETURN QUERY SELECT a.fn||' employee', prova.como(f,'authenticated',a.cmd), 'ERR:42501'::text;
    u := prova.como(m,'authenticated',a.cmd);
    -- controle: o master passa do gate (o que vier depois é validação do corpo)
    RETURN QUERY SELECT a.fn||' master', u, a.passa;
  END LOOP;
  RETURN QUERY SELECT 'consolidar_demanda_sku service_role'::text, prova.como('','service_role','SELECT public.consolidar_demanda_sku(''OBEN'',''x'',''y'')'), 'ERR:ZR003'::text;
  RETURN QUERY SELECT 'reposicao_sincronizar_embalagem_wp cron'::text, prova.como('','postgres','SELECT public.reposicao_sincronizar_embalagem_wp(''oben'')'), '1'::text;
  ins := 'INSERT INTO storage.objects(bucket_id,name) VALUES (''portal_screenshots'',''x.png'')'; upd := 'UPDATE storage.objects SET name=name'; del := 'DELETE FROM storage.objects';
  RETURN QUERY SELECT 'bucket INSERT employee'::text, prova.como(f,'authenticated',ins), 'ERR:42501'::text;
  RETURN QUERY SELECT 'bucket UPDATE employee'::text, prova.como(f,'authenticated',upd), '0'::text;
  RETURN QUERY SELECT 'bucket DELETE employee'::text, prova.como(f,'authenticated',del), '0'::text;
  RETURN QUERY SELECT 'bucket SELECT employee'::text, prova.como(f,'authenticated','SELECT 1 FROM storage.objects'), '1'::text;
  RETURN QUERY SELECT 'bucket INSERT master'::text, prova.como(m,'authenticated',ins), '1'::text;
  RETURN QUERY SELECT 'bucket UPDATE master'::text, prova.como(m,'authenticated',upd), '1'::text;
  RETURN QUERY SELECT 'bucket DELETE master'::text, prova.como(m,'authenticated',del), '1'::text;
  RETURN QUERY SELECT 'bucket outro bucket master'::text, prova.como(m,'authenticated','INSERT INTO storage.objects(bucket_id,name) VALUES (''outro'',''x'')'), 'ERR:42501'::text;
  RETURN QUERY SELECT 'bucket INSERT service_role'::text, prova.como('','service_role',ins), '1'::text;
END $f$;
SQL

aplica() { P -q --single-transaction -f "$MIG" -f "$MIG_ST" >/dev/null 2>"$RODADA/mig.err" || { cat "$RODADA/mig.err"; return 1; }; }
verm() { P -qAt -c "SELECT caso FROM prova.suite() WHERE veio IS DISTINCT FROM quero ORDER BY 1"; }
total="$(P -qAt -c "SELECT count(*) FROM prova.suite()")"

echo "── ANTES: o furo existe em cada negação, e só nelas"
# -1: o DELETE de sku_fornecedor_externo já era só de master
antes="$(verm)"; n_antes="$(printf '%s\n' "$antes" | grep -c .)"
fora="$(printf '%s\n' "$antes" | grep -v ' employee$' || true)"
esperado="$(P -qAt -c "SELECT count(*) - 1 FROM prova.suite() WHERE caso ~ '(INSERT|UPDATE|DELETE) employee$' OR (caso ~ ' employee$' AND caso ~ '^(consol|conv|promo|repos)')")"
if [ -n "$fora" ] || [ "$n_antes" != "$esperado" ]; then
  echo "  XX  ANTES: $n_antes furos, esperado $esperado; fora do padrão: [$fora]"; P -qAt -c "SELECT * FROM prova.suite() WHERE veio IS DISTINCT FROM quero" | grep -v ' employee|' ; exit 1; fi
echo "  OK  $n_antes negações abertas antes, de $total casos"

echo "── DEPOIS"; aplica; v="$(verm)"
[ -z "$v" ] || { echo "  XX  vermelhos:"; P -qAt -c "SELECT * FROM prova.suite() WHERE veio IS DISTINCT FROM quero"; exit 1; }
echo "  OK  $total/$total"
aplica; [ -z "$(verm)" ] || { echo "  XX  reaplicação avermelhou"; exit 1; }; echo "  OK  reaplicação idempotente"

# Troca de SKU executada até o fim pelo master, nos dois ramos (INSERT e ON CONFLICT). O gate de cima para na validação.
# Dois fusos de sessão: em qualquer hora do dia, ao menos um tem CURRENT_DATE diferente da data de São Paulo.
troca() {
  P -qAt <<'SQL'
BEGIN;
SET LOCAL session_replication_role = replica;
CREATE UNIQUE INDEX prova_subst ON public.sku_substituicao(empresa, sku_codigo_antigo, status);
INSERT INTO public.sku_parametros(empresa, sku_codigo_omie, ativo, tipo_reposicao) VALUES ('OBEN',101,true,'automatica'),('OBEN',102,true,'automatica');
SELECT set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000a1","role":"authenticated"}',true) \g /dev/null
CREATE TEMP TABLE r(d date) ON COMMIT DROP;
SET LOCAL TimeZone='Pacific/Kiritimati'; SELECT public.consolidar_demanda_sku('OBEN','101','102') \g /dev/null
INSERT INTO r SELECT data_substituicao FROM public.sku_substituicao WHERE sku_codigo_antigo='101';
SET LOCAL TimeZone='Pacific/Midway'; SELECT public.consolidar_demanda_sku('OBEN','101','102') \g /dev/null
INSERT INTO r SELECT data_substituicao FROM public.sku_substituicao WHERE sku_codigo_antigo='101';
SELECT count(*) || '/' || count(*) FILTER (WHERE d = (now() AT TIME ZONE 'America/Sao_Paulo')::date) || '/' ||
  (SELECT tipo_reposicao FROM public.sku_parametros WHERE sku_codigo_omie=101) FROM r;
ROLLBACK;
SQL
}
t="$(troca)"; [ "$t" = "2/2/descontinuado" ] || { echo "  XX  troca de SKU: [$t]"; exit 1; }
P -q -c "$(P -qAt -c "SELECT replace(pg_get_functiondef('public.consolidar_demanda_sku(text,text,text)'::regprocedure), '(now() AT TIME ZONE ''America/Sao_Paulo'')::date', 'CURRENT_DATE')")" >/dev/null
t="$(troca)"; [ "$t" != "2/2/descontinuado" ] || { echo "  XX  CURRENT_DATE de volta e a troca seguiu verde"; exit 1; }
P -q -f "$ANTES" >/dev/null; aplica; echo "  OK  troca de SKU executa e grava a data de São Paulo (e avermelha com CURRENT_DATE: $t)"

echo "── FALSIFICAÇÃO: uma camada por vez; o vermelho tem de ser só o alvo"
STAFF="(public.has_role(auth.uid(),'master'::public.app_role) OR public.has_role(auth.uid(),'employee'::public.app_role))"
SAB_OK=0; SAB_N=0
sabota() { # nome, regex dos vermelhos esperados (TODOS têm de casar, e ao menos 1), sql
  local v fora; SAB_N=$((SAB_N+1)); P -q -c "$3" >/dev/null 2>&1 || { echo "  XX  $1: a sabotagem não aplicou"; exit 1; }
  v="$(verm)"; fora="$(printf '%s\n' "$v" | grep -vE "$2" || true)"
  aplica || { echo "  XX  $1: a migration não restaurou"; exit 1; }
  if [ -n "$v" ] && [ -z "$fora" ]; then SAB_OK=$((SAB_OK+1)); else echo "  XX  $1: vermelhos=[$v] fora=[$fora]"; fi
}
while IFS='|' read -r esq tab pol cmd; do
  quem="$STAFF"; if [ "$esq" = storage ]; then quem="(bucket_id='portal_screenshots' AND $STAFF)"; fi
  case "$cmd" in
    INSERT) corpo="WITH CHECK ($quem)"; alvo="INSERT" ;;
    DELETE) corpo="USING ($quem)"; alvo="DELETE" ;;
    UPDATE) corpo="USING ($quem) WITH CHECK ($quem)"; alvo="UPDATE" ;;
    *)      corpo="USING ($quem) WITH CHECK ($quem)"; alvo="(INSERT|UPDATE|DELETE)" ;;
  esac
  rot="$tab"; if [ "$esq" = storage ]; then rot=bucket; fi
  # DELETE de sku_fornecedor_externo já era de master e este lote não a toca
  if [ "$tab/$cmd" = "sku_fornecedor_externo/DELETE" ]; then continue; fi
  sabota "$tab $cmd volta a staff" "^$rot $alvo employee\$" "ALTER POLICY \"$pol\" ON $esq.$tab $corpo"
done < <(P -qAt -c "SELECT p.schemaname, p.tablename, p.policyname, p.cmd FROM pg_policies p WHERE p.cmd<>'SELECT' AND NOT 'service_role'=ANY(p.roles) AND ((p.schemaname='public' AND p.tablename IN (SELECT t FROM prova.alvo)) OR p.schemaname='storage') ORDER BY 1,2,4")
for t in sku_leadtime_history purchase_orders_tracking; do
  sabota "$t sem a leitura de staff" "^$t SELECT employee\$" "DROP POLICY staff_${t}_select ON public.$t"
done
for f in consolidar_demanda_sku converter_sugestao_em_campanha_flat promover_candidato_primeira_compra reposicao_sincronizar_embalagem_wp; do
  sabota "gate antigo em $f" "^$f employee\$" "$(awk -v a="FUNCTION public.$f(" 'index($0,a){f=1} f{print} f&&/\$function\$;/{exit}' "$ANTES")"
done
echo "── PRE: corpo desconhecido aborta"
P -q -c "CREATE OR REPLACE FUNCTION public.promover_candidato_primeira_compra(p_empresa text, p_sku bigint) RETURNS $(P -qAt -c "SELECT pg_get_function_result('public.promover_candidato_primeira_compra(text,bigint)'::regprocedure)") LANGUAGE plpgsql SECURITY DEFINER AS \$x\$ BEGIN RAISE EXCEPTION 'outro'; END \$x\$" >/dev/null
SAB_N=$((SAB_N+1)); if aplica >"$RODADA/pre.txt" 2>&1; then echo "  XX  PRE aceitou corpo desconhecido"
elif grep -q 'PRE FALHOU' "$RODADA/pre.txt"; then SAB_OK=$((SAB_OK+1)); else echo "  XX  abortou por outro motivo"; cat "$RODADA/pre.txt"; fi

echo "RESULTADO CASOS=$total ANTES_ABERTOS=$n_antes SABOTAGENS=$SAB_OK/$SAB_N LOCALE=$LOCALE_TESTE"
[ "$SAB_OK" = "$SAB_N" ] && echo SEG_INSUMOS_OK
