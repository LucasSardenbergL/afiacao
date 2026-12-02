#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — crédito-IA rodada 2 PR 2: a sombra reavalia o PV quando o LIMITE do grupo muda.
# Migration sob prova: supabase/migrations/20261129210000_credito_sombra_reavalia_limite.sql (a MIGL).
# Corretivas: 20261130091000 (motivo) e 20261201190000 (P2-1: limite_desatualizado × reconfirmação).
# Base = prod: base 7 + índices + sombra v2 + IA-avaliar + saúde + 5b + reconfirmação (200000/090000), migrations reais.
# A aprovação do founder entra pelo writer único da 5b (t_aprova): a real exige ficha com teto de venda.
# Rode: bash db/test-credito-sombra-limite.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-sombra-limite.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5493}"
SLUG="credito-sombra-limite"
LOC="${LC_ALL_TESTE:-C}"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
SAB="$(mktemp -d "/tmp/sab-${SLUG}.XXXXXX")"
export LC_ALL="$LOC" LANG="$LOC"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
echo "locale do banco: $LOC"
DB=modelo
PSQLB=("$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -v ON_ERROR_STOP=1)
P()  { "${PSQLB[@]}" -d "$DB" "$@"; }
Pq() { P -tA -q "$@"; }
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres modelo

MIGS5="$REPO_ROOT/supabase/migrations/20261125200000_credito_gate_v2_sombra.sql"
MIGI="$REPO_ROOT/supabase/migrations/20261125195900_credito_sombra_indices.sql"
MIGSA="$REPO_ROOT/supabase/migrations/20261126130000_credito_sombra_saude_carga_pendente.sql"

# ══ ZONA 1 — pré-requisitos (o que as migrations leem e não criam) ═══════════════════════════
P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA auth, public TO authenticated, anon, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
CREATE ROLE sandbox_exec_teste BYPASSRLS;
GRANT USAGE ON SCHEMA public TO sandbox_exec_teste;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO sandbox_exec_teste;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO sandbox_exec_teste;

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
CREATE SCHEMA IF NOT EXISTS private;
CREATE OR REPLACE FUNCTION private.cap_credito_escrever(_uid uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$ SELECT COALESCE(_uid IS NOT NULL AND public.has_role(_uid, 'master'::public.app_role), false); $function$;
REVOKE ALL ON FUNCTION private.cap_credito_escrever(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.cap_credito_escrever(uuid) TO authenticated, service_role;

-- colunas que a sombra lê, com os tipos de prod (psql-ro 2026-11-25)
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text NOT NULL DEFAULT 'oben',
  status text NOT NULL DEFAULT 'importado', total numeric, items jsonb, customer_user_id uuid,
  omie_numero_pedido text, deleted_at timestamptz, created_by uuid, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.omie_condicao_pagamento_catalogo (empresa text NOT NULL, codigo text NOT NULL, descricao text,
  num_parcelas integer, dias_parcelas text, ativo boolean DEFAULT true, ultima_sincronizacao timestamptz, PRIMARY KEY (empresa, codigo));
CREATE TABLE public.fin_contas_receber (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company text NOT NULL, omie_codigo_cliente bigint, saldo numeric, status_titulo text, data_vencimento date,
  numero_pedido text, valor_documento numeric, omie_codigo_lancamento bigint, updated_at timestamptz DEFAULT now());
CREATE TABLE public.customer_canonical_alias (
  alias_user_id uuid PRIMARY KEY, canonical_user_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'inactive' CHECK (status IN ('active','inactive','conflict')));
CREATE TABLE public.omie_customer_account_map (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, account text NOT NULL, omie_codigo_cliente bigint);
CREATE TABLE public.sync_state (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), entity_type text NOT NULL,
  account text, last_sync_at timestamptz);
-- pg_cron não roda no PG local: stub fiel ao contrato usado (schedule/unschedule/job)
-- (schema cron.job vem do stubs-supabase.sql; aqui só schedule/unschedule)
CREATE FUNCTION cron.schedule(p_jobname text, p_schedule text, p_command text) RETURNS bigint LANGUAGE sql AS
$f$ INSERT INTO cron.job (jobid, jobname, schedule, command, active, username)   -- pg_cron grava o papel que agendou
    VALUES ((SELECT COALESCE(max(jobid), 0) + 1 FROM cron.job), p_jobname, p_schedule, p_command, true, current_user) RETURNING jobid $f$;
CREATE FUNCTION cron.unschedule(p_jobid bigint) RETURNS boolean LANGUAGE sql AS
$f$ DELETE FROM cron.job WHERE jobid = p_jobid RETURNING true $f$;
INSERT INTO public.omie_condicao_pagamento_catalogo(empresa, codigo, descricao, num_parcelas, ativo) VALUES
  ('OBEN','A28','Para 28 dias',1,true), ('OBEN','999','Informar o número de parcelas',999,true);
SQL

L=414a9727-ad1d-4998-914e-9c6ccf26cf50
G=33333333-3333-3333-3333-333333333333
V=44444444-4444-4444-4444-444444444444
C=c0000000-0000-0000-0000-000000000001
A1=a1000000-0000-0000-0000-000000000001
D=d0000000-0000-0000-0000-000000000001
E=e0000000-0000-0000-0000-000000000001
E2=e2000000-0000-0000-0000-000000000001
P -q <<SQL
INSERT INTO auth.users(id) VALUES ('$L'),('$G'),('$V') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles VALUES ('$L','master'),('$G','employee'),('$V','employee');
INSERT INTO public.commercial_roles VALUES ('$G','gerencial'),('$V','operacional');
-- grupo C: canônico C oben 101 + alias A1 ACTIVE colacor_sc 202 · D oben 501 · E colacor 601 (alias E2 CONFLICT)
INSERT INTO public.customer_canonical_alias VALUES ('$A1','$C','active'), ('$E2','$E','conflict');
INSERT INTO public.omie_customer_account_map(user_id, account, omie_codigo_cliente) VALUES
  ('$C','oben',101), ('$A1','colacor_sc',202), ('$D','oben',501), ('$E','colacor',601), ('$E2','colacor',602);
SQL

# ══ ZONA 2 — base de prod (migrations REAIS, na ordem em que foram aplicadas) ═════════════════
for m in 20260702233000_trava_credito_fase2 20260703140000_trava_credito_gate_excecao_por_par \
         20261121120000_trava_credito_piso_grupo 20261121160000_credito_limite_reserva_decisao \
         20261121200000_credito_piso_pagto_parcial 20261121180000_credito_prazo_revisao \
         20261124170000_credito_gate_fronteira_60_inclusiva; do
  P -q -1 -f "$REPO_ROOT/supabase/migrations/$m.sql" >/dev/null
done
P -q <<SQL
CREATE FUNCTION public.t_try(p_sql text) RETURNS text LANGUAGE plpgsql AS \$f\$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE; END \$f\$;
GRANT EXECUTE ON FUNCTION public.t_try(text) TO PUBLIC;
CREATE FUNCTION public.t_forca(p_sql text) RETURNS void LANGUAGE plpgsql SET session_replication_role = replica AS \$f\$
BEGIN EXECUTE p_sql; END \$f\$;
CREATE FUNCTION public.t_limite(p_grupo uuid, p_val numeric, p_prazo int, p_risco text)
RETURNS int LANGUAGE plpgsql VOLATILE AS \$f\$
DECLARE v_id uuid;
BEGIN
  v_id := public.credito_propor_limite(p_grupo, p_val, p_prazo, p_risco, 0.9, '{"k":1}'::jsonb, NULL, NULL,
            'teste', 'v1', now(), public.credito_grupo_assinatura(p_grupo),
            (SELECT versao FROM public.credito_limite WHERE grupo_user_id = p_grupo));
  -- o EFEITO da aprovação do founder, pelo writer único da 5b (como credito_aprovar_proposta faz). A
  -- aprovação real exige ficha de hoje com teto (histórico de venda) — fora do que esta prova mede
  RETURN public.t_aprova(v_id);
END \$f\$;
CREATE FUNCTION public.t_aprova(p_id uuid) RETURNS int LANGUAGE plpgsql VOLATILE AS \$f\$
DECLARE v_nova int;
BEGIN
  v_nova := private.credito_limite_gravar(p_id, '$L',
              (SELECT limite_versao_base FROM public.credito_limite_proposta WHERE id = p_id));
  PERFORM public.credito_portao(p_id::text);
  UPDATE public.credito_limite_proposta SET status = 'aprovada', decidido_por = '$L', decidido_em = now()
   WHERE id = p_id AND status = 'pendente';
  PERFORM public.credito_portao(NULL);
  RETURN v_nova;
END \$f\$;
SQL
# PV que existia ANTES da ativação (carga inicial aberta) e um faturado antigo (fora)
PVC=c0c0c0c0-0000-0000-0000-000000000001
PVF=f0f0f0f0-0000-0000-0000-000000000001
PVO=0b0b0b0b-0000-0000-0000-000000000001
P -q -c "INSERT INTO public.sales_orders(id, account, status, total, items, customer_user_id, omie_numero_pedido, created_at) VALUES
  ('$PVC','oben','separacao',300,'[{\"quantidade\":1,\"valor_unitario\":300}]','$D','9001', now()-interval '3 days'),
  ('$PVO','oben','orcamento',70,'[{\"quantidade\":1,\"valor_unitario\":70}]','$D','9003', now()-interval '5 days'),
  ('$PVF','oben','faturado',999,'[{\"quantidade\":1,\"valor_unitario\":999}]','$D','9002', now()-interval '40 days');"
P -q -c "CREATE ROLE claude_ro BYPASSRLS; GRANT USAGE ON SCHEMA public TO claude_ro;
         GRANT SELECT ON ALL TABLES IN SCHEMA public TO claude_ro;"
echo "base de prod montada (7 migrations reais)"

# ══ ZONA 3 — helpers ═════════════════════════════════════════════════════════════════════════
PASS=0; FAIL=0; QUIETO=0
ok()  { PASS=$((PASS+1)); [ "$QUIETO" = 1 ] || echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); [ "$QUIETO" = 1 ] || echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
F() { Pq -c "SELECT public.t_forca(\$q\$$1\$q\$);" >/dev/null; }
# sync de CR: empresa idade_incremental idade_full (intervalos SQL; 'x' = sem linha)
sync() {
  F "DELETE FROM public.sync_state WHERE account = '$1'"
  [ "$2" = x ] || F "INSERT INTO public.sync_state(entity_type, account, last_sync_at) VALUES ('fin_cr_incremental_ok','$1', now() - interval '$2')"
  [ "$3" = x ] || F "INSERT INTO public.sync_state(entity_type, account, last_sync_at) VALUES ('fin_cr_full_ok','$1', now() - interval '$3')"
}
sync_frescos() { sync oben '2 hours' '1 day'; sync colacor '2 hours' '1 day'; sync colacor_sc '2 hours' '1 day'; }
# pv id account status total cliente numero [items]
pv() { local it; it='[{"quantidade":1,"valor_unitario":'"$4"'}]'; [ -n "${7:-}" ] && it="$7"
  F "INSERT INTO public.sales_orders(id, account, status, total, items, customer_user_id, omie_numero_pedido) VALUES ('$1','$2','$3',$4,'$it'::jsonb,'$5','$6')"; }
tit() { # company codigo saldo numero_pv valor_doc lancamento [dias_vencido] [status]
  F "INSERT INTO public.fin_contas_receber(company, omie_codigo_cliente, saldo, status_titulo, data_vencimento, numero_pedido, valor_documento, omie_codigo_lancamento) VALUES ('$1',$2,$3,'${8:-A VENCER}', (now() AT TIME ZONE 'America/Sao_Paulo')::date - (${7:--10}), NULLIF('$4',''), $5, $6)"; }
lote() { Pq -c "SELECT private.credito_sombra_lote(${1:-100}, 45);"; }
J() { python3 -c "import sys,json; d=json.load(sys.stdin); print($1)"; }
dec() { Pq -c "SELECT $2 FROM public.credito_sombra_pv_atual WHERE sales_order_id = '$1';"; }
nres() { Pq -c "SELECT count(*) FROM public.credito_sombra_reserva WHERE sales_order_id = '$1' AND status = '${2:-ativa}';"; }
limpa_dados() { F "DELETE FROM public.credito_sombra_reserva; DELETE FROM public.credito_sombra_decisao;
  DELETE FROM public.credito_sombra_tentativa; DELETE FROM public.credito_sombra_lote;
  DELETE FROM public.credito_limite_reconfirmacao;
  DELETE FROM public.credito_limite; DELETE FROM public.credito_limite_proposta;
  DELETE FROM public.fin_contas_receber; DELETE FROM public.sales_orders WHERE id NOT IN ('$PVC','$PVF','$PVO');
  DELETE FROM public.credito_operacao_revisao;
  UPDATE public.sales_orders SET status = 'cancelado' WHERE id = '$PVC'; UPDATE public.sales_orders SET status = 'orcamento' WHERE id = '$PVO'"; sync_frescos; }   # a carga já foi provada no S4c
como() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
            -c "SET ROLE authenticated;" -c "$2" | tail -1; }
comorole() { Pq -c "SET ROLE $1;" -c "SELECT public.t_try(\$q\$$2\$q\$);" | tail -1; }

u() { printf '%08x-0000-0000-0000-%012x' "$1" "$2"; }   # uuid de teste


# ══ ZONA 4 — prod de hoje (sombra v2 + saúde) e a MIGL ═════════════════════════════════════
# pré-requisitos da cadeia da reconfirmação (IA-avaliar + 5b + 200000), espelho do test-credito-reconfirmacao.sh
P -q <<'SQL'
ALTER TABLE public.fin_contas_receber
  ADD COLUMN data_emissao date, ADD COLUMN categoria_codigo text, ADD COLUMN ausente_omie_desde timestamptz,
  ADD COLUMN nome_cliente text, ADD COLUMN observacao text;
CREATE TABLE public.v_titulo_baixas (company text, omie_codigo_lancamento bigint, tipo text,
                                     data_baixa_final date, origem_baixa text);
CREATE TABLE public.profiles (user_id uuid, name text, razao_social text, document text);
CREATE TABLE public.radar_ingest_state (mes_referencia text, status text, situacao_aplicada_em timestamptz,
                                        situacao_aplicada_fechamento timestamptz, finalizado_em timestamptz);
CREATE TABLE public.radar_situacao_cadastral (cnpj text, lote text, situacao text);
SQL
# ordem de prod: índices → sombra v2 → IA-avaliar → saúde → 5b → reconfirmação (200000); a MIGL (210000) vem depois
MIGIA="$REPO_ROOT/supabase/migrations/20261126090000_credito_ia_avaliar.sql"
MIG5B="$REPO_ROOT/supabase/migrations/20261126150000_credito_reducao_automatica.sql"
MIGR="$REPO_ROOT/supabase/migrations/20261129200000_credito_reconfirmacao_vigente.sql"
for m in "$MIGI" "$MIGS5" "$MIGIA" "$MIGSA" "$MIG5B" "$MIGR"; do
  P -q -1 -f "$m" > "$SAB/base.log" 2>&1 || { echo "base $m falhou: $(grep -v NOTICE "$SAB/base.log" | head -c 900)"; exit 1; }
done
# fiel à prod (psql-ro 2026-11-29): anon/authenticated/service_role têm USAGE em private
P -q -c "GRANT USAGE ON SCHEMA private TO anon, authenticated, service_role;"
MIGL="$REPO_ROOT/supabase/migrations/20261129210000_credito_sombra_reavalia_limite.sql"
tem() { case "$2" in *"$3"*) ok "$1 ($3)";; *) bad "$1 — esperado conter [$3], veio [$2]";; esac; }
MIGC="$REPO_ROOT/supabase/migrations/20261130091000_credito_r2_sombra_limite_so_sem_limite.sql"
# ALVO=C ⇒ o espelho sabota a corretiva 091000; ALVO=N ⇒ a corretiva P2-1 (o helper vivo); default = a MIGL
MIGN="$REPO_ROOT/supabase/migrations/20261201190000_credito_r2_sombra_reavalia_reconfirmado.sql"
alvo_src() { if [ "${ALVO:-L}" = C ]; then echo "$MIGC"; elif [ "${ALVO:-L}" = N ]; then echo "$MIGN"; else echo "$MIGL"; fi; }
espelho() { python3 - "$(alvo_src)" "$SAB/m.sql" "$1" "$2" "${3:-}" <<'PY'
import sys
src, dst, velho, novo, sem_guarda = sys.argv[1:6]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
t = t.replace(velho, novo)
if sem_guarda:
    a = t.index("DO $guarda$"); b = t.index("$guarda$;", a + 12) + len("$guarda$;")
    t = t[:a] + t[b:]
open(dst, "w", encoding="utf-8").write(t)
PY
}

eq "G0 corpo de credito_sombra_lote da cadeia = PROD (md5 prosrc, psql-ro 2026-11-29)" \
   "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_sombra_lote(integer,integer)'::regprocedure")" "596f27be11bf79818b163b36fd0c29e6"
espelho "'596f27be11bf79818b163b36fd0c29e6'" "'096f27be11bf79818b163b36fd0c29e6'"
if P -q -1 -f "$SAB/m.sql" > "$SAB/g.log" 2>&1; then bad "G1 guarda não pegou drift"
else tem "G1 guarda aborta com corpo de prod divergente" "$(cat "$SAB/g.log")" "GUARDA credito-sombra-limite"; fi
eq "G1 nada ficou" "$(Pq -c "SELECT to_regprocedure('private.credito_sombra_limite_mudou(uuid,text,text)') IS NULL")" "t"
if P -q -1 -f "$MIGL" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (guarda + delta + pós-condição)"
else bad "A0 migration falhou: $(grep -v NOTICE "$SAB/a.log" | head -c 900)"; exit 1; fi
echo "md5 novo: $(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_sombra_lote(integer,integer)'::regprocedure")"
if P -q -1 -f "$MIGL" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente"
else bad "A0b re-aplicar falhou: $(grep -v NOTICE "$SAB/a2.log" | head -c 400)"; fi
# corretiva C1 da reconfirmação (sem FK, casamento por origem) — em prod veio antes da 091000
MIGRC="$REPO_ROOT/supabase/migrations/20261130090000_credito_r2_reconfirmacao_sem_fk.sql"
P -q -1 -f "$MIGRC" > "$SAB/rc0.log" 2>&1 || { echo "base $MIGRC falhou: $(grep -v NOTICE "$SAB/rc0.log" | head -c 900)"; exit 1; }
# ── a corretiva (NULL→versão só conta quando a decisão foi sem_limite) ──
python3 - "$MIGC" "$SAB/gc.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'c44fbfd70feaaa71a057e9e21c38c668'", "'044fbfd70feaaa71a057e9e21c38c668'", 1))
PY
if P -q -1 -f "$SAB/gc.sql" > "$SAB/gc.log" 2>&1; then bad "C0 guarda da corretiva não pegou helper divergente da 210000"
else tem "C0 guarda da corretiva exige o helper da 210000" "$(cat "$SAB/gc.log")" "GUARDA credito-sombra-limite-motivo"; fi
if P -q -1 -f "$MIGC" > "$SAB/c.log" 2>&1; then ok "C1 corretiva aplica"
else bad "C1 corretiva falhou: $(grep -v NOTICE "$SAB/c.log" | head -c 900)"; exit 1; fi
if P -q -1 -f "$MIGC" > "$SAB/c2.log" 2>&1; then ok "C1b corretiva re-aplica (idempotente)"
else bad "C1b re-aplicar corretiva falhou: $(grep -v NOTICE "$SAB/c2.log" | head -c 400)"; fi
eq "C2 helper da cadeia = PROD antes da P2-1 (md5 prosrc, psql-ro 2026-12-01)" \
   "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_sombra_limite_mudou(uuid,text,text)'::regprocedure")" "07bfa8932e19e33f567e762906757342"
# ── a corretiva P2-1 (decisão limite_desatualizado reavalia quando o vigente se reconfirma) ──
python3 - "$MIGN" "$SAB/gn.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'07bfa8932e19e33f567e762906757342'", "'00bfa8932e19e33f567e762906757342'", 1))
PY
if P -q -1 -f "$SAB/gn.sql" > "$SAB/gn.log" 2>&1; then bad "N0 guarda da P2-1 não pegou helper divergente da 091000"
else tem "N0 guarda da P2-1 exige o helper da 091000" "$(cat "$SAB/gn.log")" "GUARDA credito-sombra-reconfirmado"; fi
if P -q -1 -f "$MIGN" > "$SAB/n.log" 2>&1; then ok "N1 corretiva P2-1 aplica"
else bad "N1 corretiva P2-1 falhou: $(grep -v NOTICE "$SAB/n.log" | head -c 900)"; exit 1; fi
echo "md5 novo do helper: $(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_sombra_limite_mudou(uuid,text,text)'::regprocedure")"
if P -q -1 -f "$MIGN" > "$SAB/n2.log" 2>&1; then ok "N1b corretiva P2-1 re-aplica (idempotente)"
else bad "N1b re-aplicar P2-1 falhou: $(grep -v NOTICE "$SAB/n2.log" | head -c 400)"; fi

# ── helpers ──
ndec() { Pq -c "SELECT count(*) FROM public.credito_sombra_decisao WHERE sales_order_id = '$1';"; }
ultv() { Pq -c "SELECT COALESCE(limite_versao::text, 'null') || '/' || motivo FROM public.credito_sombra_decisao WHERE sales_order_id = '$1' ORDER BY avaliado_em DESC LIMIT 1;"; }

# ══ ZONA 5 — asserts (cada check limpa o próprio estado) ═════════════════════════════════════
check_limite_novo() {
  limpa_dados; local a; a=$(u 1 1)
  pv "$a" oben separacao 300 "$D" 9101; lote >/dev/null
  eq "L1 sem limite ⇒ decisão sem_limite" "$(ultv "$a")" "null/sem_limite"
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  lote >/dev/null
  eq "L1 limite aprovado ⇒ o PV é REAVALIADO (decisão nova sobre a versão 1)" "$(ndec "$a")/$(ultv "$a" | cut -d/ -f1)" "2/1"
  tem "L1 a decisão nova já não é sem_limite" "$(ultv "$a")" "1/"
  eq "L1 a reserva ativa é UMA (a anterior substituída)" "$(nres "$a")/$(nres "$a" substituida)" "1/1"
  lote >/dev/null
  eq "L2 lote seguinte não reavalia de novo (o PV sai sozinho)" "$(ndec "$a")" "2"
}
check_reducao() {
  limpa_dados; local a; a=$(u 1 2)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  pv "$a" oben importado 300 "$D" 9102; lote >/dev/null
  eq "L3 decisão sobre a versão 1" "$(ndec "$a")/$(ultv "$a" | cut -d/ -f1)" "1/1"
  F "UPDATE public.credito_limite SET versao = 2 WHERE grupo_user_id = '$D'"
  lote >/dev/null
  eq "L3 limite trocou de versão (redução/aprovação) ⇒ reavalia" "$(ndec "$a")/$(ultv "$a" | cut -d/ -f1)" "2/2"
}
check_faturado() {
  limpa_dados; local a; a=$(u 1 3)
  pv "$a" oben faturado 300 "$D" 9103; lote >/dev/null
  eq "L4 faturado sem limite ⇒ decidido" "$(ndec "$a")" "1"
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  lote >/dev/null
  eq "L4 faturado NÃO é reavaliado pela troca do limite (reserva já vira título)" "$(ndec "$a")" "1"
}
check_transferida() {
  limpa_dados; local a; a=$(u 1 4)
  pv "$a" oben faturado 300 "$D" 9104; lote >/dev/null
  tit oben 501 300 9104 300 88001
  lote >/dev/null
  eq "L5 a reserva foi transferida ao título" "$(nres "$a" transferida)" "1"
  F "UPDATE public.sales_orders SET status = 'separacao' WHERE id = '$a'"   # status que volta (reimport)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  lote >/dev/null
  eq "L5 PV com reserva transferida NÃO é reavaliado (nada de reserva nova)" "$(ndec "$a")/$(nres "$a")" "1/0"
}
check_tentativa() {
  limpa_dados; local a; a=$(u 1 5)
  pv "$a" oben separacao 300 "$D" 9105; lote >/dev/null
  # a última observação passa a ser uma tentativa NÃO-erro do mesmo conteúdo (ex.: valor ilegível visto depois)
  F "INSERT INTO public.credito_sombra_tentativa (id, lote_id, sales_order_id, company, conteudo_md5, resultado)
     SELECT gen_random_uuid(), (SELECT lote_id FROM public.credito_sombra_decisao WHERE sales_order_id = '$a' LIMIT 1), '$a', 'oben',
            private.credito_sombra_versao('$a') ->> 'md5', 'valor_parcial'"
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  lote >/dev/null
  eq "L6 última observação é tentativa (não decisão) ⇒ não reavalia pelo limite" "$(ndec "$a")" "1"
}
check_conteudo() {
  limpa_dados; local a; a=$(u 1 6)
  pv "$a" oben separacao 300 "$D" 9106; lote >/dev/null
  F "UPDATE public.sales_orders SET total = 400, items = '[{\"quantidade\":1,\"valor_unitario\":400}]' WHERE id = '$a'"
  lote >/dev/null
  eq "L7 regressão: mudança de conteúdo continua reavaliando" "$(ndec "$a")" "2"
}
# corretiva: decisão SEM limite por outro motivo (piso vencido) não reavalia pelo limite — sem laço
check_piso_vencido() {
  limpa_dados; local a; a=$(u 1 7)
  tit oben 501 900 '' 900 88070 61 ATRASADO          # vencido ≥ 60 d com saldo ⇒ piso do grupo D
  pv "$a" oben separacao 300 "$D" 9107; lote >/dev/null
  eq "K1 controle: a decisão é piso_vencido_60d SEM versão de limite" "$(ultv "$a")" "null/piso_vencido_60d"
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null 2>&1 || true
  eq "K1 controle: o grupo TEM limite agora" "$(Pq -c "SELECT count(*) FROM public.credito_limite WHERE grupo_user_id = '$D'")" "1"
  lote >/dev/null; lote >/dev/null
  eq "K1 piso vencido + limite aprovado (versão nova DEPOIS da decisão) ⇒ reavalia UMA vez" "$(ndec "$a")" "2"
  lote >/dev/null; lote >/dev/null
  eq "K1 mais 2 lotes ⇒ nº de decisões ESTÁVEL (sem laço)" "$(ndec "$a")/$(ultv "$a")" "2/null/piso_vencido_60d"
}
# corretiva: sem_limite sem limite novo não reavalia sozinho
check_sem_limite_estavel() {
  limpa_dados; local a; a=$(u 1 8)
  pv "$a" oben separacao 300 "$D" 9108; lote >/dev/null
  eq "K2 controle: sem_limite" "$(ultv "$a")" "null/sem_limite"
  lote >/dev/null; lote >/dev/null
  eq "K2 sem limite novo ⇒ 2 lotes ⇒ nenhuma reavaliação" "$(ndec "$a")" "1"
}
# corretiva: sem_limite reavalia pelo MOTIVO mesmo quando vigente_desde é anterior à decisão (aprovação em
# voo durante o lote — 2ª opinião Fable P2-3/P2-4); a cláusula do motivo morde sozinha
check_sem_limite_antigo() {
  limpa_dados; local a; a=$(u 1 10)
  pv "$a" oben separacao 300 "$D" 9110; lote >/dev/null
  eq "K4 controle: sem_limite" "$(ultv "$a")" "null/sem_limite"
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  F "UPDATE public.credito_limite SET vigente_desde = now() - interval '1 day' WHERE grupo_user_id = '$D'"
  eq "K4 controle: vigente_desde ANTERIOR à decisão" \
     "$(Pq -c "SELECT bool_and(l.vigente_desde < d.avaliado_em) FROM public.credito_limite l, public.credito_sombra_decisao d WHERE l.grupo_user_id = '$D' AND d.sales_order_id = '$a'")" "t"
  lote >/dev/null
  eq "K4 sem_limite + limite novo (vigente_desde antigo) ⇒ reavalia pelo motivo" "$(ndec "$a")/$(ultv "$a" | cut -d/ -f1)" "2/1"
}
# corretiva: o limite que a decisão usou SUMIU ⇒ reavalia uma vez (sem_limite) e para
check_limite_removido() {
  limpa_dados; local a; a=$(u 1 9)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null
  pv "$a" oben separacao 300 "$D" 9109; lote >/dev/null
  eq "K3 controle: decisão sobre a v1" "$(ultv "$a" | cut -d/ -f1)" "1"
  F "DELETE FROM public.credito_limite WHERE grupo_user_id = '$D'"
  lote >/dev/null; lote >/dev/null; lote >/dev/null
  eq "K3 limite removido ⇒ reavalia UMA vez (sem_limite) e para" "$(ndec "$a")/$(ultv "$a")" "2/null/sem_limite"
}
# ── P2-1: decisão limite_desatualizado × reconfirmação do vigente ──
# desatualiza a ficha do vigente de D (dias) · reconfirma: atualizado_em reconfirmada_em origem (expressões SQL)
ficha_ha() { F "UPDATE public.credito_limite SET ficha_calculada_em = now() - interval '$1 days' WHERE grupo_user_id = '$D'"; }
reconf() { F "INSERT INTO public.credito_limite_reconfirmacao (raiz, versao, reconfirmada_em, ficha, origem_proposta_id, atualizado_em)
              SELECT grupo_user_id, versao, $2, '{}'::jsonb, $3, $1 FROM public.credito_limite WHERE grupo_user_id = '$D'
              ON CONFLICT (raiz) DO UPDATE SET versao = EXCLUDED.versao, reconfirmada_em = EXCLUDED.reconfirmada_em,
                origem_proposta_id = EXCLUDED.origem_proposta_id, atualizado_em = EXCLUDED.atualizado_em"; }
check_reconfirmado() {
  limpa_dados; local a; a=$(u 2 1)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null; ficha_ha 20
  pv "$a" oben separacao 300 "$D" 9201; lote >/dev/null
  eq "R1 controle: ficha > 14 d ⇒ decisão limite_desatualizado sobre a v1" "$(ultv "$a")" "1/limite_desatualizado"
  reconf "now()" "now()" "origem_proposta_id"
  lote >/dev/null
  eq "R1 vigente reconfirmado DEPOIS da decisão ⇒ reavalia (mesma versão)" "$(ndec "$a")/$(ultv "$a" | cut -d/ -f1)" "2/1"
  tem "R1 a decisão nova já não é limite_desatualizado (o gate vê a frescura)" "$(ultv "$a" | grep -v limite_desatualizado || echo DESATUALIZADO)" "1/"
  lote >/dev/null; lote >/dev/null
  eq "R1 mais 2 lotes ⇒ nº de decisões ESTÁVEL (sem laço)" "$(ndec "$a")" "2"
}
check_reconfirmado_corrida() {
  limpa_dados; local a; a=$(u 2 5)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null; ficha_ha 20
  pv "$a" oben separacao 300 "$D" 9205; lote >/dev/null
  eq "R1b controle: limite_desatualizado" "$(ultv "$a")" "1/limite_desatualizado"
  # a transação da redução começou 1 min ANTES da decisão e só commitou agora (now() de início de transação)
  reconf "(SELECT min(avaliado_em) FROM public.credito_sombra_decisao WHERE sales_order_id = '$a') - interval '1 minute'" "now()" "origem_proposta_id"
  lote >/dev/null; lote >/dev/null
  eq "R1b reconfirmação com relógio ANTERIOR à decisão, commitada depois ⇒ reavalia UMA vez" "$(ndec "$a")/$(ultv "$a" | cut -d/ -f1)" "2/1"
}
check_reconfirmado_antes() {
  limpa_dados; local a; a=$(u 2 2)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null; ficha_ha 20
  reconf "now() - interval '1 day'" "now() - interval '20 days'" "origem_proposta_id"   # antiga: não refresca
  pv "$a" oben separacao 300 "$D" 9202; lote >/dev/null
  eq "R2 controle: reconfirmação velha não refresca ⇒ limite_desatualizado" "$(ultv "$a")" "1/limite_desatualizado"
  lote >/dev/null; lote >/dev/null
  eq "R2 reconfirmação que não refresca (vigente segue > 14 d) ⇒ 2 lotes ⇒ nenhuma reavaliação" "$(ndec "$a")" "1"
}
check_reconfirmado_orfao() {
  limpa_dados; local a; a=$(u 2 3)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null; ficha_ha 20
  pv "$a" oben separacao 300 "$D" 9203; lote >/dev/null
  eq "R3 controle: limite_desatualizado" "$(ultv "$a")" "1/limite_desatualizado"
  reconf "now()" "now()" "gen_random_uuid()"   # mesma raiz+versão, origem de OUTRA aprovação (órfã)
  lote >/dev/null; lote >/dev/null
  eq "R3 reconfirmação órfã (origem ≠ vigente) ⇒ não reavalia" "$(ndec "$a")/$(ultv "$a")" "1/1/limite_desatualizado"
}
check_reconfirmado_outro_motivo() {
  limpa_dados; local a; a=$(u 2 4)
  Pq -c "SELECT public.t_limite('$D', 5000, 28, 'baixo');" >/dev/null; ficha_ha 9   # janela da reconfirmação
  pv "$a" oben separacao 300 "$D" 9204; lote >/dev/null
  tem "R4 controle: decisão sobre a v1 com o limite FRESCO" "$(ultv "$a" | grep -v limite_desatualizado || echo DESATUALIZADO)" "1/"
  reconf "now()" "now()" "origem_proposta_id"
  lote >/dev/null; lote >/dev/null
  eq "R4 reconfirmação de vigente já fresco ⇒ decisão de outro motivo NÃO reavalia" "$(ndec "$a")" "1"
}
check_acl() {
  tem "X1 authenticated não executa o helper" "$(comorole authenticated "SELECT private.credito_sombra_limite_mudou('$D', 'oben', 'x')")" "42501"
  tem "X1 service_role não executa o helper" "$(comorole service_role "SELECT private.credito_sombra_limite_mudou('$D', 'oben', 'x')")" "42501"
}
TODOS=(check_limite_novo check_reducao check_faturado check_transferida check_tentativa check_conteudo check_acl
       check_piso_vencido check_sem_limite_estavel check_limite_removido check_sem_limite_antigo
       check_reconfirmado check_reconfirmado_corrida check_reconfirmado_antes check_reconfirmado_orfao check_reconfirmado_outro_motivo)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

# ══ ZONA 6 — falsificação (controle verde na MESMA invocação; uma camada por vez) ═══════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
python3 - "$MIGL" "$SAB/r.sql" "$MIGC" "$SAB/rc.sql" "$MIGN" "$SAB/rn.sql" <<'PY'
import sys
for src, dst in ((sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4]), (sys.argv[5], sys.argv[6])):
    t = open(src, encoding="utf-8").read()
    a = t.index("DO $guarda$"); b = t.index("$guarda$;", a + 12) + len("$guarda$;")
    open(dst, "w", encoding="utf-8").write(t[:a] + t[b:])
PY
# restaura = a MIGL e as corretivas, na ordem do apply (a MIGL sozinha recria o helper antigo)
restaura() { { P -q -1 -f "$SAB/r.sql" && P -q -1 -f "$SAB/rc.sql" && P -q -1 -f "$SAB/rn.sql"; } > "$SAB/r.log" 2>&1 || { echo "  ⚠️  restauração falhou"; FAIL=$((FAIL+1)); }; }
sabota() { # rótulo check velho novo
  espelho "$3" "$4" x || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if ! P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $1: espelho não aplicou — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1)); return
  fi
  # espelho da MIGL recria o helper antigo: as corretivas voltam por cima (091000 e P2-1)
  if [ "${ALVO:-L}" = L ] && ! { P -q -1 -f "$SAB/rc.sql" && P -q -1 -f "$SAB/rn.sql"; } > "$SAB/s2.log" 2>&1; then
    echo "  ⚠️  $1: corretiva não re-aplicou — $(grep -v NOTICE "$SAB/s2.log" | head -c 300)"; FAIL=$((FAIL+1)); return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$2"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $1: $2 ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $1: $2 continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
sabota_aplica() { # rótulo velho novo — a pós-condição TEM de abortar
  espelho "$2" "$3" x || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1)); restaura
  else case "$(cat "$SAB/s.log")" in *"POS FALHOU"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: abortou por outro motivo — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1));; esac; fi
}
sabota "F1 lote sem o ramo do limite" check_limite_novo "                AND private.credito_sombra_limite_mudou(x.id, x.company, x.md5)))" "                AND (false AND private.credito_sombra_limite_mudou(x.id, x.company, x.md5))))"
ALVO=C sabota "F2 helper sem comparar a versão" check_reducao "o.limite_versao IS DISTINCT FROM (SELECT l.versao FROM public.credito_limite l WHERE l.grupo_user_id = o.grupo)" "o.limite_versao IS NULL"
sabota "F3 faturado reavaliado" check_faturado "            OR (x.origem = 'omie' AND x.status <> 'faturado'" "            OR (x.origem = 'omie'"
sabota "F4 sem barrar reserva transferida" check_transferida "                                   AND rs.status IN ('transferida','liberada'))" "                                   AND false)"
ALVO=C sabota "F5 helper ignora a tentativa (base = última DECISÃO)" check_tentativa "AND t.company = p_company AND t.resultado <> 'erro') o" "AND t.company = p_company AND t.resultado <> 'erro' AND false) o"
sabota_aplica "F6 helper aberto ao authenticated (pós-condição)" "  REVOKE ALL ON FUNCTION private.credito_sombra_limite_mudou(uuid, text, text) FROM PUBLIC, anon, authenticated, service_role;" "  GRANT EXECUTE ON FUNCTION private.credito_sombra_limite_mudou(uuid, text, text) TO authenticated, service_role; RETURN;"
ALVO=C sabota "K1 NULL por motivo transitório volta a laçar (sem comparar com vigente_desde)" check_piso_vencido "(o.motivo = 'sem_limite' OR l.vigente_desde > o.em)" "(o.motivo = 'sem_limite' OR true)"
ALVO=C sabota "K1b versão nova não reavalia a decisão NULL por piso/sync" check_piso_vencido "(o.motivo = 'sem_limite' OR l.vigente_desde > o.em)" "(o.motivo = 'sem_limite' OR (false AND l.vigente_desde > o.em))"
ALVO=C sabota "K2 sem_limite reavalia sem limite novo" check_sem_limite_estavel "                 ELSE EXISTS (SELECT 1 FROM public.credito_limite l" "                 ELSE true OR EXISTS (SELECT 1 FROM public.credito_limite l"
ALVO=C sabota "K3 limite usado e removido deixa de contar" check_limite_removido "                 WHEN o.limite_versao IS NOT NULL THEN
                   o.limite_versao IS DISTINCT FROM" "                 WHEN o.limite_versao IS NOT NULL THEN
                   EXISTS (SELECT 1 FROM public.credito_limite l WHERE l.grupo_user_id = o.grupo) AND o.limite_versao IS DISTINCT FROM"
ALVO=C sabota "K4 sem a cláusula do motivo (só vigente_desde)" check_sem_limite_antigo "(o.motivo = 'sem_limite' OR l.vigente_desde > o.em)" "(o.motivo = 'sem_limite' AND false OR l.vigente_desde > o.em)"
ALVO=C sabota_aplica "PK helper sem a regra do motivo (pós-condição da corretiva)" "(o.motivo = 'sem_limite' OR l.vigente_desde > o.em)" "(l.vigente_desde > o.em)"
ALVO=C sabota_aplica "PA helper aberto ao authenticated (pós-condição da corretiva re-confere o ACL)" "DO \$pos\$" "GRANT EXECUTE ON FUNCTION private.credito_sombra_limite_mudou(uuid, text, text) TO authenticated;
DO \$pos\$"
ALVO=N sabota "RN1 sem a cláusula da reconfirmação" check_reconfirmado "OR (o.motivo = 'limite_desatualizado'" "OR (false AND o.motivo = 'limite_desatualizado'"
ALVO=N sabota "RN2 janela da frescura afrouxada (30 d em vez de 14)" check_reconfirmado_antes ">= now() - interval '14 days'))" ">= now() - interval '14 days' - interval '16 days'))"
ALVO=N sabota "RN2b direção invertida (reavalia o vigente VENCIDO)" check_reconfirmado "AND private.credito_limite_fresco_em(" "AND NOT private.credito_limite_fresco_em("
ALVO=N sabota "RN3 frescura sem casar versão+origem (reconfirmação órfã conta)" check_reconfirmado_orfao "AND private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em)" "AND GREATEST(l.ficha_calculada_em, (SELECT max(rc.reconfirmada_em) FROM public.credito_limite_reconfirmacao rc WHERE rc.raiz = l.grupo_user_id)) /* private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em) */"
ALVO=N sabota "RN5 a 1ª versão (relógio: atualizado_em > avaliado_em) congela na corrida" check_reconfirmado_corrida "AND private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em)" "AND EXISTS (SELECT 1 FROM public.credito_limite_reconfirmacao rc WHERE rc.raiz = l.grupo_user_id AND rc.versao = l.versao AND rc.origem_proposta_id = l.origem_proposta_id AND rc.atualizado_em > o.em) AND now() /* private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em) */"
ALVO=N sabota "RN4 sem exigir o motivo limite_desatualizado" check_reconfirmado_outro_motivo "OR (o.motivo = 'limite_desatualizado'" "OR (o.motivo = 'limite_desatualizado' OR true"
ALVO=N sabota_aplica "PN helper sem a regra da reconfirmação (pós-condição da P2-1)" "OR (o.motivo = 'limite_desatualizado'" "OR (false"
ALVO=N sabota_aplica "PNA helper aberto ao authenticated (pós-condição da P2-1 re-confere o ACL)" "DO \$pos\$" "GRANT EXECUTE ON FUNCTION private.credito_sombra_limite_mudou(uuid, text, text) TO authenticated;
DO \$pos\$"
echo "falsificação: $SABS sabotagens mordidas · FAIL=$FAIL"
[ "$FAIL" = 0 ] || exit 1
echo "TUDO VERDE: PASS=$PASS · $SABS sabotagens"
