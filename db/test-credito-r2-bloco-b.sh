#!/usr/bin/env bash
# shellcheck disable=SC2329  # os check_* são invocados indiretamente, pelo array TODOS e pelo sabota() (o shellcheck não vê).
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — crédito-IA rodada 2, BLOCO B da revisão Codex retroativa (2026-12-02): ficha e sombra.
# Migration sob prova: supabase/migrations/20261202235000_credito_r2_bloco_b_ficha_sombra.sql (a MIGBB).
# Base = prod: a cadeia REAL do test-credito-alerta-omie-codex.sh (base 7 + sombra v2 + IA-avaliar +
# saúde + 5b + reconfirmação + rodada 2 + alerta Omie) + a ficha da rodada 2 (220000 → 230000 → 092000).
# G0 prova repo = prod (md5 prosrc dos 2 corpos, psql-ro 2026-12-02 23:4x UTC).
# Achados: B3 (ausente ≠ zero: faturamento sem cobertura; exposição com resíduo indeterminado),
# B2 (frescor pelo timestamp bruto), B5 (pontual sem emissão ≠ nunca honrou), B4 (parcela sem vencimento).
# Rode: bash db/test-credito-r2-bloco-b.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-r2-bloco-b.sh
# ╚═════════════════════════════════════════════════════════════════
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5496}"
SLUG="credito-r2-bloco-b"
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

md5f() { Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$1'::regprocedure"; }
FICHA='public.credito_ficha(uuid)'
AVAL='private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'
echo "· aplicação"
eq "G0 corpos da cadeia do repo = PROD (ficha/avaliar, psql-ro 2026-12-02)" \
   "$(md5f "$FICHA")/$(md5f "$AVAL")" "2b710b605f4cdb3841b8d809f3900593/c9e700abc0d56d2ed6b3e8ca0c681c6d"
python3 - "$MIGBB" "$SAB/g.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
assert t.count("'2b710b605f4cdb3841b8d809f3900593'") == 1
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'2b710b605f4cdb3841b8d809f3900593'", "'0b710b605f4cdb3841b8d809f3900593'"))
PY
if P -q -1 -f "$SAB/g.sql" > "$SAB/g.log" 2>&1; then bad "G1 guarda não pegou ficha divergente"
else tem "G1 guarda aborta com ficha divergente do pré-flight" "$(cat "$SAB/g.log")" "GUARDA credito-r2-bloco-b"; fi
eq "G1 nada mudou" "$(md5f "$FICHA")/$(md5f "$AVAL")" "2b710b605f4cdb3841b8d809f3900593/c9e700abc0d56d2ed6b3e8ca0c681c6d"
if P -q -1 -f "$MIGBB" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (guarda + 2 corpos + pós-condição)"
else bad "A0 migration falhou: $(grep -v NOTICE "$SAB/a.log" | head -c 1500)"; exit 1; fi
echo "md5 novos: ficha=$(md5f "$FICHA") avaliar=$(md5f "$AVAL")"
if P -q -1 -f "$MIGBB" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente"
else bad "A0b re-aplicar falhou: $(grep -v NOTICE "$SAB/a2.log" | head -c 600)"; fi
# decisão documentada: re-aplicar a 210000 do alerta DEPOIS desta aborta na guarda dela (conferida
# contra o avaliar antigo) — e não altera nada
if P -q -1 -f "$MIGB" > "$SAB/b.log" 2>&1; then bad "A1 re-aplicar a 210000 passou (a guarda do alerta não vê o avaliar novo)"
else tem "A1 re-aplicar a 210000 depois desta aborta na guarda do alerta (aceito)" "$(cat "$SAB/b.log")" "GUARDA credito-alerta-omie-codex"; fi
eq "A1b o avaliar segue o desta migration" "$(md5f "$AVAL")" "$(python3 -c "import re,sys; t=open(sys.argv[1]).read(); print(re.search(r\"credito_sombra_avaliar\(uuid,text,bigint,numeric,integer\)', '[0-9a-f]{32}', '([0-9a-f]{32})'\", t).group(1))" "$MIGBB")"

# ══ cenários — raiz D (um par só: oben 501) ══════════════════════════════════════════════════
HOJE="(now() AT TIME ZONE 'America/Sao_Paulo')::date"
ficha() { Pq -c "SELECT public.credito_ficha('$D') $1"; }
zera() { F "DELETE FROM public.fin_contas_receber; DELETE FROM public.v_titulo_baixas"; sync_frescos; }
# titulo lanc status categoria emissao(dias atrás|null) vencimento(dias atrás|null) valor saldo
titulo() { local em="NULL" ve="NULL"; [ "$4" = null ] || em="$HOJE - $4"; [ "$5" = null ] || ve="$HOJE - $5"
  F "INSERT INTO public.fin_contas_receber(company, omie_codigo_cliente, omie_codigo_lancamento, status_titulo,
       categoria_codigo, data_emissao, data_vencimento, valor_documento, saldo)
     VALUES ('oben', 501, $1, '$2', NULLIF('$3',''), $em, $ve, $6, $7)"; }
baixa() { F "INSERT INTO public.v_titulo_baixas VALUES ('oben', $1, 'CR', $HOJE - $2, 'titulo')"; }

check_b2() {   # 48h02 é defasado (antes: round(48.03,1)=48.0 passava); 47h58 segue fresco
  zera; titulo 1 'A VENCER' 1.01.01 10 -20 3000 3000
  sync oben '48 hours 2 minutes' '1 day'
  eq "B2a 48h02: horas exibidas 48.0, fresco=false, sync_defasado:oben" \
     "$(ficha "-> 'sync' -> 'oben' ->> 'horas'")/$(ficha "-> 'sync' -> 'oben' ->> 'fresco'")/$(ficha "-> 'motivos_ausencia' ? 'sync_defasado:oben'")" "48.0/false/t"
  sync oben '47 hours 58 minutes' '1 day'
  eq "B2b 47h58: fresco=true, sem sync_defasado" \
     "$(ficha "-> 'sync' -> 'oben' ->> 'fresco'")/$(ficha "-> 'motivos_ausencia' ? 'sync_defasado:oben'")" "true/f"
  sync oben '-1 day' '1 day'   # last_sync_at AMANHÃ (idade negativa)
  eq "B2c sync no futuro não é cobertura: fresco=false, sync_defasado:oben" \
     "$(ficha "-> 'sync' -> 'oben' ->> 'fresco'")/$(ficha "-> 'motivos_ausencia' ? 'sync_defasado:oben'")" "false/t"
}
check_b3_ficha() {   # zero sem cobertura ≠ zero; zero com fonte fresca = zero observado
  zera; sync oben x x
  eq "B3a CR nunca sincronizado, 0 título: faturamento/compra média NULL + faturamento_sem_cobertura" \
     "$(ficha "->> 'faturamento_180d_brl'")/$(ficha "->> 'compra_media_mensal_brl'")/$(ficha "-> 'motivos_ausencia' ? 'faturamento_sem_cobertura'")/$(ficha "->> 'estado_historico'")" \
     "//t/historico_inconclusivo"
  sync_frescos
  eq "B3b fonte fresca, 0 título: zero observado (0/0.00, sem o motivo)" \
     "$(ficha "->> 'faturamento_180d_brl'")/$(ficha "->> 'compra_media_mensal_brl'")/$(ficha "-> 'motivos_ausencia' ? 'faturamento_sem_cobertura'")" "0/0.00/f"
  titulo 1 'A VENCER' 1.01.01 10 -20 600 600; sync oben '3 days' '3 days'
  eq "B3c fonte defasada com venda: o positivo segue (piso observado)" \
     "$(ficha "->> 'faturamento_180d_brl'")/$(ficha "-> 'motivos_ausencia' ? 'faturamento_sem_cobertura'")" "600/f"
}
check_b5() {   # pago em dia com vencimento e SEM emissão: não é "nunca honrou"
  zera; titulo 2 'A VENCER' 1.01.01 10 -20 3000 3000
  titulo 1 'RECEBIDO' 2.01.01 null 20 500 0; baixa 1 20
  eq "B5a pontual sem emissão: 1 paga, honrado NULL, prazo_honrado_indeterminado, sem nunca_honrado, teto 7" \
     "$(ficha "->> 'n_parcelas_pagas_365d'")/$(ficha "->> 'maior_prazo_honrado_dias'")/$(ficha "-> 'motivos_ausencia' ? 'prazo_honrado_indeterminado'")/$(ficha "-> 'motivos_ausencia' ? 'prazo_nunca_honrado'")/$(ficha "->> 'teto_prazo_dias'")" \
     "1//t/f/7"
  F "DELETE FROM public.v_titulo_baixas"; baixa 1 5   # venceu há 20 d, pago há 5 d: 15 d de atraso
  eq "B5b atrasado (controle): segue prazo_nunca_honrado, teto 7" \
     "$(ficha "-> 'motivos_ausencia' ? 'prazo_nunca_honrado'")/$(ficha "-> 'motivos_ausencia' ? 'prazo_honrado_indeterminado'")/$(ficha "->> 'teto_prazo_dias'")" "t/f/7"
  F "DELETE FROM public.v_titulo_baixas"; baixa 1 20
  titulo 4 'RECEBIDO' 1.01.01 30 30 200 0; baixa 4 30   # à vista: vencimento = emissão
  eq "B5c misto (à vista + pontual sem emissão): os dois motivos, honrado NULL, teto 7" \
     "$(ficha "-> 'motivos_ausencia' ? 'prazo_honrado_nao_positivo'")/$(ficha "-> 'motivos_ausencia' ? 'prazo_honrado_indeterminado'")/$(ficha "->> 'maior_prazo_honrado_dias'")/$(ficha "->> 'teto_prazo_dias'")" "t/t//7"
}
check_b4() {   # parcela paga sem vencimento entra e deixa a proporção indeterminada
  zera; titulo 2 'A VENCER' 1.01.01 10 -20 3000 3000
  titulo 1 'RECEBIDO' 1.01.01 50 30 100 0; baixa 1 30
  eq "B4a controle (só a pontual): 1 paga, pct 0, p50 0, p80 0, evidência suficiente" \
     "$(ficha "->> 'n_parcelas_pagas_365d'")/$(ficha "->> 'pct_valor_atrasado'")/$(ficha "->> 'atraso_p50_dias'")/$(ficha "->> 'atraso_p80_dias'")/$(ficha "->> 'evidencia_suficiente'")" "1/0.0000/0.0/0.0/true"
  titulo 5 'RECEBIDO' 1.01.01 40 null 700 0; baixa 5 -1   # baixa com data de AMANHÃ
  eq "B4e baixa no futuro não conta: segue 1 paga, pct 0, evidência suficiente" \
     "$(ficha "->> 'n_parcelas_pagas_365d'")/$(ficha "->> 'pct_valor_atrasado'")/$(ficha "->> 'evidencia_suficiente'")" "1/0.0000/true"
  F "DELETE FROM public.fin_contas_receber WHERE omie_codigo_lancamento = 5; DELETE FROM public.v_titulo_baixas WHERE omie_codigo_lancamento = 5"
  titulo 3 'RECEBIDO' 1.01.01 40 null 900 0; baixa 3 10
  eq "B4b + R\$ 900 sem vencimento: 2 pagas, pct/p50/p80 NULL, valor_pago_indeterminado, sem evidência" \
     "$(ficha "->> 'n_parcelas_pagas_365d'")/$(ficha "->> 'pct_valor_atrasado'")/$(ficha "->> 'atraso_p50_dias'")/$(ficha "->> 'atraso_p80_dias'")/$(ficha "-> 'motivos_ausencia' ? 'valor_pago_indeterminado'")/$(ficha "->> 'evidencia_suficiente'")" \
     "2////t/false"
  eq "B4c o honrado da pontual segue (20 d) e não há nunca_honrado" \
     "$(ficha "->> 'maior_prazo_honrado_dias'")/$(ficha "-> 'motivos_ausencia' ? 'prazo_nunca_honrado'")" "20/f"
  F "DELETE FROM public.fin_contas_receber WHERE omie_codigo_lancamento = 1; DELETE FROM public.v_titulo_baixas WHERE omie_codigo_lancamento = 1"
  eq "B4d só a sem vencimento: nem nunca_honrado nem honrado — indeterminado, teto 7" \
     "$(ficha "-> 'motivos_ausencia' ? 'prazo_nunca_honrado'")/$(ficha "-> 'motivos_ausencia' ? 'prazo_honrado_indeterminado'")/$(ficha "->> 'teto_prazo_dias'")" "f/t/7"
}
aval() { Pq -c "SELECT private.credito_sombra_avaliar('$PVC', 'oben', 501, 100, 28) $1"; }
PVX=0d0d0d0d-0000-0000-0000-000000000001   # outro PV do grupo D, sem reserva (exposição que ninguém mediu)
check_b3_sombra() {   # resíduo indeterminado ⇒ exposição NULL, não a soma parcial
  zera; titulo 1 'A VENCER' 1.01.01 10 -20 50 50
  eq "B3d controle: exposição medida = 50" "$(aval "->> 'exposicao_titulos_brl'")" "50"
  titulo 2 'PAGTO PARCIAL' 1.01.01 10 -20 300 0
  eq "B3e PAGTO PARCIAL sem saldo: exposição NULL (antes 50)" "$(aval "->> 'exposicao_titulos_brl'")/$(aval "? 'exposicao_titulos_brl'")" "/t"
  # com limite vigente, fresco e risco baixo: a decisão chega à etapa da exposição
  F "DELETE FROM public.credito_limite_reconfirmacao; DELETE FROM public.credito_limite; DELETE FROM public.credito_limite_proposta"
  Pq -c "SELECT public.t_limite('$D', 10000, 28, 'baixo');" >/dev/null
  eq "B3f com limite: resíduo indeterminado segura em amarelo/exposicao_indeterminada" "$(aval "->> 'faixa'")/$(aval "->> 'motivo'")" "amarelo/exposicao_indeterminada"
  F "DELETE FROM public.fin_contas_receber WHERE omie_codigo_lancamento = 2"
  eq "B3g controle com limite: verde/dentro_limite, títulos 50, reservas 0" \
     "$(aval "->> 'faixa'")/$(aval "->> 'motivo'")/$(aval "->> 'exposicao_titulos_brl'")/$(aval "->> 'exposicao_reservas_brl'")" "verde/dentro_limite/50/0"
  pv "$PVX" oben separacao 200 "$D" 9100
  eq "B3h PV do grupo sem reserva: reservas NULL (não 0), títulos seguem 50, amarelo" \
     "$(aval "->> 'exposicao_reservas_brl'")/$(aval "? 'exposicao_reservas_brl'")/$(aval "->> 'exposicao_titulos_brl'")/$(aval "->> 'motivo'")" "/t/50/exposicao_indeterminada"
  F "DELETE FROM public.sales_orders WHERE id = '$PVX'; DELETE FROM public.credito_limite_reconfirmacao; DELETE FROM public.credito_limite; DELETE FROM public.credito_limite_proposta"
}
check_acl() {
  eq "C1 ACL de prod: ficha só postgres+service_role, avaliar só postgres; anon/authenticated sem EXECUTE" \
     "$(Pq -c "SELECT has_function_privilege('anon','$FICHA','EXECUTE') OR has_function_privilege('authenticated','$FICHA','EXECUTE')
               OR has_function_privilege('anon','$AVAL','EXECUTE') OR has_function_privilege('authenticated','$AVAL','EXECUTE')")/$(Pq -c "SELECT has_function_privilege('service_role','$FICHA','EXECUTE')")" "f/t"
}
TODOS=(check_b2 check_b3_ficha check_b5 check_b4 check_b3_sombra check_acl)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

# ══ falsificação (controle verde na MESMA invocação; uma camada por vez) ═══════════════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
NSAB=17   # sabotagens declaradas abaixo (conferido contra a contagem no fim)
# espelho: troca 1 trecho; sem a guarda (o corpo corrente pode ser o sabotado anterior) e, em sabota,
# sem a pós-condição de md5 (o corpo sabotado não é o novo por definição)
espelho() { python3 - "$MIGBB" "$SAB/m.sql" "$1" "$2" "${3:-sem_pos}" <<'PY'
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
  local f0=$FAIL p0=$PASS; QUIETO=1; "$2"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $1: $2 ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $1: $2 continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
sabota_aplica() { # rótulo velho novo — a pós-condição TEM de abortar
  espelho "$2" "$3" com_pos || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1)); restaura
  else case "$(cat "$SAB/s.log")" in *"POS credito-r2-bloco-b"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: abortou por outro motivo — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1));; esac; fi
}
sabota "F1 B2 volta a comparar o arredondado" check_b2 \
  "           now() - max(s.last_sync_at) BETWEEN interval '0' AND interval '48 hours'" \
  "           round((extract(epoch FROM now() - max(s.last_sync_at)) / 3600)::numeric, 1) BETWEEN 0 AND 48"
sabota "F2 B3 zero sem cobertura volta a ser zero" check_b3_ficha \
  "  ELSIF COALESCE(v_fat, 0) = 0 AND NOT v_sync_ok THEN" "  ELSIF false THEN"
sabota "F3 B5 nunca_honrado sem exigir 0 pontual" check_b5 \
  "        AND COALESCE(v_pg_pontual, 0) = 0 AND COALESCE(v_pg_sem_venc, 0) = 0 THEN" "        THEN"
sabota "F4 B5 indeterminado cai no teto do ausente (28)" check_b5 \
  "OR v_prazo_nunca_honrado OR v_prazo_indeterminado THEN 7" "OR v_prazo_nunca_honrado THEN 7"
sabota "F5 B4 parcela sem vencimento volta a sumir" check_b4 \
  "       -- atraso NULL, conta como paga e deixa proporção/percentis indeterminados" \
  "       AND f.data_vencimento IS NOT NULL"
sabota "F6 B4 proporção ignora o atraso desconhecido" check_b4 \
  "                     AND NOT bool_or(atraso IS NULL)
                -- 0 parcela" "
                -- 0 parcela"
sabota "F7 B4 percentil sobre o subconjunto" check_b4 \
  "           CASE WHEN NOT bool_or(atraso IS NULL)
                THEN round(percentile_cont(0.5)" "           CASE WHEN true
                THEN round(percentile_cont(0.5)"
sabota "F8 B4/B5 nunca_honrado ignora a parcela sem vencimento" check_b4 \
  "AND COALESCE(v_pg_sem_venc, 0) = 0 THEN" "THEN"
sabota "F9 B3 sombra devolve a soma parcial" check_b3_sombra \
  "'exposicao_titulos_brl', CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END," "'exposicao_titulos_brl', v_titulos,"
sabota "F12 B2 sync no futuro volta a valer" check_b2 \
  "BETWEEN interval '0' AND interval '48 hours'" "<= interval '48 hours'"
sabota "F13 baixa no futuro volta a contar" check_b4 \
  "       AND b.data_baixa_final::date <= v_hoje" "       AND true"
sabota "F14 B5 misto: o à vista esconde o desconhecido" check_b5 \
  "AND (COALESCE(v_pg_pontual_sem_em, 0) > 0 OR" "AND (false OR"
sabota "F15 reservas com PV não medido voltam a 0" check_b3_sombra \
  "'exposicao_reservas_brl', CASE WHEN v_pv_indet THEN NULL ELSE v_reservas END," "'exposicao_reservas_brl', v_reservas,"
sabota "F16 resíduo indeterminado libera verde" check_b3_sombra \
  "    ELSIF v_indet > 0 OR v_pv_indet THEN" "    ELSIF false THEN"
sabota "F17 p80 sempre NULL" check_b4 \
  "           CASE WHEN NOT bool_or(atraso IS NULL)
                THEN round(percentile_cont(0.8)" "           CASE WHEN false
                THEN round(percentile_cont(0.8)"
sabota_aplica "F10 avaliar aberto ao anon (pós-condição)" \
  "DO \$pos\$" "GRANT EXECUTE ON FUNCTION private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer) TO anon;
DO \$pos\$"
sabota_aplica "F11 corpo da ficha diferente do desta migration (pós-condição md5)" \
  "  ELSIF COALESCE(v_fat, 0) = 0 AND NOT v_sync_ok THEN" "  ELSIF COALESCE(v_fat, 0) = 0 AND NOT v_sync_ok AND true THEN"

# controle depois das sabotagens: a migration restaurada continua verde
restaura
QUIETO=1; f0=$FAIL; for c in "${TODOS[@]}"; do "$c"; done; QUIETO=0
if [ "$FAIL" = "$f0" ]; then ok "Z1 restaurada continua verde"; else bad "Z1 restaurada ficou vermelha"; fi
eq "Z2 corpos finais = os desta migration" "$(md5f "$FICHA")/$(md5f "$AVAL")" "$(python3 -c "import re,sys; t=open(sys.argv[1]).read(); m=re.findall(r\"'[0-9a-f]{32}', '([0-9a-f]{32})'\", t); print('/'.join(m[:2]))" "$MIGBB")"
echo "resultado: PASS=$PASS FAIL=$FAIL sabotagens_vermelhas=$SABS/$NSAB locale=$LOC"
[ "$FAIL" = 0 ] && [ "$SABS" = "$NSAB" ] && echo "PROVA_OK credito-r2-bloco-b" && exit 0
exit 1
