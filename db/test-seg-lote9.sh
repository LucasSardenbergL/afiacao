#!/usr/bin/env bash
# Prova PG17 da migration 20261223230000_seg_scanner_lote9.sql (scanner Lovable, lote 9).
#   bash db/test-seg-lote9.sh > log 2>&1; echo $?          (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5497 bash db/test-seg-lote9.sh
# ANTES (o furo existe) → migration 2x → DEPOIS com controles → sabotagens, uma camada por vez.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}"
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
RODADA="$(mktemp -d /tmp/seg-lote9.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5496}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prova
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prova -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261223230000_seg_scanner_lote9.sql"

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$RODADA/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
P -q --single-transaction -f "$RODADA/snap.sql" >/dev/null

M=00000000-0000-0000-0000-0000000000a1   # master
F=00000000-0000-0000-0000-0000000000f1   # employee
G=00000000-0000-0000-0000-0000000000f2   # employee, colega
C=00000000-0000-0000-0000-0000000000c1   # cliente que ataca
V=00000000-0000-0000-0000-0000000000c2   # cliente vítima
D=00000000-0000-0000-0000-0000000000d1   # desligado: sem papel, is_employee=false
R=00000000-0000-0000-0000-0000000000d2   # papel retirado à mão: sem papel, is_employee=true
P -q <<SQL
-- O snapshot vem sem os GRANTs de tabela do Supabase: sem isto todo 42501 seria do harness
-- (os asserts ANTES existem para pegar exatamente esse engano).
GRANT USAGE ON SCHEMA public, private, auth TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
-- ACL viva em 2026-12-23
GRANT EXECUTE ON FUNCTION public.set_config(text, text, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public._tint_preflight() TO PUBLIC, anon, authenticated;
-- Posterior ao snapshot; só o que a migration lê. RLS fechada, como em produção (só master lê).
CREATE TABLE IF NOT EXISTS public.funcionario_desligamentos (user_id uuid NOT NULL);
ALTER TABLE public.funcionario_desligamentos ENABLE ROW LEVEL SECURITY;
ALTER ROLE service_role BYPASSRLS;
SET session_replication_role = replica;
INSERT INTO auth.users(id) VALUES ('$M'),('$F'),('$G'),('$C'),('$V'),('$D'),('$R');
INSERT INTO public.user_roles(user_id, role) VALUES ('$M','master'),('$F','employee'),('$G','employee'),('$C','customer'),('$V','customer');
INSERT INTO public.profiles(user_id, name, is_employee) VALUES
  ('$M','Master',true),('$F','Func',true),('$C','Cliente',false),('$D','Desligado',false),('$R','Sem papel',true);
INSERT INTO public.funcionario_desligamentos(user_id) VALUES ('$D');
SQL

# como <uid> <role> <sql> → última linha da saída, ou ERR:<sqlstate>. Sempre desfaz.
como() {
  local saida
  if saida="$(P -qAt -v VERBOSITY=sqlstate 2>&1 <<SQL
BEGIN;
SELECT pg_catalog.set_config('request.jwt.claims', CASE WHEN '$1' = '' THEN '' ELSE '{"sub":"$1"}' END, true) \g /dev/null
SET LOCAL session_replication_role = replica;
SET LOCAL ROLE $2;
$3;
ROLLBACK;
SQL
)"; then printf '%s\n' "$saida" | tail -1
  else printf '%s\n' "$saida" | grep -oE '(ERROR|ERRO):  [0-9A-Z]{5}' | head -1 | sed -E 's/^[A-Z]+:  /ERR:/'; fi
}
PASS=0; FAIL=0; MUDO=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); [ "$MUDO" = 1 ] || echo "  OK  $1 (=$2)"
       else FAIL=$((FAIL+1)); [ "$MUDO" = 1 ] || echo "  XX  $1 — esperado [$3], veio [$2]"; fi; }

TABELAS="call_log farmer_calls farmer_mixgap_feedback farmer_copilot_sessions farmer_recommendations farmer_bundle_recommendations route_visits"
SO_INSERT="route_queue_snapshot carteira_coverage farmer_client_scores"   # sem policy própria de UPDATE/DELETE nas três
# A coluna que diz "é meu" e a que aponta o cliente, por tabela.
dono() { case "$1" in farmer_mixgap_feedback) echo seller_user_id ;; route_visits) echo visited_by ;; carteira_coverage) echo covered_user_id ;; *) echo farmer_id ;; esac; }
# Uma linha por tabela e por dono, preenchendo sozinho todo NOT NULL sem default: o que se prova é a
# policy, e um 23502 no lugar do 42501 seria outro motivo para a mesma recusa.
P -q <<'SQL'
CREATE FUNCTION public.t_insert(t text, coluna_dono text, dono uuid, cliente uuid) RETURNS text LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE cols text := ''; vals text := ''; a record; v text;
BEGIN
  FOR a IN SELECT at.attname, at.atttypid, at.atttypid::regtype::text AS tipo, at.attnotnull, at.atthasdef,
                  ty.typtype, ty.typcategory, at.attgenerated
             FROM pg_attribute at JOIN pg_type ty ON ty.oid = at.atttypid
            WHERE at.attrelid = ('public.' || t)::regclass AND at.attnum > 0 AND NOT at.attisdropped LOOP
    CONTINUE WHEN a.attgenerated <> '';
    IF a.attname = coluna_dono THEN v := quote_literal(dono);
    ELSIF a.attname = 'customer_user_id' THEN v := quote_literal(cliente);
    ELSIF a.attnotnull AND NOT a.atthasdef THEN
      v := CASE WHEN a.typtype = 'e' THEN quote_literal((SELECT enumlabel FROM pg_enum WHERE enumtypid = a.atttypid ORDER BY enumsortorder LIMIT 1))
                WHEN a.tipo = 'uuid' THEN quote_literal(cliente)
                WHEN a.tipo = 'jsonb' THEN '''{}''' WHEN a.tipo = 'boolean' THEN 'false'
                WHEN a.typcategory = 'D' THEN 'now()' WHEN a.typcategory = 'N' THEN '1'
                WHEN a.typcategory = 'A' THEN '''{}''' ELSE quote_literal(gen_random_uuid()) END;
    ELSE CONTINUE; END IF;
    cols := cols || ',' || quote_ident(a.attname); vals := vals || ',' || v;
  END LOOP;
  RETURN format('INSERT INTO public.%I(%s) VALUES (%s)', t, substr(cols, 2), substr(vals, 2));
END $$;
-- CHECKs de vocabulário não são objeto desta prova.
DO $$ DECLARE c record; BEGIN
  FOR c IN SELECT conrelid::regclass t, conname FROM pg_constraint WHERE contype = 'c' AND conrelid IN
    ('public.call_log'::regclass,'public.farmer_calls'::regclass,'public.farmer_mixgap_feedback'::regclass,'public.farmer_copilot_sessions'::regclass,
     'public.farmer_recommendations'::regclass,'public.farmer_bundle_recommendations'::regclass,'public.route_visits'::regclass,
     'public.route_queue_snapshot'::regclass,'public.carteira_coverage'::regclass,'public.farmer_client_scores'::regclass,
     'public.kb_documents'::regclass,'public.kb_competitors'::regclass,'public.kb_competitor_products'::regclass) LOOP
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', c.t, c.conname);
  END LOOP; END $$;
SQL
ins() { P -qAt -c "SELECT public.t_insert('$1','$2','$3','$V')"; }
for t in $TABELAS; do  # uma linha do cliente C e uma do funcionário F, já gravadas
  P -q -c "SET session_replication_role = replica" -c "$(ins "$t" "$(dono "$t")" $C)" -c "$(ins "$t" "$(dono "$t")" $F)"
done
for t in kb_documents kb_competitors kb_competitor_products; do
  P -q -c "SET session_replication_role = replica" -c "$(ins "$t" created_by $G)" -c "$(ins "$t" created_by $F)" -c "$(ins "$t" created_by $D)"
done
conta() { echo "WITH x AS ($1 RETURNING 1) SELECT count(*) FROM x"; }
grava() { como "$1" authenticated "$2; SELECT 'gravou'"; }

# Pega tabela ESQUECIDA: toda escrita permissiva que aceita "a linha é minha" e não está na restritiva de
# equipe tem de constar aqui, com motivo. (A 1a versão desta migration deixou route_queue_snapshot de fora.)
#   do cliente: addresses..webauthn_credentials · só master ou permissão dada pelo master: fin_period_overrides,
#   gov_iniciativas, tarefa_templates, tarefas, tarefa_* (atribuída pelo master), venda_excecao_credito ·
#   exige linha que só a equipe cria: standard_processes · carteira visível: visitas_agendadas ·
#   customer_visit_scores e gamification_scores: já fechadas na PROD (2026-12-23), o snapshot é anterior ·
#   item do próprio autor: melhoria_* · equipe na expressão: kb_*
SOBRAS="WITH p AS (
  SELECT c.oid, c.relname, regexp_replace(regexp_replace(coalesce(pg_get_expr(p.polwithcheck,p.polrelid), pg_get_expr(p.polqual,p.polrelid)), '\s+', ' ', 'g'),
         '(user_roles|ur|fin_permissoes|cr|commercial_roles)\.user_id = (\( ?SELECT )?auth\.uid\(\)', '', 'g') e
    FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
   WHERE c.relnamespace = 'public'::regnamespace AND p.polpermissive AND p.polcmd IN ('a','w','d','*')
     AND (p.polroles = '{0}' OR 'authenticated'::regrole::oid = ANY (p.polroles)))
SELECT coalesce(string_agg(relname, ' ' ORDER BY relname COLLATE \"C\"), 'nenhuma') FROM (SELECT DISTINCT relname FROM p
 WHERE e ~ '(= \( ?SELECT auth\.uid\(\)|= auth\.uid\(\)|auth\.uid\(\) = )' AND e !~ '''employee'''
   AND NOT EXISTS (SELECT 1 FROM pg_policy r WHERE r.polrelid = p.oid AND r.polname = 'so_equipe_insere')) s"

PERMITIDAS="addresses customer_visit_scores dashboard_visits fin_period_overrides gamification_scores gov_iniciativas melhoria_mensagens order_reviews orders profiles push_subscriptions recurring_schedules referrals standard_processes tarefa_eventos tarefa_satisfacao_candidatos tarefa_templates tarefas telemetria_probes tool_events training_completions user_tools venda_excecao_credito visitas_agendadas webauthn_credentials"
NOME="UPDATE public.profiles SET name='Novo' WHERE user_id="
suite() {
  local t d
  for t in $TABELAS; do d="$(dono "$t")"
    eq "$t: cliente INSERT → 42501"          "$(grava $C "$(ins "$t" "$d" $C)")" ERR:42501
    eq "$t: cliente UPDATE → 0"              "$(como $C authenticated "$(conta "UPDATE public.$t SET $d=$d WHERE $d='$C'")")" 0
    eq "$t: cliente DELETE → 0"              "$(como $C authenticated "$(conta "DELETE FROM public.$t WHERE $d='$C'")")" 0
    eq "$t: funcionário INSERT"              "$(grava $F "$(ins "$t" "$d" $F)")" gravou
    eq "$t: funcionário UPDATE"              "$(como $F authenticated "$(conta "UPDATE public.$t SET $d=$d WHERE $d='$F'")")" 1
    eq "$t: funcionário em nome de outro → 42501" "$(grava $F "$(ins "$t" "$d" $G)")" ERR:42501
    eq "$t: master INSERT"                   "$(grava $M "$(ins "$t" "$d" $M)")" gravou
    eq "$t: service_role INSERT"             "$(como '' service_role "$(ins "$t" "$d" $F); SELECT 'gravou'")" gravou
  done
  for t in $SO_INSERT; do d="$(dono "$t")"
    eq "$t: cliente INSERT → 42501"          "$(grava $C "$(ins "$t" "$d" $C)")" ERR:42501
    eq "$t: funcionário INSERT"              "$(grava $F "$(ins "$t" "$d" $F)")" gravou
    eq "$t: funcionário em nome de outro → 42501" "$(grava $F "$(ins "$t" "$d" $G)")" ERR:42501
    eq "$t: master INSERT"                   "$(grava $M "$(ins "$t" "$d" $M)")" gravou
  done
  eq "nenhuma tabela esquecida"              "$(P -qAt -c "$SOBRAS")" "$PERMITIDAS"
  for t in kb_documents kb_competitors kb_competitor_products; do
    eq "$t: em nome do colega → 42501"       "$(grava $F "$(ins "$t" created_by $G)")" ERR:42501
    eq "$t: em nome próprio"                 "$(grava $F "$(ins "$t" created_by $F)")" gravou
    eq "$t: cliente → 42501"                 "$(grava $C "$(ins "$t" created_by $C)")" ERR:42501
    eq "$t: master em nome próprio"          "$(grava $M "$(ins "$t" created_by $M)")" gravou
    eq "$t: funcionário altera o seu"        "$(como $F authenticated "$(conta "UPDATE public.$t SET created_by=created_by WHERE created_by='$F'")")" 1
    eq "$t: funcionário altera o do colega → 0" "$(como $F authenticated "$(conta "UPDATE public.$t SET created_by=created_by WHERE created_by='$G'")")" 0
    eq "$t: passar o seu ao colega → 42501"  "$(como $F authenticated "$(conta "UPDATE public.$t SET created_by='$G' WHERE created_by='$F'")")" ERR:42501
    eq "$t: desligado altera o antigo → 0"   "$(como $D authenticated "$(conta "UPDATE public.$t SET created_by=created_by WHERE created_by='$D'")")" 0
    eq "$t: master altera qualquer um"       "$(como $M authenticated "$(conta "UPDATE public.$t SET created_by=created_by WHERE created_by='$G'")")" 1
  done
  eq "perfil: cliente edita o próprio"         "$(como $C authenticated "$(conta "$NOME'$C'")")" 1
  eq "perfil: cliente no alheio → 0"           "$(como $C authenticated "$(conta "$NOME'$D'")")" 0
  eq "perfil: desligado → 42501"               "$(como $D authenticated "$(conta "$NOME'$D'")")" ERR:42501
  eq "perfil: sem papel, vira cliente → 42501" "$(como $R authenticated "$(conta "UPDATE public.profiles SET name='x', is_employee=false WHERE user_id='$R'")")" ERR:42501
  eq "perfil: funcionário vira cliente → 42501" "$(como $F authenticated "$(conta "UPDATE public.profiles SET is_employee=false WHERE user_id='$F'")")" ERR:42501
  eq "perfil: master edita qualquer um"        "$(como $M authenticated "$(conta "$NOME'$C'")")" 1
  eq "set_config: funcionário → 42501"         "$(como $F authenticated "SELECT public.set_config('fin.bypass_lock','true',false)")" ERR:42501
  eq "set_config: cliente → 42501"             "$(como $C authenticated "SELECT public.set_config('fin.bypass_lock','true',false)")" ERR:42501
  eq "set_config: service_role segue"          "$(como '' service_role "SELECT public.set_config('fin.origem','sync',true)")" sync
  eq "_tint_preflight: cliente → 42501"        "$(como $C authenticated "SELECT public._tint_preflight()")" ERR:42501
  eq "_tint_preflight: anon → 42501"           "$(como '' anon "SELECT public._tint_preflight()")" ERR:42501
}
aplica() { P -q --single-transaction -f "$MIG" >/dev/null 2>"$RODADA/mig.err" || { cat "$RODADA/mig.err"; return 1; }; }

echo "── ANTES: o furo existe"
for t in $TABELAS $SO_INSERT; do eq "ANTES $t: cliente grava" "$(grava $C "$(ins "$t" "$(dono "$t")" $C)")" gravou; done
for t in kb_documents kb_competitors kb_competitor_products; do eq "ANTES $t: em nome do colega" "$(grava $F "$(ins "$t" created_by $G)")" gravou; done
eq "ANTES desligado muda o nome"        "$(como $D authenticated "$(conta "$NOME'$D'")")" 1
eq "ANTES funcionário vira cliente"     "$(como $F authenticated "$(conta "UPDATE public.profiles SET is_employee=false WHERE user_id='$F'")")" 1
eq "ANTES cliente liga o bypass"        "$(como $C authenticated "SELECT public.set_config('fin.bypass_lock','true',true)")" true
[ "$FAIL" = 0 ] || { echo "FURO NAO REPRODUZIDO"; exit 1; }

echo "── DEPOIS (aplicada 2x)"
aplica; aplica
suite
echo "ASSERTS: $PASS ok, $FAIL falha(s)"
[ "$FAIL" = 0 ] || exit 1

echo "── SABOTAGENS (cada uma tem de reprovar; o controle verde é na mesma invocação)"
SAB_OK=0; SAB_RUIM=0
sabota() { # <nome> <sql>
  P -q -c "$2" >/dev/null
  PASS=0; FAIL=0; MUDO=1; suite; MUDO=0
  if [ "$FAIL" -gt 0 ]; then SAB_OK=$((SAB_OK+1)); echo "  OK  [$1] reprovou ($FAIL)"; else SAB_RUIM=$((SAB_RUIM+1)); echo "  XX  [$1] PASSOU"; fi
  aplica
}
sabota "fila de rota esquecida"  "DROP POLICY so_equipe_insere ON public.route_queue_snapshot"
sabota "insert do call_log"      "DROP POLICY so_equipe_insere ON public.call_log"
sabota "update do farmer_calls"  "DROP POLICY so_equipe_altera ON public.farmer_calls"
sabota "delete do route_visits"  "DROP POLICY so_equipe_apaga ON public.route_visits"
sabota "restritiva só p/ master" "ALTER POLICY so_equipe_insere ON public.call_log WITH CHECK (public.has_role(auth.uid(),'master'))"
sabota "autor livre no insert"   "ALTER POLICY kb_documents_insert_staff ON public.kb_documents WITH CHECK (public.has_role(auth.uid(),'employee') OR public.has_role(auth.uid(),'master'))"
sabota "autor livre no update"   "ALTER POLICY kb_competitors_update_staff ON public.kb_competitors USING (public.has_role(auth.uid(),'employee') OR public.has_role(auth.uid(),'master')) WITH CHECK (true)"
sabota "perfil sem o helper"     "ALTER POLICY \"Users can update own profile\" ON public.profiles WITH CHECK (auth.uid() = user_id AND is_employee = false)"
sabota "helper sem desligado"    "CREATE OR REPLACE FUNCTION private.perfil_proprio_editavel() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS \$f\$ SELECT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id=auth.uid() AND p.is_employee=false) \$f\$"
sabota "helper sem a linha antiga" "CREATE OR REPLACE FUNCTION private.perfil_proprio_editavel() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS \$f\$ SELECT NOT EXISTS (SELECT 1 FROM public.funcionario_desligamentos d WHERE d.user_id=auth.uid()) AND NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.user_id=auth.uid() AND r.role IN ('employee','master')) \$f\$"
sabota "helper sempre falso"     "CREATE OR REPLACE FUNCTION private.perfil_proprio_editavel() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS \$f\$ SELECT false \$f\$"
sabota "set_config aberto"       "GRANT EXECUTE ON FUNCTION public.set_config(text,text,boolean) TO authenticated"
sabota "set_config sem service"  "REVOKE EXECUTE ON FUNCTION public.set_config(text,text,boolean) FROM service_role"
sabota "preflight aberto"        "GRANT EXECUTE ON FUNCTION public._tint_preflight() TO PUBLIC"
PASS=0; FAIL=0; MUDO=1; suite; MUDO=0
eq "controle final volta ao verde" "$FAIL" 0
echo "SABOTAGENS: $SAB_OK reprovaram, $SAB_RUIM passaram"
[ "$SAB_RUIM" = 0 ] && [ "$FAIL" = 0 ] || exit 1
echo "FIM_OK seg-lote9 ($LOCALE_TESTE)"
