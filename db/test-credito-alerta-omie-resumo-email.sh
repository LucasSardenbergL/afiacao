#!/usr/bin/env bash
# shellcheck disable=SC2329  # os check_* são invocados indiretamente, pelo array TODOS e pelo sabota() (o shellcheck não vê).
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — crédito-IA, alerta do Omie: resumo diário também por E-MAIL, com piso de R$ 500 (2026-12-09).
# Migration sob prova: supabase/migrations/20261211090100_credito_alerta_omie_resumo_email.sql (a MIGC),
# aplicada sobre a MIGA + MIGB (já em prod). Base copiada de db/test-credito-alerta-omie-codex.sh (zonas 1–5).
# ACL de prod: public.pode_ver_carteira_completa SEM EXECUTE para authenticated (o helper é o private).
# Base = prod: base 7 + sombra v2 + IA-avaliar + saúde + 5b + reconfirmação + rodada 2 (migrations REAIS).
# A decisão 🔴 vem da SOMBRA REAL (lote → credito_sombra_decisao); o fechamento reexecuta o avaliar real.
# Único stub do caminho: _push_enviar (grava a chamada numa tabela em vez de net.http_post).
# Rode: bash db/test-credito-alerta-omie-codex.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-alerta-omie-codex.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5497}"
SLUG="credito-alerta-omie-resumo-email"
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
PASS=0; FAIL=0; QUIETO=0
echo "· aplicação"
eq "G0 corpo de credito_sombra_avaliar da cadeia = PROD (md5 prosrc, psql-ro 2026-12-02)" \
   "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'::regprocedure")" \
   "c9e700abc0d56d2ed6b3e8ca0c681c6d"
python3 - "$MIGA" "$SAB/g.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
assert t.count("'c9e700abc0d56d2ed6b3e8ca0c681c6d'") == 1
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'c9e700abc0d56d2ed6b3e8ca0c681c6d'", "'09e700abc0d56d2ed6b3e8ca0c681c6d'"))
PY
if P -q -1 -f "$SAB/g.sql" > "$SAB/g.log" 2>&1; then bad "G1 guarda não pegou contrato divergente"
else tem "G1 guarda aborta com avaliar divergente do conferido" "$(cat "$SAB/g.log")" "GUARDA credito-alerta-omie"; fi
eq "G1 nada ficou" "$(Pq -c "SELECT to_regclass('public.credito_alerta_omie_episodio') IS NULL")" "t"
if P -q -1 -f "$MIGA" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (guarda + objetos + pós-condição)"
else bad "A0 migration falhou: $(grep -v NOTICE "$SAB/a.log" | head -c 1500)"; exit 1; fi
if P -q -1 -f "$MIGA" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente"
else bad "A0b re-aplicar falhou: $(grep -v NOTICE "$SAB/a2.log" | head -c 600)"; fi
eq "A0c cron: 1 job de cada, dono postgres" \
   "$(Pq -c "SELECT string_agg(jobname || '@' || username, ',' ORDER BY jobname) FROM cron.job WHERE jobname LIKE 'credito-alerta-omie%'")" \
   "credito-alerta-omie@postgres,credito-alerta-omie-resumo@postgres"
# o achado P2-4 reproduzido: com a ACL de prod, a policy da MIGA dá 42501 ao gestor no SELECT direto
Pq -c "SELECT private.credito_alerta_omie_tick();" >/dev/null
tem "PR0 MIGA sob a ACL de prod: gestor lê as tabelas por SELECT direto ⇒ 42501 (o achado)" \
    "$(como "$G" "SELECT public.t_try(\$q\$SELECT count(*) FROM public.credito_alerta_omie_rodada\$q\$)")" "42501"
python3 - "$MIGB" "$SAB/gb.sql" <<'PY2'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
assert t.count("'f0f2d525c64abf8a5b41f9ba43a8388b'") == 1
open(sys.argv[2], "w", encoding="utf-8").write(t.replace("'f0f2d525c64abf8a5b41f9ba43a8388b'", "'00f2d525c64abf8a5b41f9ba43a8388b'"))
PY2
eq "GB0 corpo do tick da MIGA neste PG = o de PROD (md5 prosrc, psql-ro 2026-12-02)" \
   "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_alerta_omie_tick()'::regprocedure")" "f0f2d525c64abf8a5b41f9ba43a8388b"
if P -q -1 -f "$SAB/gb.sql" > "$SAB/gb.log" 2>&1; then bad "GB1 guarda da MIGB não pegou corpo divergente"
else tem "GB1 guarda da MIGB aborta com corpo divergente do conferido" "$(cat "$SAB/gb.log")" "GUARDA credito-alerta-omie-codex"; fi
eq "GB1 nada ficou" "$(Pq -c "SELECT to_regprocedure('private.credito_alerta_omie_destino(uuid)') IS NULL")" "t"
if P -q -1 -f "$MIGB" > "$SAB/b.log" 2>&1; then ok "B0 migration de correção aplica (guarda + objetos + pós-condição)"
else bad "B0 migration de correção falhou: $(grep -v NOTICE "$SAB/b.log" | head -c 1500)"; exit 1; fi
if P -q -1 -f "$MIGB" > "$SAB/b2.log" 2>&1; then ok "B0b re-aplicação idempotente"
else bad "B0b re-aplicar falhou: $(grep -v NOTICE "$SAB/b2.log" | head -c 600)"; fi
eq "B0c cron do resumo de hora em hora 11-14 UTC, dono postgres" \
   "$(Pq -c "SELECT schedule || '@' || username FROM cron.job WHERE jobname = 'credito-alerta-omie-resumo'")" "0 11-14 * * *@postgres"
restaura() { P -q -1 -f "$MIGB" > "$SAB/r.log" 2>&1 || { echo "  ⚠️  restaurar falhou: $(grep -v NOTICE "$SAB/r.log" | head -c 300)"; exit 1; }; }

# ══ ZONA 5 — helpers e cenários ═══════════════════════════════════════════════════════════════
tick()   { Pq -c "SELECT private.credito_alerta_omie_tick() ->> 'erros';"; }
q()      { Pq -c "$1"; }
neps()   { q "SELECT count(*) || '/' || count(*) FILTER (WHERE status = 'aberto') FROM public.credito_alerta_omie_episodio WHERE grupo_user_id = '$1';"; }
npush()  { q "SELECT count(*) FROM public.t_push;"; }
nenv()   { q "SELECT count(*) FROM public.credito_alerta_omie_envio;"; }
lote_id(){ q "SELECT push_lote_id FROM public.credito_alerta_omie_envio WHERE push_lote_id IS NOT NULL ORDER BY enfileirado_em LIMIT 1;"; }
assina() { F "INSERT INTO public.push_subscriptions(user_id, endpoint) VALUES ('$1', 'https://push.teste/$1')"; }
dono()   { F "INSERT INTO public.carteira_assignments(customer_user_id, owner_user_id, source, eligible) VALUES ('$1', '$2', 'omie', true)"; }
envelhece_envios() { F "UPDATE public.credito_alerta_omie_envio SET criado_em = criado_em - interval '$1', enfileirado_em = enfileirado_em - interval '$1'"; }
reconf_velho() { F "UPDATE public.credito_alerta_omie_episodio SET reconferido_em = now() - interval '2 hours' WHERE status = 'aberto'"; }
paga()   { F "UPDATE public.fin_contas_receber SET saldo = 0, status_titulo = 'RECEBIDO' WHERE omie_codigo_lancamento = $1"; }
limpa() {
  F "DELETE FROM public.credito_alerta_omie_pv; DELETE FROM public.credito_alerta_omie_envio;
     DELETE FROM public.credito_alerta_omie_episodio; DELETE FROM public.credito_alerta_omie_resumo;
     DELETE FROM public.credito_alerta_omie_rodada; DELETE FROM public.t_push; DELETE FROM public.push_subscriptions;
     DELETE FROM public.carteira_assignments; DELETE FROM public.venda_excecao_credito"
  limpa_dados
}
P1=$(u 9 1); P2=$(u 9 2); PD=$(u 9 5)
# grupo C (raiz C): PV na Oben (C, 101) + PV na Colacor (A2, 203), título vencido 61 d na Oben; dono V
monta_c() {
  limpa; dono "$C" "$V"
  pv "$P1" oben importado 300 "$C" 9301; pv "$P2" colacor importado 200 "$A2" 9302
  tit oben 101 900 '' 900 71001 61 ATRASADO
  lote >/dev/null
}

check_resumo() {
  monta_c; assina "$V"; tick >/dev/null
  eq "M1 sem assinatura do founder ⇒ sem_canal" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "sem_canal"
  eq "M1 mesmo dia ⇒ não duplica" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "ja_existe"
  F "DELETE FROM public.credito_alerta_omie_resumo"; assina "$L"
  eq "M2 com assinatura ⇒ enfileirado" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "enfileirado"
  eq "M2 contagem, R$ e top 5" \
     "$(q "SELECT episodios_abertos || '/' || pvs_pendentes || '/' || valor_pendente_brl || '/' || jsonb_array_length(top5) || '/' || (top5->0->>'nome') FROM public.credito_alerta_omie_resumo")" \
     "1/2/500/1/Cliente Secreto Ltda"
  eq "M2 push do resumo ao founder, sem nome de cliente" \
     "$(q "SELECT user_ids::text || '/' || url || '/' || (corpo LIKE '%Secreto%') FROM public.t_push WHERE tag = 'credito-omie-resumo'")" "{$L}//credito/fila?aba=omie/false"
}

check_resumo_rodada() {   # P1-9: resumo nunca sela número sem rodada medida
  monta_c; assina "$L"
  eq "M3 sem rodada ⇒ sem_rodada_recente, nada gravado" \
     "$(q "SELECT private.credito_alerta_omie_resumo_diario()")/$(q "SELECT count(*) FROM public.credito_alerta_omie_resumo")" "sem_rodada_recente/0"
  tick >/dev/null; F "UPDATE public.credito_alerta_omie_rodada SET erros = 1"
  eq "M3 última rodada com erro ⇒ sem_rodada_recente" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "sem_rodada_recente"
  F "UPDATE public.credito_alerta_omie_rodada SET erros = 0, terminado_em = now() - interval '40 minutes'"
  eq "M3 rodada velha (> 30 min) ⇒ sem_rodada_recente" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "sem_rodada_recente"
  tick >/dev/null
  eq "M3 controle: rodada fresca ⇒ resumo sai" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "enfileirado"
}

# ══ ZONA 6 — a migration sob prova: resumo diário também por e-mail, piso R$ 500 ═══════════════════
# (o que veio acima é a base do db/test-credito-alerta-omie-codex.sh: prod de hoje, com MIGA + MIGB REAIS)
MIGC="$REPO_ROOT/supabase/migrations/20261211090100_credito_alerta_omie_resumo_email.sql"
P -q <<'SQL'
-- espelho de public.fornecedor_alerta (PROD 09/12: colunas que a função escreve + CHECKs + defaults)
CREATE TABLE public.fornecedor_alerta (
  id bigserial PRIMARY KEY,
  empresa text NOT NULL,
  tipo text NOT NULL CHECK (tipo = ANY (ARRAY['promocao_suspensa','aumento_anunciado','promocao_nova','polling_erro',
    'mapeamento_pendente','oportunidade_calculada','tarefa_atrasada','whatsapp_sla','erro_app','outro',
    'param_auto_resumo','reposicao_pedido_minimo'])),
  severidade text NOT NULL CHECK (severidade = ANY (ARRAY['info','atencao','urgente'])),
  titulo text NOT NULL,
  mensagem text,
  status text DEFAULT 'pendente_notificacao'
    CHECK (status = ANY (ARRAY['pendente_notificacao','notificado','falha_notificacao','ignorado'])),
  tentativas integer DEFAULT 0,
  criado_em timestamptz DEFAULT now(),
  tipo_alerta text
);
-- RLS de PROD (09/12): staff lê, master edita
ALTER TABLE public.fornecedor_alerta ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Staff lê fornecedor_alerta" ON public.fornecedor_alerta FOR SELECT
  USING ((SELECT public.has_role(auth.uid(), 'master'::public.app_role))
         OR (SELECT public.has_role(auth.uid(), 'employee'::public.app_role)));
CREATE POLICY "Admin/manager editam fornecedor_alerta" ON public.fornecedor_alerta
  USING ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
GRANT SELECT ON public.fornecedor_alerta TO authenticated;
SQL
eq "C0 corpo do resumo após a MIGB neste PG = o de PROD (md5 prosrc, psql-ro 2026-12-09)" \
   "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.credito_alerta_omie_resumo_diario()'::regprocedure")" \
   "1da34c8ce2252f8d7847eef505493364"
# PRE: corpo vivo desconhecido ⇒ a migration ABORTA antes de recriar
python3 - "$MIGB" "$SAB/gc.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
v = "    RETURN 'sem_rodada_recente';"
assert t.count(v) >= 1
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(v, "    RETURN 'sem_rodada_recente'; -- deriva", 1))
PY
P -q -1 -f "$SAB/gc.sql" > "$SAB/gc0.log" 2>&1 || true
if P -q -f "$MIGC" > "$SAB/gc.log" 2>&1; then bad "C1 PRE não pegou corpo vivo divergente"
else tem "C1 PRE aborta com corpo vivo divergente" "$(cat "$SAB/gc.log")" "PRE FALHOU"; fi
eq "C1b nada mudou: coluna email_alerta_id não foi criada" \
   "$(q "SELECT count(*) FROM information_schema.columns WHERE table_name = 'credito_alerta_omie_resumo' AND column_name = 'email_alerta_id'")" "0"
P -q -1 -f "$MIGB" > /dev/null 2>&1
if P -q -f "$MIGC" > "$SAB/c.log" 2>&1; then ok "C2 migration aplica (trava + PRE + objetos + PÓS)"
else bad "C2 migration não aplicou — $(grep -v NOTICE "$SAB/c.log" | head -c 400)"; fi
if P -q -f "$MIGC" > "$SAB/c2.log" 2>&1; then ok "C2b re-aplicação idempotente (PRE aceita o próprio corpo)"
else bad "C2b re-aplicação falhou — $(grep -v NOTICE "$SAB/c2.log" | head -c 400)"; fi
# volta ao predecessor (MIGB) e reaplica a MIGC: a PRE só aceita predecessor ou este corpo.
volta_pred() { P -q -1 -f "$MIGB" > "$SAB/vb.log" 2>&1 || { echo "  ⚠️  voltar ao predecessor falhou: $(grep -v NOTICE "$SAB/vb.log" | head -c 300)"; exit 1; }; }
restaura() { volta_pred; P -q -f "$MIGC" > "$SAB/r.log" 2>&1 || { echo "  ⚠️  restaurar falhou: $(grep -v NOTICE "$SAB/r.log" | head -c 300)"; exit 1; }; }

nfa()   { q "SELECT count(*) FROM public.fornecedor_alerta"; }
msg()   { q "SELECT mensagem FROM public.fornecedor_alerta ORDER BY id DESC LIMIT 1"; }
limpa_fa() { F "DELETE FROM public.fornecedor_alerta"; }
# grupo D (código 501 da Oben): PV de R$ 300, título vencido 61 d com saldo $1
monta_cd() {   # C acima do piso (R$ 900) + D com saldo $1
  monta_c; limpa_fa
  pv "$PD" oben importado 300 "$D" 9401; tit oben 501 "$1" '' "$1" 71501 61 ATRASADO
  lote >/dev/null; tick >/dev/null
}
ultima_dec_d() { echo "SELECT id FROM public.credito_sombra_decisao WHERE grupo_user_id = '$D' ORDER BY avaliado_em DESC, id LIMIT 1"; }

check_email_acima() {   # E1: grupo acima do piso vira 1 linha, com vencido e data; resumo aponta o e-mail
  monta_cd 300
  eq "E1 status do push inalterado (sem assinatura ⇒ sem_canal)" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "sem_canal"
  eq "E1 1 e-mail na fila, tipo outro, empresa grupo, pendente" \
     "$(q "SELECT count(*) || '/' || min(tipo) || '/' || min(empresa) || '/' || min(status) || '/' || min(severidade) FROM public.fornecedor_alerta")" \
     "1/outro/grupo/pendente_notificacao/atencao"
  eq "E1 resumo guarda o id do e-mail" \
     "$(q "SELECT (r.email_alerta_id = f.id)::text FROM public.credito_alerta_omie_resumo r, public.fornecedor_alerta f")" "true"
  tem "E1 linha do grupo C com vencido e data" "$(msg)" "Cliente Secreto Ltda [novo] — 2 pedido(s) em aberto, R\$ 500,00 · vencido R\$ 900,00 desde"
  eq "E1 grupo D (R\$ 300) NÃO tem linha" "$(q "SELECT (mensagem LIKE '%Outro Cliente SA%')::text FROM public.fornecedor_alerta")" "false"
  tem "E1 rodapé conta o grupo abaixo do piso" "$(msg)" "Abaixo do piso (não listados): 1 cliente(s), R\$ 300,00 vencidos no total."
  tem "E1 título conta só os listados" "$(q "SELECT titulo FROM public.fornecedor_alerta")" "Crédito: 1 cliente(s) devendo há 60+ dias"
}

check_email_piso_exato() {   # E2: R$ 500 exatos entram (piso inclusivo)
  monta_cd 500; q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  tem "E2 R\$ 500,00 exatos entram na lista" "$(msg)" "Outro Cliente SA [novo] — 1 pedido(s) em aberto, R\$ 300,00 · vencido R\$ 500,00 desde"
}

check_email_so_abaixo() {   # E3: só grupos abaixo do piso ⇒ nenhum e-mail, resumo segue gravado com NULL
  limpa; limpa_fa; dono "$C" "$V"   # = monta_c, mas o título já nasce com R$ 120 (a sombra avalia uma vez)
  pv "$P1" oben importado 300 "$C" 9301; pv "$P2" colacor importado 200 "$A2" 9302
  tit oben 101 120 '' 120 71001 61 ATRASADO
  lote >/dev/null; tick >/dev/null
  eq "E3 controle: o episódio do grupo C segue aberto" "$(neps "$C")" "1/1"
  eq "E3 resumo gravado (sem_canal)" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "sem_canal"
  eq "E3 nenhum e-mail e email_alerta_id NULL" \
     "$(nfa)/$(q "SELECT coalesce(email_alerta_id::text, 'null') FROM public.credito_alerta_omie_resumo")" "0/null"
}

check_email_indet() {   # E4: valor indeterminado ⇒ seção "a confirmar", nunca abaixo do piso por falta de número
  monta_cd 300
  F "UPDATE public.credito_sombra_decisao SET piso = piso || '{\"valor_indeterminado\": true, \"vencido\": null}'::jsonb WHERE id = ($(ultima_dec_d))"
  q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  tem "E4 grupo indeterminado listado em 'a confirmar'" "$(msg)" "Valor a confirmar:
• Outro Cliente SA [novo] — 1 pedido(s) em aberto, R\$ 300,00 · vencido comprovado desde"
  eq "E4 indeterminado NÃO entra no rodapé" "$(q "SELECT (mensagem LIKE '%Abaixo do piso%')::text FROM public.fornecedor_alerta")" "false"
  tem "E4 título conta acima + a confirmar" "$(q "SELECT titulo FROM public.fornecedor_alerta")" "Crédito: 2 cliente(s)"
}

check_email_sem_decisao() {   # E5: piso sem 'vencido' (chave ausente) ⇒ a confirmar, não abaixo
  monta_cd 300
  F "UPDATE public.credito_sombra_decisao SET piso = piso - 'vencido' WHERE id = ($(ultima_dec_d))"
  q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  tem "E5 vencido ausente ⇒ a confirmar" "$(msg)" "Valor a confirmar:
• Outro Cliente SA"
}

check_email_idem() {   # E6: 2ª chamada no mesmo dia não duplica o e-mail
  monta_cd 300; q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  eq "E6 2ª chamada ⇒ ja_existe" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "ja_existe"
  eq "E6 continua 1 e-mail" "$(nfa)" "1"
}

check_email_sem_rodada() {   # E7: sem rodada medida ⇒ nem resumo nem e-mail
  monta_c; limpa_fa; tick >/dev/null; F "DELETE FROM public.credito_alerta_omie_rodada"
  eq "E7 sem rodada ⇒ sem_rodada_recente e 0 e-mail" \
     "$(q "SELECT private.credito_alerta_omie_resumo_diario()")/$(nfa)" "sem_rodada_recente/0"
}


check_email_motivo() {   # E8: episódio aberto que o tick não confirma 🔴 (ultimo_motivo ≠ piso) fica fora
  monta_cd 600
  F "UPDATE public.credito_alerta_omie_episodio SET ultimo_motivo = 'raiz_divergente' WHERE grupo_user_id = '$D'"
  q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  eq "E8 grupo com ultimo_motivo ≠ piso não aparece (nem no rodapé)" \
     "$(q "SELECT (mensagem LIKE '%Outro Cliente SA%')::text || '/' || (mensagem LIKE '%Abaixo do piso%')::text FROM public.fornecedor_alerta")" "false/false"
}

check_email_ordem() {   # E9: 2 grupos acima ⇒ maior vencido primeiro
  monta_cd 600; q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  eq "E9 C (R\$ 900) antes de D (R\$ 600)" \
     "$(q "SELECT (strpos(mensagem, 'Cliente Secreto') BETWEEN 1 AND strpos(mensagem, 'Outro Cliente') - 1)::text FROM public.fornecedor_alerta")" "true"
}

check_email_posicao() {   # E10: decisão de dias atrás ⇒ a linha diz de quando é a posição
  monta_cd 600
  F "UPDATE public.credito_sombra_decisao SET avaliado_em = now() - interval '5 days' WHERE id = ($(ultima_dec_d))"
  q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  tem "E10 linha de D traz a data da posição" "$(msg)" \
      "vencido R\$ 600,00 desde $(q "SELECT to_char((now() AT TIME ZONE 'America/Sao_Paulo')::date - 61, 'DD/MM/YYYY')") (posição de $(q "SELECT to_char(((now() - interval '5 days') AT TIME ZONE 'America/Sao_Paulo')::date, 'DD/MM')"))"
  eq "E10 posição de hoje não ganha o sufixo" "$(q "SELECT (mensagem LIKE '%Cliente Secreto%posição de%Outro Cliente%')::text FROM public.fornecedor_alerta")" "false"
}

check_email_data_ruim() {   # E11: data que parece data mas é inválida não derruba o resumo
  monta_cd 600
  F "UPDATE public.credito_sombra_decisao SET piso = piso || '{\"vencimento_mais_antigo\": \"2026-02-30\"}'::jsonb WHERE id = ($(ultima_dec_d))"
  eq "E11 resumo sai (sem_canal)" "$(q "SELECT private.credito_alerta_omie_resumo_diario()")" "sem_canal"
  tem "E11 data inválida vira 'data a confirmar'" "$(msg)" "R\$ 300,00 · vencido R\$ 600,00 desde data a confirmar"
}

check_email_sem_dec() {   # E12: decisão vinculada não é 🔴 de piso ⇒ "sem posição", nunca abaixo do piso
  monta_cd 600
  F "UPDATE public.credito_sombra_decisao SET motivo = 'sem_limite' WHERE id = ($(ultima_dec_d))"
  q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  tem "E12 grupo sem decisão vai para conferir" "$(msg)" "Outro Cliente SA [novo] — 1 pedido(s) em aberto, R\$ 300,00 · sem posição de crédito registrada, conferir"
}

check_email_rls() {   # R1–R3: a lista de devedores só é lida por quem vê a carteira completa
  monta_cd 300; q "SELECT private.credito_alerta_omie_resumo_diario()" >/dev/null
  F "INSERT INTO public.fornecedor_alerta (empresa, tipo, severidade, titulo) VALUES ('oben', 'outro', 'info', 'controle')"
  eq "R1 employee operacional: vê o alerta comum, não o de crédito" \
     "$(como "$V" "SELECT count(*) FILTER (WHERE tipo_alerta IS NULL) || '/' || count(*) FILTER (WHERE tipo_alerta = 'credito_omie_resumo') FROM public.fornecedor_alerta")" "1/0"
  eq "R2 gestor (gerencial) vê os dois" \
     "$(como "$G" "SELECT count(*) FROM public.fornecedor_alerta")" "2"
  eq "R3 master vê os dois" "$(como "$L" "SELECT count(*) FROM public.fornecedor_alerta")" "2"
}

echo "── regressão do resumo (asserts M1–M3 da MIGB, sobre a função nova)"
check_resumo; check_resumo_rodada
echo "── e-mail"
check_email_acima; check_email_piso_exato; check_email_so_abaixo; check_email_indet
check_email_sem_decisao; check_email_idem; check_email_sem_rodada
check_email_motivo; check_email_ordem; check_email_posicao; check_email_data_ruim; check_email_sem_dec; check_email_rls

# ══ ZONA 7 — falsificação: sabota a MIGC, exige vermelho, restaura ══════════════════════════════
SABS=0; NSAB=0
espelhoC() { python3 - "$MIGC" "$SAB/m.sql" "$1" "$2" <<'PY'
import sys, hashlib
src, dst, velho, novo = sys.argv[1:5]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
t = t.replace(velho, novo)
a = t.index("AS $function$") + len("AS $function$"); b = t.index("$function$;", a)
md = hashlib.md5(t[a:b].encode()).hexdigest()
import re
este = re.search(r"IS DISTINCT FROM '([0-9a-f]{32})' THEN\n    RAISE EXCEPTION 'PÓS", t).group(1)
t = t.replace(este, md)   # sabotagem coerente: PRE/PÓS aceitam o corpo sabotado (testa o assert, não a guarda)
open(dst, "w", encoding="utf-8").write(t)
PY
}
sabotaC() { # rótulo check velho novo
  NSAB=$((NSAB+1))
  espelhoC "$3" "$4" || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  volta_pred
  if ! P -q -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $1: espelho não aplicou — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1)); restaura; return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$2"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $1: $2 ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $1: $2 continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
echo "── falsificação"
sabotaC "S1 sem piso (R\$ 1 entra)" check_email_acima "WHEN c.vencido >= v_piso THEN 'acima'" "WHEN c.vencido >= 0 THEN 'acima'"
sabotaC "S2 piso exclusivo (> em vez de >=)" check_email_piso_exato "WHEN c.vencido >= v_piso THEN 'acima'" "WHEN c.vencido > v_piso THEN 'acima'"
sabotaC "S3 indeterminado tratado como zero" check_email_indet \
  "CASE WHEN NOT c.tem_dec OR c.indet IS TRUE OR c.vencido IS NULL THEN 'confirmar'" "CASE WHEN NOT c.tem_dec THEN 'confirmar'"
sabotaC "S4 vencido ausente vira zero" check_email_sem_decisao \
  "CASE WHEN NOT c.tem_dec OR c.indet IS TRUE OR c.vencido IS NULL THEN 'confirmar'" "CASE WHEN NOT c.tem_dec OR c.indet IS TRUE THEN 'confirmar'"
sabotaC "S5 resumo não guarda o id do e-mail" check_email_acima \
  "COALESCE(v_dest, '{}'), v_status, v_canal, v_email_id);" "COALESCE(v_dest, '{}'), v_status, v_canal, NULL);"
sabotaC "S6 e-mail mesmo sem ninguém listado" check_email_so_abaixo \
  "IF COALESCE(v_em.n_acima, 0) + COALESCE(v_em.n_conf, 0) > 0 THEN" "IF true THEN"
sabotaC "S7 rodapé some" check_email_acima "    IF v_em.n_abaixo > 0 THEN" "    IF false THEN"
sabotaC "S8 resumo sela sem rodada (regressão M3)" check_email_sem_rodada \
  "    RETURN 'sem_rodada_recente';" "    NULL;"
sabotaC "S10 sem filtro do motivo do tick" check_email_motivo \
  "     WHERE ep.status = 'aberto' AND ep.ultimo_motivo = 'piso_vencido_60d'" "     WHERE ep.status = 'aberto'"
sabotaC "S11 ordem invertida" check_email_ordem \
  "E'\n' ORDER BY vencido DESC, valor DESC NULLS LAST" "E'\n' ORDER BY vencido ASC, valor DESC NULLS LAST"
sabotaC "S12 posição antiga sem data" check_email_posicao \
  "CASE WHEN c.posicao < v_dia THEN" "CASE WHEN false THEN"
sabotaC "S13 data validada por regex" check_email_data_ruim \
  "CASE WHEN pg_input_is_valid(d.piso ->> 'vencimento_mais_antigo', 'date')" "CASE WHEN (d.piso ->> 'vencimento_mais_antigo') ~ '^\d{4}-\d{2}-\d{2}\$'"
sabotaC "S14 policy restritiva aberta" check_email_rls \
  "  USING (tipo_alerta IS DISTINCT FROM 'credito_omie_resumo'" "  USING (true OR tipo_alerta IS DISTINCT FROM 'credito_omie_resumo'"
# a PÓS tem dente: corpo que não é o deste arquivo ⇒ aborta
python3 - "$MIGC" "$SAB/p.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
v = "  v_piso constant numeric := 500;"
assert t.count(v) == 1
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(v, "  v_piso constant numeric := 501;"))
PY
NSAB=$((NSAB+1)); volta_pred
if P -q -f "$SAB/p.sql" > "$SAB/p.log" 2>&1; then echo "  ❌ S9 PÓS não pegou corpo divergente"; FAIL=$((FAIL+1))
else case "$(cat "$SAB/p.log")" in *"PÓS FALHOU"*) echo "  ✅ S9 PÓS abortou com corpo divergente"; SABS=$((SABS+1));;
     *) echo "  ❌ S9 abortou por outro motivo — $(grep -v NOTICE "$SAB/p.log" | head -c 300)"; FAIL=$((FAIL+1));; esac; fi
restaura

QUIETO=1; f0=$FAIL; check_email_acima; check_email_indet; check_email_rls; check_resumo; QUIETO=0
if [ "$FAIL" = "$f0" ]; then ok "Z1 restaurada continua verde"; else bad "Z1 restaurada ficou vermelha"; fi
echo "resultado: PASS=$PASS FAIL=$FAIL sabotagens_vermelhas=$SABS/$NSAB locale=$LOC"
[ "$FAIL" = 0 ] && [ "$SABS" = "$NSAB" ] && echo "PROVA_OK credito-alerta-omie-resumo-email" && exit 0
exit 1
