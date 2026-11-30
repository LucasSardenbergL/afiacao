#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════╗
# PROVA PG17 — crédito-IA rodada 2 PR 5: pacote P (prazo honrado ≤ 0 = ausente, teto mínimo de um degrau, fila com a redução automática, reavaliar grupo).
# Migration sob prova: 20261129230000_credito_pacote_p_calibracao.sql (a MIGP), sobre o PR 3 (a MIGF) aplicado.
# Base: cadeia REAL de prod (base 7 + sombra v2 + PR 4 + 5b); a guarda de md5 da MIGR prova repo = prod.
# Rode: bash db/test-credito-pacote-p.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-pacote-p.sh
# ╚══════════════════════════════════════════════════════════════════╝
set -euo pipefail

# ── arranque PG17 descartável (idêntico em todos os harnesses; contorna keg-only do brew) ──
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"   # PGBIN portátil (Mac brew / CI apt)
PORT="${PGPORT_TEST:-5497}"
SLUG="credito-pacote-p"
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

MIGF="$REPO_ROOT/supabase/migrations/20261129220000_credito_ficha_uma_passada_lote_57014.sql"
QUIETO=0; PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); [ "$QUIETO" = 1 ] || echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); [ "$QUIETO" = 1 ] || echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
tem() { case "$2" in *"$3"*) ok "$1 ($3)";; *) bad "$1 — esperado conter [$3], veio [$2]";; esac; }
q()   { P -tA -q -c "$1" || echo "ERRO_SQL"; }

# ── a ficha ANTIGA (o corpo de prod, renomeado) fica como oráculo do diferencial ──
eq "G0 corpos da cadeia do repo = PROD (md5 prosrc, psql-ro 2026-11-29)" \
   "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.credito_ficha(uuid)'::regprocedure")/$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.credito_aprovar_propostas_lote(uuid[],text)'::regprocedure")" \
   "5ccf05740093f97b730bef9d408a9a1f/38c42ca0f28e979d6f98eafd0c527ce1"
q "DO \$d\$ BEGIN EXECUTE replace(pg_get_functiondef('public.credito_ficha(uuid)'::regprocedure),
     'FUNCTION public.credito_ficha(', 'FUNCTION public.credito_ficha_antiga('); END \$d\$;" >/dev/null

python3 - "$MIGF" "$SAB/g.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'5ccf05740093f97b730bef9d408a9a1f'", "'0ccf05740093f97b730bef9d408a9a1f'", 1))
PY
if P -q -1 -f "$SAB/g.sql" > "$SAB/g.log" 2>&1; then bad "G1 guarda não pegou drift"
else tem "G1 guarda aborta com corpo de prod divergente" "$(cat "$SAB/g.log")" "GUARDA credito-ficha-lote"; fi
if P -q -1 -f "$MIGF" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (guarda + corpos + pós-condição)"
else bad "A0 migration falhou: $(grep -v NOTICE "$SAB/a.log" | head -c 900)"; exit 1; fi
echo "md5 novos: ficha=$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.credito_ficha(uuid)'::regprocedure") lote=$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.credito_aprovar_propostas_lote(uuid[],text)'::regprocedure")"
if P -q -1 -f "$MIGF" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente"
else bad "A0b re-aplicar falhou: $(grep -v NOTICE "$SAB/a2.log" | head -c 400)"; fi

# ── semeadura aleatória reprodutível: grupos com 1–3 pares (às vezes via alias), títulos de todo
#    status/categoria/data/valor (com NULLs), baixas de título e de conta-corrente, NULL e na fronteira ──
P -q <<'SQL'
CREATE TABLE public.t_raiz (raiz uuid PRIMARY KEY);
CREATE FUNCTION public.t_semeia(p_seed double precision, p_n integer) RETURNS void LANGUAGE plpgsql
SET session_replication_role = replica AS $f$
DECLARE
  i int; k int; j int; v_r uuid; v_u uuid; v_co text; v_cod bigint; v_lanc bigint := 0; v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_em date; v_st text; v_peq boolean;
BEGIN
  PERFORM setseed(p_seed);
  DELETE FROM public.t_raiz; DELETE FROM public.v_titulo_baixas; DELETE FROM public.fin_contas_receber;
  DELETE FROM public.omie_customer_account_map; DELETE FROM public.customer_canonical_alias; DELETE FROM public.profiles;
  -- CR em dia nas 3 empresas (sem isto NENHUMA ficha tem evidência suficiente e o ramo dos tetos não roda);
  -- semente NEGATIVA deixa a colacor defasada (o ramo sync_defasado / sem evidência entra no diferencial)
  DELETE FROM public.sync_state;
  INSERT INTO public.sync_state VALUES ('oben','fin_cr_incremental_ok',now() - interval '1 hour'),
    ('colacor','fin_cr_incremental_ok',now() - CASE WHEN p_seed < 0 THEN interval '3 days' ELSE interval '1 hour' END),
    ('colacor_sc','fin_cr_incremental_ok',now() - interval '1 hour');
  FOR i IN 1..p_n LOOP
    v_r := gen_random_uuid();
    v_peq := random() < 0.25;   -- cliente de compra miúda (compra média < R$ 33): o teto 0 do pacote P
    INSERT INTO public.t_raiz VALUES (v_r);
    INSERT INTO public.profiles VALUES (v_r, 'g' || i, NULL,
      (ARRAY['12345678000190','11.222.333/0001-44','', NULL, '123.456.789-00'])[1 + floor(random() * 5)::int]);
    FOR k IN 1..(1 + floor(random() * 3)::int) LOOP
      v_co := (ARRAY['oben','colacor','colacor_sc'])[1 + floor(random() * 3)::int];
      v_cod := (i * 10 + k)::bigint;
      v_u := v_r;
      IF random() < 0.3 THEN
        v_u := gen_random_uuid();
        INSERT INTO public.customer_canonical_alias VALUES (v_u, v_r, 'active');
      END IF;
      INSERT INTO public.omie_customer_account_map(user_id, account, omie_codigo_cliente) VALUES (v_u, v_co, v_cod);
      FOR j IN 1..floor(random() * 14)::int LOOP
        v_lanc := v_lanc + 1;
        v_st := (ARRAY['RECEBIDO','RECEBIDO','RECEBIDO','A VENCER','ATRASADO','CANCELADO',NULL,'VENCE HOJE','PAGTO PARCIAL'])[1 + floor(random() * 9)::int];
        v_em := CASE WHEN random() < 0.05 THEN NULL ELSE v_hoje - floor(random() * 420)::int END;
        INSERT INTO public.fin_contas_receber(company, omie_codigo_cliente, omie_codigo_lancamento, status_titulo,
          data_emissao, data_vencimento, valor_documento, saldo, categoria_codigo, ausente_omie_desde)
        VALUES (v_co, v_cod, v_lanc, v_st, v_em,
          CASE WHEN random() < 0.05 THEN NULL ELSE COALESCE(v_em, v_hoje - 30) + floor(random() * 100)::int - 10 END,
          CASE WHEN random() < 0.05 THEN NULL WHEN v_peq OR random() < 0.1 THEN round((1 + random() * 14)::numeric, 2) ELSE round((random() * 5000)::numeric, 2) END,
          CASE WHEN v_st = 'RECEBIDO' THEN 0 ELSE round((random() * 3000)::numeric, 2) END,
          (ARRAY['1.01.01','1.01.03','1.02.01',NULL])[1 + floor(random() * 4)::int],
          CASE WHEN random() < 0.1 THEN now() END);
        -- 0..2 baixas por título: a de título (CR) na maioria, às vezes CP/conta-corrente/NULL,
        -- datas de 0 a 420 d (cruza a fronteira de 365)
        FOR k IN 1..floor(random() * 3)::int LOOP
          INSERT INTO public.v_titulo_baixas VALUES (v_co, v_lanc,
            CASE WHEN random() < 0.9 THEN 'CR' ELSE 'CP' END,
            CASE WHEN random() < 0.07 THEN NULL ELSE v_hoje - floor(random() * 420)::int END,
            CASE WHEN random() < 0.85 THEN 'titulo' ELSE 'conta_corrente' END);
        END LOOP;
      END LOOP;
    END LOOP;
  END LOOP;
END $f$;
-- diferencial: quantas fichas diferem (sem calculada_em) e a 1ª chave divergente, para o log
CREATE FUNCTION public.t_diff() RETURNS text LANGUAGE sql AS $f$
  WITH x AS (SELECT r.raiz, public.credito_ficha(r.raiz) - 'calculada_em' AS n,
                    public.credito_ficha_antiga(r.raiz) - 'calculada_em' AS a FROM public.t_raiz r)
  SELECT count(*) FILTER (WHERE n IS DISTINCT FROM a) || '/' || count(*) ||
         COALESCE(' ' || (SELECT string_agg(k, ',') FROM (SELECT e.key k FROM x, jsonb_each(x.a) e
                            WHERE x.n -> e.key IS DISTINCT FROM e.value GROUP BY e.key ORDER BY e.key LIMIT 4) z), '')
    FROM x;
$f$;
SQL

P -q <<'SQL'
CREATE FUNCTION public.t_forca(p_sql text) RETURNS void LANGUAGE plpgsql SET session_replication_role = replica AS $f$
BEGIN EXECUTE p_sql; END $f$;
CREATE FUNCTION public.t_trym(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE || ':' || SQLERRM; END $f$;
GRANT EXECUTE ON FUNCTION public.t_trym(text) TO PUBLIC;
SQL
lucas() { { P -tA -q -c "SELECT set_config('request.jwt.claims', '{\"sub\":\"$L\"}', false);" -c "$1" || echo "ERRO_SQL"; } | tail -1; }

# ══ o pacote P sobre o PR 3 ══════════════════════════════════════════════════════════════
MIGP="$REPO_ROOT/supabase/migrations/20261129230000_credito_pacote_p_calibracao.sql"
q "DO \$d\$ BEGIN EXECUTE replace(pg_get_functiondef('public.credito_ficha(uuid)'::regprocedure),
     'FUNCTION public.credito_ficha(', 'FUNCTION public.credito_ficha_pr3('); END \$d\$;" >/dev/null
espelho() { python3 - "$MIGP" "$SAB/m.sql" "$1" "$2" "${3:-}" <<'PY'
import sys
src, dst, velho, novo, guarda = sys.argv[1:6]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
t = t.replace(velho, novo)
if not guarda:
    a = t.index("DO $guarda$"); b = t.index("$guarda$;", a + 12) + len("$guarda$;")
    t = t[:a] + t[b:]
open(dst, "w", encoding="utf-8").write(t)
PY
}
espelho "'a9b7dfc2c5069a92fc88088e5fa6df07'" "'09b7dfc2c5069a92fc88088e5fa6df07'" com_guarda
if P -q -1 -f "$SAB/m.sql" > "$SAB/g.log" 2>&1; then bad "GP guarda não pegou ficha que não é a do PR 3"
else tem "GP guarda exige a ficha do PR 3" "$(cat "$SAB/g.log")" "GUARDA credito-pacote-p"; fi
if P -q -1 -f "$MIGP" > "$SAB/a.log" 2>&1; then ok "AP migration aplica"
else bad "AP migration falhou: $(grep -v NOTICE "$SAB/a.log" | head -c 900)"; exit 1; fi
echo "md5 novos: ficha=$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.credito_ficha(uuid)'::regprocedure") fila=$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.credito_fila_propostas(text)'::regprocedure")"
if P -q -1 -f "$MIGP" > "$SAB/a2.log" 2>&1; then ok "APb re-aplicação idempotente"
else bad "APb re-aplicar falhou: $(grep -v NOTICE "$SAB/a2.log" | head -c 400)"; fi

# diferença nova × PR 3: só nas 3 chaves, e cada uma pelo motivo certo. Devolve
# "<n_injustificadas>|<n_honrado>|<n_teto>" — injustificada = qualquer outra diferença.
P -q <<'SQL'
CREATE FUNCTION public.t_diff_p() RETURNS text LANGUAGE sql AS $f$
  WITH x AS (SELECT public.credito_ficha(r.raiz) - 'calculada_em' AS n,
                    public.credito_ficha_pr3(r.raiz) - 'calculada_em' AS a FROM public.t_raiz r),
  c AS (
    SELECT (x.n - ARRAY['maior_prazo_honrado_dias','teto_prazo_dias','teto_limite_brl'])
             IS DISTINCT FROM (x.a - ARRAY['maior_prazo_honrado_dias','teto_prazo_dias','teto_limite_brl']) AS outra,
           -- honrado: só ≤ 0 → NULL; o resto igual
           (x.n -> 'maior_prazo_honrado_dias') IS DISTINCT FROM (x.a -> 'maior_prazo_honrado_dias') AS d_hon,
           (x.n -> 'maior_prazo_honrado_dias') IS DISTINCT FROM (x.a -> 'maior_prazo_honrado_dias')
             AND NOT ((x.a ->> 'maior_prazo_honrado_dias')::int <= 0 AND x.n -> 'maior_prazo_honrado_dias' = 'null'::jsonb) AS hon_ruim,
           -- teto de prazo: só muda quando o honrado virou NULL, e então vale a regra do ausente
           (x.n -> 'teto_prazo_dias') IS DISTINCT FROM (x.a -> 'teto_prazo_dias')
             AND NOT ((x.a ->> 'maior_prazo_honrado_dias')::int <= 0 AND (x.n ->> 'teto_prazo_dias')::int = 28) AS tp_ruim,
           -- teto de limite: só 0 → 100, com evidência e cadastro não irregular, sem piso
           (x.n -> 'teto_limite_brl') IS DISTINCT FROM (x.a -> 'teto_limite_brl') AS d_teto,
           (x.n -> 'teto_limite_brl') IS DISTINCT FROM (x.a -> 'teto_limite_brl')
             AND NOT ((x.a ->> 'teto_limite_brl')::numeric = 0 AND (x.n ->> 'teto_limite_brl')::numeric = 100
                      AND (x.a ->> 'evidencia_suficiente')::boolean AND x.a ->> 'situacao_cadastral' <> 'irregular'
                      AND x.a ->> 'piso_estado' = 'livre' AND x.a ->> 'estado_historico' = 'com_historico') AS teto_ruim,
           -- teto 0 que DEVIA ter subido e não subiu
           (x.a ->> 'teto_limite_brl')::numeric = 0 AND (x.n ->> 'teto_limite_brl')::numeric = 0
             AND (x.a ->> 'evidencia_suficiente')::boolean AND x.a ->> 'situacao_cadastral' <> 'irregular'
             AND x.a ->> 'piso_estado' = 'livre' AND x.a ->> 'estado_historico' = 'com_historico' AS teto_faltou,
           (x.n ->> 'maior_prazo_honrado_dias')::int <= 0 AS hon_ficou
      FROM x)
  SELECT count(*) FILTER (WHERE outra OR hon_ruim OR tp_ruim OR teto_ruim OR teto_faltou OR hon_ficou) || '|' ||
         count(*) FILTER (WHERE d_hon) || '|' || count(*) FILTER (WHERE d_teto) FROM c;
$f$;
SQL
SEEDS="0.11 0.42 -0.73"
check_calibracao() {
  local s r; for s in $SEEDS; do
    q "SELECT public.t_semeia($s, 150)" >/dev/null
    r=$(q "SELECT public.t_diff_p()")
    eq "P1 seed $s: nova × PR 3 só difere pelos 2 motivos do pacote (injustificadas)" "${r%%|*}" "0"
  done
  q "SELECT public.t_semeia(0.42, 150)" >/dev/null
  r=$(q "SELECT public.t_diff_p()")
  local hon teto; hon=$(echo "$r" | cut -d'|' -f2); teto=$(echo "$r" | cut -d'|' -f3)
  if [ "${hon:-0}" -gt 0 ]; then ok "P2 o sorteio exercita o honrado ≤ 0 → ausente ($hon grupos)"; else bad "P2 nenhum grupo com honrado ≤ 0 (o diferencial não prova nada)"; fi
  local semev; semev=$(q "SELECT public.t_semeia(-0.73, 150); SELECT count(*) FROM public.t_raiz r WHERE (public.credito_ficha_pr3(r.raiz) ->> 'teto_limite_brl')::numeric = 0 AND public.credito_ficha_pr3(r.raiz) ->> 'estado_historico' = 'com_historico' AND public.credito_ficha_pr3(r.raiz) ->> 'piso_estado' = 'livre' AND NOT (public.credito_ficha_pr3(r.raiz) ->> 'evidencia_suficiente')::boolean")
  if [ "${semev:-0}" -gt 0 ]; then ok "P3b há teto 0 SEM evidência no sorteio — o piso de R$ 100 não pode alcançá-lo ($semev)"; else bad "P3b nenhum teto 0 sem evidência (a exigência de evidência não é exercitada)"; fi
  if [ "${teto:-0}" -gt 0 ]; then ok "P3 o sorteio exercita o teto mínimo de R$ 100 ($teto grupos)"; else bad "P3 nenhum grupo com teto 0 elegível (o diferencial não prova nada)"; fi
}
check_fila() {
  tem "P4 a fila aceita a redução automática (gestor)" \
      "$(P -tA -q -c "SELECT set_config('request.jwt.claims', '{\"sub\":\"$L\"}', false);" -c "SELECT public.t_trym(\$x\$SELECT count(*) FROM public.credito_fila_propostas('aplicada_auto_reducao')\$x\$)" | tail -1)" "OK"
  tem "P4 status inventado continua recusado" \
      "$(P -tA -q -c "SELECT set_config('request.jwt.claims', '{\"sub\":\"$L\"}', false);" -c "SELECT public.t_trym(\$x\$SELECT count(*) FROM public.credito_fila_propostas('xyz')\$x\$)" | tail -1)" "22023"
}
check_reavaliar() {
  q "SELECT public.t_semeia(0.11, 10)" >/dev/null
  local r tok; r=$(q "SELECT raiz FROM public.t_raiz ORDER BY raiz LIMIT 1")
  q "SELECT public.t_forca(\$q\$DELETE FROM public.credito_avaliacao;
     INSERT INTO public.credito_avaliacao (raiz, ultima_proposta_em, proxima_tentativa_em, tentativas) VALUES ('$r', now() - interval '1 day', now() + interval '3 hours', 4)\$q\$)" >/dev/null
  tem "P5 quem não é aprovador recebe 42501" "$(q "SELECT public.t_trym(\$x\$SELECT public.credito_reavaliar_grupo('$r')\$x\$)")" "42501"
  eq "P5 aprovador recoloca a raiz" "$(lucas "SELECT public.credito_reavaliar_grupo('$r') ->> 'recolocada'")" "true"
  eq "P5 data, backoff e tentativas zerados" \
     "$(q "SELECT (ultima_proposta_em IS NULL) || '/' || (proxima_tentativa_em IS NULL) || '/' || tentativas FROM public.credito_avaliacao WHERE raiz = '$r'")" "true/true/0"
  tok=$(q "SELECT gen_random_uuid()")
  q "SELECT public.t_forca(\$q\$UPDATE public.credito_avaliacao SET token = '$tok', reivindicada_ate = now() + interval '5 minutes', ultima_proposta_em = now() WHERE raiz = '$r'\$q\$)" >/dev/null
  eq "P6 reivindicação VIVA da edge não é tocada" \
     "$(lucas "SELECT public.credito_reavaliar_grupo('$r') ->> 'motivo'")/$(q "SELECT (ultima_proposta_em IS NOT NULL) FROM public.credito_avaliacao WHERE raiz = '$r'")" "em_avaliacao_agora/t"
  eq "P6 raiz sem avaliação: diz, não inventa" "$(lucas "SELECT public.credito_reavaliar_grupo(gen_random_uuid()) ->> 'motivo'")" "sem_avaliacao"
  tem "P7 anon não executa" "$(P -tA -q -c "SET ROLE anon;" -c "SELECT public.t_trym(\$x\$SELECT public.credito_reavaliar_grupo('$r')\$x\$)" | tail -1)" "42501"
}

TODOS=(check_calibracao check_fila check_reavaliar)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
python3 - "$MIGP" "$SAB/r.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
a = t.index("DO $guarda$"); b = t.index("$guarda$;", a + 12) + len("$guarda$;")
open(sys.argv[2], "w", encoding="utf-8").write(t[:a] + t[b:])
PY
restaura() { P -q -1 -f "$SAB/r.sql" > "$SAB/r.log" 2>&1 || { echo "  ⚠️  restauração falhou"; FAIL=$((FAIL+1)); }; }
sabota() { # rótulo check velho novo
  espelho "$3" "$4" || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if ! P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $1: espelho não aplicou — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1)); return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$2"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $1: $2 ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $1: $2 continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
sabota "F1 honrado ≤ 0 continua valendo" check_calibracao "  IF v_honrado <= 0 THEN
    v_honrado := NULL;" "  IF false THEN
    v_honrado := NULL;"
sabota "F2 honrado: zera também o positivo" check_calibracao "  IF v_honrado <= 0 THEN" "  IF v_honrado <= 30 THEN"
sabota "F3 sem o teto mínimo" check_calibracao "      IF v_teto_lim = 0 AND v_evid AND v_cad IS DISTINCT FROM 'irregular' THEN
        v_teto_lim := 100;" "      IF false THEN
        v_teto_lim := 100;"
sabota "F4 teto mínimo sem exigir evidência" check_calibracao "      IF v_teto_lim = 0 AND v_evid AND v_cad IS DISTINCT FROM 'irregular' THEN" "      IF v_teto_lim = 0 THEN"
sabota "F5 fila sem o status da redução" check_fila "IF p_status IS NULL OR p_status NOT IN ('pendente','aprovada','recusada','expirada','aplicada_auto_reducao') THEN" "IF p_status IS NULL OR p_status NOT IN ('pendente','aprovada','recusada','expirada') THEN -- aplicada_auto_reducao (sabotado: só no comentário)"
sabota "F6 reavaliar sem o gate do aprovador" check_reavaliar "          AND EXISTS (SELECT 1 FROM public.credito_aprovador a WHERE a.user_id = v_uid)) THEN
    RAISE EXCEPTION 'credito_reavaliar_grupo" "          OR true) THEN NULL; END IF; IF false THEN
    RAISE EXCEPTION 'credito_reavaliar_grupo"
sabota "F7 reavaliar atropela a reivindicação viva" check_reavaliar "   WHERE raiz = p_raiz AND (token IS NULL OR reivindicada_ate IS NULL OR reivindicada_ate < now());" "   WHERE raiz = p_raiz;"
echo "falsificação: $SABS sabotagens mordidas · FAIL=$FAIL"
[ "$FAIL" = 0 ] || exit 1
echo "TUDO VERDE: PASS=$PASS · $SABS sabotagens"
