#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════╗
# PROVA PG17 — crédito-IA rodada 2 PR 1: reconfirmação da frescura do vigente + reavaliação IA escalonada.
# Migration sob prova: 20261129200000_credito_reconfirmacao_vigente.sql (a MIGR).
# Base: cadeia REAL de prod (base 7 + sombra v2 + PR 4 + 5b); a guarda de md5 da MIGR prova repo = prod.
# Rode: bash db/test-credito-reconfirmacao.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-reconfirmacao.sh
# ╚══════════════════════════════════════════════════════════════════╝
set -euo pipefail

# ── arranque PG17 descartável (idêntico em todos os harnesses; contorna keg-only do brew) ──
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"   # PGBIN portátil (Mac brew / CI apt)
PORT="${PGPORT_TEST:-5491}"
SLUG="credito-reconfirmacao"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL="${LC_ALL_TESTE:-C}" LANG="${LC_ALL_TESTE:-C}"


SAB="$(mktemp -d "/tmp/sab-${SLUG}.XXXXXX")"
cleanup() { exec 3>&- 2>/dev/null || true; "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB"; }
trap cleanup EXIT

# o BANCO nasce no locale da rodada (collation/ctype), não só o cliente (Codex diff P2)
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="${LC_ALL_TESTE:-C}" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
PSQL=("$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1)
P()  { "${PSQL[@]}" "$@"; }
Pq() { P -tA -q "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"   # auth.uid() = request.jwt.claims (fiel à prod)
P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA auth, public TO authenticated, anon, service_role;
-- DEFAULT PRIVILEGE do Supabase: objeto novo em public NASCE ABERTO (database.md §4) —
-- sem isto o harness nasce fechado por acidente e os REVOKE não são testados.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
-- … e o papel do builder do Lovable (sandbox_exec_<ref>, BYPASSRLS): INSERT em tabela e EXECUTE em
-- função nova, medido em prod (pg_default_acl, psql-ro 2026-11-21) — P0 Codex diff.
CREATE ROLE sandbox_exec_teste BYPASSRLS;
GRANT USAGE ON SCHEMA public TO sandbox_exec_teste;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO sandbox_exec_teste;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO sandbox_exec_teste;
SQL

# ══════════════════════════════════════════════════════════════════════════════
# ZONA 1 — PRÉ-REQUISITOS (o que a migração lê mas não cria; helpers de role verbatim de prod)
# ══════════════════════════════════════════════════════════════════════════════
P -q <<'SQL'
CREATE TYPE public.app_role AS ENUM ('employee','customer','master');
CREATE TYPE public.commercial_role AS ENUM
  ('operacional','gerencial','estrategico','super_admin','farmer','hunter','closer','master');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE TABLE public.commercial_roles (user_id uuid NOT NULL, commercial_role public.commercial_role NOT NULL);

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role app_role)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $function$;
CREATE OR REPLACE FUNCTION public.get_commercial_role(_user_id uuid)
RETURNS commercial_role LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$ SELECT commercial_role FROM public.commercial_roles WHERE user_id = _user_id LIMIT 1 $function$;
CREATE OR REPLACE FUNCTION public.pode_ver_carteira_completa(_uid uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  SELECT has_role(_uid, 'master'::app_role)
    OR (has_role(_uid, 'employee'::app_role)
        AND get_commercial_role(_uid) IN ('gerencial'::commercial_role,'estrategico'::commercial_role,'super_admin'::commercial_role));
$function$;

-- private.cap_credito_escrever: corpo de prod (md5 functiondef 4389a0b7…, psql-ro 2026-11-21)
CREATE SCHEMA IF NOT EXISTS private;
CREATE OR REPLACE FUNCTION private.cap_credito_escrever(_uid uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  SELECT COALESCE(_uid IS NOT NULL AND public.has_role(_uid, 'master'::public.app_role), false);
$function$;
REVOKE ALL ON FUNCTION private.cap_credito_escrever(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.cap_credito_escrever(uuid) TO authenticated, service_role;

-- colunas que a sombra v2 e a PR 4 leem (tipos de prod; união dos harnesses da sombra e da 5b)
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text NOT NULL DEFAULT 'oben',
  status text NOT NULL DEFAULT 'importado', total numeric, items jsonb, customer_user_id uuid,
  omie_numero_pedido text, deleted_at timestamptz, created_by uuid, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.omie_condicao_pagamento_catalogo (empresa text NOT NULL, codigo text NOT NULL, descricao text,
  num_parcelas integer, dias_parcelas text, ativo boolean DEFAULT true, ultima_sincronizacao timestamptz, PRIMARY KEY (empresa, codigo));
CREATE TABLE public.fin_contas_receber (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company text NOT NULL, omie_codigo_cliente bigint, saldo numeric, status_titulo text, data_vencimento date,
  numero_pedido text, updated_at timestamptz DEFAULT now());
CREATE TABLE public.customer_canonical_alias (
  alias_user_id uuid PRIMARY KEY, canonical_user_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'inactive' CHECK (status IN ('active','inactive','conflict')));
CREATE TABLE public.omie_customer_account_map (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, account text NOT NULL, omie_codigo_cliente bigint);
SQL
# usuários: Lucas (master + allowlist), M2 (master FORA da allowlist), G gestor, V vendedor, U customer
L=414a9727-ad1d-4998-914e-9c6ccf26cf50
M2=22222222-2222-2222-2222-222222222222
G=33333333-3333-3333-3333-333333333333
V=44444444-4444-4444-4444-444444444444
U=55555555-5555-5555-5555-555555555555
P -q <<SQL
INSERT INTO auth.users(id) VALUES ('$L'),('$M2'),('$G'),('$V'),('$U') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles VALUES ('$L','master'),('$M2','master'),('$G','employee'),('$V','employee'),('$U','customer');
INSERT INTO public.commercial_roles VALUES ('$G','gerencial'),('$V','operacional');
SQL


# ══════════════════════════════════════════════════════════════════
# ZONA 2 — MIGRATIONS REAIS na ordem de prod (base → sombra v2 → PR 4 → 5b); depois a MIGR
# ══════════════════════════════════════════════════════════════════
for m in 20260702233000_trava_credito_fase2 20260703140000_trava_credito_gate_excecao_por_par \
         20261121120000_trava_credito_piso_grupo 20261121160000_credito_limite_reserva_decisao \
         20261121180000_credito_prazo_revisao 20261121200000_credito_piso_pagto_parcial \
         20261124170000_credito_gate_fronteira_60_inclusiva; do
  P -q -1 -f "$REPO_ROOT/supabase/migrations/$m.sql" >/dev/null
done
P -q <<'SQL'
ALTER TABLE public.fin_contas_receber
  ADD COLUMN IF NOT EXISTS omie_codigo_lancamento bigint, ADD COLUMN data_emissao date, ADD COLUMN IF NOT EXISTS valor_documento numeric,
  ADD COLUMN categoria_codigo text, ADD COLUMN ausente_omie_desde timestamptz,
  ADD COLUMN nome_cliente text, ADD COLUMN observacao text;
CREATE TABLE public.v_titulo_baixas (company text, omie_codigo_lancamento bigint, tipo text,
                                     data_baixa_final date, origem_baixa text);
CREATE TABLE public.sync_state (account text, entity_type text, last_sync_at timestamptz);
CREATE TABLE public.profiles (user_id uuid, name text, razao_social text, document text);
CREATE TABLE public.radar_ingest_state (mes_referencia text, status text, situacao_aplicada_em timestamptz,
                                        situacao_aplicada_fechamento timestamptz, finalizado_em timestamptz);
CREATE TABLE public.radar_situacao_cadastral (cnpj text, lote text, situacao text);
CREATE OR REPLACE FUNCTION cron.schedule(p_nome text, p_sched text, p_cmd text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  SELECT jobid INTO v FROM cron.job WHERE jobname = p_nome;
  IF v IS NULL THEN
    v := COALESCE((SELECT max(jobid) FROM cron.job), 0) + 1;
    INSERT INTO cron.job(jobid, jobname, schedule, command, active, username) VALUES (v, p_nome, p_sched, p_cmd, true, current_user);
  ELSE
    UPDATE cron.job SET schedule = p_sched, command = p_cmd WHERE jobid = v;
  END IF;
  RETURN v;
END $f$;
SQL

P -q <<'SQL'
CREATE OR REPLACE FUNCTION cron.unschedule(p_jobid bigint) RETURNS boolean LANGUAGE sql AS
$f$ DELETE FROM cron.job WHERE jobid = p_jobid RETURNING true $f$;
SQL

P -q -c "CREATE ROLE claude_ro BYPASSRLS; GRANT USAGE ON SCHEMA public TO claude_ro;"
for m in 20261125195900_credito_sombra_indices 20261125200000_credito_gate_v2_sombra \
         20261126090000_credito_ia_avaliar 20261126130000_credito_sombra_saude_carga_pendente \
         20261126150000_credito_reducao_automatica; do
  P -q -1 -f "$REPO_ROOT/supabase/migrations/$m.sql" > "$SAB/base.log" 2>&1 || { echo "base $m falhou: $(grep -v NOTICE "$SAB/base.log" | head -c 900)"; exit 1; }
done
# fiel à prod (psql-ro 2026-11-29): anon/authenticated/service_role TÊM USAGE em private — o ACL da
# FUNÇÃO é a única camada; sem isto o teste de ACL passaria pelo schema (falsificação S15 pegou)
P -q -c "GRANT USAGE ON SCHEMA private TO anon, authenticated, service_role;"
echo "base de prod aplicada (base 7 + sombra v2 + PR 4 + 5b)"

MIGR="$REPO_ROOT/supabase/migrations/20261129200000_credito_reconfirmacao_vigente.sql"
QUIETO=0; PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); [ "$QUIETO" = 1 ] || echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); [ "$QUIETO" = 1 ] || echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
tem() { case "$2" in *"$3"*) ok "$1 ($3)";; *) bad "$1 — esperado conter [$3], veio [$2]";; esac; }

# corretiva da revisão (sem FK, chave nos 2 lados, teto escalonado, órfã) — aplicada logo depois da MIGR
MIGC="$REPO_ROOT/supabase/migrations/20261130090000_credito_r2_reconfirmacao_sem_fk.sql"
# ALVO=C ⇒ o espelho sabota a corretiva (as funções que ela redefine); default = a MIGR
espelho() { python3 - "$( [ "${ALVO:-R}" = C ] && echo "$MIGC" || echo "$MIGR" )" "$SAB/m.sql" "$1" "$2" <<'PY'
import sys
src, dst, velho, novo = sys.argv[1:5]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
open(dst, "w", encoding="utf-8").write(t.replace(velho, novo))
PY
}
# a MIGR sem a guarda de drift: restauração depois de uma sabotagem (o corpo sabotado não passa na guarda)
sem_guarda() { python3 - "$MIGR" "$SAB/r.sql" "$MIGC" "$SAB/rc.sql" <<'PY'
import sys
for src, dst in ((sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4])):
    t = open(src, encoding="utf-8").read()
    a = t.index("DO $guarda$"); b = t.index("$guarda$;", a + 12) + len("$guarda$;")
    open(dst, "w", encoding="utf-8").write(t[:a] + t[b:])
    if dst.endswith("rc.sql"):   # a corretiva também sem a pós-condição (sabotagem SEM_POS da MIGR)
        t = t[:a] + t[b:]; a = t.index("DO $pos$"); b = t.index("$pos$;", a + 9) + len("$pos$;")
        open(dst.replace("rc.sql", "rcs.sql"), "w", encoding="utf-8").write(t[:a] + t[b:])
PY
}

# ── G: a guarda de drift (antes da aplicação real; -1 = a transação inteira volta) ──
eq "G0 corpos da cadeia do repo = PROD (md5 prosrc, psql-ro 2026-11-29)" \
   "$(Pq -c "SELECT string_agg(md5(prosrc), ',' ORDER BY oid::regprocedure::text) FROM pg_proc WHERE oid IN ('private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)'::regprocedure, 'private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'::regprocedure, 'private.credito_reduzir_limite(uuid)'::regprocedure, 'private.credito_raizes_elegiveis()'::regprocedure, 'public.credito_registrar_avaliacao(uuid,uuid,jsonb,text)'::regprocedure)")" \
   "fa7e30aef95f0488baeef8dc453b9949,3bd62a200492db72e810e107b7393ff6,0f119a19be79d37f35f5b78dff4de7e6,10c189f29a44ec5b2d289901f3bf900b,10837e2d10752ab1776de3c3e869f278"
espelho "'10c189f29a44ec5b2d289901f3bf900b'" "'00c189f29a44ec5b2d289901f3bf900b'"
if P -q -1 -f "$SAB/m.sql" > "$SAB/g.log" 2>&1; then bad "G1 guarda não pegou drift"
else tem "G1 guarda aborta com corpo de prod divergente" "$(cat "$SAB/g.log")" "GUARDA credito-reconfirmacao"; fi
eq "G1 nada ficou da tentativa abortada" "$(Pq -c "SELECT to_regclass('public.credito_limite_reconfirmacao') IS NULL")" "t"

if P -q -1 -f "$MIGR" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (guarda + objetos + pós-condição)"
else bad "A0 migration falhou: $(head -c 1200 "$SAB/a.log")"; exit 1; fi
echo "md5 novos: $(Pq -c "SELECT string_agg(p.proname || '=' || md5(p.prosrc), ' ' ORDER BY p.proname) FROM pg_proc p WHERE p.oid IN ('private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)'::regprocedure, 'private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'::regprocedure, 'private.credito_reduzir_limite(uuid)'::regprocedure, 'private.credito_raizes_elegiveis()'::regprocedure, 'public.credito_registrar_avaliacao(uuid,uuid,jsonb,text)'::regprocedure)")"
if P -q -1 -f "$MIGR" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente (guarda aceita o corpo novo)"
else bad "A0b re-aplicar falhou: $(head -c 400 "$SAB/a2.log")"; fi
# ── a corretiva: guarda própria, aplicação, idempotência ──
python3 - "$MIGC" "$SAB/gc.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'a1cc3ddf79cf9b8e075b4810c4e8d8ed'", "'01cc3ddf79cf9b8e075b4810c4e8d8ed'", 1))
PY
if P -q -1 -f "$SAB/gc.sql" > "$SAB/gc.log" 2>&1; then bad "C0 guarda da corretiva não pegou corpo divergente da 200000"
else tem "C0 guarda da corretiva exige o corpo da 200000" "$(cat "$SAB/gc.log")" "GUARDA credito-reconfirmacao-sem-fk"; fi
eq "C0 a FK da 200000 existe antes da corretiva (a prova parte do estado real)" \
   "$(Pq -c "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.credito_limite_reconfirmacao'::regclass AND contype = 'f'")" "1"
if P -q -1 -f "$MIGC" > "$SAB/c.log" 2>&1; then ok "C1 corretiva aplica (guarda + delta + pós-condição)"
else bad "C1 corretiva falhou: $(head -c 1200 "$SAB/c.log")"; exit 1; fi
if P -q -1 -f "$MIGC" > "$SAB/c2.log" 2>&1; then ok "C1b corretiva re-aplica (idempotente)"
else bad "C1b re-aplicar corretiva falhou: $(head -c 400 "$SAB/c2.log")"; fi
eq "C2 sem FK na trilha" "$(Pq -c "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.credito_limite_reconfirmacao'::regclass AND contype = 'f'")" "0"
# ══════════════════════════════════════════════════════════════════
# ZONA 3 — SEED + helpers (mesmo grupo C do PR 4: canônico oben 101 + alias A1 ACTIVE colacor_sc 202)
# ══════════════════════════════════════════════════════════════════
C=c0000000-0000-0000-0000-000000000001
A1=a1000000-0000-0000-0000-000000000001
F=f0000000-0000-0000-0000-000000000001
X=99999999-9999-9999-9999-999999999999
P -q <<SQL
INSERT INTO public.customer_canonical_alias VALUES ('$A1','$C','active');
INSERT INTO public.omie_customer_account_map(user_id, account, omie_codigo_cliente) VALUES
  ('$C','oben',101), ('$A1','colacor_sc',202), ('$F','oben',701);
INSERT INTO public.profiles VALUES ('$C','Cliente C','Razao C','12345678000190'), ('$F','Cliente F',NULL,'11222333000144');
INSERT INTO public.radar_ingest_state VALUES ('2026-10','complete',now(),'2026-11-01','2026-11-01');
INSERT INTO public.radar_situacao_cadastral VALUES ('12345678000190','2026-10','02'), ('11222333000144','2026-10','02');

CREATE FUNCTION public.t_forca(p_sql text) RETURNS void LANGUAGE plpgsql SET session_replication_role = replica AS \$f\$
BEGIN EXECUTE p_sql; END \$f\$;
CREATE FUNCTION public.t_trym(p_sql text) RETURNS text LANGUAGE plpgsql AS \$f\$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE || ':' || SQLERRM; END \$f\$;
GRANT EXECUTE ON FUNCTION public.t_trym(text) TO PUBLIC;
CREATE FUNCTION public.t_registra(p_tok uuid, p_raiz uuid, p_lim numeric, p_prazo int, p_risco text,
                                  p_ficha jsonb DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS \$f\$
BEGIN
  RETURN public.credito_registrar_avaliacao(p_tok, p_raiz, jsonb_build_object(
    'ficha', COALESCE(p_ficha, public.credito_ficha(p_raiz)), 'limite_brl', p_lim, 'prazo_max_dias', p_prazo,
    'risco', p_risco, 'confianca', 0.8, 'saida_ia', '{}'::jsonb, 'travas', '[]'::jsonb,
    'modelo', 'teste', 'versao_politica', 'v1'));
END \$f\$;
CREATE FUNCTION public.t_espera_a() RETURNS boolean LANGUAGE plpgsql AS \$f\$
BEGIN
  FOR i IN 1..600 LOOP   -- até 30 s
    -- pg_stat_activity é snapshot POR TRANSAÇÃO: sem limpar, as 600 voltas releem a 1ª foto
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'z_lote_a' AND state = 'active'
                AND wait_event = 'PgSleep') THEN RETURN true; END IF;
    PERFORM pg_sleep(0.05);
  END LOOP;
  RETURN false;
END \$f\$;
CREATE FUNCTION public.t_claim(p_n int, p_tok uuid) RETURNS text LANGUAGE sql AS \$f\$
  SELECT COALESCE(string_agg(r::text, ',' ORDER BY r), '') FROM public.credito_reivindicar_raizes(p_n, p_tok, 300) r \$f\$;
-- proposta de redução forjada (fora do redutor) + writer NA MESMA transação → OK | SQLSTATE:msg
CREATE FUNCTION public.t_auto(p_raiz uuid, p_lim numeric, p_prazo int, p_risco text, p_base int,
                              p_decidido timestamptz DEFAULT now(), p_versao int DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS \$f\$
DECLARE v uuid := gen_random_uuid();
BEGIN
  PERFORM public.t_forca(format(\$i\$INSERT INTO public.credito_limite_proposta (id, grupo_user_id, grupo_assinatura,
    limite_versao_base, limite_sugerido_brl, prazo_max_dias, risco, ficha, ficha_calculada_em, status, decidido_em,
    motivo_decisao) VALUES (%L, %L, 'x', %s, %s, %s, %L, '{}'::jsonb, now(), 'aplicada_auto_reducao', %L, 'forjada')\$i\$,
    v, p_raiz, COALESCE(p_base::text, 'NULL'), p_lim, p_prazo, p_risco, p_decidido));
  RETURN public.t_trym(format('SELECT private.credito_limite_gravar(%L, NULL, %s)', v, COALESCE(COALESCE(p_versao, p_base)::text, 'NULL')));
END \$f\$;
SQL

T1=11111111-0000-0000-0000-000000000001
T2=11111111-0000-0000-0000-000000000002
HOJE="((now() AT TIME ZONE 'America/Sao_Paulo')::date)"
# falha do SQL não derruba o laço (set -e): quem julga é o assert, que recebe a marca ERRO_SQL
q()  { P -tA -q -c "$1" || echo "ERRO_SQL"; }
JX() { python3 -c "import sys,json; d=json.load(sys.stdin); print($1)"; }
reset() { q "SELECT public.t_forca(\$q\$
  DELETE FROM public.credito_limite_reconfirmacao; DELETE FROM public.credito_sombra_reserva; DELETE FROM public.credito_sombra_decisao;
  DELETE FROM public.credito_sombra_tentativa; DELETE FROM public.sales_orders;
  DELETE FROM public.credito_limite; DELETE FROM public.credito_limite_proposta; DELETE FROM public.credito_avaliacao;
  DELETE FROM public.credito_reducao_verificacao; DELETE FROM public.credito_reserva; DELETE FROM public.credito_decisao_pedido;
  DELETE FROM public.fin_contas_receber; DELETE FROM public.v_titulo_baixas; DELETE FROM public.sync_state;
  DELETE FROM public.omie_customer_account_map WHERE user_id = '$X' OR (user_id = '$C' AND account <> 'oben')
     OR user_id::text LIKE 'eeeeeeee-%';
  UPDATE public.radar_situacao_cadastral SET situacao = '02';
  INSERT INTO public.sync_state VALUES ('oben','fin_cr_incremental_ok',now()-interval '1 hour'),
    ('colacor','fin_cr_incremental_ok',now()-interval '1 hour'), ('colacor_sc','fin_cr_incremental_ok',now()-interval '1 hour'),
    ('oben','fin_cr_full_ok',now()-interval '1 day'), ('colacor','fin_cr_full_ok',now()-interval '1 day'), ('colacor_sc','fin_cr_full_ok',now()-interval '1 day');
\$q\$)" >/dev/null; }
# título: co cod lanc status emis_dias(N=null) venc_dias(neg=futuro) valor saldo(N=null) [cat]
tit() { local e="$HOJE - $5" s="$8"; [ "$5" = N ] && e=NULL; [ "$8" = N ] && s=NULL
  q "SELECT public.t_forca(\$q\$INSERT INTO public.fin_contas_receber(company, omie_codigo_cliente,
    omie_codigo_lancamento, status_titulo, data_emissao, data_vencimento, valor_documento, saldo, categoria_codigo)
    VALUES ('$1',$2,$3,'$4',$e,$HOJE - ($6),$7,$s,'${9:-1.01.03}')\$q\$)" >/dev/null; }
baixa() { q "SELECT public.t_forca(\$q\$INSERT INTO public.v_titulo_baixas VALUES ('$1',$2,'CR',$HOJE - $3,'titulo')\$q\$)" >/dev/null; }
paga() { q "SELECT public.t_forca(\$q\$UPDATE public.fin_contas_receber SET status_titulo = 'RECEBIDO', saldo = 0 WHERE omie_codigo_lancamento = $1\$q\$)" >/dev/null; }
hist() { local i; for i in 1 2 3 4 5 6; do tit "$1" "$2" $(($3+i)) RECEBIDO 30 10 1000 0; baixa "$1" $(($3+i)) 8; done; }
lucas() { { P -tA -q -c "SELECT set_config('request.jwt.claims', '{\"sub\":\"$L\"}', false);" -c "$1" || echo "ERRO_SQL"; } | tail -1; }
como() { { P -tA -q -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
            -c "SET ROLE authenticated;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" || echo "ERRO_SQL"; } | tail -1; }
comorole() { { P -tA -q -c "SET ROLE $1;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" || echo "ERRO_SQL"; } | tail -1; }
# C com histórico: 6 pagas na oben + 1 em aberto na colacor_sc (R$ 600) ⇒ teto 3.300 / 21 d
base_c() { reset; hist oben 101 0; tit colacor_sc 202 7 'A VENCER' 5 -25 600 600 1.01.02; }
# vigente de C aprovado pelo Lucas pelo caminho REAL (claim → registro → aprovação); $1 limite, $2 prazo, $3 risco
vig_c() { base_c; q "SELECT public.t_claim(5, '$T1');" >/dev/null
  local pid; pid=$(q "SELECT public.t_registra('$T1', '$C', ${1:-3300}, ${2:-21}, '${3:-baixo}');")
  lucas "SELECT public.credito_aprovar_proposta('$pid')" >/dev/null
  # a ficha aprovada envelhece $4 dias (a base do E2); sem trigger (replica) — só a data
  [ -n "${4:-}" ] && q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite SET ficha_calculada_em = now() - interval '${4} days'\$q\$)" >/dev/null
  return 0; }
red() { q "SELECT private.credito_reduzir_limite('$1')"; }
vg()  { q "SELECT limite_brl::bigint || '/' || prazo_max_dias || '/' || risco || '/v' || versao FROM public.credito_limite WHERE grupo_user_id = '$1'"; }

# ── helpers da rodada 2 ──
# envelhece a ficha aprovada do vigente de C em N dias (a origem continua a MESMA proposta aprovada)
idade() { q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite SET ficha_calculada_em = now() - interval '$1 days' WHERE grupo_user_id = '$C'\$q\$)" >/dev/null; }
rcf()   { red "$C" | JX "(d.get('reconfirmacao') or {}).get('motivo') or ('reconfirmado' if (d.get('reconfirmacao') or {}).get('reconfirmado') else d['resultado'])"; }
nrc()   { q "SELECT count(*) FROM public.credito_limite_reconfirmacao WHERE raiz = '$C'"; }
# a linha inteira do vigente (tudo que a reconfirmação NÃO pode tocar)
lin()   { q "SELECT md5(row(l.*)::text) FROM public.credito_limite l WHERE l.grupo_user_id = '$C'"; }
# limiar do escalonamento de C (7..10 d) e um envelhecimento seguro acima dele
LIM_C=""; lim_c() { [ -n "$LIM_C" ] || LIM_C=$(q "SELECT 7 + private.credito_escalonamento('$C', 4)"); echo "$LIM_C"; }
PVC=c0c0c0c0-0000-0000-0000-0000000000c1
pv_c() { q "SELECT public.t_forca(\$q\$INSERT INTO public.sales_orders(id, account, status, total, items, customer_user_id, omie_numero_pedido)
          VALUES ('$PVC','oben','separacao',100,'[{\"quantidade\":1,\"valor_unitario\":100}]','$C','7001') ON CONFLICT (id) DO NOTHING\$q\$)" >/dev/null; }
gate_sombra() { pv_c; q "SELECT private.credito_sombra_avaliar('$PVC','oben',101,100,21) ->> 'motivo'"; }
gate_v1() { pv_c; q "SELECT private.credito_avaliar_reservar('$PVC','oben',101,'rev-' || gen_random_uuid(),100,21,'sombra',NULL) ->> 'motivo'"; }

# ══════════════════════════════════════════════════════════════════
# ZONA 4 — ASSERTS (cada check reseta o próprio estado: re-executável na falsificação)
# ══════════════════════════════════════════════════════════════════
check_fresco() {
  vig_c
  eq "R1 ficha recém-aprovada ⇒ não reconfirma (ainda fresco)" "$(rcf)" "ainda_fresco"
  eq "R1 nada gravado" "$(nrc)" "0"
}
check_reconfirma() {
  vig_c; idade "$(( $(lim_c) + 1 ))"; local antes; antes=$(lin)
  eq "R2 ficha velha, grupo íntegro ⇒ reconfirma" "$(rcf)" "reconfirmado"
  eq "R2 trilha: 1 linha da versão vigente, origem = a aprovação" \
     "$(q "SELECT count(*) || '/' || max(rc.versao) || '/' || bool_and(rc.origem_proposta_id = l.origem_proposta_id) || '/' || bool_and(rc.reconfirmada_em > now() - interval '1 minute') FROM public.credito_limite_reconfirmacao rc JOIN public.credito_limite l ON l.grupo_user_id = rc.raiz WHERE rc.raiz = '$C'")" "1/1/true/true"
  eq "R2 o vigente NÃO muda (valor, prazo, risco, versão, ficha_calculada_em, aprovado_por)" "$(lin)" "$antes"
  eq "R2 2ª passada logo depois: ainda fresco (não regrava)" "$(rcf)" "ainda_fresco"
}
check_gate() {
  vig_c; idade 15
  eq "F1 sombra: ficha > 14 d sem reconfirmação ⇒ limite_desatualizado" "$(gate_sombra)" "limite_desatualizado"
  eq "F1 gate v1: idem" "$(gate_v1)" "limite_desatualizado"
  eq "F1 reconfirma" "$(rcf)" "reconfirmado"
  local s v; s=$(gate_sombra); v=$(gate_v1)
  # erro de SQL e resposta vazia NÃO contam como "deixou de ser desatualizado" (assert verde por ausência)
  case "$s" in ""|ERRO_SQL|limite_desatualizado) bad "F2 sombra: reconfirmado deveria sair de desatualizado (veio [$s])";; *) ok "F2 sombra: reconfirmado ⇒ não é mais desatualizado ($s)";; esac
  case "$v" in ""|ERRO_SQL|limite_desatualizado) bad "F2 gate v1: idem (veio [$v])";; *) ok "F2 gate v1: idem ($v)";; esac
  # a reconfirmação de OUTRA versão não vale
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite_reconfirmacao SET versao = versao + 7 WHERE raiz = '$C'\$q\$)" >/dev/null
  eq "F3 reconfirmação de outra versão não conta (sombra)" "$(gate_sombra)" "limite_desatualizado"
  eq "F3 idem (gate v1)" "$(gate_v1)" "limite_desatualizado"
}
check_teto() {
  vig_c; idade 11
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite SET limite_brl = 9900 WHERE grupo_user_id = '$C'\$q\$)" >/dev/null
  eq "N1 vigente acima do teto de hoje ⇒ não reconfirma" "$(rcf)" "acima_do_teto_limite"
  eq "N1 nada gravado" "$(nrc)" "0"
}
check_teto_prazo() {
  vig_c; idade 11
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite SET prazo_max_dias = 120 WHERE grupo_user_id = '$C'\$q\$)" >/dev/null
  eq "N2 prazo acima do teto de hoje ⇒ não reconfirma" "$(rcf)" "acima_do_teto_prazo"
}
check_vencido_novo() {
  vig_c 3300 21 baixo 11
  tit oben 101 62 ATRASADO 40 16 5000 5000          # cruzou 15 d depois da ficha; exposição ≥ limite ⇒ sem corte
  eq "N3 vencido 15 d novo sem corte ⇒ não reconfirma" "$(rcf)" "vencido_15d_novo"
  eq "N3 vigente intacto (o E2 não cortou)" "$(vg $C)" "3300/21/baixo/v1"
}
check_aviso() {
  vig_c; idade 11
  q "SELECT public.t_forca(\$q\$UPDATE public.sync_state SET last_sync_at = now() - interval '5 days'\$q\$)" >/dev/null
  tem "N4 sync defasado ⇒ não reconfirma" "$(rcf)" "aviso:"
}
check_revisavel() {
  vig_c 3300 21 baixo 11
  tit oben 101 62 ATRASADO 40 16 1000 1000
  eq "N5 E2 corta (v2, origem = redução)" "$(red $C | JX "d['resultado']")/$(vg $C)" "reduzido/1600/21/baixo/v2"
  paga 62
  eq "N5 vigente reduzido (revisável) ⇒ não reconfirma: só o founder lava" "$(rcf)" "vigente_revisavel"
}
check_60d() {
  vig_c; idade 70
  eq "N6 70 d desde a ficha aprovada (acima de 60 + 0..9) ⇒ só o founder" "$(rcf)" "teto_60d_so_founder"
}
# teto escalonado: a borda é 60 + escalonamento(raiz, 10) — o mesmo hash do retorno à IA (40 + h)
H10_C=""; h10_c() { [ -n "$H10_C" ] || H10_C=$(q "SELECT private.credito_escalonamento('$C', 10)"); echo "$H10_C"; }
check_60d_escalonado() {
  local h; h=$(h10_c)
  if [ "${h:-0}" -ge 2 ]; then ok "N6b o hash de C ($h) deixa a borda acima de 61 d (o teto fixo de 60 morderia)"
  else bad "N6b hash de C = $h: a borda do teto escalonado não se distingue do teto fixo"; fi
  vig_c; idade "$(( 60 + h - 1 ))"
  eq "N6b um dia antes do teto escalonado (60+$h) ⇒ ainda reconfirma" "$(rcf)" "reconfirmado"
  vig_c; idade "$(( 60 + h + 1 ))"
  eq "N6b um dia depois do teto escalonado ⇒ só o founder" "$(rcf)" "teto_60d_so_founder"
}
# a chave ausente nos DOIS lados não é "igual" (chamada direta ao writer com a ficha de hoje sem a chave)
check_chave() {
  vig_c; idade 11
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite_proposta SET ficha = ficha - 'situacao_cadastral' WHERE status = 'aprovada' AND grupo_user_id = '$C'\$q\$)" >/dev/null
  eq "K1 chave ausente na ficha de hoje E na de origem ⇒ não reconfirma" \
     "$(q "SELECT private.credito_reconfirmar_limite('$C', l, public.credito_ficha('$C') - 'situacao_cadastral', 0, ARRAY[]::text[]) ->> 'motivo' FROM public.credito_limite l WHERE l.grupo_user_id = '$C'")" \
     "ficha_sem_chave:situacao_cadastral"
  eq "K1 nada gravado" "$(nrc)" "0"
}
# sem a FK, a reconfirmação órfã (vigente recriado com a MESMA versão) não pode valer
check_orfa() {
  vig_c; idade 11
  eq "O1 reconfirma a v1" "$(rcf)" "reconfirmado"
  idade 20
  local r1; r1=$(q "SELECT private.credito_limite_fresco_em(grupo_user_id, versao, ficha_calculada_em) > now() - interval '1 day' FROM public.credito_limite WHERE grupo_user_id = '$C'")
  eq "O1 controle: a reconfirmação da MESMA aprovação conta" "$r1" "t"
  # o vigente some e renasce v1 por OUTRA aprovação (a trilha da v1 antiga fica: não há mais CASCADE)
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite SET origem_proposta_id = gen_random_uuid() WHERE grupo_user_id = '$C'\$q\$)" >/dev/null
  eq "O2 trilha órfã (mesma versão, outra origem) NÃO renova a frescura" \
     "$(q "SELECT private.credito_limite_fresco_em(grupo_user_id, versao, ficha_calculada_em) < now() - interval '19 days' FROM public.credito_limite WHERE grupo_user_id = '$C'")" "t"
}
# a reconfirmação dentro do lote (transação longa) NÃO trava a aprovação do founder
check_concorrencia() {
  vig_c; idade 13
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_avaliacao SET ultima_proposta_em = now() - interval '8 days' WHERE raiz = '$C'\$q\$)" >/dev/null
  q "SELECT public.t_claim(5, '$T2');" >/dev/null
  local pid; pid=$(q "SELECT public.t_registra('$T2', '$C', 3300, 21, 'baixo', jsonb_set(public.credito_ficha('$C'), '{limite_versao_base}', '1'));")
  tem "Z0 há proposta pendente sobre a v1" "$(q "SELECT status FROM public.credito_limite_proposta WHERE id = '$pid'")" "pendente"
  # sessão A = o lote: reconfirma e segura a transação aberta
  PGAPPNAME=z_lote_a P -tA -q > "$SAB/za.log" 2>&1 <<SQL &
BEGIN;
SELECT 'A:' || (private.credito_reduzir_limite('$C') -> 'reconfirmacao' ->> 'reconfirmado');
SELECT pg_sleep(6);
COMMIT;
SQL
  local apid=$!
  # B só entra quando A já reconfirmou e está dormindo DENTRO da transação
  # controle: B só segue com A (identificada pelo application_name) DORMINDO dentro da transação — se a
  # espera esgotar, o check fica VERMELHO aqui (nunca um verde porque B rodou sem contenção)
  local dorme; dorme=$(q "SELECT public.t_espera_a()")
  local b; b=$(lucas "SET lock_timeout = '1500ms'; SELECT public.t_trym(\$x\$SELECT public.credito_aprovar_proposta('$pid')\$x\$)")
  wait "$apid" || true
  eq "Z0b controle: B entrou com A dormindo dentro da transação" "$dorme" "t"
  tem "Z1 controle: A reconfirmou dentro da transação longa" "$(cat "$SAB/za.log")" "A:true"
  ZB_ULTIMO="$b"   # a K4 exige que o vermelho venha do lock (55P03), não de outro assert
  eq "Z2 a aprovação do founder NÃO espera o lote (lock_timeout 1,5 s)" "$b" "OK"
  eq "Z2 aprovada: v2" "$(vg $C | cut -d/ -f4)" "v2"
}
check_ficha_mudou() {
  vig_c; idade 11
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite_proposta SET ficha = ficha || '{\"estado_historico\":\"historico_inconclusivo\"}' WHERE status = 'aprovada' AND grupo_user_id = '$C'\$q\$)" >/dev/null
  eq "N7 o que o founder viu mudou ⇒ não reconfirma" "$(rcf)" "ficha_mudou:estado_historico"
}
check_vencidos_cresceu() {
  vig_c; idade 11
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_limite_proposta SET ficha = ficha || '{\"n_titulos_vencidos_15d\":-1}' WHERE status = 'aprovada' AND grupo_user_id = '$C'\$q\$)" >/dev/null
  eq "N8 vencidos ≥ 15 d cresceram desde a aprovação ⇒ não reconfirma" "$(rcf)" "vencidos_15d_cresceu"
}
check_escalonamento() {
  eq "E1 escalonamento 0..3 cobre os 4 dias em 400 raízes" \
     "$(q "SELECT min(d) || '/' || max(d) || '/' || count(DISTINCT d) FROM (SELECT private.credito_escalonamento(gen_random_uuid(), 4) d FROM generate_series(1,400)) x")" "0/3/4"
  eq "E1 escalonamento 0..9 cobre os 10 dias" \
     "$(q "SELECT min(d) || '/' || max(d) || '/' || count(DISTINCT d) FROM (SELECT private.credito_escalonamento(gen_random_uuid(), 10) d FROM generate_series(1,1000)) x")" "0/9/10"
  eq "E1 estável por raiz" "$(q "SELECT private.credito_escalonamento('$C', 4) = private.credito_escalonamento('$C', 4)")" "t"
  vig_c; idade "$(( $(lim_c) - 1 ))"
  eq "E2 um dia antes do limiar da raiz ⇒ ainda fresco" "$(rcf)" "ainda_fresco"
}
# o laço da IA: vigente íntegro só volta quando não se reconfirmou a tempo (12 d) ou perto dos 60 d
check_ia() {
  vig_c
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_avaliacao SET ultima_proposta_em = now() - interval '8 days' WHERE raiz = '$C'\$q\$)" >/dev/null
  eq "I1 vigente íntegro e fresco fica fora do laço" "$(q "SELECT public.t_claim(5, '$T2');")" ""
  idade 13
  eq "I2 13 d sem reconfirmação ⇒ volta à IA" "$(q "SELECT public.t_claim(5, '$T2');")" "$C"
  local pid; pid=$(q "SELECT public.t_registra('$T2', '$C', 3300, 21, 'baixo', jsonb_set(public.credito_ficha('$C'), '{limite_versao_base}', '1'));")
  tem "I3 registrar aceita a proposta sobre o vigente reavaliável" "$pid" "-"
  eq "I3 proposta pendente sobre a versão vigente" "$(q "SELECT status || '/' || limite_versao_base FROM public.credito_limite_proposta WHERE id = '$pid'")" "pendente/1"
  lucas "SELECT public.credito_aprovar_proposta('$pid')" >/dev/null
  eq "I4 só o founder renova pela aprovação: v2 com ficha nova" \
     "$(q "SELECT versao || '/' || (ficha_calculada_em > now() - interval '1 hour') FROM public.credito_limite WHERE grupo_user_id = '$C'")" "2/true"
}
check_ia_reconfirmado() {
  vig_c; idade 11
  eq "I5 reconfirma" "$(rcf)" "reconfirmado"
  idade 13
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_avaliacao SET ultima_proposta_em = now() - interval '8 days' WHERE raiz = '$C'\$q\$)" >/dev/null
  eq "I5 reconfirmado há pouco ⇒ fora do laço da IA mesmo com a ficha aprovada há 13 d" "$(q "SELECT public.t_claim(5, '$T2');")" ""
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_avaliacao SET token = '$T2', reivindicada_ate = now() + interval '5 minutes' WHERE raiz = '$C'\$q\$)" >/dev/null
  tem "I6 registrar recusa vigente íntegro e reconfirmado" \
      "$(q "SELECT public.t_trym(\$x\$SELECT public.t_registra('$T2', '$C', 3300, 21, 'baixo', jsonb_set(public.credito_ficha('$C'), '{limite_versao_base}', '1'))\$x\$);")" "grupo_com_limite_vigente"
  idade 50
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_avaliacao SET token = NULL, reivindicada_ate = NULL WHERE raiz = '$C'\$q\$)" >/dev/null
  eq "I7 ficha aprovada há 50 d ⇒ volta à IA (antes do teto de 60 d)" "$(q "SELECT public.t_claim(5, '$T2');")" "$C"
}
check_lote() {
  vig_c; idade 11
  q "SELECT private.credito_reducao_lote(25, 20)" >/dev/null
  eq "L1 o lote do cron reconfirma e registra na verificação" \
     "$(q "SELECT resultado || '/' || (detalhes -> 'reconfirmacao' ->> 'reconfirmado') FROM public.credito_reducao_verificacao WHERE raiz = '$C'")" "sem_mudanca/true"
  eq "L1 trilha gravada pelo lote" "$(nrc)" "1"
}
check_acl() {
  local f
  for f in "private.credito_reconfirmar_limite('$C', NULL::public.credito_limite, '{}'::jsonb, 0, ARRAY[]::text[])" \
           "private.credito_limite_fresco_em('$C', 1, now())" "private.credito_vigente_reavaliavel('$C')" \
           "private.credito_escalonamento('$C', 4)"; do
    tem "X1 authenticated não executa ${f%%(*}" "$(como "$U" "SELECT $f")" "42501"
  done
  tem "X2 service_role não lê a trilha" "$(comorole service_role "SELECT count(*) FROM public.credito_limite_reconfirmacao")" "42501"
  tem "X2 authenticated não lê a trilha" "$(como "$L" "SELECT count(*) FROM public.credito_limite_reconfirmacao")" "42501"
  tem "X4 builder Lovable (sandbox_exec) não lê a trilha" "$(comorole sandbox_exec_teste "SELECT count(*) FROM public.credito_limite_reconfirmacao")" "42501"
  tem "X4 builder Lovable não escreve na trilha" "$(comorole sandbox_exec_teste "INSERT INTO public.credito_limite_reconfirmacao VALUES ('$C', 1, now(), '{}', '$C', now())")" "42501"
  tem "X4 builder Lovable não executa a frescura" "$(comorole sandbox_exec_teste "SELECT private.credito_limite_fresco_em('$C', 1, now())")" "42501"
  tem "X3 service_role não reconfirma" "$(comorole service_role "SELECT private.credito_reconfirmar_limite('$C', NULL::public.credito_limite, '{}'::jsonb, 0, ARRAY[]::text[])")" "42501"
}

TODOS=(check_fresco check_reconfirma check_gate check_teto check_teto_prazo check_vencido_novo check_aviso
       check_revisavel check_60d check_60d_escalonado check_ficha_mudou check_vencidos_cresceu check_escalonamento
       check_ia check_ia_reconfirmado check_lote check_acl check_chave check_orfa check_concorrencia)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

# ══════════════════════════════════════════════════════════════════
# ZONA 5 — FALSIFICAÇÃO (espelho em $SAB; nunca supabase/migrations/). Controle verde na MESMA
# invocação; cada sabotagem é UMA camada e o check-alvo tem de ficar VERMELHO; restaura com a MIGR
# sem a guarda (o corpo sabotado, com razão, não passa nela).
# ══════════════════════════════════════════════════════════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
sem_guarda
# restaura = a MIGR e a corretiva, na ordem do apply (a MIGR sozinha recria os corpos antigos)
restaura() { { P -q -1 -f "$SAB/r.sql" && P -q -1 -f "$SAB/rc.sql"; } > "$SAB/r.log" 2>&1 || { echo "  ⚠️  restauração falhou: $(head -c 300 "$SAB/r.log")"; FAIL=$((FAIL+1)); }; }
sabota() { # rótulo check velho novo
  local rot="$1" chk="$2"
  espelho "$3" "$4" || { echo "  ⚠️  $rot: trecho não achado"; FAIL=$((FAIL+1)); return; }
  python3 - "$SAB/m.sql" ${SEM_POS:+x} <<'PY'
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
a = t.index("DO $guarda$"); b = t.index("$guarda$;", a + 12) + len("$guarda$;")
t = t[:a] + t[b:]
if len(sys.argv) > 2:   # SEM_POS: a camada comportamental sem a pós-condição na frente
    a = t.index("DO $pos$"); b = t.index("$pos$;", a + 9) + len("$pos$;")
    t = t[:a] + t[b:]
open(p, "w", encoding="utf-8").write(t)
PY
  if ! P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $rot: espelho não aplicou — $(head -c 300 "$SAB/s.log")"; FAIL=$((FAIL+1)); return
  fi
  # espelho da MIGR recria os corpos antigos das funções da corretiva: a corretiva volta por cima
  local rcf_sql="$SAB/rc.sql"; [ -n "${SEM_POS:-}" ] && rcf_sql="$SAB/rcs.sql"
  if [ "${ALVO:-R}" != C ] && ! P -q -1 -f "$rcf_sql" > "$SAB/s2.log" 2>&1; then
    echo "  ⚠️  $rot: corretiva não re-aplicou sobre o espelho — $(head -c 300 "$SAB/s2.log")"; FAIL=$((FAIL+1)); return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$chk"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $rot: $chk ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $rot: $chk continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
ALVO=C sabota "S1 sem o teto de limite" check_teto "IF (p_f ->> 'teto_limite_brl') IS NULL OR p_l.limite_brl > (p_f ->> 'teto_limite_brl')::numeric THEN" "IF false THEN"
ALVO=C sabota "S2 sem o teto de prazo" check_teto_prazo "IF (p_f ->> 'teto_prazo_dias') IS NULL OR p_l.prazo_max_dias > (p_f ->> 'teto_prazo_dias')::integer THEN" "IF false THEN"
ALVO=C sabota "S3 sem o vencido novo" check_vencido_novo "  IF p_novos IS DISTINCT FROM 0 THEN" "  IF false THEN"
ALVO=C sabota "S4 sem os avisos" check_aviso "  IF cardinality(COALESCE(p_avisos, ARRAY[]::text[])) > 0 THEN" "  IF false THEN"
ALVO=C sabota "S5 reconfirma vigente reduzido" check_revisavel "  IF private.credito_vigente_revisavel(p_raiz) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vigente_revisavel');" "  IF false THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vigente_revisavel');"
ALVO=C SEM_POS=1 sabota "S6 sem o teto de 60 d" check_60d "  IF p_l.ficha_calculada_em < now() - make_interval(days => 60 + private.credito_escalonamento(p_raiz, 10)) THEN" "  IF false THEN"
# ── corretiva 20261130090000: cada camada nova morde sozinha ──
ALVO=C SEM_POS=1 sabota "K1 sem exigir a chave nos dois lados" check_chave "    IF NOT (p_f ? v_k AND v_fo ? v_k) THEN" "    IF false THEN"
ALVO=C SEM_POS=1 sabota "K2 frescura aceita a trilha órfã (sem casar a origem)" check_orfa "                                                 AND l.origem_proposta_id = rc.origem_proposta_id" ""
ALVO=C SEM_POS=1 sabota "K3 teto de volta a 60 d fixo" check_60d_escalonado "  IF p_l.ficha_calculada_em < now() - make_interval(days => 60 + private.credito_escalonamento(p_raiz, 10)) THEN" "  IF p_l.ficha_calculada_em < now() - interval '60 days' THEN"
ALVO=C SEM_POS=1 sabota "K4 a FK de volta (lock de linha no vigente)" check_concorrencia "-- ── 4. Pós-condição ──" "ALTER TABLE public.credito_limite_reconfirmacao ADD FOREIGN KEY (raiz) REFERENCES public.credito_limite(grupo_user_id) ON DELETE CASCADE;
-- ── 4. Pós-condição ──"
ZB_ULTIMO=""; ALVO=C SEM_POS=1 sabota "K4b (marca do ramo) a FK de volta" check_concorrencia "-- ── 4. Pós-condição ──" "ALTER TABLE public.credito_limite_reconfirmacao ADD FOREIGN KEY (raiz) REFERENCES public.credito_limite(grupo_user_id) ON DELETE CASCADE;
-- ── 4. Pós-condição ──"
case "$ZB_ULTIMO" in *55P03*) echo "  ✅ K4b mordeu pela marca certa: a aprovação estourou o lock_timeout (55P03)"; SABS=$((SABS+1));;
  *) echo "  ❌ K4b o vermelho não veio do lock (B=[$ZB_ULTIMO])"; FAIL=$((FAIL+1));; esac
ALVO=C sabota "S7 sem conferir o que o founder viu" check_ficha_mudou "    IF (p_f -> v_k) IS DISTINCT FROM (v_fo -> v_k) THEN" "    IF false THEN"
ALVO=C sabota "S8 sem conferir vencidos ≥ 15 d" check_vencidos_cresceu "     OR (p_f ->> 'n_titulos_vencidos_15d')::integer > (v_fo ->> 'n_titulos_vencidos_15d')::integer THEN" "     OR false THEN"
# na corretiva a versão é casada em 2 lugares (WHERE e JOIN com o vigente) — uma camada só, sabotada inteira
ALVO=C SEM_POS=1 sabota "S9 frescura sem casar a versão" check_gate "                                                 AND l.versao = rc.versao
                                                 AND l.origem_proposta_id = rc.origem_proposta_id
                    WHERE rc.raiz = p_raiz AND rc.versao = p_versao));" "                                                 AND l.origem_proposta_id = rc.origem_proposta_id
                    WHERE rc.raiz = p_raiz));"
ALVO=C sabota "S10 sem o limiar escalonado (regrava sempre)" check_reconfirma "  IF v_fresco >= now() - make_interval(days => 7 + private.credito_escalonamento(p_raiz, 4)) THEN" "  IF false THEN"
ALVO=C sabota "S11 reconfirmação escreve no vigente (lava a ficha)" check_reconfirma "  RETURN jsonb_build_object('reconfirmado', true, 'reconfirmada_em', v_em, 'versao', p_l.versao);" "  PERFORM public.t_forca('UPDATE public.' || 'credito_limite SET ficha_calculada_em = now() WHERE grupo_user_id = ' || quote_literal(p_raiz));
  RETURN jsonb_build_object('reconfirmado', true, 'reconfirmada_em', v_em, 'versao', p_l.versao);"
sabota "S12 IA não volta aos 12 d" check_ia "                           < now() - interval '12 days'" "                           < now() - interval '120 days'"
sabota "S13 IA não volta perto dos 60 d" check_ia_reconfirmado "                           < now() - make_interval(days => 40 + private.credito_escalonamento(p_raiz, 10))));" "                           < now() - make_interval(days => 400)));"
SEM_POS=1 sabota "S14 registrar volta ao escopo antigo (só revisável)" check_ia "IF FOUND AND NOT (private.credito_vigente_reavaliavel(p_raiz)" "IF FOUND AND NOT (private.credito_vigente_revisavel(p_raiz)"
SEM_POS=1 sabota "S15 ACL das funções novas abertas" check_acl '    EXECUTE format('\''REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role'\'', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = to_regprocedure(f) AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('\''REVOKE ALL ON FUNCTION %s FROM %s'\'', f, g.papel);
    END LOOP;' '    EXECUTE format('\''GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role'\'', f);'
SEM_POS=1 sabota "S16 tabela sem o laço aclexplode (default privilege do builder fica)" check_acl '  REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM PUBLIC, anon, authenticated, service_role;
  FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
             FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
            WHERE c.oid = '\''public.credito_limite_reconfirmacao'\''::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
    EXECUTE format('\''REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM %s'\'', g.papel);
  END LOOP;' '  -- o default privilege do builder ao criar a tabela (sandbox_exec: SELECT, INSERT), sem o laço que o tira
  GRANT SELECT, INSERT ON TABLE public.credito_limite_reconfirmacao TO sandbox_exec_teste;
  REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM PUBLIC, anon, authenticated, service_role;'
# a pós-condição, por si, aborta as mesmas sabotagens (camada própria)
sabota_aplica() { # rótulo velho novo
  espelho "$2" "$3" || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1)); restaura
  else case "$(cat "$SAB/s.log")" in *"POS FALHOU"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: abortou por outro motivo — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1));; esac; fi
}
sabota_aplica 'P14 registrar volta ao escopo antigo (só revisável) (pós-condição)' 'IF FOUND AND NOT (private.credito_vigente_reavaliavel(p_raiz)' 'IF FOUND AND NOT (private.credito_vigente_revisavel(p_raiz)'
sabota_aplica 'P15 ACL das funções novas abertas (pós-condição)' '    EXECUTE format('\''REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role'\'', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = to_regprocedure(f) AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('\''REVOKE ALL ON FUNCTION %s FROM %s'\'', f, g.papel);
    END LOOP;' '    EXECUTE format('\''GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role'\'', f);'
sabota_aplica 'P16 tabela sem o laço aclexplode (pós-condição)' '  REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM PUBLIC, anon, authenticated, service_role;
  FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
             FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
            WHERE c.oid = '\''public.credito_limite_reconfirmacao'\''::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
    EXECUTE format('\''REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM %s'\'', g.papel);
  END LOOP;' '  -- o default privilege do builder ao criar a tabela (sandbox_exec: SELECT, INSERT), sem o laço que o tira
  GRANT SELECT, INSERT ON TABLE public.credito_limite_reconfirmacao TO sandbox_exec_teste;
  REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM PUBLIC, anon, authenticated, service_role;'
ALVO=C sabota_aplica 'PK a FK de volta (pós-condição da corretiva)' "-- ── 4. Pós-condição ──" "ALTER TABLE public.credito_limite_reconfirmacao ADD FOREIGN KEY (raiz) REFERENCES public.credito_limite(grupo_user_id) ON DELETE CASCADE;
-- ── 4. Pós-condição ──"
ALVO=C sabota_aplica 'PA frescura aberta ao authenticated (pós-condição da corretiva re-confere o ACL)' "-- ── 4. Pós-condição ──" "GRANT EXECUTE ON FUNCTION private.credito_limite_fresco_em(uuid,integer,timestamp with time zone) TO authenticated;
-- ── 4. Pós-condição ──"
ALVO=C sabota_aplica 'PC writer sem a chave nos dois lados (pós-condição da corretiva)' "    IF NOT (p_f ? v_k AND v_fo ? v_k) THEN" "    IF NOT (true) AND false THEN"
echo "falsificação: $SABS sabotagens mordidas · FAIL=$FAIL"
[ "$FAIL" = 0 ] || exit 1
echo "TUDO VERDE: PASS=$PASS · $SABS sabotagens"
