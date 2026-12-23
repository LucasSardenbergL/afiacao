#!/usr/bin/env bash
# Prova PG17 da migration 20261222233000_seg_scanner_lote8.sql (scanner Lovable, lote 8).
#   bash db/test-seg-lote8.sh > log 2>&1; echo $?          (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-seg-lote8.sh
# Base: schema-snapshot + corpos vivos de produção (db/fixtures/seg-lote8-prod-antes.sql) → migration.
# Cada negação casa a SQLSTATE 42501 (ou zero linha sob RLS) e tem o CONTROLE do papel que deve passar.
# Ordem: ANTES (o furo existe) → migration → suíte verde → reaplicação → uma sabotagem por camada.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}"
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
RODADA="$(mktemp -d /tmp/seg-lote8.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5498}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prova
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prova -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261222233000_seg_scanner_lote8.sql"
MIG_DH="$REPO_ROOT/supabase/migrations/20261222233100_seg_data_health_basis_so_diagnostico.sql"

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$RODADA/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
P -q --single-transaction -f "$RODADA/snap.sql" >/dev/null
P -q -f "$REPO_ROOT/db/fixtures/seg-lote8-prod-antes.sql" >/dev/null

M=00000000-0000-0000-0000-0000000000a1; F=00000000-0000-0000-0000-0000000000f1
H=00000000-0000-0000-0000-0000000000b1; C=00000000-0000-0000-0000-0000000000c1
P -q <<SQL
-- O snapshot vem sem os GRANTs de tabela do Supabase: sem isto todo 42501 seria do harness, não da migration
-- (os asserts ANTES existem para pegar exatamente esse engano).
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
SET session_replication_role = replica;
ALTER ROLE service_role BYPASSRLS;
INSERT INTO auth.users(id) VALUES ('$M'),('$F'),('$H'),('$C');
INSERT INTO public.user_roles(user_id, role) VALUES ('$M','master'),('$F','employee'),('$H','employee'),('$C','customer');
INSERT INTO public.commercial_roles(user_id, commercial_role) VALUES ('$F','farmer'),('$H','hunter');
INSERT INTO public.profiles(user_id, name, document) VALUES ('$C','Cliente Teste','11222333000181');
INSERT INTO public.pedido_compra_sugerido(id, empresa, status) VALUES (1,'OBEN','pendente_aprovacao'),(2,'OBEN','pendente_aprovacao');
INSERT INTO public.pedidos_programados_config(account) VALUES ('oben');
INSERT INTO public.sales_orders(id, customer_user_id, created_by, status, account, items, subtotal, total, created_at, order_date_kpi)
  VALUES (gen_random_uuid(),'$C','$M','faturado','oben','[]',10,10, now() - interval '10 days', current_date - 10);
SQL

# como <uid> <role> <sql> → última linha da saída, ou ERR:<sqlstate>. Sempre desfaz.
como() {
  local saida
  if saida="$(P -qAt -v VERBOSITY=sqlstate 2>&1 <<SQL
BEGIN;
SELECT set_config('request.jwt.claims', CASE WHEN '$1' = '' THEN '' ELSE '{"sub":"$1"}' END, true) \g /dev/null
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

UPD="WITH x AS (UPDATE public.pedido_compra_sugerido SET status='aprovado_aguardando_disparo' WHERE id=1 RETURNING 1) SELECT count(*) FROM x"
DEL="WITH x AS (DELETE FROM public.pedido_compra_sugerido WHERE id=2 RETURNING 1) SELECT count(*) FROM x"
INS="WITH x AS (INSERT INTO public.pedido_compra_sugerido(id,empresa) VALUES (99,'OBEN') RETURNING 1) SELECT count(*) FROM x"
PPU="WITH x AS (UPDATE public.pedidos_programados_config SET updated_at=now() RETURNING 1) SELECT count(*) FROM x"
PPI="WITH x AS (INSERT INTO public.pedidos_programados_config(account) VALUES ('colacor') RETURNING 1) SELECT count(*) FROM x"
PPD="WITH x AS (DELETE FROM public.pedidos_programados_config RETURNING 1) SELECT count(*) FROM x"
sp() { echo "WITH x AS (INSERT INTO public.standard_processes(name,segmento,etapas,status,created_by,reviewed_by) VALUES ('p',(SELECT s FROM seg8),'[]','$1','$2',$3) RETURNING 1) SELECT count(*) FROM x"; }
DH="SELECT count(freshness_basis) > 0 FROM public.get_data_health()"
CS="SELECT COALESCE(string_agg(c->>'last_error', ','), 'nulo') FROM jsonb_array_elements(public.get_carteira_saude()->'crons') c"

# Valor válido de segmento lido do próprio CHECK/enum; diagnóstico e cron com linha conhecida.
P -q -v f="$F" <<'SQL' >/dev/null
CREATE TABLE public.seg8(s text);
INSERT INTO public.seg8 SELECT COALESCE((SELECT (regexp_match(pg_get_constraintdef(oid), '''([a-z_]+)'''))[1] FROM pg_constraint
  WHERE conrelid='public.standard_processes'::regclass AND contype='c' AND pg_get_constraintdef(oid) ~ 'segmento' LIMIT 1), 'geral');
GRANT SELECT ON public.seg8 TO authenticated;
INSERT INTO public.standard_processes(name,segmento,etapas,status,created_by) SELECT 'r', s, '[]', 'draft', :'f' FROM public.seg8;
DO $$ DECLARE r text; BEGIN
  SELECT pg_get_function_result('public._data_health_compute()'::regprocedure) INTO r;
  EXECUTE format('CREATE OR REPLACE FUNCTION public._data_health_compute() RETURNS %s LANGUAGE sql STABLE AS $f$
    SELECT * FROM (VALUES (''x''::text,''d''::text,''ok''::text,1::bigint,1::bigint,''tabela.coluna''::text,''m''::text,''e''::text,''c''::text,''h''::text,''low''::text)) v $f$', r);
END $$;
INSERT INTO cron.job(jobid, jobname, schedule, command, active) VALUES (9001,'carteira-rebuild-nightly','* * * * *','x',true);
INSERT INTO cron.job_run_details(jobid, runid, status, return_message, start_time) VALUES (9001,9001,'failed','relation "private.segredo" nao existe',now());
SQL

suite() {
  eq "employee UPDATE pedido → 0 linhas"        "$(como $F authenticated "$UPD")" 0
  eq "employee DELETE pedido → 0 linhas"        "$(como $F authenticated "$DEL")" 0
  eq "employee INSERT pedido → 42501"           "$(como $F authenticated "$INS")" ERR:42501
  eq "employee segue LENDO pedidos"             "$(como $F authenticated "SELECT count(*) FROM public.pedido_compra_sugerido")" 2
  eq "master UPDATE pedido"                     "$(como $M authenticated "$UPD")" 1
  eq "master DELETE pedido"                     "$(como $M authenticated "$DEL")" 1
  eq "master INSERT pedido"                     "$(como $M authenticated "$INS")" 1
  eq "service_role UPDATE pedido"               "$(como '' service_role "$UPD")" 1
  eq "employee corrigir_cancelamento → 42501"   "$(como $F authenticated "SELECT public.corrigir_cancelamento_pos_disparo(1,'a','b','c','d')")" ERR:42501
  eq "master corrigir_cancelamento passa o gate" "$(como $M authenticated "SELECT public.corrigir_cancelamento_pos_disparo(1,'a','b','c','d')")" ERR:P0001
  eq "employee split → 42501"                   "$(como $F authenticated "SELECT public.pedido_compra_split(1,5)")" ERR:42501
  eq "master split passa o gate"                "$(como $M authenticated "SELECT public.pedido_compra_split(1,5)")" ERR:P0001
  eq "employee aceitar_portal → 42501"          "$(como $F authenticated "SELECT public.sayerlack_aceitar_portal(NULL,NULL,'x')")" ERR:42501
  eq "master aceitar_portal passa o gate"       "$(como $M authenticated "SELECT public.sayerlack_aceitar_portal(NULL,NULL,'x')")" ERR:22023
  eq "farmer não lê candidatos da Caça"         "$(como $F authenticated "SELECT count(*) > 0 FROM public.v_caca_candidatos")" f
  eq "hunter lê candidatos"                     "$(como $H authenticated "SELECT count(*) > 0 FROM public.v_caca_candidatos")" t
  eq "master lê candidatos"                     "$(como $M authenticated "SELECT count(*) > 0 FROM public.v_caca_candidatos")" t
  eq "farmer não lê compradores"                "$(como $F authenticated "SELECT count(*) > 0 FROM public.v_caca_compradores")" f
  eq "hunter lê compradores"                    "$(como $H authenticated "SELECT count(*) > 0 FROM public.v_caca_compradores")" t
  eq "service_role lê compradores"              "$(como '' service_role "SELECT count(*) > 0 FROM public.v_caca_compradores")" t
  eq "customer não lê candidatos"               "$(como $C authenticated "SELECT count(*) > 0 FROM public.v_caca_candidatos")" f
  eq "employee LÊ config do programado"         "$(como $F authenticated "SELECT count(*) FROM public.pedidos_programados_config")" 1
  eq "customer não lê config"                   "$(como $C authenticated "SELECT count(*) FROM public.pedidos_programados_config")" 0
  eq "employee UPDATE config → 0"               "$(como $F authenticated "$PPU")" 0
  eq "employee DELETE config → 0"               "$(como $F authenticated "$PPD")" 0
  eq "employee INSERT config → 42501"           "$(como $F authenticated "$PPI")" ERR:42501
  eq "master UPDATE config"                     "$(como $M authenticated "$PPU")" 1
  eq "master INSERT config"                     "$(como $M authenticated "$PPI")" 1
  eq "employee publica guia → 42501"            "$(como $F authenticated "$(sp published $F NULL)")" ERR:42501
  eq "employee forja autor → 42501"             "$(como $F authenticated "$(sp draft $M NULL)")" ERR:42501
  eq "employee forja revisor → 42501"           "$(como $F authenticated "$(sp draft $F "'$M'")")" ERR:42501
  eq "employee cria rascunho próprio"           "$(como $F authenticated "$(sp draft $F NULL)")" 1
  eq "employee envia para revisão"              "$(como $F authenticated "$(sp in_review $F NULL)")" 1
  eq "master publica guia"                      "$(como $M authenticated "$(sp published $M NULL)")" 1
  eq "employee forja revisor por UPDATE → 42501" "$(como $F authenticated "UPDATE public.standard_processes SET reviewed_by='$M' WHERE created_by='$F'")" ERR:42501
  eq "employee edita o próprio rascunho"        "$(como $F authenticated "WITH x AS (UPDATE public.standard_processes SET name='q' WHERE created_by='$F' RETURNING 1) SELECT count(*) FROM x")" 1
  eq "anon sem acesso a guias"                  "$(como '' anon "SELECT count(*) FROM public.standard_processes")" ERR:42501
  eq "employee sem freshness_basis"             "$(como $F authenticated "$DH")" f
  eq "master com freshness_basis"               "$(como $M authenticated "$DH")" t
  eq "employee sem erro cru do cron"            "$(como $F authenticated "$CS")" nulo
  eq "master com erro cru do cron"              "$(como $M authenticated "$CS" | grep -c private.segredo || true)" 1
  eq "views de cron fora da API"                "$(P -qAt -c "SELECT bool_or(has_table_privilege(r, v, 'SELECT')) FROM unnest(ARRAY['anon','authenticated']) r, unnest(ARRAY['public.v_cron_jobs_status','public.v_cron_jobs_falhas']) v")" f
}
aplica() { P -q --single-transaction -f "$MIG" -f "$MIG_DH" >/dev/null 2>"$RODADA/mig.err" || { cat "$RODADA/mig.err"; return 1; }; }

echo "── ANTES: o furo existe"
eq "ANTES employee aprova por UPDATE"  "$(como $F authenticated "$UPD")" 1
eq "ANTES farmer lê candidatos"        "$(como $F authenticated "SELECT count(*) > 0 FROM public.v_caca_candidatos")" t
eq "ANTES employee troca o destino"    "$(como $F authenticated "$PPU")" 1
eq "ANTES employee publica guia"       "$(como $F authenticated "$(sp published $F NULL)")" 1
eq "ANTES view de cron na API"          "$(P -qAt -c "SELECT has_table_privilege('anon','public.v_cron_jobs_status','SELECT')")" t
echo "── DEPOIS"; aplica; suite
echo "── REAPLICAÇÃO (idempotente)"; aplica; MUDO=1; suite; MUDO=0; echo "  suíte repetida: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ] || { echo "VERMELHO antes das sabotagens"; exit 1; }

echo "── FALSIFICAÇÃO: uma camada por vez, e a suíte tem de avermelhar"
SAB_OK=0; SAB_N=0
sabota() { # nome, vermelhos mínimos, sql
  local f0=$FAIL p0=$PASS; SAB_N=$((SAB_N+1)); P -q -c "$3" >/dev/null; MUDO=1; suite; MUDO=0
  local v=$((FAIL-f0)) g=$((PASS-p0)); FAIL=$f0; PASS=$p0
  aplica || { echo "  XX  $1: a migration não restaurou"; exit 1; }
  if [ "$v" = "$2" ] && [ "$g" -gt 20 ]; then SAB_OK=$((SAB_OK+1)); echo "  OK  $1: $v vermelho(s), $g verdes de controle"
  else echo "  XX  $1: $v vermelho(s), esperado $2 ($g verdes)"; fi
}
STAFF="public.has_role(auth.uid(),'employee') OR public.has_role(auth.uid(),'master')"
sabota "UPDATE de pedido volta a staff" 1 "ALTER POLICY staff_pedido_compra_sugerido_update ON public.pedido_compra_sugerido USING ($STAFF) WITH CHECK ($STAFF)"
sabota "DELETE de pedido volta a staff" 1 "ALTER POLICY staff_pedido_compra_sugerido_delete ON public.pedido_compra_sugerido USING ($STAFF)"
sabota "INSERT de pedido volta a staff" 1 "ALTER POLICY staff_pedido_compra_sugerido_insert ON public.pedido_compra_sugerido WITH CHECK ($STAFF)"
sabota "cap_caca_ler abre a todo staff" 2 "CREATE OR REPLACE FUNCTION private.cap_caca_ler(_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS 'SELECT public.has_role(_uid,''employee'') OR public.has_role(_uid,''master'')'"
sabota "config do programado volta a staff" 3 "ALTER POLICY pp_config_master_all ON public.pedidos_programados_config USING ($STAFF) WITH CHECK ($STAFF)"
sabota "guia sem trava de revisão" 3 "ALTER POLICY standard_processes_insert_staff ON public.standard_processes WITH CHECK ($STAFF)"
sabota "UPDATE de guia sem trava de revisor" 1 "ALTER POLICY standard_processes_update_owner_or_master ON public.standard_processes USING ($STAFF) WITH CHECK ($STAFF)"
sabota "anon volta a ler guias" 1 "GRANT SELECT ON public.standard_processes TO anon"
# RPCs e diagnóstico: devolve o corpo de ANTES (o de produção), um por vez.
antes_de() { awk -v alvo="FUNCTION public.$1(" 'index($0,alvo){f=1} f{print} f&&/^\$function\$/{exit}' "$REPO_ROOT/db/fixtures/seg-lote8-prod-antes.sql"; }
sabota "gate antigo em corrigir_cancelamento" 1 "$(antes_de corrigir_cancelamento_pos_disparo)"
sabota "gate antigo em pedido_compra_split" 1 "$(antes_de pedido_compra_split)"
sabota "gate antigo em sayerlack_aceitar_portal" 1 "$(antes_de sayerlack_aceitar_portal)"
sabota "get_data_health de antes" 1 "$(antes_de get_data_health)"
sabota "get_carteira_saude de antes" 1 "$(antes_de get_carteira_saude)"
sabota "view de cron volta à API" 1 "GRANT SELECT ON public.v_cron_jobs_falhas TO anon"

echo "── PRE: corpo desconhecido aborta"
P -q -c "CREATE OR REPLACE FUNCTION public.get_carteira_saude() RETURNS jsonb LANGUAGE sql STABLE AS 'SELECT NULL::jsonb'" >/dev/null
if aplica >/dev/null 2>&1; then echo "  XX  PRE deixou passar"; FAIL=$((FAIL+1)); else
  eq "PRE aborta com a marca" "$(grep -c 'PRE FALHOU' "$RODADA/mig.err")" 1; fi

echo "RESULTADO PASS=$PASS FAIL=$FAIL SABOTAGENS=$SAB_OK/$SAB_N LOCALE=$LOCALE_TESTE"
[ "$FAIL" = 0 ] && [ "$SAB_OK" = "$SAB_N" ]
