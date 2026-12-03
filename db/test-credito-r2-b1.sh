#!/usr/bin/env bash
# shellcheck disable=SC2329  # os check_* são invocados indiretamente, pelo array TODOS e pelo sabota() (o shellcheck não vê).
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — crédito-IA rodada 2, B1 + gate dormente (revisão Codex retroativa, 2026-12-03).
# Migration sob prova: supabase/migrations/20261203014000_credito_r2_b1_reconfirmacao_gate.sql (a MIGB1).
# Base = prod: a cadeia REAL do test-credito-r2-bloco-b.sh (rodada 2 + alerta Omie) + o bloco B (235000).
# G0 prova repo = prod (md5 prosrc dos 2 corpos, psql-ro 2026-12-03 01:3x UTC).
# B1: a reconfirmação não renova a frescura com ficha de exposição/histórico indeterminado.
# Gate: credito_avaliar_reservar grava/devolve exposição NULL (não a soma parcial) com v_indet > 0.
# Rode: bash db/test-credito-r2-b1.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-r2-b1.sh
# ╚═════════════════════════════════════════════════════════════════
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5497}"
SLUG="credito-r2-b1"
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
MIGN="$REPO_ROOT/supabase/migrations/20261201190000_credito_r2_sombra_reavalia_reconfirmado.sql"
# ══ ZONA 4b — pré-requisitos do alerta (o que a MIGA lê e a base não cria) ═══════════════════════
A2=a2000000-0000-0000-0000-000000000001     # 2º cadastro do grupo C, na Colacor (alias ACTIVE)
X=99999999-0000-0000-0000-000000000001      # dono de carteira SEM papel de staff
P -q <<SQL
ALTER TABLE public.sales_orders ADD COLUMN vendedor_user_id uuid;
CREATE TABLE public.carteira_assignments (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_user_id uuid UNIQUE, owner_user_id uuid, source text, eligible boolean NOT NULL DEFAULT true);
CREATE TABLE public.push_subscriptions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL,
  endpoint text, subscription jsonb, created_at timestamptz DEFAULT now());
CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text);
INSERT INTO vault.decrypted_secrets VALUES ('CRON_SECRET', 'segredo-de-teste');
-- stub do transporte: em prod é net.http_post para a edge enviar-push (contrato de 5 argumentos)
CREATE TABLE public.t_push (n bigserial, user_ids uuid[], titulo text, corpo text, url text, tag text);
CREATE FUNCTION public._push_enviar(p_user_ids uuid[], p_titulo text, p_corpo text, p_url text, p_tag text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS
\$f\$ INSERT INTO public.t_push(user_ids, titulo, corpo, url, tag) VALUES (p_user_ids, p_titulo, p_corpo, p_url, p_tag) \$f\$;
INSERT INTO auth.users(id) VALUES ('$A2'), ('$X') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles VALUES ('$X','customer');
INSERT INTO public.customer_canonical_alias VALUES ('$A2','$C','active');
INSERT INTO public.omie_customer_account_map(user_id, account, omie_codigo_cliente) VALUES ('$A2','colacor',203);
INSERT INTO public.profiles(user_id, name, razao_social) VALUES ('$C','c','Cliente Secreto Ltda'), ('$D','d','Outro Cliente SA');
SQL

# fila + enforcement dormente (credito_fila_alertar) e a rodada 2 (o lote de prod): MIGL → 091000 → P2-1
MIGF="$REPO_ROOT/supabase/migrations"
for m in "$MIGF/20261125230000_credito_fila_enforcement_dormente.sql" "$MIGF/20261126010000_credito_fila_v_select_claude_ro.sql" \
         "$MIGF/20261126120000_credito_fila_v_sem_coluna_fechada.sql" "$MIGF/20261126150000_credito_prontidao_pos_6b.sql" \
         "$MIGL" "$MIGC" "$MIGN"; do
  P -q -1 -f "$m" > "$SAB/base.log" 2>&1 || { echo "base $m falhou: $(grep -v NOTICE "$SAB/base.log" | head -c 900)"; exit 1; }
done

# fiel à prod (psql-ro 2026-12-02): o helper das policies é o PRIVATE; o wrapper public não tem EXECUTE
# para authenticated/anon (só o dono, que é quem roda as RPCs SECURITY DEFINER)
P -q <<'SQL'
CREATE OR REPLACE FUNCTION private.pode_ver_carteira_completa(_uid uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$ SELECT public.pode_ver_carteira_completa(_uid) $function$;
REVOKE ALL ON FUNCTION private.pode_ver_carteira_completa(uuid) FROM PUBLIC, anon, sandbox_exec_teste;
GRANT EXECUTE ON FUNCTION private.pode_ver_carteira_completa(uuid) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.pode_ver_carteira_completa(uuid) FROM PUBLIC, anon, authenticated, service_role, sandbox_exec_teste;
SQL
V2=55555555-5555-5555-5555-555555555555     # vendedor que RECEBE a carteira na transferência
P -q -c "INSERT INTO auth.users(id) VALUES ('$V2') ON CONFLICT DO NOTHING; INSERT INTO public.user_roles VALUES ('$V2','employee'); INSERT INTO public.commercial_roles VALUES ('$V2','operacional');"
MIGA="$REPO_ROOT/supabase/migrations/20261202120000_credito_alerta_omie.sql"
MIGB="$REPO_ROOT/supabase/migrations/20261202210000_credito_alerta_omie_codex.sql"
MIGBB="$REPO_ROOT/supabase/migrations/20261202235000_credito_r2_bloco_b_ficha_sombra.sql"
PASS=0; FAIL=0; QUIETO=0

# a ficha da rodada 2 na ordem de prod (PR 3 → pacote P → corretiva) e o alerta (120000 → 210000)
for m in "$MIGF/20261129220000_credito_ficha_uma_passada_lote_57014.sql" "$MIGF/20261129230000_credito_pacote_p_calibracao.sql" \
         "$MIGF/20261130090000_credito_r2_reconfirmacao_sem_fk.sql" \
         "$MIGF/20261130092000_credito_r2_pacote_p_correcoes.sql" "$MIGA" "$MIGB"; do
  P -q -1 -f "$m" > "$SAB/base.log" 2>&1 || { echo "base $m falhou: $(grep -v NOTICE "$SAB/base.log" | head -c 900)"; exit 1; }
done
echo "cadeia montada (rodada 2 + alerta Omie)"
# o bloco B (prod desde o recibo #1705) e só então a MIGB1
P -q -1 -f "$MIGBB" > "$SAB/base.log" 2>&1 || { echo "base $MIGBB falhou: $(grep -v NOTICE "$SAB/base.log" | head -c 900)"; exit 1; }
MIGB1="$REPO_ROOT/supabase/migrations/20261203014000_credito_r2_b1_reconfirmacao_gate.sql"
echo "cadeia montada (+ bloco B)"

md5f() { Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$1'::regprocedure"; }
RECONF='private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])'
GATE='private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)'
PROD_MD5="6bc334a59473b2d573e0e86182a47388/379d2409022d5768020302c5400ed5a4"
NOVO_MD5="$(python3 -c "import re,sys; t=open(sys.argv[1]).read(); m=re.findall(r\"'[0-9a-f]{32}', '([0-9a-f]{32})'\", t); print('/'.join(m[:2]))" "$MIGB1")"
echo "· aplicação"
eq "G0 corpos da cadeia do repo = PROD (reconfirmar/avaliar_reservar, psql-ro 2026-12-03)" "$(md5f "$RECONF")/$(md5f "$GATE")" "$PROD_MD5"
python3 - "$MIGB1" "$SAB/g.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
assert t.count("'6bc334a59473b2d573e0e86182a47388'") == 1
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'6bc334a59473b2d573e0e86182a47388'", "'0bc334a59473b2d573e0e86182a47388'"))
PY
if P -q -1 -f "$SAB/g.sql" > "$SAB/g.log" 2>&1; then bad "G1 guarda não pegou corpo divergente"
else tem "G1 guarda aborta com corpo divergente do pré-flight" "$(cat "$SAB/g.log")" "GUARDA credito-r2-b1"; fi
eq "G1b nada mudou" "$(md5f "$RECONF")/$(md5f "$GATE")" "$PROD_MD5"
if P -q -1 -f "$MIGB1" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (guarda + 2 corpos + pós-condição)"
else bad "A0 migration falhou: $(grep -v NOTICE "$SAB/a.log" | head -c 1500)"; exit 1; fi
eq "A0a md5 novos = os declarados na migration" "$(md5f "$RECONF")/$(md5f "$GATE")" "$NOVO_MD5"
if P -q -1 -f "$MIGB1" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente"
else bad "A0b re-aplicar falhou: $(grep -v NOTICE "$SAB/a2.log" | head -c 600)"; fi

# ══ cenários — raiz D (um par só: oben 501) ══════════════════════════════════════════════════
HOJE="(now() AT TIME ZONE 'America/Sao_Paulo')::date"
zera() { F "DELETE FROM public.fin_contas_receber; DELETE FROM public.v_titulo_baixas"; sync_frescos; }
# titulo lanc status categoria emissao(dias atrás|null) vencimento(dias atrás|null) valor saldo
titulo() { local em="NULL" ve="NULL"; [ "$4" = null ] || em="$HOJE - $4"; [ "$5" = null ] || ve="$HOJE - $5"
  F "INSERT INTO public.fin_contas_receber(company, omie_codigo_cliente, omie_codigo_lancamento, status_titulo,
       categoria_codigo, data_emissao, data_vencimento, valor_documento, saldo)
     VALUES ('oben', 501, $1, '$2', NULLIF('$3',''), $em, $ve, $6, $7)"; }
baixa() { F "INSERT INTO public.v_titulo_baixas VALUES ('oben', $1, 'CR', $HOJE - $2, 'titulo')"; }
CHAVES="'piso_estado','sem_vencido_60d','estado_historico','historico_ok','risco_forcado',null,'evidencia_suficiente',true,'situacao_cadastral','regular'"
# vigente de D aprovado há 20 d (fora da frescura de 7+0..3 d, dentro do teto de 60 d), origem com as chaves
vig_d() {
  F "DELETE FROM public.credito_limite_reconfirmacao; DELETE FROM public.credito_limite; DELETE FROM public.credito_limite_proposta"
  Pq -c "SELECT public.t_limite('$D', 1000, 28, 'baixo');" >/dev/null
  F "UPDATE public.credito_limite_proposta SET ficha = jsonb_build_object($CHAVES, 'n_titulos_vencidos_15d', 0) WHERE grupo_user_id = '$D'"
  F "UPDATE public.credito_limite SET ficha_calculada_em = now() - interval '20 days' WHERE grupo_user_id = '$D'"
}
# rc <campo> <sql jsonb que sobrescreve a ficha de hoje> — sempre sem reconfirmação anterior
rc() { F "DELETE FROM public.credito_limite_reconfirmacao"
  Pq -c "SELECT private.credito_reconfirmar_limite('$D', l, (jsonb_build_object($CHAVES, 'n_titulos_vencidos_15d', 0,
           'teto_limite_brl', 5000, 'teto_prazo_dias', 60, 'calculada_em', now(), 'em_aberto_brl', 50,
           'motivos_ausencia', '[]'::jsonb) || ($2)::jsonb) - '${RC_MENOS:-zz}', 0, ARRAY[]::text[]) ->> '$1'
         FROM public.credito_limite l WHERE l.grupo_user_id = '$D'"; }
nreconf() { Pq -c "SELECT count(*) FROM public.credito_limite_reconfirmacao"; }

check_b1_writer() {
  vig_d
  eq "R0 controle: ficha íntegra reconfirma (e grava a trilha)" "$(rc reconfirmado "'{}'")/$(nreconf)" "true/1"
  eq "R1 em_aberto_brl nulo: não reconfirma" "$(rc motivo "'{\"em_aberto_brl\":null}'")/$(nreconf)" "ficha_indeterminada:em_aberto_brl/0"
  eq "R1b em_aberto_brl ausente: não reconfirma" "$(RC_MENOS=em_aberto_brl rc motivo "'{}'")/$(nreconf)" "ficha_indeterminada:em_aberto_brl/0"
  eq "R1c controle do R1b: remover outra chave neutra segue reconfirmando" "$(RC_MENOS=zz rc reconfirmado "'{}'")" "true"
  local m
  for m in exposicao_indeterminada valor_pago_indeterminado prazo_honrado_indeterminado faturamento_sem_cobertura; do
    eq "R2 motivo $m: não reconfirma" "$(rc motivo "'{\"motivos_ausencia\":[\"sync_ok\",\"$m\"]}'")/$(nreconf)" "ficha_indeterminada:$m/0"
  done
  eq "R3 dois sinais: lista ordenada" "$(rc motivo "'{\"em_aberto_brl\":null,\"motivos_ausencia\":[\"exposicao_indeterminada\"]}'")" "ficha_indeterminada:em_aberto_brl,exposicao_indeterminada"
  eq "R4 motivos_ausencia nulo: não reconfirma" "$(rc motivo "'{\"motivos_ausencia\":null}'")/$(nreconf)" "ficha_sem_chave:motivos_ausencia/0"
  eq "R4c motivos_ausencia AUSENTE: não reconfirma" "$(RC_MENOS=motivos_ausencia rc motivo "'{}'")/$(nreconf)" "ficha_sem_chave:motivos_ausencia/0"
  eq "R4b motivos_ausencia em texto: não reconfirma" "$(rc motivo "'{\"motivos_ausencia\":\"exposicao_indeterminada\"}'")" "ficha_sem_chave:motivos_ausencia"
  eq "R5 precisão: motivo fora da lista B1 segue reconfirmando" "$(rc reconfirmado "'{\"motivos_ausencia\":[\"prazo_honrado_nao_positivo\",\"faturamento_indeterminado_x\"]}'")" "true"
}
# a ficha REAL (contrato de nomes): o redutor entrega credito_ficha(D) e o writer recusa
red() { Pq -c "SELECT private.credito_reduzir_limite('$D') -> 'reconfirmacao' ->> 'motivo'"; }
# dois comandos: a contagem lê DEPOIS do commit da escrita (no mesmo comando veria o snapshot de antes)
redok() { local r; r="$(Pq -c "SELECT private.credito_reduzir_limite('$D') -> 'reconfirmacao' ->> 'reconfirmado'")"
  echo "$r/$(Pq -c "SELECT count(*) FROM public.credito_limite_reconfirmacao rc JOIN public.credito_limite l
                      ON l.grupo_user_id = rc.raiz AND l.versao = rc.versao WHERE rc.raiz = '$D'")"; }
# histórico íntegro de D: 6 parcelas de venda pagas em dia (prazo 30 d) + 1 título aberto de R$ 50
hist_d() { local i; zera; titulo 1 'A VENCER' 1.01.01 10 -20 50 50
  for i in 1 2 3 4 5 6; do titulo $((10+i)) RECEBIDO 1.01.01 $((60+i)) $((30+i)) 1000 0; baixa $((10+i)) $((30+i)); done; }
# vigente cuja ORIGEM é a ficha real de AGORA (as chaves coincidem) e 0/0 (cabe em qualquer teto conhecido)
vig_real() { vig_d
  F "UPDATE public.credito_limite_proposta SET ficha = public.credito_ficha('$D') WHERE grupo_user_id = '$D'"
  F "UPDATE public.credito_limite SET limite_brl = 0, prazo_max_dias = 0 WHERE grupo_user_id = '$D'"; }
check_b1_ficha_real() {
  hist_d; vig_real
  eq "E0 controle: ficha real íntegra igual à origem reconfirma pelo redutor (linha da versão vigente)" "$(redok)" "true/1"
  zera; titulo 1 'A VENCER' 1.01.01 10 -20 50 50; titulo 2 'PAGTO PARCIAL' 1.01.01 10 -20 300 0; vig_d
  eq "E1 PAGTO PARCIAL sem saldo (em_aberto nulo) pelo redutor: não reconfirma" "$(red)/$(nreconf)" "ficha_indeterminada:em_aberto_brl,exposicao_indeterminada/0"
  zera; titulo 1 'A VENCER' 1.01.01 10 -20 50 50; titulo 3 'RECEBIDO' 1.01.01 40 null 900 0; baixa 3 10; vig_d
  eq "E2b só a parcela sem vencimento: os dois sinais" "$(red)/$(nreconf)" "ficha_indeterminada:prazo_honrado_indeterminado,valor_pago_indeterminado/0"
  zera; titulo 1 'A VENCER' 1.01.01 10 -20 50 50; titulo 4 'RECEBIDO' 2.01.01 null 20 500 0; baixa 4 20; vig_d
  eq "E3 pontual sem emissão (B5) pelo redutor: não reconfirma" "$(red)" "ficha_indeterminada:prazo_honrado_indeterminado"
  # no redutor, sem cobertura sempre chega junto do aviso sync_defasado (barra antes); o writer barra sozinho
  zera; sync oben x x; vig_d
  eq "E4 CR nunca sincronizado: o redutor barra pelo aviso" "$(red)" "aviso:sync_defasado"
  local r4; r4="$(Pq -c "SELECT private.credito_reconfirmar_limite('$D', l, public.credito_ficha('$D'), 0, ARRAY[]::text[]) ->> 'motivo' FROM public.credito_limite l WHERE l.grupo_user_id = '$D'")"
  case "$r4" in ficha_indeterminada:*faturamento_sem_cobertura*) ok "E4b writer com a ficha real sem cobertura e sem aviso: não reconfirma ($r4)";; *) bad "E4b sem cobertura — veio [$r4]";; esac
  zera
}
# gate dormente: decisão de pedido (modo sombra, sem solicitação)
gate() { F "DELETE FROM public.credito_reserva; DELETE FROM public.credito_decisao_pedido"
  Pq -c "SELECT private.credito_avaliar_reservar('$PVC', 'oben', 501, 'r-$1', 100, 28, 'sombra')" > "$SAB/gate.json"; }
gj() { J "$1" < "$SAB/gate.json"; }
gd() { Pq -c "SELECT $1 FROM public.credito_decisao_pedido ORDER BY created_at DESC LIMIT 1"; }
# o P1 aceito no #4424: vigente sem_evidencia cuja origem JÁ era a ficha com a parcela sem vencimento (chaves
# iguais) — sem o B1 renovaria a frescura (provado pela F4, que exige true/1 sem o sinal)
cen_p1_4424() { hist_d; titulo 3 'RECEBIDO' 1.01.01 40 null 900 0; baixa 3 10; vig_real
  F "UPDATE public.credito_limite SET risco = 'sem_evidencia' WHERE grupo_user_id = '$D'"; }
check_p1_4424() {
  cen_p1_4424
  eq "E2 #4424: sem_evidencia + parcela sem vencimento, origem igual — só valor_pago_indeterminado, nada gravado" \
     "$(red)/$(nreconf)" "ficha_indeterminada:valor_pago_indeterminado/0"
}
check_gate() {
  zera; titulo 1 'A VENCER' 1.01.01 10 -20 50 50
  vig_d; F "UPDATE public.credito_limite SET ficha_calculada_em = now() WHERE grupo_user_id = '$D'"
  gate 1
  eq "K0 controle: verde/dentro_limite, exposição 50 na linha e no retorno" \
     "$(gj "d['faixa']+'/'+d['motivo']+'/'+str(d['exposicao_titulos_brl'])")/$(gd "coalesce(exposicao_titulos_brl::text,'NULL')")" "verde/dentro_limite/50/50"
  titulo 2 'PAGTO PARCIAL' 1.01.01 10 -20 300 0   # forma real: parcial com saldo espelhado zero
  gate 2
  eq "K1 PAGTO PARCIAL sem saldo: amarelo/exposicao_indeterminada, retorno NULL (não 50), sem reserva" \
     "$(gj "d['faixa']+'/'+d['motivo']+'/'+str(d['exposicao_titulos_brl'])")/$(Pq -c "SELECT count(*) FROM public.credito_reserva")" "amarelo/exposicao_indeterminada/None/0"
  eq "K2 linha de credito_decisao_pedido grava NULL (não a soma parcial)" "$(gd "coalesce(exposicao_titulos_brl::text,'NULL')")/$(gd "exposicao_reservas_brl")" "NULL/0"
  F "DELETE FROM public.fin_contas_receber WHERE omie_codigo_lancamento = 2"
  titulo 2 'A VENCER' 1.01.01 10 -20 300 NULL   # saldo ausente (stub; o DDL de prod gera o saldo)
  gate 3
  eq "K3 saldo ausente: amarelo, exposição NULL na linha" "$(gj "d['faixa']+'/'+str(d['exposicao_titulos_brl'])")/$(gd "coalesce(exposicao_titulos_brl::text,'NULL')")" "amarelo/None/NULL"
  F "DELETE FROM public.credito_reserva; DELETE FROM public.credito_decisao_pedido"
  zera
}
check_acl() {
  eq "C1 ACL de prod: os dois só postgres; anon/authenticated/service_role sem EXECUTE" \
     "$(Pq -c "SELECT has_function_privilege('anon','$RECONF','EXECUTE') OR has_function_privilege('authenticated','$RECONF','EXECUTE')
               OR has_function_privilege('service_role','$RECONF','EXECUTE')
               OR has_function_privilege('anon','$GATE','EXECUTE') OR has_function_privilege('authenticated','$GATE','EXECUTE')
               OR has_function_privilege('service_role','$GATE','EXECUTE')")" "f"
}
TODOS=(check_b1_writer check_b1_ficha_real check_p1_4424 check_gate check_acl)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c" 2>> "$SAB/ctl.err"; done
if grep -qE "ERRO(R)?:" "$SAB/ctl.err"; then bad "controle sem erro de SQL — $(grep -m1 -E "ERRO(R)?:" "$SAB/ctl.err" | head -c 300)"; else ok "controle sem erro de SQL"; fi
echo "controle: PASS=$PASS FAIL=$FAIL"

# ══ falsificação (controle verde na MESMA invocação; uma camada por vez) ═══════════════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
NSAB=14   # sabotagens declaradas abaixo (conferido contra a contagem no fim)
espelho() { python3 - "$MIGB1" "$SAB/m.sql" "$1" "$2" "${3:-sem_pos}" <<'PY'
import sys
src, dst, velho, novo, modo = sys.argv[1:6]
t = open(src, encoding="utf-8").read()
def corta(t, ini, fim):
    a = t.index(ini); b = t.index(fim, a + len(ini)) + len(fim)
    return t[:a] + t[b:]
t = corta(t, "DO $guarda$", "$guarda$;")
if velho:
    n = t.count(velho)
    if n != 1:
        sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
    t = t.replace(velho, novo)
if modo == "sem_pos":
    t = corta(t, "DO $pos$", "$pos$;")
open(dst, "w", encoding="utf-8").write(t)
PY
}
restaura() {
  if ! { espelho "" "" com_pos && P -q -1 -f "$SAB/m.sql" > "$SAB/r.log" 2>&1; }; then
    echo "  ⚠️  restaurar falhou: $(grep -v NOTICE "$SAB/r.log" | head -c 300)"; exit 1
  fi
}
sabota() { # rótulo check velho novo
  espelho "$3" "$4" || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if ! P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $1: espelho não aplicou — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1)); return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$2" 2> "$SAB/chk.err"; QUIETO=0
  if grep -qE "ERRO(R)?:" "$SAB/chk.err"; then
    echo "  ❌ $1: $2 vermelho por ERRO de SQL, não pela asserção — $(grep -m1 -E "ERRO(R)?:" "$SAB/chk.err" | head -c 200)"; FAIL=$((f0+1)); PASS=$p0
  elif [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $1: $2 ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $1: $2 continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
sabota_libera() { # rótulo cenário velho novo — sem a camada, o cenário TEM de gravar a reconfirmação
  espelho "$3" "$4" || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1 || { echo "  ⚠️  $1: espelho não aplicou"; FAIL=$((FAIL+1)); return; }
  local v; "$2" 2> "$SAB/chk.err"; v="$(redok 2>> "$SAB/chk.err")"
  if grep -qE "ERRO(R)?:" "$SAB/chk.err"; then echo "  ❌ $1: erro de SQL"; FAIL=$((FAIL+1))
  elif [ "$v" = "true/1" ]; then echo "  ✅ $1: sem a camada gravou ($v)"; SABS=$((SABS+1))
  else echo "  ❌ $1: sem a camada veio [$v], não true/1 (camada redundante)"; FAIL=$((FAIL+1)); fi
  restaura
}
sabota_aplica() { # rótulo velho novo [mensagem exata] — a pós-condição TEM de abortar
  espelho "$2" "$3" com_pos || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1)); restaura
  else case "$(cat "$SAB/s.log")" in *"POS credito-r2-b1${4:-}"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: abortou por outro motivo — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1));; esac; fi
}
sabota "F1 B1 inteiro desligado" check_b1_writer \
  "  IF v_indet IS NOT NULL THEN" "  IF false THEN"
sabota "F2 em_aberto_brl nulo deixa de barrar" check_b1_writer \
  "WHERE (p_f ->> 'em_aberto_brl') IS NULL" "WHERE false"
sabota "F3 exposicao_indeterminada fora da lista" check_b1_writer \
  "IN ('exposicao_indeterminada'," "IN ('x_exposicao',"
sabota_libera "F4 valor_pago_indeterminado fora da lista: o caso #4424 RECONFIRMA (true/1)" cen_p1_4424 \
  "'valor_pago_indeterminado'," "'x_valor_pago',"
sabota "F5 prazo_honrado_indeterminado fora da lista (ficha real)" check_b1_ficha_real \
  "'prazo_honrado_indeterminado','faturamento_sem_cobertura'" "'x_prazo','faturamento_sem_cobertura'"
sabota "F6 faturamento_sem_cobertura fora da lista (ficha real)" check_b1_ficha_real \
  "'prazo_honrado_indeterminado','faturamento_sem_cobertura'" "'prazo_honrado_indeterminado','x_fat'"
sabota "F7 chave motivos_ausencia AUSENTE passa (só ela: null/texto seguem barrados)" check_b1_writer \
  "  IF jsonb_typeof(p_f -> 'motivos_ausencia') IS DISTINCT FROM 'array' THEN" "  IF p_f ? 'motivos_ausencia' AND jsonb_typeof(p_f -> 'motivos_ausencia') IS DISTINCT FROM 'array' THEN"
sabota "F8 precisão: qualquer motivo barra" check_b1_writer \
  "           WHERE e IN ('exposicao_indeterminada'," "           WHERE e IS NOT NULL OR e IN ('exposicao_indeterminada',"
sabota "F9 gate grava a soma parcial na decisão" check_gate \
  "CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END, v_reservas," "v_titulos, v_reservas,"
sabota "F10 gate devolve a soma parcial" check_gate \
  "'exposicao_titulos_brl', CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END," "'exposicao_titulos_brl', v_titulos,"
sabota_aplica "F11 reconfirmar aberto ao anon (pós-condição)" \
  "DO \$pos\$" "GRANT EXECUTE ON FUNCTION $RECONF TO anon;
DO \$pos\$" ": $RECONF executável por PUBLIC/anon/authenticated"
sabota_aplica "F12 corpo do gate diferente do desta migration (pós-condição md5)" \
  "'exposicao_titulos_brl', CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END," "'exposicao_titulos_brl', CASE WHEN v_indet > 0 AND true THEN NULL ELSE v_titulos END,"
sabota "F13 gate volta à régua antiga (parcial zerado não é indeterminado)" check_gate \
  "count(*) FILTER (WHERE f.saldo IS NULL OR (f.status_titulo = 'PAGTO PARCIAL' AND NOT f.saldo > 0))," "count(*) FILTER (WHERE f.saldo IS NULL),"
sabota_aplica "F14 gate SECURITY INVOKER (pós-condição; md5 do corpo preservado)" \
  "DO \$pos\$" "ALTER FUNCTION $GATE SECURITY INVOKER;
DO \$pos\$" ": $GATE perdeu SECURITY DEFINER"

# controle depois das sabotagens: a migration restaurada continua verde
restaura
QUIETO=1; f0=$FAIL; for c in "${TODOS[@]}"; do "$c"; done; QUIETO=0
if [ "$FAIL" = "$f0" ]; then ok "Z1 restaurada continua verde"; else bad "Z1 restaurada ficou vermelha"; fi
eq "Z2 corpos finais = os desta migration" "$(md5f "$RECONF")/$(md5f "$GATE")" "$NOVO_MD5"
echo "resultado: PASS=$PASS FAIL=$FAIL sabotagens_vermelhas=$SABS/$NSAB locale=$LOC"
[ "$FAIL" = 0 ] && [ "$SABS" = "$NSAB" ] && echo "PROVA_OK credito-r2-b1" && exit 0
exit 1
