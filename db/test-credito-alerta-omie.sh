#!/usr/bin/env bash
# shellcheck disable=SC2329  # os check_* são invocados indiretamente, pelo array TODOS e pelo sabota() (o shellcheck não vê).
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — crédito-IA, opção A do memo Omie: alerta 🔴 com sensor (sem bloqueio).
# Migration sob prova: supabase/migrations/20261202120000_credito_alerta_omie.sql (a MIGA).
# Base = prod: base 7 + sombra v2 + IA-avaliar + saúde + 5b + reconfirmação + rodada 2 (migrations REAIS).
# A decisão 🔴 vem da SOMBRA REAL (lote → credito_sombra_decisao); o fechamento reexecuta o avaliar real.
# Único stub do caminho: _push_enviar (grava a chamada numa tabela em vez de net.http_post).
# Rode: bash db/test-credito-alerta-omie.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-credito-alerta-omie.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5497}"
SLUG="credito-alerta-omie"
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

MIGA="$REPO_ROOT/supabase/migrations/20261202120000_credito_alerta_omie.sql"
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
restaura() { P -q -1 -f "$MIGA" > "$SAB/r.log" 2>&1 || { echo "  ⚠️  restaurar falhou: $(grep -v NOTICE "$SAB/r.log" | head -c 300)"; exit 1; }; }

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
P1=$(u 9 1); P2=$(u 9 2); P3=$(u 9 3); P4=$(u 9 4); PD=$(u 9 5); PD2=$(u 9 6); PY=$(u 9 7)
# grupo C (raiz C): PV na Oben (C, 101) + PV na Colacor (A2, 203), título vencido 61 d na Oben; dono V
monta_c() {
  limpa; dono "$C" "$V"
  pv "$P1" oben importado 300 "$C" 9301; pv "$P2" colacor importado 200 "$A2" 9302
  tit oben 101 900 '' 900 71001 61 ATRASADO
  lote >/dev/null
}

check_dedup() {
  monta_c
  eq "D0 controle: as 2 decisões da sombra são 🔴 piso na MESMA raiz" \
     "$(q "SELECT count(*) || '/' || count(DISTINCT grupo_user_id) || '/' || min(grupo_user_id::text) FROM public.credito_sombra_pv_atual WHERE sales_order_id IN ('$P1','$P2') AND motivo = 'piso_vencido_60d'")" "2/1/$C"
  eq "D1 tick sem erro" "$(tick)" "0"
  eq "D1 1 episódio para a raiz (Oben + Colacor = 1 cliente)" "$(neps "$C")" "1/1"
  eq "D1 os 2 PVs no episódio" "$(q "SELECT count(*) FROM public.credito_alerta_omie_pv")" "2"
  eq "D1 1 envio ao vendedor, sem canal (vendedor sem assinatura)" \
     "$(q "SELECT gatilho || '/' || destino || '/' || destinatarios::text || '/' || status || '/' || motivo_sem_canal || '/' || pvs || '/' || valor_brl || '/' || vencido_brl FROM public.credito_alerta_omie_envio")" \
     "abertura/vendedor/{$V}/sem_canal/sem_assinatura_push/2/500/900"
  eq "D1 nenhum push sem canal" "$(npush)" "0"
  assina "$V"; tick >/dev/null
  eq "D2 com assinatura: o MESMO envio vira enfileirado (2ª tentativa)" \
     "$(q "SELECT count(*) || '/' || min(status) || '/' || min(tentativas) FROM public.credito_alerta_omie_envio")" "1/enfileirado/2"
  eq "D2 1 push, para o vendedor" "$(q "SELECT count(*) || '/' || min(user_ids::text) FROM public.t_push")" "1/{$V}"
  eq "D2 corpo: N clientes e R$ com separador fixo" "$(q "SELECT corpo FROM public.t_push")" "1 cliente(s) com pedido aberto no Omie · R\$ 500,00"
  eq "D2 sem nome de cliente no push" "$(q "SELECT count(*) FROM public.t_push WHERE corpo || titulo LIKE '%Secreto%'")" "0"
  eq "D2 link de abertura com o lote" "$(q "SELECT url = '/credito/alerta/abrir/' || (SELECT push_lote_id FROM public.credito_alerta_omie_envio) FROM public.t_push")" "t"
  tick >/dev/null
  eq "D3 dedup: tick seguinte não cria envio nem push" "$(nenv)/$(npush)" "1/1"
  pv "$P3" oben importado 150 "$C" 9303; lote >/dev/null; tick >/dev/null
  eq "D4 PV novo entra no MESMO episódio, sem envio novo" \
     "$(neps "$C")/$(q "SELECT count(*) FROM public.credito_alerta_omie_pv")/$(nenv)/$(npush)" "1/1/3/1/1"
}

check_abrir() {
  monta_c; assina "$V"; tick >/dev/null
  local l; l=$(lote_id)
  tem "B1 gestor que NÃO é destinatário não abre" "$(como "$G" "SELECT public.t_try(\$q\$SELECT public.credito_alerta_omie_abrir('$l')\$q\$)")" "42501"
  tem "B1 lote inexistente não abre" "$(como "$V" "SELECT public.t_try(\$q\$SELECT public.credito_alerta_omie_abrir(gen_random_uuid())\$q\$)")" "42501"
  eq "B1 ninguém registrou abertura" "$(q "SELECT count(*) FROM public.credito_alerta_omie_envio WHERE aberto_em IS NOT NULL")" "0"
  eq "B2 vendedor abre: 1 cliente, nome e R$" \
     "$(como "$V" "SELECT (r->0->>'nome') || '/' || (r->0->>'pvs') || '/' || (r->0->>'valor_brl') || '/' || jsonb_array_length(r) FROM public.credito_alerta_omie_abrir('$l') r")" \
     "Cliente Secreto Ltda/2/500/1"
  eq "B2 abertura gravada em nome de quem clicou" "$(q "SELECT aberto_por FROM public.credito_alerta_omie_envio")" "$V"
  local t1; t1=$(q "SELECT aberto_em FROM public.credito_alerta_omie_envio")
  como "$V" "SELECT 1 FROM public.credito_alerta_omie_abrir('$l')" >/dev/null
  eq "B3 abrir de novo não reescreve a 1ª abertura" "$(q "SELECT aberto_em FROM public.credito_alerta_omie_envio")" "$t1"
}

check_sem_acao() {
  monta_c; assina "$V"; tick >/dev/null
  envelhece_envios '6 days'; tick >/dev/null
  eq "R1 controle: 6 d sem abrir ⇒ ainda sem re-envio" "$(nenv)/$(npush)" "1/1"
  envelhece_envios '2 days'; tick >/dev/null
  eq "R1 8 d sem abrir ⇒ re-envio sem_acao_7d" \
     "$(nenv)/$(npush)/$(q "SELECT gatilho FROM public.credito_alerta_omie_envio ORDER BY criado_em DESC LIMIT 1")" "2/2/sem_acao_7d"
}

check_pv_novo_7d() {
  monta_c; assina "$V"; tick >/dev/null
  como "$V" "SELECT 1 FROM public.credito_alerta_omie_abrir('$(lote_id)')" >/dev/null
  envelhece_envios '8 days'; F "UPDATE public.credito_alerta_omie_pv SET entrou_em = entrou_em - interval '9 days'"
  tick >/dev/null
  eq "R2 controle: aberto e sem PV novo ⇒ sem re-envio mesmo após 8 d" "$(nenv)" "1"
  pv "$P3" oben importado 150 "$C" 9303; lote >/dev/null; tick >/dev/null
  eq "R2 PV novo depois do envio (8 d) ⇒ re-envio pv_novo_7d" \
     "$(nenv)/$(q "SELECT gatilho || '/' || pvs FROM public.credito_alerta_omie_envio ORDER BY criado_em DESC LIMIT 1")" "2/pv_novo_7d/3"
}

check_founder() {
  limpa; dono "$D" "$X"     # dono sem papel de staff = sem vendedor mapeado
  pv "$PD" oben importado 300 "$D" 9401; pv "$PD2" oben importado 100 "$D" 9402
  tit oben 501 900 '' 900 72001 61 ATRASADO
  lote >/dev/null; tick >/dev/null
  eq "V1 sem vendedor mapeado ⇒ founder" \
     "$(q "SELECT destino || '/' || destinatarios::text || '/' || status FROM public.credito_alerta_omie_envio")" "founder_sem_vendedor/{$L}/sem_canal"
  F "UPDATE public.sales_orders SET status = 'faturado' WHERE id = '$PD2'"; tick >/dev/null
  eq "V2 faturado ANTES de qualquer push emitido ⇒ alertado_antes = f" \
     "$(q "SELECT desfecho || '/' || alertado_antes FROM public.credito_alerta_omie_pv WHERE sales_order_id = '$PD2'")" "faturado_com_episodio_aberto/false"
}

check_desfecho() {
  monta_c; assina "$V"; tick >/dev/null
  F "UPDATE public.sales_orders SET status = 'faturado' WHERE id = '$P1'; UPDATE public.sales_orders SET status = 'cancelado' WHERE id = '$P2'"
  tick >/dev/null
  eq "S1 faturado com episódio aberto, depois do alerta" \
     "$(q "SELECT desfecho || '/' || alertado_antes FROM public.credito_alerta_omie_pv WHERE sales_order_id = '$P1'")" "faturado_com_episodio_aberto/true"
  eq "S1 cancelado" "$(q "SELECT desfecho FROM public.credito_alerta_omie_pv WHERE sales_order_id = '$P2'")" "cancelado"
  envelhece_envios '8 days'; tick >/dev/null
  eq "S2 episódio sem PV pendente não re-envia" "$(nenv)" "1"
}

check_fecha() {
  monta_c; assina "$V"; tick >/dev/null
  tick >/dev/null   # 1ª reconferência (o episódio nasceu no passo 3 do tick anterior): ainda 🔴
  paga 71001; tick >/dev/null
  eq "F0 controle: reconferido há < 1 h ⇒ não reconfere ainda" "$(neps "$C")" "1/1"
  reconf_velho; tick >/dev/null
  eq "F1 título pago ⇒ episódio fechado (piso_regularizado)" \
     "$(q "SELECT status || '/' || motivo_fechamento FROM public.credito_alerta_omie_episodio")" "fechado/piso_regularizado"
  eq "F1 PVs pendentes ⇒ segurado até regularizar, alertados" \
     "$(q "SELECT count(*) || '/' || min(desfecho) || '/' || bool_and(alertado_antes) FROM public.credito_alerta_omie_pv")" "2/segurado_ate_regularizar/true"
  tick >/dev/null; tick >/dev/null
  eq "F2 decisões 🔴 velhas (antes do pagamento) NÃO reabrem" "$(neps "$C")" "1/0"
  tit oben 101 400 '' 400 71002 61 ATRASADO
  pv "$P4" oben importado 120 "$C" 9304; lote >/dev/null; tick >/dev/null
  eq "F3 dívida nova + decisão nova ⇒ episódio NOVO e envio de abertura" \
     "$(neps "$C")/$(q "SELECT count(*) FILTER (WHERE gatilho = 'abertura') FROM public.credito_alerta_omie_envio")" "2/1/2"
}

check_nao_fecha_sem_evidencia() {
  monta_c; assina "$V"; tick >/dev/null
  paga 71001; sync oben '30 hours' '1 day'; reconf_velho; tick >/dev/null
  eq "E1 pago mas sync defasado ⇒ continua aberto (ausente ≠ pago)" "$(neps "$C")" "1/1"
  eq "E1 a reconferência rodou (não foi o limite de 1 h)" \
     "$(q "SELECT reconferido_em > now() - interval '1 minute' FROM public.credito_alerta_omie_episodio")" "t"
  envelhece_envios '8 days'; tick >/dev/null
  eq "E1b sem 🔴 reconfirmado, 8 d sem abrir NÃO re-envia" "$(nenv)/$(npush)" "1/1"
  sync_frescos; reconf_velho; tick >/dev/null
  eq "E2 controle: sync fresco ⇒ fecha" "$(neps "$C")" "1/0"
}

check_amarelo() {
  limpa; pv "$PY" oben importado 300 "$D" 9501; lote >/dev/null
  eq "Y0 controle: decisão sem_limite" "$(q "SELECT motivo FROM public.credito_sombra_pv_atual WHERE sales_order_id = '$PY'")" "sem_limite"
  tick >/dev/null
  eq "Y1 🟡 não abre episódio nem push" "$(q "SELECT count(*) FROM public.credito_alerta_omie_episodio")/$(npush)" "0/0"
  eq "Y1 contador 🟡 no painel" "$(como "$G" "SELECT (r->'amarelo')::text FROM public.credito_alerta_omie_painel() r")" \
     '{"pvs": 1, "grupos": 1, "valor_brl": 300}'
  F "UPDATE public.sales_orders SET status = 'faturado' WHERE id = '$PY'"
  eq "Y2 faturado sai do contador" "$(como "$G" "SELECT r->'amarelo'->>'pvs' FROM public.credito_alerta_omie_painel() r")" "0"
}

check_painel() {
  monta_c; assina "$V"; tick >/dev/null
  eq "P1 gestor lê o 🔴 e o sensor" \
     "$(como "$G" "SELECT (r->'vermelho'->0->>'nome') || '/' || (r->'vermelho'->0->>'envio_status') || '/' || (r->'sensor'->>'envios_emitidos') || '/' || (r->'rodada'->>'erros') FROM public.credito_alerta_omie_painel() r")" \
     "Cliente Secreto Ltda/enfileirado/1/0"
  tem "P2 vendedor operacional não lê o painel" "$(como "$V" "SELECT public.t_try(\$q\$SELECT public.credito_alerta_omie_painel()\$q\$)")" "42501"
  eq "P3 anon não executa painel nem abrir" \
     "$(q "SELECT has_function_privilege('anon','public.credito_alerta_omie_painel()','EXECUTE') OR has_function_privilege('anon','public.credito_alerta_omie_abrir(uuid)','EXECUTE')")" "f"
  eq "P5 RLS: gestor lê as tabelas do alerta sob SET ROLE authenticated" \
     "$(como "$G" "SELECT (SELECT count(*) FROM public.credito_alerta_omie_episodio) || '/' || (SELECT count(*) FROM public.credito_alerta_omie_envio) || '/' || (SELECT count(*) FROM public.credito_alerta_omie_pv)")" "1/1/2"
  eq "P5 RLS: vendedor operacional lê 0 linhas" \
     "$(como "$V" "SELECT (SELECT count(*) FROM public.credito_alerta_omie_episodio) + (SELECT count(*) FROM public.credito_alerta_omie_envio) + (SELECT count(*) FROM public.credito_alerta_omie_pv) + (SELECT count(*) FROM public.credito_alerta_omie_rodada)")" "0"
  tem "P4 authenticated não roda o job" "$(comorole authenticated "SELECT private.credito_alerta_omie_tick()")" "42501"
  tem "P4 service_role não roda o job" "$(comorole service_role "SELECT private.credito_alerta_omie_tick()")" "42501"
}

check_guarda() {
  tem "W1 service_role não grava episódio fora do job (portão)" \
      "$(comorole service_role "INSERT INTO public.credito_alerta_omie_episodio(id, grupo_user_id, motivo) VALUES (gen_random_uuid(), '$C', 'piso_vencido_60d')")" "42501"
  tem "W1 sandbox do builder não grava envio" \
      "$(comorole sandbox_exec_teste "INSERT INTO public.credito_alerta_omie_rodada(id) VALUES (gen_random_uuid())")" "42501"
  tem "W1 authenticated não grava PV" \
      "$(comorole authenticated "UPDATE public.credito_alerta_omie_pv SET desfecho = 'cancelado'")" "42501"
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

check_excecao() {
  monta_c; assina "$V"; tick >/dev/null
  F "INSERT INTO public.venda_excecao_credito(id, sales_order_id, company, omie_codigo_cliente, motivo, valido_ate, aprovado_por)
     VALUES (gen_random_uuid(), '$P1', 'oben', 101, 'teste', now() + interval '1 day', '$L'),
            (gen_random_uuid(), '$P2', 'colacor', 203, 'teste', now() + interval '1 day', '$L')"
  reconf_velho; tick >/dev/null
  tem "X0 controle: com a exceção, a reavaliação passa do piso" \
      "$(q "SELECT CASE WHEN ultimo_motivo = 'piso_vencido_60d' THEN 'AINDA_PISO' ELSE 'PASSOU' END FROM public.credito_alerta_omie_episodio")" "PASSOU"
  eq "X1 exceção de pedido NÃO fecha o episódio (a dívida segue)" "$(neps "$C")" "1/1"
  eq "X1 nenhum PV marcado como segurado" "$(q "SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho IS NOT NULL")" "0"
}

check_excluido() {
  monta_c; assina "$V"; tick >/dev/null
  F "UPDATE public.sales_orders SET deleted_at = now() WHERE id = '$P1'"; tick >/dev/null
  eq "K1 PV excluído no app ⇒ desfecho excluido" "$(q "SELECT desfecho FROM public.credito_alerta_omie_pv WHERE sales_order_id = '$P1'")" "excluido"
  eq "K1 sai da contagem do painel" "$(como "$G" "SELECT r->'vermelho'->0->>'pvs' FROM public.credito_alerta_omie_painel() r")" "1"
}

check_ativacao_velha() {
  limpa; dono "$C" "$V"; assina "$V"
  pv "$P1" oben importado 300 "$C" 9301; tit oben 101 900 '' 900 71001 61 ATRASADO
  lote >/dev/null; paga 71001        # pagou DEPOIS da decisão 🔴 e ANTES do 1º tick
  tick >/dev/null
  eq "T1 decisão 🔴 velha é reconferida antes do envio: episódio fecha no mesmo tick" "$(neps "$C")" "1/0"
  eq "T1 nenhum envio nem push" "$(nenv)/$(npush)" "0/0"
  eq "T1 PV fechado sem aviso não conta como segurado no sensor" \
     "$(como "$G" "SELECT r->'sensor'->>'pv_segurado' FROM public.credito_alerta_omie_painel() r")" "0"
}

check_faturado_nao_confirmado() {
  monta_c; assina "$V"; tick >/dev/null
  paga 71001; sync oben '30 hours' '1 day'
  F "UPDATE public.sales_orders SET status = 'faturado' WHERE id = '$P1'"; tick >/dev/null
  eq "N1 faturado sem 🔴 reconfirmado (sync defasado) ⇒ piso não confirmado" \
     "$(q "SELECT desfecho FROM public.credito_alerta_omie_pv WHERE sales_order_id = '$P1'")" "faturado_piso_nao_confirmado"
  sync_frescos; F "UPDATE public.sales_orders SET status = 'faturado' WHERE id = '$P2'"; tick >/dev/null
  eq "N2 faturado depois de pago (sync fresco) ⇒ fecha e conta como faturado após regularizar" \
     "$(neps "$C")/$(q "SELECT desfecho FROM public.credito_alerta_omie_pv WHERE sales_order_id = '$P2'")" "1/0/faturado_apos_regularizar"
}

check_abre_antigo() {
  monta_c; assina "$V"; tick >/dev/null
  local l1; l1=$(lote_id)
  envelhece_envios '8 days'; tick >/dev/null
  eq "O0 controle: 8 d sem abrir ⇒ 2º envio" "$(nenv)" "2"
  como "$V" "SELECT 1 FROM public.credito_alerta_omie_abrir('$l1')" >/dev/null   # abre o aviso ANTIGO
  envelhece_envios '8 days'; F "UPDATE public.credito_alerta_omie_pv SET entrou_em = entrou_em - interval '30 days'"
  tick >/dev/null
  eq "O1 abrir o aviso antigo depois do último conta para o episódio (sem 3º envio)" "$(nenv)" "2"
}

TODOS=(check_dedup check_abrir check_sem_acao check_pv_novo_7d check_founder check_desfecho check_fecha
       check_nao_fecha_sem_evidencia check_amarelo check_painel check_guarda check_resumo
       check_excecao check_excluido check_ativacao_velha check_faturado_nao_confirmado check_abre_antigo)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

# ══ ZONA 6 — falsificação (controle verde na MESMA invocação; uma camada por vez) ═══════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
espelho() { python3 - "$MIGA" "$SAB/m.sql" "$1" "$2" <<'PY'
import sys
src, dst, velho, novo = sys.argv[1:5]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
open(dst, "w", encoding="utf-8").write(t.replace(velho, novo))
PY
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
  espelho "$2" "$3" || { echo "  ⚠️  $1: trecho não achado"; FAIL=$((FAIL+1)); return; }
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1)); restaura
  else case "$(cat "$SAB/s.log")" in *"POS credito-alerta-omie"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: abortou por outro motivo — $(grep -v NOTICE "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1));; esac; fi
}
sabota "F1 sem dedup: re-envia a cada tick" check_dedup \
  "        v_gatilho := NULL;                      -- envio em retry, ou avisado há menos de 7 d" \
  "        v_gatilho := 'abertura';"
sabota "F2 push sem medir a assinatura" check_dedup \
  "WHERE ps.user_id = ANY (g.destinatarios)) THEN 'sem_assinatura_push'" \
  "WHERE ps.user_id = ANY (g.destinatarios) AND false) THEN 'sem_assinatura_push'"
sabota "F3 abrir sem conferir o destinatário" check_abrir \
  "        WHERE v.push_lote_id = p_lote AND v_uid = ANY (v.destinatarios)) THEN" \
  "        WHERE v.push_lote_id = p_lote) THEN"
sabota "F4 re-envio antes de 7 d" check_sem_acao \
  "v_ult.enfileirado_em > now() - interval '7 days'" "v_ult.enfileirado_em > now() + interval '1 day'"
sabota "F5 aberto não segura o re-envio" check_pv_novo_7d \
  "WHERE v.episodio_id = e.id AND v.aberto_em >= v_ult.enfileirado_em) THEN" "WHERE v.episodio_id = e.id AND false) THEN"
sabota "F6 dono sem papel de staff vira vendedor" check_founder \
  "ur.role::text IN ('employee','master')" "true"
sabota "F7 faturado com 🔴 confirmado não é reconhecido" check_desfecho \
  "WHEN r.status = 'faturado' AND r.episodio_id = ANY (v_vermelho) THEN 'faturado_com_episodio_aberto'" "WHEN false THEN 'x'"
sabota "F8 decisão velha reabre episódio" check_fecha \
  "'-infinity'::timestamptz)" "'-infinity'::timestamptz) - interval '100 years'"
sabota "F9 sync defasado conta como pago" check_nao_fecha_sem_evidencia \
  "'risco_sem_evidencia','prazo_ilegivel'" "'risco_sem_evidencia','sync_defasado','prazo_ilegivel'"
sabota "F10 painel sem gate de gestor" check_painel \
  "  IF NOT COALESCE(public.pode_ver_carteira_completa(auth.uid()), false) THEN" "  IF false THEN"
sabota "F11 🟡 conta PV faturado" check_amarelo \
  "WHERE u.motivo = 'sem_limite' AND s.status NOT IN ('faturado','cancelado')" "WHERE u.motivo = 'sem_limite' AND s.status NOT IN ('cancelado')"
sabota "F12 resumo duplica no mesmo dia" check_resumo \
  "    RETURN 'ja_existe';" "    NULL;"
sabota "F15 exceção de um pedido fecha o episódio" check_excecao \
  "         AND (v_res -> 'piso' ->> 'excecao_id') IS NULL
         AND (v_res -> 'piso' ->> 'motivo') IS DISTINCT FROM 'excecao_valida' THEN" "         THEN"
sabota "F16 PV excluído fica pendente" check_excluido \
  "AND (s.id IS NULL OR s.deleted_at IS NOT NULL OR s.status IN ('faturado','cancelado')) LOOP" "AND (s.status IN ('faturado','cancelado')) LOOP"
sabota "F17 envio sem 🔴 reconfirmado" check_nao_fecha_sem_evidencia \
  "WHERE ep.status = 'aberto' AND ep.ultimo_motivo = c_motivo" "WHERE ep.status = 'aberto'"
sabota "F18 episódio novo não é reconferido no tick da entrada" check_ativacao_velha \
  "AND (sx.saiu OR ep.reconferido_em IS NULL OR" "AND (sx.saiu OR"
sabota "F19 faturado conta como ignorado sem 🔴 confirmado" check_faturado_nao_confirmado \
  "WHEN r.status = 'faturado' AND r.episodio_id = ANY (v_vermelho) THEN" "WHEN r.status = 'faturado' THEN"
sabota "F20 abertura por envio, não por episódio" check_abre_antigo \
  "WHERE v.episodio_id = e.id AND v.aberto_em >= v_ult.enfileirado_em) THEN" "WHERE v.episodio_id = e.id AND v.aberto_em >= v_ult.enfileirado_em AND v.criado_em = v_ult.criado_em) THEN"
sabota "F21 policy de leitura aberta a qualquer logado" check_painel \
  "'USING ((SELECT public.pode_ver_carteira_completa((SELECT auth.uid()))))'," "'USING (true)',"
sabota_aplica "F13 painel aberto ao anon (pós-condição)" \
  "REVOKE ALL ON FUNCTION public.credito_alerta_omie_painel() FROM PUBLIC, anon;" \
  "GRANT EXECUTE ON FUNCTION public.credito_alerta_omie_painel() TO anon;"
sabota_aplica "F14 trigger de guarda ausente (pós-condição)" \
  "    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON public.%I '" \
  "    CONTINUE WHEN r.tabela = 'credito_alerta_omie_pv';
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON public.%I '"

# controle depois das sabotagens: a migration restaurada continua verde
QUIETO=1; f0=$FAIL; check_dedup; check_fecha; QUIETO=0
if [ "$FAIL" = "$f0" ]; then ok "Z1 restaurada continua verde"; else bad "Z1 restaurada ficou vermelha"; fi
echo "resultado: PASS=$PASS FAIL=$FAIL sabotagens_vermelhas=$SABS/21 locale=$LOC"
[ "$FAIL" = 0 ] && [ "$SABS" = 21 ] && echo "PROVA_OK credito-alerta-omie" && exit 0
exit 1
