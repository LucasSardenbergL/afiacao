#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════╗
# PROVA PG17 — Canal WhatsApp PR-6: motor de disparo por rota (portão de reserva + elegibilidade).
# Migration sob prova: 20261213120000_whatsapp_disparo_rota.sql — sobre as REAIS do PR-5 (20261211140000) e do
# consentimento único (20261212090435), na ordem de prod: o consentimento é a tabela única, não um stub.
# Rode: bash db/test-whatsapp-disparo-rota.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-disparo-rota.sh
# ╚══════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5486}"
SLUG="whatsapp-disparo-rota"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL="${LC_ALL_TESTE:-C}" LANG="${LC_ALL_TESTE:-C}"

SAB="$(mktemp -d "/tmp/sab-${SLUG}.XXXXXX")"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB"; }
trap cleanup EXIT

# o locale do teste vai ao initdb (senão as duas rodadas criam o banco em C) — conferido abaixo
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="${LC_ALL_TESTE:-C}" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
PSQL=("$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1)
P()  { "${PSQL[@]}" "$@"; }
Pq() { P -tA -q "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA auth, public TO authenticated, anon, service_role;
-- DEFAULT PRIVILEGE do Supabase: objeto novo em public NASCE ABERTO — sem isto os REVOKE não são testados.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
SQL

# ══════════════════════════════════════════════════════════════════
# ZONA 1 — PRÉ-REQUISITOS (colunas de prod que a migration lê; conferidas por psql-ro em 11/12)
# ══════════════════════════════════════════════════════════════════
P -q <<'SQL'
CREATE SCHEMA IF NOT EXISTS private;
CREATE TYPE public.app_role AS ENUM ('employee','customer','master');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
-- pré-requisitos do consentimento único (os mesmos da prova dele, db/test-whatsapp-consentimento-unico.sh)
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
CREATE TABLE public.customer_contacts (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, phone text);
CREATE FUNCTION private.pode_ver_carteira_completa(_uid uuid) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT public.has_role(_uid, 'master'::public.app_role) $f$;
CREATE FUNCTION private.clientes_contato_visiveis(_uid uuid) RETURNS SETOF uuid
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $f$ SELECT NULL::uuid WHERE false $f$;
GRANT USAGE ON SCHEMA private TO authenticated;
GRANT EXECUTE ON FUNCTION private.pode_ver_carteira_completa(uuid), private.clientes_contato_visiveis(uuid) TO authenticated;
CREATE TABLE public.whatsapp_templates (nome text PRIMARY KEY, ativo boolean NOT NULL DEFAULT false);
INSERT INTO public.whatsapp_templates VALUES ('colacor_proposta_recompra', false), ('colacor_status_pedido', false);
CREATE TABLE public.whatsapp_template_sends (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), template_nome text, phone_e164 text,
  dedupe_key text NOT NULL UNIQUE, status text NOT NULL DEFAULT 'queued', retry_seguro boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(), reservado_em timestamptz NOT NULL DEFAULT clock_timestamp(), conversation_id uuid,
  body_params jsonb NOT NULL DEFAULT '[]'::jsonb, origem text, disparado_por uuid,
  tentativa_id uuid NOT NULL DEFAULT gen_random_uuid(), wa_message_id text, erro text);
CREATE TABLE public.whatsapp_template_teto_diario (dia date PRIMARY KEY, reservas integer NOT NULL DEFAULT 0 CHECK (reservas >= 0));
CREATE TABLE public.company_config (key text PRIMARY KEY, value text);
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, name text, phone text);
-- whatsapp_conversations/messages: colunas, NOT NULL, índices únicos e CHECKs de prod (psql-ro 12/12)
CREATE TABLE public.whatsapp_conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), phone_key text NOT NULL UNIQUE, phone_e164 text, contact_name text,
  customer_user_id uuid, assigned_operator_id uuid,
  status text NOT NULL DEFAULT 'aberta' CHECK (status IN ('aberta','aguardando_cliente','fechada')),
  opt_in_status text NOT NULL DEFAULT 'unknown', last_inbound_at timestamptz, last_message_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(), legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.whatsapp_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id) ON DELETE CASCADE,
  wa_message_id text UNIQUE, direction text NOT NULL CHECK (direction IN ('in','out')),
  type text NOT NULL DEFAULT 'text' CHECK (type IN ('text','audio','image','template','system')),
  body text, media_id text, status text, sender_user_id uuid, wa_timestamp timestamptz,
  created_at timestamptz NOT NULL DEFAULT now());
-- bruto do webhook (prod, psql-ro 19/12): id, payload NOT NULL, received_at default now(), processed_at
CREATE TABLE public.whatsapp_webhook_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), payload jsonb NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(), processed_at timestamptz);
CREATE TABLE public.carteira_assignments (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_user_id uuid NOT NULL UNIQUE, owner_user_id uuid NOT NULL);
CREATE TABLE public.route_calendar_override (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), data date NOT NULL UNIQUE,
  cancela_rota boolean NOT NULL);
CREATE TABLE public.route_disparo_config (id boolean PRIMARY KEY DEFAULT true, meta_tier_cap integer NOT NULL DEFAULT 1000,
  disparo_inicio time NOT NULL DEFAULT '00:00', disparo_corte time NOT NULL DEFAULT '23:59:59.999999');
INSERT INTO public.route_disparo_config (id, meta_tier_cap) VALUES (true, 1000);
-- agenda semanal (route_fundacao 20260528160000): 0=dom..6=sáb
CREATE TABLE public.route_schedule (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), weekday smallint NOT NULL CHECK (weekday BETWEEN 0 AND 6),
  city text NOT NULL, uf text NOT NULL DEFAULT 'MG', is_daily boolean NOT NULL DEFAULT false, ativo boolean NOT NULL DEFAULT true);
-- corpo de PROD (20260604130000): o inbound decide PARAR por ela
CREATE FUNCTION public.wa_is_stop_keyword(p_body text) RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path TO 'public' AS $f$
  select case
    when p_body is null then false
    else trim(upper(regexp_replace(
           translate(p_body,
             'àáâãäåèéêëìíîïòóôõöùúûüçñÀÁÂÃÄÅÈÉÊËÌÍÎÏÒÓÔÕÖÙÚÛÜÇÑ',
             'aaaaaaeeeeiiiiooooouuuucnAAAAAAEEEEIIIIOOOOOUUUUCN'),
           '[^A-Za-z ]', '', 'g')))
         in ('PARAR','SAIR','STOP','CANCELAR','DESCADASTRAR')
  end; $f$;
-- guarda de PROD (20261114210026), corpo de pg_get_functiondef: staff não muda opt_in_status/telefone nem cria conversa
CREATE FUNCTION public.whatsapp_conversations_guarda_opt_in() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS $f$
BEGIN
  IF current_user IN ('service_role', 'postgres', 'supabase_admin') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  IF TG_OP = 'INSERT' THEN
    RAISE EXCEPTION 'conversa de WhatsApp só nasce no servidor' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.opt_in_status IS DISTINCT FROM OLD.opt_in_status THEN
      RAISE EXCEPTION 'opt_in_status só muda pelo próprio cliente (inbound do WhatsApp)' USING ERRCODE = '42501';
    END IF;
    IF NEW.phone_key IS DISTINCT FROM OLD.phone_key OR NEW.phone_e164 IS DISTINCT FROM OLD.phone_e164 THEN
      RAISE EXCEPTION 'telefone da conversa não muda pelo client' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.opt_in_status = 'opt_out' THEN
    RAISE EXCEPTION 'conversa com opt_out não se apaga pelo client (o descadastro iria junto)' USING ERRCODE = '42501';
  END IF;
  RETURN OLD;
END $f$;
CREATE TRIGGER trg_whatsapp_conversations_guarda_opt_in BEFORE INSERT OR DELETE OR UPDATE ON public.whatsapp_conversations
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_conversations_guarda_opt_in();
-- (o AFTER INSERT trg_push_whatsapp_inbound de prod fica de fora: engole toda exceção, não muda o fluxo)
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, status text DEFAULT 'rascunho', account text,
  omie_pedido_id bigint, omie_numero_pedido text, deleted_at timestamptz, order_date_kpi date,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());

-- pg_cron (só o catálogo e as 2 funções que a migration usa; o comando não executa aqui)
-- schema cron + cron.job vêm do stubs-supabase.sql
CREATE FUNCTION cron.schedule(p_nome text, p_sched text, p_cmd text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  v := COALESCE((SELECT max(jobid) FROM cron.job), 0) + 1;
  INSERT INTO cron.job(jobid, jobname, schedule, command, active) VALUES (v, p_nome, p_sched, p_cmd, true);
  RETURN v;
END $f$;
CREATE FUNCTION cron.unschedule(p_id bigint) RETURNS boolean LANGUAGE sql AS $f$
  DELETE FROM cron.job WHERE jobid = p_id RETURNING true $f$;

CREATE FUNCTION public.t_trym(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE || ':' || SQLERRM; END $f$;
GRANT EXECUTE ON FUNCTION public.t_trym(text) TO PUBLIC;
-- RELÓGIO VIRTUAL (decisão B): "passar o tempo" = deslocar para TRÁS, de uma vez, todo timestamptz das tabelas do
-- WhatsApp (gatilhos desligados: é a MESMA história, só mais velha). Equivale ao relógio andar p_secs.
CREATE FUNCTION public.t_avancar(p_secs numeric) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record;
BEGIN
  PERFORM pg_catalog.set_config('session_replication_role', 'replica', true);
  FOR r IN SELECT c.table_name AS tab,
                  string_agg(format('%I = %I - make_interval(secs => %s)', c.column_name, c.column_name, p_secs), ', ') AS sets
             FROM information_schema.columns c
            WHERE c.table_schema = 'public' AND c.data_type = 'timestamp with time zone'
              AND c.table_name IN ('whatsapp_messages', 'whatsapp_conversations', 'whatsapp_consentimentos',
                                   'whatsapp_consentimento_revogacoes', 'whatsapp_template_sends',
                                   'whatsapp_disparo_rota_log', 'whatsapp_webhook_events', 'whatsapp_inbound_paradas')
            GROUP BY c.table_name LOOP
    EXECUTE format('UPDATE public.%I SET %s', r.tab, r.sets);
  END LOOP;
  PERFORM pg_catalog.set_config('session_replication_role', 'origin', true);
END $f$;
-- t_ts(s): a mensagem MANIFESTADA no instante virtual 10·s chega AGORA. O relógio virtual (t_relogio) anda até
-- max(anterior + 1, 10·s + 1) — chamada em ordem = entrega em tempo real (1 s depois); fora de ordem = ATRASADA —
-- e o horário do provedor sai = now() − (entrega − manifestação). Escala 10: os degraus de 5 s dos asserts > δ.
CREATE TABLE public.t_relogio (id boolean PRIMARY KEY DEFAULT true, v numeric NOT NULL);
INSERT INTO public.t_relogio VALUES (true, -1000);
CREATE FUNCTION public.t_ts(p_secs numeric) RETURNS timestamptz LANGUAGE plpgsql AS $f$
DECLARE v_ant numeric; v_alvo numeric;
BEGIN
  SELECT r.v INTO v_ant FROM public.t_relogio r FOR UPDATE;
  v_alvo := GREATEST(v_ant + 1, 10 * p_secs + 1);
  PERFORM public.t_avancar(v_alvo - v_ant);
  UPDATE public.t_relogio SET v = v_alvo;
  RETURN now() - make_interval(secs => v_alvo - 10 * p_secs);
END $f$;
SQL

# A reserva comum VIVA (corpo de 20261114210026, que o PRE aceita), extraída do arquivo real.
# velha_tpl recria ESSE corpo (e o ACL do PR-1): usado no início e ao restaurar depois de sabotagem.
VELHA="$SAB/tpl-velha.sql"
python3 - "$REPO_ROOT/supabase/migrations/20261114210026_seg_lote2_nvoip_optout_template.sql" "$VELHA" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
i = t.index("CREATE OR REPLACE FUNCTION public.whatsapp_template_reservar(")
j = t.index("$fn$;", t.index("AS $fn$", i) + 7) + len("$fn$;")
acl = ("\nREVOKE ALL ON FUNCTION public.whatsapp_template_reservar(text, text, uuid, text, jsonb, text, uuid) FROM PUBLIC, anon, authenticated;\n"
       "GRANT EXECUTE ON FUNCTION public.whatsapp_template_reservar(text, text, uuid, text, jsonb, text, uuid) TO service_role;\n")
open(sys.argv[2], "w", encoding="utf-8").write(t[i:j] + acl)
PY
P -q -f "$VELHA"
# as migrations de prod que vêm ANTES desta (PR-5 e o consentimento único), reais
P -q -1 -f "$REPO_ROOT/supabase/migrations/20261211140000_whatsapp_status_pedido.sql"
P -q -1 -f "$REPO_ROOT/supabase/migrations/20261212090435_whatsapp_consentimento_unico.sql"
# a policy da fundação (20260528140000) como em prod: staff FOR ALL — esta migration a troca por só-leitura (r8 P0-3)
P -q <<'SQL'
ALTER TABLE public.whatsapp_messages ENABLE ROW LEVEL SECURITY;
CREATE POLICY "wa_msg_staff_all" ON public.whatsapp_messages FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = (select auth.uid()) AND ur.role IN ('employee','master')))
  WITH CHECK (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = (select auth.uid()) AND ur.role IN ('employee','master')));
SQL

S=11111111-1111-1111-1111-111111111111     # staff (employee)
M=33333333-3333-3333-3333-333333333333     # master
U=22222222-2222-2222-2222-222222222222     # customer (não-staff)
C1=c1000000-0000-0000-0000-000000000001
C2=c2000000-0000-0000-0000-000000000002
C3=c3000000-0000-0000-0000-000000000003
X=e0000000-0000-0000-0000-00000000000e     # execução
K1=3799990001; K2=3799990002; K3=3799990003   # phone_key canônica (nacional) de C1/C2/C3
P -q <<SQL
INSERT INTO auth.users(id) VALUES ('$S'),('$U'),('$M') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles VALUES ('$S','employee'),('$U','customer'),('$M','master');
SQL

MIG="$REPO_ROOT/supabase/migrations/20261213120000_whatsapp_disparo_rota.sql"
# follow-up: motivo próprio da virada do dia na reserva (WT432 ⇒ virada_do_dia), aplicada logo depois da do PR-6
MIG_VIRADA="$REPO_ROOT/supabase/migrations/20261222030000_whatsapp_reserva_virada_do_dia.sql"
# follow-up: o rótulo "amanhã (dd/mm)" só na véspera
MIG_AMANHA="$REPO_ROOT/supabase/migrations/20261222180000_whatsapp_amanha_so_na_vespera.sql"
# follow-up: o 1-toque confere o calendário (a ÚLTIMA a recriar a reserva — é o corpo sob prova)
MIG_CALENDARIO="$REPO_ROOT/supabase/migrations/20261224180000_whatsapp_manual_dia_sem_entrega.sql"
# scanner Lovable, lote 12: a lista FECHADA de pares template/origem (a ÚLTIMA a recriar a reserva — é o corpo sob prova).
# Aplicada na ZONA 4 (as provas que importam este arquivo até lá seguem sobre o corpo do calendário).
MIG_LISTA="$REPO_ROOT/supabase/migrations/20270101200000_seg_lote12_whatsapp_reserva_lista_fechada.sql"
QUIETO=0; PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); [ "$QUIETO" = 1 ] || echo "  ✅ $1"; }
VERMELHOS=""  # rótulos dos asserts vermelhos do check em curso (a falsificação diz QUAL caiu, não só que "algo" caiu)
bad() { FAIL=$((FAIL+1)); VERMELHOS="$VERMELHOS|${1%% *}"; [ "$QUIETO" = 1 ] || echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
tem() { case "$2" in *"$3"*) ok "$1 ($3)";; *) bad "$1 — esperado conter [$3], veio [$2]";; esac; }
q()  { Pq -c "$1"; }
como() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
            -c "SET ROLE authenticated;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" | tail -1; }
comoval() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
               -c "SET ROLE authenticated;" -c "$2" | tail -1; }
comorole() { Pq -c "SET ROLE $1;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" | tail -1; }
# ate_travado: espera (até 10 s) uma sessão concorrente SEGURAR uma trava consultiva — os testes de corrida não
# dependem de `sleep` cego (sob carga a 2ª sessão chegava antes da 1ª travar e o vermelho/verde virava sorte)
ate_travado() { local i; for i in $(seq 1 200); do
  [ "$(q "SELECT count(*) FROM pg_catalog.pg_locks WHERE locktype = 'advisory' AND granted AND pid <> pg_backend_pid()")" -gt 0 ] && return 0
  sleep 0.05; done; echo "  ⚠️  ate_travado: a sessão concorrente não travou em 10 s"; }
# ate_na_espera: espera (até 10 s) a RESERVA de outra sessão chegar ao ciclo de espera pelas travas (pg_sleep dentro dela)
ate_na_espera() { local i; for i in $(seq 1 200); do
  [ "$(q "SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE wait_event = 'PgSleep' AND query LIKE '%whatsapp_template_reservar%' AND pid <> pg_backend_pid()")" -gt 0 ] && return 0
  sleep 0.05; done; bad "ate_na_espera: a reserva concorrente não chegou à espera em 10 s"; }
# data da rota RELATIVA ao relógio do banco: hoje+1 em SP — a ÚNICA que a reserva final aceita (route-schedule.ts)
D=$(q "SELECT ((now() AT TIME ZONE 'America/Sao_Paulo')::date + 1)::text")
# o corpo que a edge manda: o 2º parâmetro é o rótulo do prazo (formatarPrazoEntrega) — r7 P1-6
PRAZO="jsonb_build_array('Fulano', 'amanhã (' || to_char(date '$D', 'DD/MM') || ')', 'itens')"

# BASE = o corpo VIVO em prod: a migration do PR-6 com a whatsapp_template_reservar da ÚLTIMA migration que a recria. Espelhar só
# $MIG deixava o W20b (espera virada_do_dia) vermelho em TODA sabotagem de check_d4_snapshot — vermelho que não provava nada.
BASE="$SAB/base.sql"
python3 - "$MIG" "$MIG_LISTA" "$BASE" <<'PY'
import re, sys
def bloco(t, arq):
    m = re.findall(r"CREATE OR REPLACE FUNCTION public\.whatsapp_template_reservar\(.*?AS (?P<q>\$\w*\$).*?(?P=q)\s*;", t, re.S)
    if len(m) != 1:
        sys.exit(f"base: {arq} tem {len(m)} definições da reserva (precisa 1)")
    return re.search(r"CREATE OR REPLACE FUNCTION public\.whatsapp_template_reservar\(.*?AS (?P<q>\$\w*\$).*?(?P=q)\s*;", t, re.S)
mig, vir = (open(p, encoding="utf-8").read() for p in sys.argv[1:3])
a, b = bloco(mig, "MIG"), bloco(vir, "MIG_LISTA")
open(sys.argv[3], "w", encoding="utf-8").write(mig[:a.start()] + b.group(0) + mig[a.end():])
PY
espelho() { python3 - "${ORIGEM:-$BASE}" "$SAB/m.sql" "$1" "$2" <<'PY'
import sys
src, dst, velho, novo = sys.argv[1:5]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
open(dst, "w", encoding="utf-8").write(t.replace(velho, novo))
PY
}

# ══════════════════════════════════════════════════════════════════
# ZONA 2 — MIGRATION REAL (+ guarda PRE contra corpo alheio e idempotência)
# ══════════════════════════════════════════════════════════════════
if P -q -1 -f "$MIG" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (PRE + objetos + PÓS)"
else bad "A0 migration falhou: $(grep -m5 -E 'ERROR|FALHOU|CONTEXT|LINE' "$SAB/a.log" || head -c 800 "$SAB/a.log")"; exit 1; fi
if P -q -1 -f "$MIG" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente (cron não duplica)"
else bad "A0b re-aplicação falhou: $(head -c 600 "$SAB/a2.log")"; fi
# corpo alheio já vivo ⇒ PRE aborta antes de sobrescrever
q "CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_reservar(p_execucao_id uuid, p_data_rota date, p_customer_user_id uuid, p_dedupe_key text, p_phone_keys text[]) RETURNS TABLE (resultado text, log_id uuid) LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS \$x\$ BEGIN RETURN QUERY SELECT 'reservado'::text, NULL::uuid; END \$x\$;" >/dev/null
if P -q -1 -f "$MIG" > "$SAB/g.log" 2>&1; then bad "G PRE não pegou corpo alheio"
else tem "G PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: public.whatsapp_disparo_rota_reservar"; fi
q "DROP FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]);" >/dev/null
P -q -1 -f "$MIG" >/dev/null
P -q -1 -f "$MIG_VIRADA" > "$SAB/v.log" 2>&1 || { bad "A0c migration da virada do dia falhou: $(grep -m3 -E 'ERROR|FALHOU' "$SAB/v.log")"; exit 1; }
ok "A0c migration da virada do dia aplica sobre a do PR-6 (PRE + corpo + PÓS)"
if P -q -1 -f "$MIG_VIRADA" > "$SAB/v2.log" 2>&1; then ok "A0d re-aplicação da migration da virada idempotente"
else bad "A0d re-aplicação da virada falhou: $(head -c 600 "$SAB/v2.log")"; fi
P -q -1 -f "$MIG_AMANHA" > "$SAB/am.log" 2>&1 || { bad "A0e migration do rótulo amanhã falhou: $(grep -m3 -E 'ERROR|FALHOU' "$SAB/am.log")"; exit 1; }
ok "A0e migration do rótulo 'amanhã' aplica sobre a da virada (PRE + corpo + PÓS)"
if P -q -1 -f "$MIG_AMANHA" > "$SAB/am2.log" 2>&1; then ok "A0f re-aplicação da migration do rótulo idempotente"
else bad "A0f re-aplicação do rótulo falhou: $(head -c 600 "$SAB/am2.log")"; fi
P -q -1 -f "$MIG_CALENDARIO" > "$SAB/cal.log" 2>&1 || { bad "A0g migration do calendário falhou: $(grep -m3 -E 'ERROR|FALHOU' "$SAB/cal.log")"; exit 1; }
# ══════════════════════════════════════════════════════════════════
# ZONA 3 — SEEDS (base limpa por check)
# ══════════════════════════════════════════════════════════════════
base() {
  q "TRUNCATE public.whatsapp_disparo_rota_log, public.whatsapp_template_sends, public.whatsapp_messages, public.whatsapp_conversations,
              public.sales_orders, public.profiles, public.whatsapp_template_teto_diario, public.company_config,
              public.carteira_assignments, public.route_calendar_override, public.route_schedule, public.customer_contacts,
              public.whatsapp_consentimentos, public.whatsapp_consentimento_revogacoes, public.whatsapp_webhook_events,
              public.whatsapp_inbound_paradas;
     INSERT INTO public.route_schedule (weekday, city) SELECT g, 'FORMIGA' FROM generate_series(0, 6) g;
     UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = true, modo_geral = false, piloto_clientes = ARRAY['$C1','$C2']::uuid[],
            max_envios_dia = 5, supressao_compra_dias = 7, cadencia_proposta_dias = 14,
            inbound_reconciliado_em = now();
     UPDATE public.whatsapp_templates SET ativo = true WHERE nome = 'colacor_proposta_recompra';
     UPDATE public.route_disparo_config SET meta_tier_cap = 1000, disparo_inicio = '00:00', disparo_corte = '23:59:59.999999';
     INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES
       ('$K1', '$C1', 'opt_in'), ('$K2', '$C2', 'opt_in'), ('$K3', '$C3', 'opt_in');
     INSERT INTO public.profiles (user_id, phone) VALUES
       ('$C1', '(37) 9999-0001'), ('$C2', '(37) 9999-0002'), ('$C3', '(37) 9999-0003');" >/dev/null
  aceite "$C1" "$K1"; aceite "$C2" "$K2"; aceite "$C3" "$K3"
}
# aceite <cliente|NULL> <chave> [aceito_em SQL] — consentimento OFERTAS registrado pelo staff na TABELA ÚNICA
aceite() {
  local cli="NULL"; [ "$1" = "NULL" ] || cli="'$1'"
  q "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
     VALUES ($cli, 'ofertas', '+55$2', 'ficha assinada pelo cliente', ${3:-now() - interval '1 hour'}, '$S', 'staff')" >/dev/null
}
# parar <chave> <wa_message_id> — o PARAR do inbound como fato durável (o trigger alcança os clientes do telefone)
parar() { q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id)
             VALUES ('ofertas', '$1', now(), 'inbound_parar', '$2')" >/dev/null; }
vig() { q "SELECT public.whatsapp_consentimento_vigente('+55$1', 'ofertas', ${2:-NULL})::text"; }
# stp <pedido> [cliente] — pedido Omie do cliente (default C2) + consentimento 'status_pedido' dele em K2; ecoa a dedupe do PR-5
stp() {
  local cli="${2:-$C2}"
  q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido) VALUES ('$cli', 'faturado', 'oben', $1, 'PV$1');
     INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
     SELECT '$C2', 'status_pedido', '+55$K2', 'ficha assinada pelo cliente', now() - interval '1 hour', '$S', 'staff'
      WHERE NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimentos WHERE finalidade = 'status_pedido' AND revogado_em IS NULL)" >/dev/null
  echo "status_pedido:oben:$1:faturado"
}
dk() { echo "proposta:$1:$D"; }
kd() { case "$1" in "$C1") echo "$K1";; "$C2") echo "$K2";; *) echo "$K3";; esac; }
# resv <cliente> [array SQL de phone_keys] — default: a phone_key canônica do cliente
resv() {
  local keys="${2:-}"
  [ -n "$keys" ] || keys="ARRAY['$(kd "$1")']"
  q "SELECT resultado FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$1', '$(dk "$1")', $keys)"
  # o motor grava a cidade da agenda na vaga antes do POST (r6 P1-8)
  q "UPDATE public.whatsapp_disparo_rota_log SET rota_cidade = 'FORMIGA', rota_uf = 'MG' WHERE rota_cidade IS NULL" >/dev/null
}
eleg() { q "SELECT $2 FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$1']::uuid[], now(), 7, 14)"; }
conv() { echo "(SELECT id FROM public.whatsapp_conversations WHERE phone_key = '$1')"; }
# tpl <dedupe> <phone_key da conversa> <phone_e164> <origem> <autor|NULL> [template] [body jsonb SQL] — a reserva comum (whatsapp-send-template)
tpl() {
  local autor="NULL"; [ "$5" = "NULL" ] || autor="'$5'"
  # corpo default: o da edge — proposta: o rótulo do prazo; aviso de pedido: [nome, número do pedido (PV<id>), estado]
  local corpo="${7:-}"
  if [ -z "$corpo" ]; then
    if [ "$4" = status_pedido ]; then corpo="jsonb_build_array('Fulano', 'PV' || split_part('$1', ':', 3), 'foi faturado')"; else corpo="$PRAZO"; fi
  fi
  q "SELECT resultado FROM public.whatsapp_template_reservar('$1', '${6:-colacor_proposta_recompra}', $(conv "$2"), '$3', $corpo, '$4', $autor)"
}
# motor_final <cliente>: a edge do motor chamando a reserva comum (service_role ⇒ sem autor) com a vaga
motor_final() {
  tpl "$(dk "$1")" "$(kd "$1")" "+55$(kd "$1")" proposta NULL
}

# ══════════════════════════════════════════════════════════════════
# ZONA 4 — ASSERTS
# ══════════════════════════════════════════════════════════════════
# aqui, e não no preparo: outras provas importam o arquivo até esta ZONA e têm placar fixo (F1 do agente de pedido)
ok "A0g migration do calendário no 1-toque aplica sobre a do rótulo (TRAVA + PRE + corpo + PÓS)"
if P -q -1 -f "$MIG_CALENDARIO" > "$SAB/cal2.log" 2>&1; then ok "A0h re-aplicação da migration do calendário idempotente"
else bad "A0h re-aplicação do calendário falhou: $(head -c 600 "$SAB/cal2.log")"; fi
eq "A0i ACL: service_role executa a reserva; anon e authenticated não" \
   "$(q "SELECT string_agg(r || '=' || has_function_privilege(r, 'public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)', 'EXECUTE'), ',') FROM unnest(ARRAY['anon','authenticated','service_role']) r")" \
   "anon=false,authenticated=false,service_role=true"
if P -q -1 -f "$MIG_LISTA" > "$SAB/lista.log" 2>&1; then ok "A0j migration da lista fechada de pares aplica sobre a do calendário (TRAVA + PRE + corpo + PÓS)"
else bad "A0j migration da lista fechada falhou: $(grep -m3 -E 'ERROR|FALHOU' "$SAB/lista.log")"; exit 1; fi
if P -q -1 -f "$MIG_LISTA" > "$SAB/lista2.log" 2>&1; then ok "A0k re-aplicação da migration da lista fechada idempotente"
else bad "A0k re-aplicação da lista fechada falhou: $(head -c 600 "$SAB/lista2.log")"; fi
eq "A0l ACL depois da lista fechada: service_role executa a reserva; anon e authenticated não" \
   "$(q "SELECT string_agg(r || '=' || has_function_privilege(r, 'public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid)', 'EXECUTE'), ',') FROM unnest(ARRAY['anon','authenticated','service_role']) r")" \
   "anon=false,authenticated=false,service_role=true"
# a PÓS da lista fechada tem dente: o corpo com a condição alterada aborta a migration
python3 - "$MIG_LISTA" "$SAB/lista-furada.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
velho = "AND p_origem = 'status_pedido')) IS NOT TRUE THEN"
if t.count(velho) != 1:
    sys.exit("lista-furada: ancora ausente ou repetida")
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(velho, "AND p_origem = 'status_pedido')) IS FALSE THEN"))
PY
if P -q -1 -f "$SAB/lista-furada.sql" > "$SAB/lista3.log" 2>&1; then bad "A0m PÓS da lista fechada não pegou o corpo alterado"
else tem "A0m PÓS da lista fechada aborta com o corpo alterado" "$(cat "$SAB/lista3.log")" "PÓS FALHOU: corpo de whatsapp_template_reservar"; fi
check_lista_fechada() { # scanner Lovable, lote 12: só os dois pares template/origem conferidos reservam
  local k
  base
  eq "L1 3º template com origem 'rota' ⇒ origem_incompativel" "$(tpl "rota:1" "$K1" "+55$K1" rota "$S" colacor_terceiro)" "vaga_recusada:origem_incompativel"
  eq "L2 3º template com origem 'manual' ⇒ origem_incompativel" "$(tpl "manual:1" "$K1" "+55$K1" manual "$S" colacor_terceiro)" "vaga_recusada:origem_incompativel"
  eq "L3 3º template com origem 'proposta' (1-toque) ⇒ origem_incompativel" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S" colacor_terceiro)" "vaga_recusada:origem_incompativel"
  eq "L4 3º template com origem 'status_pedido' ⇒ origem_incompativel" "$(tpl "status_pedido:oben:1:faturado" "$K2" "+55$K2" status_pedido NULL colacor_terceiro)" "vaga_recusada:origem_incompativel"
  eq "L5 template de proposta com origem 'rota' ⇒ origem_incompativel" "$(tpl "rota:5" "$K1" "+55$K1" rota "$S")" "vaga_recusada:origem_incompativel"
  eq "L6 template de proposta com origem desconhecida ⇒ origem_incompativel" "$(tpl "x:6" "$K1" "+55$K1" outra "$S")" "vaga_recusada:origem_incompativel"
  eq "L7 nenhuma das recusas deixou reserva nem gastou o teto do dia" "$(sends)/$(teto_hoje)" "0/0"
  base # fixture limpa: sob sabotagem uma das recusas acima vira reserva e tomaria a dedupe dos controles
  eq "L8 controle: o par da proposta reserva" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  k=$(stp 301)
  eq "L9 controle: o par do aviso de pedido reserva" "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
}
check_feliz() {
  base
  eq "R1 chave ligada + piloto + folga ⇒ reservado" "$(resv "$C1")" "reservado"
  eq "R1b a vaga nasce no ledger como 'reservado'" "$(q "SELECT decisao || '|' || dedupe_key FROM public.whatsapp_disparo_rota_log")" "reservado|$(dk "$C1")"
}
check_chave() {
  base; q "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = false" >/dev/null
  eq "R2 chave desligada ⇒ nada reserva" "$(resv "$C1")" "chave_desligada"
  eq "R2b e nada nasce no ledger" "$(q "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "0"
}
check_default_desligado() {
  eq "R2c a linha de config nasce DESLIGADA (default)" \
     "$(q "SELECT (column_default = 'false') FROM information_schema.columns WHERE table_name = 'whatsapp_disparo_rota_config' AND column_name = 'envio_ativo'")" "t"
}
check_template() {
  base; q "UPDATE public.whatsapp_templates SET ativo = false WHERE nome = 'colacor_proposta_recompra'" >/dev/null
  eq "R3 template inativo ⇒ não reserva" "$(resv "$C1")" "template_inativo"
}
check_piloto() {
  base
  eq "R4 cliente fora da lista do piloto ⇒ recusado" "$(resv "$C3")" "fora_do_piloto"
  q "UPDATE public.whatsapp_disparo_rota_config SET modo_geral = true" >/dev/null
  eq "R4b modo_geral ⇒ qualquer cliente da fila" "$(resv "$C3")" "reservado"
}
check_cap_dia() {
  base; q "UPDATE public.whatsapp_disparo_rota_config SET max_envios_dia = 1" >/dev/null
  resv "$C1" >/dev/null
  eq "R5 teto do dia atingido ⇒ cap_dia" "$(resv "$C2")" "cap_dia"
  q "UPDATE public.whatsapp_disparo_rota_log SET decisao = 'pulado', motivo = 'ja_enviada'" >/dev/null
  eq "R5b vaga liberada (pulado) não conta no teto" "$(resv "$C2")" "reservado"
}
check_cap_meta() {
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55 31 98888-7777', 'status:x', 'sent');" >/dev/null
  eq "R6 1 destinatário nas 24h com tier 1 ⇒ cap_meta (status do pedido conta)" "$(resv "$C1")" "cap_meta"
  q "UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = true" >/dev/null
  eq "R6b recusa PROVADA não conta no tier" "$(resv "$C1")" "reservado"
  q "TRUNCATE public.whatsapp_disparo_rota_log;
     UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = false" >/dev/null
  eq "R6c envio INCERTO conta no tier" "$(resv "$C1")" "cap_meta"
  q "UPDATE public.whatsapp_template_sends SET created_at = now() - interval '25 hours', reservado_em = now() - interval '25 hours'" >/dev/null
  eq "R6d envio de 25h atrás já saiu da janela" "$(resv "$C1")" "reservado"
  # agora: a vaga de C1 está viva no ledger e ainda não virou envio; tier 1 ⇒ ela ocupa a única vaga
  eq "R6e vaga em voo (sem send ainda) conta no tier" "$(resv "$C2")" "cap_meta"
}
check_tier_fino() {
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, conversation_id)
             SELECT '+55 37 9999-0001', 'status:y', 'sent', id FROM public.whatsapp_conversations WHERE phone_key = '$K1';" >/dev/null
  eq "R6g destinatário JÁ contado nas 24h não consome vaga nova do tier" "$(resv "$C1")" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('5531988887777', 'status:z', 'queued', now() - interval '25 hours', now());" >/dev/null
  eq "R6h retry (reservado_em recente, created_at velho) conta no tier pelo instante efetivo" "$(resv "$C1")" "cap_meta"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, retry_seguro)
             VALUES ('5537999990001', '$(dk "$C1")', 'failed', true);" >/dev/null
  eq "R6i recusa provada antiga da MESMA chave não impede a nova vaga" "$(resv "$C1")" "reservado"
  eq "R6j ... e essa vaga em voo segue contando no tier (a recusa velha não a esconde)" "$(resv "$C2")" "cap_meta"
}
check_consentimento() {
  base; q "SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE phone_key = '$K1'" >/dev/null
  eq "N1 conversa em opt_in SEM consentimento OFERTAS na tabela única (só respondeu o atendimento) ⇒ sem_consentimento_ofertas" "$(resv "$C1")" "sem_consentimento_ofertas"
  base; parar "$K1" wamid.n1
  eq "N1b [decisão B: o gate de prontidão vê o fato sem a linha em opt_out] aceite seguido de PARAR (revogação durável) ⇒ sem_consentimento_ofertas" "$(resv "$C1")" "linha_incoerente"
  base; q "SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE phone_key = '$K1'" >/dev/null; aceite "$C2" "$K1"
  eq "N1c consentimento do telefone dado por OUTRO cliente ⇒ titularidade ambígua (telefone_compartilhado)" "$(resv "$C1")" "telefone_compartilhado"
  base; q "SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE phone_key = '$K1'" >/dev/null; aceite NULL "$K1"
  eq "N1d consentimento SEM cliente (OFERTAS de número ainda não casado) não vale para o cliente ⇒ sem_consentimento_ofertas" "$(resv "$C1")" "sem_consentimento_ofertas"
  base; q "UPDATE public.whatsapp_conversations SET opt_in_status = 'unknown' WHERE phone_key = '$K1'" >/dev/null
  eq "N2 consentimento na tabela vale mesmo com a conversa 'unknown' (a tabela é a verdade)" "$(resv "$C1")" "reservado"
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('37999990001', NULL, 'opt_out')" >/dev/null
  # variante SEM dono: o motivo reportado tem de ser o consentimento (LGPD), não o dono — a ordem importa
  eq "N3 opt-out numa VARIANTE do telefone ⇒ opt_out" "$(resv "$C1" "ARRAY['$K1','37999990001']")" "opt_out"
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('37999990001', '$C2', 'opt_in')" >/dev/null
  eq "N4 variante do telefone com OUTRO dono ⇒ telefone_sem_dono_inequivoco" "$(resv "$C1" "ARRAY['$K1','37999990001']")" "telefone_sem_dono_inequivoco"
  base; q "UPDATE public.whatsapp_conversations SET legal_hold = true WHERE phone_key = '$K1'" >/dev/null
  eq "N5 legal hold ⇒ legal_hold" "$(resv "$C1")" "legal_hold"
  base; q "UPDATE public.whatsapp_conversations SET last_inbound_at = now() - interval '2 hours' WHERE phone_key = '$K1'" >/dev/null
  eq "N6 inbound recente no telefone ⇒ janela_aberta_com_humano" "$(resv "$C1")" "janela_aberta_com_humano"
  base; q "INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi) VALUES ('$C1', 'faturado', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 1)" >/dev/null
  eq "N7 compra no meio do lote: o portão REVALIDA ⇒ comprou_recente" "$(resv "$C1")" "comprou_recente"
  base; q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('1', 'proposta:$C1:2026-12-01', 'sent')" >/dev/null
  eq "N7b proposta manual de outra data no meio do lote ⇒ cadencia_proposta" "$(resv "$C1")" "cadencia_proposta"
  base
  tem "N8 NULL na lista do piloto é recusado (23514)" "$(q "SELECT public.t_trym(\$q\$UPDATE public.whatsapp_disparo_rota_config SET piloto_clientes = ARRAY[NULL]::uuid[]\$q\$)")" "23514"
  tem "N9 telefone fora do formato ⇒ 22023" "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', '$(dk "$C1")', ARRAY['abc'])\$q\$)")" "22023"
}
check_cap_meta_distinto() {
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES
             ('+55 (37) 99999-0001', 'a', 'sent'), ('5537999990001', 'b', 'sent');" >/dev/null
  eq "R6f mesmo telefone em 2 envios = 1 destinatário único" "$(resv "$C1")" "reservado"
}
check_dup() {
  base; resv "$C1" >/dev/null
  eq "R7 mesma dedupe_key de novo ⇒ ja_reservado" "$(resv "$C1")" "ja_reservado"
  q "TRUNCATE public.whatsapp_disparo_rota_log;
     INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('5537999990002', '$(dk "$C1")', 'queued');" >/dev/null
  eq "R7b a vendedora já mandou (1-toque, mesma chave) ⇒ ja_enviada" "$(resv "$C1")" "ja_enviada"
  tem "R7c dedupe_key fora do formato ⇒ 22023" \
      "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', 'proposta:$C2:$D', ARRAY['$K1'])\$q\$)")" "22023"
  tem "R7d índice único: 2ª vaga viva da mesma chave ⇒ 23505" \
      "$(q "SELECT public.t_trym(\$q\$INSERT INTO public.whatsapp_disparo_rota_log (execucao_id, data_rota, customer_user_id, decisao, motivo, dedupe_key, phone_key, phone_keys) VALUES ('$X','$D','$C2','enviado','x','k','1',ARRAY['1']), ('$X','$D','$C2','incerto','x','k','1',ARRAY['1'])\$q\$)")" "23505"
}
check_concorrencia() {
  base; q "UPDATE public.whatsapp_disparo_rota_config SET max_envios_dia = 1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', '$(dk "$C1")', ARRAY['$K1'])" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(resv "$C2")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "R8 2 workers concorrentes com teto 1 ⇒ 1 vaga só (o 2º espera e vê cap_dia)" \
     "$rb/$(q "SELECT count(*) FROM public.whatsapp_disparo_rota_log WHERE decisao = 'reservado'")" "cap_dia/1"
}
check_acl() {
  base   # R9k precisa de linha na conversa (UPDATE sem linha não dispara a guarda)
  tem "R9 anon não executa o portão" "$(comorole anon "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X','$D','$C1','$(dk "$C1")',ARRAY['$K1'])")" "42501"
  tem "R9b authenticated (staff) não executa o portão" "$(como "$S" "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X','$D','$C1','$(dk "$C1")',ARRAY['$K1'])")" "42501"
  tem "R9c authenticated não executa a elegibilidade" "$(como "$S" "SELECT * FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], now(), 7, 14)")" "42501"
  eq  "R9d service_role executa" "$(comorole service_role "SELECT * FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], now(), 7, 14)")" "OK"
  tem "R9e staff não liga a chave (sem escrita na config)" "$(como "$S" "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = true")" "42501"
  tem "R9g service_role (a edge) não escreve na config — não liga o próprio motor" "$(comorole service_role "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = true")" "42501"
  tem "R9h service_role não apaga o ledger" "$(comorole service_role "DELETE FROM public.whatsapp_disparo_rota_log")" "42501"
  tem "R9i authenticated não executa a reserva comum" "$(como "$S" "SELECT * FROM public.whatsapp_template_reservar('k','colacor_proposta_recompra',NULL,'+55','[]','proposta','$S')")" "42501"
  tem "R9j helper do portão fechado até ao service_role" "$(comorole service_role "SELECT public.whatsapp_disparo_rota_destino('$C1', ARRAY['$K1'])")" "42501"
  tem "R9k staff não executa o inbound (não forja OFERTAS)" "$(como "$S" "SELECT * FROM public.whatsapp_inbound_registrar('f','5537999990001','text','OFERTAS',NULL,now(),NULL, true)")" "42501"
  eq  "R9l as colunas de marketing da conversa NÃO existem (consentimento = tabela única)" \
      "$(q "SELECT count(*) FROM information_schema.columns WHERE table_name = 'whatsapp_conversations' AND column_name IN ('marketing_opt_in_em','consentimento_evento_em')")" "0"
  eq  "R9m staff segue editando o resto da conversa" "$(como "$S" "UPDATE public.whatsapp_conversations SET legal_hold = legal_hold")" "OK"
  tem "R9f staff não escreve no ledger" "$(como "$S" "INSERT INTO public.whatsapp_disparo_rota_log (execucao_id, data_rota, customer_user_id, decisao, motivo) VALUES ('$X','$D','$C1','pulado','x')")" "42501"
}
check_rls() {
  base; resv "$C1" >/dev/null
  eq "L1 master lê o ledger" "$(comoval "$M" "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "1"
  eq "L1b employee NÃO lê o ledger (telefone integral de toda carteira)" "$(comoval "$S" "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "0"
  eq "L2 customer não lê o ledger (RLS)" "$(comoval "$U" "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "0"
  eq "L3 customer não lê a config (RLS)" "$(comoval "$U" "SELECT count(*) FROM public.whatsapp_disparo_rota_config")" "0"
  tem "L4 anon não lê o ledger" "$(comorole anon "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "42501"
  q "INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp)
     VALUES ($(conv "$K1"), 'm.rls', 'in', 'text', 'VOLTAR', now())" >/dev/null
  eq "L5 staff LÊ a conversa (inbox)" "$(comoval "$S" "SELECT count(*) FROM public.whatsapp_messages")" "1"
  tem "L6 staff NÃO insere evidência do inbound (r8 P0-3)" \
      "$(como "$S" "INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp) SELECT conversation_id, 'm.forja', 'in', 'text', 'VOLTAR', now() FROM public.whatsapp_messages LIMIT 1")" "42501"
  tem "L7 staff NÃO altera o horário de um VOLTAR (r8 P0-3)" \
      "$(como "$S" "UPDATE public.whatsapp_messages SET wa_timestamp = now() - interval '1 day'")" "42501"
  tem "L8 staff NÃO trunca (TRUNCATE não passa por RLS)" "$(como "$S" "TRUNCATE public.whatsapp_messages")" "42501"
}
check_supressao() {
  base
  q "INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi) VALUES
       ('$C1', 'faturado', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 3),
       ('$C2', 'orcamento', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 1),
       ('$C2', 'cancelado', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 1),
       ('$C2', 'faturado',  (now() AT TIME ZONE 'America/Sao_Paulo')::date - 30);
     INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi, deleted_at) VALUES
       ('$C3', 'faturado', (now() AT TIME ZONE 'America/Sao_Paulo')::date, now());" >/dev/null
  eq "E1 venda canônica há 3 dias ⇒ comprou_recente" "$(eleg "$C1" comprou_recente)" "t"
  eq "E1b orçamento/cancelado recentes NÃO são compra (universo canônico)" "$(eleg "$C2" comprou_recente)" "f"
  eq "E1c a venda antiga é a última venda real" "$(eleg "$C2" "ultima_venda = (now() AT TIME ZONE 'America/Sao_Paulo')::date - 30")" "t"
  eq "E1d pedido deletado não suprime" "$(eleg "$C3" comprou_recente)" "f"
  q "INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi, created_at) VALUES ('$C3', 'importado', NULL, now())" >/dev/null
  eq "E1e venda SEM order_date_kpi criada hoje suprime (ausente ≠ não comprou)" "$(eleg "$C3" comprou_recente)" "t"
}
check_cadencia() {
  base
  q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em) VALUES
       ('1', 'proposta:$C1:2026-12-01', 'queued', now() - interval '2 days', now() - interval '2 days'),
       ('2', 'proposta:$C2:2026-11-01', 'sent', now() - interval '20 days', now() - interval '20 days'),
       ('3', 'proposta:$C3:2026-12-02', 'failed', now() - interval '1 day', now() - interval '1 day');
     UPDATE public.whatsapp_template_sends SET retry_seguro = true WHERE dedupe_key LIKE 'proposta:$C3:%';" >/dev/null
  eq "E2 proposta 'queued' há 2 dias conta na cadência" "$(eleg "$C1" proposta_recente)" "t"
  eq "E2b proposta de 20 dias atrás já saiu da cadência de 14" "$(eleg "$C2" proposta_recente)" "f"
  eq "E2c recusa PROVADA não conta" "$(eleg "$C3" proposta_recente)" "f"
  q "UPDATE public.whatsapp_template_sends SET retry_seguro = false WHERE dedupe_key LIKE 'proposta:$C3:%'" >/dev/null
  eq "E2d 'failed' INCERTO conta" "$(eleg "$C3" proposta_recente)" "t"
  q "TRUNCATE public.whatsapp_template_sends" >/dev/null; resv "$C2" >/dev/null
  eq "E2e vaga reservada pelo motor conta (antes do envio existir)" "$(eleg "$C2" proposta_recente)" "t"
  eq "E2f status de pedido (outra chave) não conta como proposta" \
     "$(q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('9', 'status_pedido:$C1:x', 'sent'); SELECT 1" >/dev/null; eleg "$C1" proposta_recente)" "f"
}
check_conversa() {
  base
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status, last_inbound_at) VALUES
       ('k1', '$C1', 'opt_out', NULL), ('k2', '$C2', 'opt_in', now() - interval '2 hours'),
       ('k3', '$C3', 'opt_in', now() - interval '30 hours');" >/dev/null
  eq "E3 conversa com opt_out ⇒ opt_out" "$(eleg "$C1" opt_out)" "t"
  eq "E4 inbound há 2h ⇒ janela aberta (fica com o humano)" "$(eleg "$C2" janela_aberta)" "t"
  eq "E4b inbound há 30h ⇒ janela fechada" "$(eleg "$C3" janela_aberta)" "f"
}
check_linhas() {
  base
  eq "E5 1 linha por cliente pedido, sem histórico = tudo false (ninguém some)" \
     "$(q "SELECT count(*) || '|' || bool_or(comprou_recente OR proposta_recente OR opt_out OR janela_aberta) FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1','$C1','$C2']::uuid[], now(), 7, 14)")" "2|false"
  tem "E5b parâmetro nulo ⇒ 22023" "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], now(), NULL, 14)\$q\$)")" "22023"
}
check_cron() {
  eq "C1 cron único, 09h/12h BRT, timeout explícito" \
     "$(q "SELECT count(*) FROM cron.job WHERE jobname = 'whatsapp-disparo-rota' AND schedule = '0 12,15 * * *' AND command LIKE '%timeout_milliseconds:=150000%'")" "1"
}

# ── P0 da 2ª rodada do Codex ───────────────────────────────────────────────────────────────
check_candidatos() { # espelho SQL de waPhoneCandidates (mesmos casos de src/lib/whatsapp/inbound.test.ts)
  eq "F1 celular com o 9 ⇒ [canônica, sem o 9]" "$(q "SELECT public.whatsapp_phone_candidates('(37) 93222-0001')::text")" "{37932220001,3732220001}"
  eq "F1b fixo (começa em 3) ⇒ só ele" "$(q "SELECT public.whatsapp_phone_candidates('+55 37 3222-0001')::text")" "{3732220001}"
  eq "F1c 55 + 11 dígitos tira o DDI" "$(q "SELECT public.whatsapp_phone_candidates('5537999990001')::text")" "{37999990001,3799990001}"
  eq "F1d 8 dígitos de celular ganha o 9" "$(q "SELECT public.whatsapp_phone_candidates('3799990001')::text")" "{3799990001,37999990001}"
  eq "F1f 0055 (discagem internacional) vira a chave nacional — titularidade não escapa pelo formato" "$(q "SELECT public.whatsapp_phone_candidates('0055 37 99999-0001')::text")" "{37999990001,3799990001}"
  eq "F1e ilegível ⇒ vazio (nunca NULL)" "$(q "SELECT public.whatsapp_phone_candidates('abc')::text || '|' || public.whatsapp_phone_candidates(NULL)::text")" "{}|{}"
}
check_p0_canonica() { # P0-1: o opt-in de uma VARIANTE não autoriza outro número
  local CEL="ARRAY['37932220001','3732220001']"
  base; q "UPDATE public.whatsapp_conversations SET phone_key = '37932220001' WHERE phone_key = '$K1';
           UPDATE public.profiles SET phone = '(37) 93222-0001' WHERE user_id = '$C1';
           SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE customer_user_id = '$C1'" >/dev/null
  aceite "$C1" 3732220001
  eq "P0-1 consentimento só no FIXO (variante sem o 9) não autoriza o CELULAR" "$(resv "$C1" "$CEL")" "sem_consentimento_ofertas"
  aceite "$C1" 37932220001
  eq "P0-1c consentimento na chave EXATA ⇒ reservado" "$(resv "$C1" "$CEL")" "reservado"
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status, legal_hold) VALUES ('37999990001', '$C1', 'opt_in', true)" >/dev/null
  eq "P0-1d legal hold numa VARIANTE ⇒ legal_hold" "$(resv "$C1" "ARRAY['$K1','37999990001']")" "legal_hold"
}
check_p0_compartilhado() { # P0-2: telefone no cadastro de OUTRO usuário, conversa só de A
  base; q "UPDATE public.profiles SET phone = '+55 37 99999-0001' WHERE user_id = '$C2'" >/dev/null
  eq "P0-2 outro cadastro com o mesmo telefone (variante) ⇒ telefone_compartilhado" "$(resv "$C1")" "telefone_compartilhado"
  q "UPDATE public.profiles SET phone = NULL WHERE user_id = '$C2'" >/dev/null
  eq "P0-2b o próprio cadastro (e o outro sem telefone) não trava" "$(resv "$C1")" "reservado"
  base; q "UPDATE public.profiles SET phone = '0055 37 99999-0001' WHERE user_id = '$C2'" >/dev/null
  eq "P0-2c outro cadastro com 0055 na frente ⇒ telefone_compartilhado" "$(resv "$C1")" "telefone_compartilhado"
  base; q "UPDATE public.profiles SET phone = '37 99999-0001 (whats)' WHERE user_id = '$C2'" >/dev/null
  eq "P0-2f outro cadastro em formato LIVRE (a regra estrita não lê) ⇒ telefone_compartilhado (leitura larga)" "$(resv "$C1")" "telefone_compartilhado"
  base; q "UPDATE public.profiles SET phone = '(37) 98888-1234' WHERE user_id = '$C1'" >/dev/null
  eq "P0-2d o cliente TROCOU o telefone do cadastro ⇒ a conversa antiga não basta" "$(resv "$C1")" "telefone_fora_do_cadastro"
  base; resv "$C1" >/dev/null; q "UPDATE public.profiles SET phone = NULL WHERE user_id = '$C1'" >/dev/null
  eq "P0-2e ... nem se ele remover o telefone entre a vaga e o POST" "$(motor_final "$C1")" "vaga_recusada:telefone_fora_do_cadastro"
}
check_p0_vaga() { # P0-4: a reserva comum consome a vaga e relê chave/piloto/destino no instante do POST
  base; resv "$C1" >/dev/null
  eq "P0-4 motor com vaga viva ⇒ reservado na reserva comum" "$(motor_final "$C1")" "reservado"
  eq "P0-4b a vaga fica CONSUMIDA pelo send" \
     "$(q "SELECT (l.send_id = s.id)::text FROM public.whatsapp_disparo_rota_log l JOIN public.whatsapp_template_sends s ON s.dedupe_key = l.dedupe_key")" "true"
  q "UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = true" >/dev/null
  eq "P0-4c vaga já consumida não autoriza o retry (claim desfeito)" "$(motor_final "$C1")/$(q "SELECT status FROM public.whatsapp_template_sends")" "vaga_recusada:vaga_ja_consumida/failed"
  base; resv "$C1" >/dev/null; q "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = false" >/dev/null
  eq "P0-4d chave desligada ENTRE a vaga e o POST ⇒ recusa, nenhum send" "$(motor_final "$C1")/$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "vaga_recusada:chave_desligada/0"
  base; resv "$C1" >/dev/null; q "UPDATE public.whatsapp_disparo_rota_config SET piloto_clientes = ARRAY['$C2']::uuid[]" >/dev/null
  eq "P0-4e cliente retirado do piloto entre a vaga e o POST ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:fora_do_piloto"
  base; resv "$C1" >/dev/null; q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
  eq "P0-4f opt-out entre a vaga e o POST ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:opt_out"
  base; resv "$C1" >/dev/null
  eq "P0-4g conversa de OUTRA chave que a da vaga ⇒ conversa_divergente" "$(tpl "$(dk "$C1")" "$K2" "+55$K1" proposta NULL)" "vaga_recusada:conversa_divergente"
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3798887777', '$C1', 'opt_in')" >/dev/null
  aceite "$C1" 3798887777
  eq "P0-4p conversa e to de OUTRO telefone do MESMO cliente (com consentimento) ⇒ conversa_divergente (a vaga é de um telefone)" \
     "$(tpl "$(dk "$C1")" 3798887777 "+553798887777" proposta NULL)" "vaga_recusada:conversa_divergente"
  eq "P0-4h destino (to) diferente de +55+chave da vaga ⇒ destino_divergente" "$(tpl "$(dk "$C1")" "$K1" "$K1" proposta NULL)" "vaga_recusada:destino_divergente"
  base
  eq "P0-4i proposta automática SEM vaga ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:vaga_ausente"
  eq "P0-4j 1-toque (autor humano) segue sem vaga" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  eq "P0-4k aviso de pedido (PR-5, service_role, sem vaga) segue" "$(tpl "$(stp 101)" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  eq "P0-4l template de PROPOSTA com origem declarada 'status_pedido' ⇒ recusa (não dispensa vaga/tier)" "$(tpl "status:$C2:2" "$K2" "+55$K2" status_pedido NULL)" "vaga_recusada:origem_incompativel"
  base; resv "$C1" >/dev/null
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3198887777', '$C1', 'opt_out')" >/dev/null
  eq "P0-4m PARAR por OUTRO telefone do cliente entre a vaga e o POST ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:opt_out_cliente"
}
check_consentimento_reserva() { # r6: a reserva final consulta a TABELA ÚNICA para TODA proposta (motor e 1-toque)
  base; q "SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE phone_key = '$K1'" >/dev/null
  eq "K1 1-toque SEM consentimento OFERTAS ⇒ recusa, nenhum send" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")/$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "vaga_recusada:sem_consentimento_ofertas/0"
  base; resv "$C1" >/dev/null; parar "$K1" wamid.k2
  eq "K2 [decisão B: o gate de prontidão vê o fato sem a linha em opt_out] PARAR (revogação na tabela) entre a vaga e o POST ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:linha_incoerente"
  base; parar "$K1" wamid.k3
  eq "K3 [decisão B: o gate de prontidão vê o fato sem a linha em opt_out] 1-toque depois de um PARAR ⇒ recusa" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:linha_incoerente"
  base; q "UPDATE public.whatsapp_conversations SET customer_user_id = NULL WHERE phone_key = '$K1'" >/dev/null
  eq "K4 1-toque numa conversa SEM cliente ⇒ recusa (consentimento é por cliente)" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:conversa_sem_cliente"
  base
  eq "K5 1-toque com o to fora da chave da conversa ⇒ conversa_divergente" "$(tpl "$(dk "$C1")" "$K1" "+55$K2" proposta "$S")" "vaga_recusada:conversa_divergente"
  eq "K5b to com DDI estrangeiro numa proposta ⇒ destino_divergente" "$(tpl "$(dk "$C1")" "$K1" "+33987654321" proposta "$S")" "vaga_recusada:destino_divergente"
  base
  eq "K6 controle: 1-toque com consentimento vigente ⇒ reservado" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  base; q "SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE finalidade = 'ofertas'" >/dev/null
  eq "K7 aviso de pedido exige SÓ o consentimento 'status_pedido' (não o de OFERTAS)" "$(tpl "$(stp 109)" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
}
check_status_pedido() { # r6 P0-4: o aviso de pedido confere, NA RESERVA, o consentimento do cliente REAL do pedido
  base; local k; k=$(stp 201)
  q "SET session_replication_role = replica; DELETE FROM public.whatsapp_consentimentos WHERE finalidade = 'status_pedido'" >/dev/null
  eq "T1 consentimento 'status_pedido' trocado de telefone antes da reserva ⇒ recusa, nenhum send" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)/$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "vaga_recusada:sem_consentimento_status/0"
  base
  eq "T2 pedido de OUTRO cliente para o telefone consentido por C2 ⇒ recusa" \
     "$(tpl "$(stp 202 "$C1")" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:sem_consentimento_status"
  base; stp 203 >/dev/null
  eq "T3 pedido que não existe ⇒ recusa" "$(tpl "status_pedido:oben:999:faturado" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:pedido_sem_cliente"
  eq "T4 dedupe fora do formato do PR-5 ⇒ recusa" "$(tpl "status:$C2:1" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:pedido_ilegivel"
  eq "T5 template de STATUS com origem 'manual' ⇒ origem_incompativel (não pula o consentimento)" \
     "$(tpl "$(stp 205)" "$K2" "+55$K2" manual NULL colacor_status_pedido)" "vaga_recusada:origem_incompativel"
  base; k=$(stp 206); parar "$K2" wamid.t6
  q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id) VALUES ('status_pedido', '$K2', now(), 'inbound_parar', 'wamid.t6')" >/dev/null
  eq "T6 [decisão B: o gate de prontidão vê o fato sem a linha em opt_out] PARAR (revogação de status_pedido) depois do consentimento ⇒ recusa" "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:linha_incoerente"
  base; stp 207 >/dev/null
  eq "T7 outro sufixo de estado no MESMO pedido (faturado_de_novo) ⇒ pedido_ilegivel, não 2º POST (r7 P0-3)" \
     "$(tpl "status_pedido:oben:207:faturado_de_novo" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:pedido_ilegivel"
  base; k=$(stp 208); q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id) VALUES ('$C1', 'cancelado', 'oben', 208)" >/dev/null
  eq "T8 gêmeo VIVO do pedido com OUTRO cliente (cancelado) ⇒ pedido_sem_cliente (unicidade antes do filtro, r7 P0-3)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:pedido_sem_cliente"
  base; k=$(stp 209); q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido) VALUES ('$C2', 'cancelado', 'oben', 209, 'PV209')" >/dev/null
  eq "T9 gêmeo vivo do MESMO cliente que não está faturado ⇒ pedido_sem_cliente (faturado unânime, r7 P0-3)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:pedido_sem_cliente"
  q "UPDATE public.sales_orders SET deleted_at = now() WHERE status = 'cancelado'" >/dev/null
  eq "T9b controle: o gêmeo EXCLUÍDO não conta ⇒ reservado" "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  base; stp 210 >/dev/null; k=$(stp 211)
  eq "T10 corpo com o número de OUTRO pedido do cliente (PV210) na chave do 211 ⇒ recusa (r8 P1-2)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido "jsonb_build_array('Fulano', 'PV210', 'foi faturado')")" "vaga_recusada:pedido_sem_cliente"
  eq "T10b texto do estado que não é o canônico ⇒ recusa (r8 P1-2)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido "jsonb_build_array('Fulano', 'PV211', 'foi entregue')")" "vaga_recusada:pedido_sem_cliente"
  eq "T10c controle: o número DESTE pedido e o texto canônico ⇒ reservado" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido "jsonb_build_array('Fulano', 'PV211', 'foi faturado')")" "reservado"
  base; k=$(stp 212); q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K2'" >/dev/null
  eq "T11 PARAR confirmado antes da reserva (linha em opt_out) ⇒ recusa mesmo com aceite (r8 P0-5)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "vaga_recusada:opt_out"
  base; k=$(stp 213)
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('status_pedido', '$K2', NULL)" \
       -c "UPDATE public.sales_orders SET status = 'cancelado' WHERE omie_pedido_id = 213" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "T12 pedido cancelado enquanto a reserva espera a trava ⇒ RELIDO depois dela, recusa (r9 P1-3)" "$rb" "vaga_recusada:pedido_sem_cliente"
  base; k=$(stp 214)
  q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido) VALUES ('$C2', 'faturado', 'oben', 214, ' PV214 ')" >/dev/null
  eq "T13 gêmeos PV214 e ' PV214 ' são o MESMO número normalizado ⇒ reservado (r9 P2-1)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  base; k=$(stp 216)
  q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido) VALUES ('$C2', 'faturado', 'oben', 216, NULL)" >/dev/null
  eq "T14 gêmeo SEM número comercial não recusa — o PR-5 usa o não nulo (r11 P1-6)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  base; k=$(stp 217)
  q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido) VALUES ('$C2', 'faturado', 'oben', 217, '   ')" >/dev/null
  eq "T14b gêmeo com número EM BRANCO é ausente (decisao.ts) ⇒ reservado (r12 P1-6)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  base; k=$(stp 218)
  q "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido) VALUES ('$C2', 'faturado', 'oben', 218, E'\\uFEFFPV218\\uFEFF')" >/dev/null
  eq "T15 gêmeo com U+FEFF em volta (o \\s do JS limpa; o do Postgres não) ⇒ o MESMO número ⇒ reservado (r13 P1-4)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
}
check_proposta_cliente() { # r6 P0-1: a proposta de A nunca sai no fio de B; outra data não compra 2º POST com o 1º incerto
  base
  eq "U1 1-toque com a dedupe de C2 na conversa de C1 ⇒ cliente_divergente" "$(tpl "$(dk "$C2")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:cliente_divergente"
  base; q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K1', 'proposta:$C1:2026-01-01', 'queued')" >/dev/null
  eq "U2 proposta do cliente INCERTA em voo (outra data) ⇒ recusa" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:proposta_incerta_em_voo"
  q "UPDATE public.whatsapp_template_sends SET status = 'sent'" >/dev/null
  eq "U3 controle: a anterior foi ENTREGUE ⇒ a nova passa (a cadência é do motor/tela)" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  base
  eq "U4 data impossível na chave (2026-99-99) ⇒ prazo_divergente (r7 P1-6)" \
     "$(tpl "proposta:$C1:2026-99-99" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:prazo_divergente"
  eq "U5 data válida mas o corpo promete OUTRO prazo ⇒ prazo_divergente (r7 P1-6)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S" colacor_proposta_recompra "jsonb_build_array('Fulano', to_char(date '$D' + 1, 'DD/MM'), 'itens')")" "vaga_recusada:prazo_divergente"
  local ano; ano=$(q "SELECT (date '$D' + interval '1 year')::date::text")
  eq "U6 o mesmo dd/mm um ANO depois (rótulo idêntico) ⇒ prazo_divergente (janela de 60 dias, r7 P1-6)" \
     "$(tpl "proposta:$C1:$ano" "$K1" "+55$K1" proposta "$S" colacor_proposta_recompra "jsonb_build_array('Fulano', to_char(date '$D', 'DD/MM'), 'itens')")" "vaga_recusada:prazo_divergente"
  # 'amanhã (dd/mm)' só na véspera: a tela aberta desde ontem mandava "amanhã (hoje)" no próprio dia
  base; eq "AM1 'amanhã' com a entrega HOJE ⇒ prazo_divergente (nada reservado)" \
     "$(tpla "$(q "SELECT (date '$D' - 1)::text")")/$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "vaga_recusada:prazo_divergente/0"
  base; eq "AM2 'amanhã' com a entrega DEPOIS de amanhã ⇒ prazo_divergente" "$(tpla "$(q "SELECT (date '$D' + 1)::text")")" "vaga_recusada:prazo_divergente"
  base; eq "AM3 controle: 'amanhã' na véspera ⇒ reservado" "$(tpla "$D")" "reservado"
  base; eq "AM4 controle: 'dd/mm' com a entrega HOJE ⇒ reservado" "$(tplp "$(q "SELECT (date '$D' - 1)::text")")" "reservado"
  base; q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
  eq "U8 PARAR confirmado antes da reserva (linha em opt_out) ⇒ recusa mesmo com aceite vigente (r8 P0-5)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:opt_out"
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('37988887777', '$C1', 'opt_out')" >/dev/null
  eq "U9 PARAR do cliente por OUTRO telefone ⇒ a 1-toque recusa (opt_out_cliente, r8 P0-1)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:opt_out_cliente"
  base
  eq "U7 controle: rótulo 'dd/mm' (rota que não é amanhã do dia útil) casa a data ⇒ reservado" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S" colacor_proposta_recompra "jsonb_build_array('Fulano', to_char(date '$D', 'DD/MM'), 'itens')")" "reservado"
}
check_consentimento_corrida() { # r6: a reserva trava o telefone (travar) — um PARAR concorrente espera e a reserva vê o estado certo
  base
  ( P -q -c "BEGIN" -c "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id)
                         VALUES ('ofertas', '$K1', now(), 'inbound_parar', 'wamid.corrida')" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "K8 PARAR em voo (não commitado) quando a 1-toque reserva ⇒ ela espera a trava e recusa" "$rb" "vaga_recusada:sem_consentimento_ofertas"
  base
  ( P -q -c "BEGIN" -c "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id)
                         VALUES ('ofertas', '$K1', now(), 'inbound_parar', 'wamid.corrida2')" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(resv "$C1")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "K9 [decisão B: o gate de prontidão vê o fato sem a linha em opt_out] ... e o portão do motor também (destino VOLÁTIL relê depois da trava)" "$rb" "linha_incoerente"
}
check_p0_tier_comum() { # P0-5: motor e 1-toque disputam o MESMO tier
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  resv "$C1" >/dev/null
  eq "P0-5 vaga do motor em voo + 1-toque de OUTRO destinatário, tier 1 ⇒ cap_meta" "$(tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S")" "cap_meta"
  eq "P0-5b ... e o claim foi desfeito (nenhum send)" "$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "0"
  eq "P0-5k origem 'rota' com 3º template não chega ao tier: a lista fechada recusa antes (lote 12)" "$(tpl "rota:1" "$K2" "+55$K2" rota "$S" colacor_terceiro)" "vaga_recusada:origem_incompativel"
  eq "P0-5c o próprio motor consome a vaga (a vaga dele não conta contra ele)" "$(motor_final "$C1")" "reservado"
  eq "P0-5d transacional (status do pedido) não é barrado pelo tier" "$(tpl "$(stp 102)" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           UPDATE public.whatsapp_conversations SET phone_key = '37932220001' WHERE phone_key = '$K1';
           UPDATE public.profiles SET phone = '(37) 93222-0001' WHERE user_id = '$C1';
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55 37 3222-0001', 'status:fixo', 'sent');" >/dev/null
  aceite "$C1" 37932220001
  eq "P0-5j aviso ao FIXO não conta como o CELULAR (variante ≠ destinatário) ⇒ cap_meta" "$(resv "$C1" "ARRAY['37932220001','3732220001']")" "cap_meta"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S" >/dev/null
  eq "P0-5e 1-toque primeiro ⇒ o portão do motor vê o send e dá cap_meta" "$(resv "$C1")" "cap_meta"
  q "UPDATE public.whatsapp_template_sends SET status = 'sent'" >/dev/null
  eq "P0-5f duplicata da MESMA chave segue 'duplicata' (não cap_meta) — o auto-conserto do 1-toque depende disso" \
     "$(tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S")" "duplicata"
  base; q "INSERT INTO public.company_config VALUES ('whatsapp_template_teto_diario', '1')" >/dev/null
  tpl "$(stp 103)" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido >/dev/null
  eq "P0-5g teto diário do PR-1 continua valendo" "$(tpl "$(stp 104)" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "teto_excedido"
}
check_p0_corrida_comum() { # P0-5 sob concorrência: os DOIS caminhos reais
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', '$(dk "$C1")', ARRAY['$K1'])" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "P0-5h motor segura a última vaga do tier; o 1-toque concorrente espera e vê cap_meta" "$rb" "cap_meta"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_template_reservar('$(dk "$C2")', 'colacor_proposta_recompra', $(conv "$K2"), '+55$K2', $PRAZO, 'proposta', '$S')" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(resv "$C1")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "P0-5i 1-toque segura a última vaga; o portão do motor concorrente espera e vê cap_meta" "$rb" "cap_meta"
}
check_cadencia_retry() { # P1: cadência pelo instante efetivo da tentativa
  base; q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
           VALUES ('1', 'proposta:$C1:2026-11-20', 'queued', now() - interval '20 days', now() - interval '1 hour')" >/dev/null
  eq "E2g proposta criada há 20 dias e REENVIADA agora conta na cadência" "$(eleg "$C1" proposta_recente)" "t"
}

# ── 4ª rodada do Codex: o inbound no banco (whatsapp_inbound_registrar) ──────────────────────
# ib <wa_id> <from> <tipo> <corpo> <instante virtual s (manifestação em 10·s; ver t_ts)> [admitir] → resultado|opt_in_status|marketing
# (marketing = consentimento OFERTAS vigente do telefone na TABELA ÚNICA, qualquer cliente)
T0="2026-12-10 12:00:00+00"
ib() { q "SELECT r.resultado || '|' || r.opt_in_status || '|' || r.marketing FROM public.whatsapp_inbound_registrar(
            '$1', '$2', '$3', \$b\$$4\$b\$, NULL, public.t_ts($5), 'Fulano', ${6:-true}) r"; }
estado() { q "SELECT c.opt_in_status || '|' || (c.phone_key ~ '^[0-9]{10,11}\$' AND public.whatsapp_consentimento_vigente('+55' || c.phone_key, 'ofertas', NULL))
             FROM public.whatsapp_conversations c WHERE c.phone_key = '$1'"; }
revs() { q "SELECT count(*) || '|' || COALESCE(string_agg(DISTINCT finalidade, ',' ORDER BY finalidade), '-') FROM public.whatsapp_consentimento_revogacoes WHERE phone_key = '$1'"; }
base_ib() { base; q "TRUNCATE public.whatsapp_messages, public.whatsapp_conversations, public.whatsapp_consentimentos, public.whatsapp_consentimento_revogacoes CASCADE; UPDATE public.t_relogio SET v = -1000" >/dev/null; }
check_chave_telefone() { # a MESMA chave nos dois lados (inbound passa '+' || from; send-template, o telefone do cadastro)
  eq "W1 from BR com o 9 ⇒ chave nacional" "$(q "SELECT public.whatsapp_chave_telefone('+5537999990001')")" "37999990001"
  eq "W1b cadastro BR sem DDI ⇒ a mesma chave" "$(q "SELECT public.whatsapp_chave_telefone('(37) 99999-0001')")" "37999990001"
  eq "W1c from estrangeiro (FR) ⇒ chave própria com +" "$(q "SELECT public.whatsapp_chave_telefone('+33987654321')")" "+33987654321"
  eq "W1d cadastro com DDI estrangeiro explícito ⇒ a MESMA chave do inbound" "$(q "SELECT public.whatsapp_chave_telefone('+33 9 87 65 43 21')")" "+33987654321"
  eq "W1e 00 + DDI estrangeiro ⇒ a mesma chave" "$(q "SELECT public.whatsapp_chave_telefone('0033 987654321')")" "+33987654321"
  eq "W1f 0055 ⇒ chave nacional" "$(q "SELECT public.whatsapp_chave_telefone('0055 37 99999-0001')")" "37999990001"
  eq "W1g +55 com dígitos de menos ⇒ ilegível (NULL)" "$(q "SELECT COALESCE(public.whatsapp_chave_telefone('+55 37 9999'), 'NULO')")" "NULO"
  eq "W1h sem DDI (33) 98765-4321 é o brasileiro, não a França" "$(q "SELECT public.whatsapp_chave_telefone('(33) 98765-4321')")" "33987654321"
  eq "W1i TAB antes do +33 (\\s) segue estrangeiro" "$(q "SELECT public.whatsapp_chave_telefone(E'\\t+33 9 87 65 43 21\\n')")" "+33987654321"
  eq "W1j texto em volta (ramal) ⇒ NULL (o formato INTEIRO é validado)" "$(q "SELECT COALESCE(public.whatsapp_chave_telefone('(37) 9999-0001 ramal 2'), 'NULO')")" "NULO"
  eq "W1k +55 sem DDD ⇒ NULL (não vira DDD 99)" "$(q "SELECT COALESCE(public.whatsapp_chave_telefone('+55 99999-0001'), 'NULO')")" "NULO"
  eq "W1l a chave BR é a MESMA da tabela única (sem variante do 9)" \
     "$(q "SELECT count(*) FROM (VALUES ('(37) 99999-0001'), ('0055 37 99999-0001'), ('+5537999990001'), ('3799990001')) v(t)
           WHERE public.whatsapp_chave_telefone(v.t) IS DISTINCT FROM private.whatsapp_consentimento_chave(v.t)")" "0"
}
check_inbound() {
  base_ib
  eq "I1 1ª mensagem real cria a conversa e promove a opt_in (sem aceite de ofertas)" "$(ib w1 5537999990001 text 'oi, bom dia' 0)" "registrada|opt_in|false"
  eq "I1b ... na chave canônica, com o cliente do cadastro casado no banco" \
     "$(q "SELECT customer_user_id || '|' || phone_e164 FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "$C1|+5537999990001"
  eq "I2 'OFERTAS?' (pergunta) NÃO é aceite" "$(ib w2 5537999990001 text 'OFERTAS?' 10)" "registrada|opt_in|false"
  eq "I2b 'OFERTAS 👎' NÃO é aceite" "$(ib w3 5537999990001 text 'OFERTAS 👎' 20)" "registrada|opt_in|false"
  eq "I2c ' ofertas ' (espaço e caixa) É aceite" "$(ib w4 5537999990001 text ' ofertas ' 30)" "registrada|opt_in|true"
  eq "I3 reentrega da MESMA mensagem ⇒ duplicata, nada muda" "$(ib w4 5537999990001 text ' ofertas ' 30)/$(q "SELECT count(*) FROM public.whatsapp_messages")" "duplicata|opt_in|true/4"
  eq "I4 'Parar!' (pontuação) ⇒ opt_out e zera o aceite" "$(ib w5 5537999990001 text 'Parar!' 40)" "registrada|opt_out|false"
  eq "I4b OFERTAS em opt_out não vale (só VOLTAR sai)" "$(ib w6 5537999990001 text 'OFERTAS' 50)" "registrada|opt_out|false"
  eq "I4c 'VOLTAR?' (pergunta) não sai do opt_out" "$(ib w7 5537999990001 text 'VOLTAR?' 55)" "registrada|opt_out|false"
  eq "I4d VOLTAR sai do opt_out e NÃO revive marketing" "$(ib w8 5537999990001 text 'voltar' 60)" "registrada|opt_in|false"
  # P0-2 r4: OFERTAS 09h00, PARAR 09h01, VOLTAR 09h02, entregues PARAR → VOLTAR → OFERTAS
  base_ib
  ib x2 5537999990002 text 'PARAR' 60 >/dev/null; ib x3 5537999990002 text 'VOLTAR' 120 >/dev/null
  eq "I5 OFERTAS ANTIGO entregue por último (depois de PARAR e VOLTAR) não ressuscita o marketing" \
     "$(ib x1 5537999990002 text 'OFERTAS' 0)" "registrada|opt_in|false"
  eq "I5b ... um OFERTAS NOVO vale" "$(ib x4 5537999990002 text 'OFERTAS' 180)" "registrada|opt_in|true"
  base_ib
  ib y1 5537999990003 text 'PARAR' 300 >/dev/null
  eq "I6 VOLTAR mais velho que o PARAR, entregue depois ⇒ segue opt_out" "$(ib y0 5537999990003 text 'VOLTAR' 100)" "registrada|opt_out|false"
  eq "I6b PARAR antigo entregue depois de um VOLTAR ⇒ PARAR SEMPRE vale" \
     "$(ib y2 5537999990003 text 'VOLTAR' 400 >/dev/null; ib y3 5537999990003 text 'sair' 200)" "registrada|opt_out|false"
  # P0-4 r4: o VOLTAR de um número não mexe no opt_out de outro (fixo = variante sem o 9 do celular)
  base_ib
  ib f1 553732220001 text 'PARAR' 0 >/dev/null; ib c1 5537932220001 text 'PARAR' 10 >/dev/null
  ib c2 5537932220001 text 'VOLTAR' 20 >/dev/null
  eq "I7 VOLTAR do celular ⇒ o FIXO segue opt_out" "$(estado 3732220001)/$(estado 37932220001)" "opt_out|false/opt_in|false"
  # P0-5 r4: estrangeiro com chave própria — e a send-template acha a MESMA conversa
  base_ib
  eq "I8 PARAR de número francês grava na chave +33…" "$(ib fr1 33987654321 text 'STOP' 0)/$(estado +33987654321)" "registrada|opt_out|false/opt_out|false"
  eq "I8b ... sem casar cadastro BR (cliente nulo)" "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_conversations WHERE phone_key = '+33987654321'")" "NULO"
  eq "I8c a chave que a send-template calcula para '+33 9 87 65 43 21' é a dessa conversa" \
     "$(q "SELECT count(*) FROM public.whatsapp_conversations WHERE phone_key = public.whatsapp_chave_telefone('+33 9 87 65 43 21')")" "1"
  base_ib
  eq "I9 evento 'system' (reação) não promove unknown" "$(ib s1 5537999990001 system '' 0)" "registrada|unknown|false"
  eq "I9b mensagem sem wa_timestamp não vira aceite" \
     "$(q "SELECT r.marketing::text FROM public.whatsapp_inbound_registrar('s2', '5537999990001', 'text', 'OFERTAS', NULL, NULL, NULL, true) r")" "false"
  tem "I10 from ilegível ⇒ 22023 (nada gravado)" "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_registrar('z', 'abc', 'text', 'oi', NULL, now(), NULL, true)\$q\$)")" "22023"
  # o PARAR vira FATO durável na tabela de revogações (as 2 finalidades), com o wa_message_id; reentrega não duplica
  base_ib
  ib p1 5537999990001 text 'OFERTAS' 0 >/dev/null
  eq "I11 PARAR revoga ofertas E status_pedido, com o id da mensagem" "$(ib p2 5537999990001 text 'PARAR' 10)/$(revs 37999990001)" "registrada|opt_out|false/2|ofertas,status_pedido"
  eq "I11b ... carimbando o wa_message_id" "$(q "SELECT count(*) FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id = 'p2' AND origem = 'inbound_parar'")" "2"
  eq "I11c reentrega do PARAR ⇒ duplicata, sem revogação nova" "$(ib p2 5537999990001 text 'PARAR' 10)/$(revs 37999990001)" "duplicata|opt_out|false/2|ofertas,status_pedido"
  base_ib
  eq "I11d PARAR na LEGENDA de uma imagem revoga" "$(ib m1 5537999990001 image 'parar' 0)/$(revs 37999990001)" "registrada|opt_out|false/2|ofertas,status_pedido"
  base_ib
  eq "I11e OFERTAS cria o aceite 'inbound_palavra' na tabela única, com a evidência da mensagem" \
     "$(ib o1 5537999990001 text 'OFERTAS' 0 >/dev/null; q "SELECT origem || '|' || wa_message_id || '|' || telefone FROM public.whatsapp_consentimentos WHERE phone_key = '37999990001'")" "inbound_palavra|o1|+5537999990001"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id = '$C1'" >/dev/null
  eq "I11f OFERTAS de número do cadastro (dono único) grava o cliente no aceite — vale para a proposta dele" \
     "$(ib o2 5537999990001 text 'OFERTAS' 0 >/dev/null; q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37999990001'")" "$C1"
  base_ib
  eq "I11g OFERTAS de número ESTRANGEIRO não vira consentimento (conversa sim)" \
     "$(ib o3 33987654321 text 'OFERTAS' 0)/$(q "SELECT count(*) FROM public.whatsapp_consentimentos")" "registrada|opt_in|false/0"
  tem "I12 anon não executa o registro do inbound" "$(comorole anon "SELECT * FROM public.whatsapp_inbound_registrar('a','5537999990001','text','oi',NULL,now(),NULL, true)")" "42501"
  tem "I12b authenticated (staff) não executa o registro do inbound" "$(como "$S" "SELECT * FROM public.whatsapp_inbound_registrar('a','5537999990001','text','oi',NULL,now(),NULL, true)")" "42501"
  eq  "I12c service_role (a edge) executa" "$(comorole service_role "SELECT * FROM public.whatsapp_inbound_registrar('a','5537999990009','text','oi',NULL,now(),NULL, true)")" "OK"
}
check_inbound_corrida() { # P0-1 r4: OFERTAS e PARAR concorrentes na criação da 1ª conversa — o PARAR não se perde
  base_ib
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_inbound_registrar('k1', '5537999990005', 'text', 'OFERTAS', NULL, timestamptz '$T0', NULL, true)" \
       -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_registrar('k2', '5537999990005', 'text', 'PARAR', NULL, timestamptz '$T0' + interval '5 seconds', NULL, true)\$q\$)")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "I13 1ª conversa disputada: o PARAR concorrente registra (não sai pela chave única) e vence" \
     "$rb/$(estado 37999990005)/$(q "SELECT count(*) FROM public.whatsapp_messages")" "OK/opt_out|false/2"
}
check_inbound_r7() { # Codex r6: PARAR com o cliente da conversa, ordem real dos fatos, titular por qualquer vínculo, PARAR reentregue
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3798887777', '$C1', 'opt_in')" >/dev/null
  aceite "$C1" "$K1" "timestamptz '$T0' - interval '1 day'"
  eq "V1 PARAR pelo telefone ANTIGO (ligado ao cliente só pela conversa) revoga o OFERTAS do telefone novo (P0-2)" \
     "$(ib v1 553798887777 text 'PARAR' 0 >/dev/null; vig "$K1" "'$C1'")" "false"
  base_ib; ib a1 5537999990001 text 'PARAR' 0 >/dev/null; ib a3 5537999990001 text 'VOLTAR' 120 >/dev/null
  eq "V2 PARAR 0s · OFERTAS 60s · VOLTAR 120s entregues PARAR→VOLTAR→OFERTAS ⇒ o OFERTAS não vale (P0-3)" \
     "$(ib a2 5537999990001 text 'OFERTAS' 60)" "registrada|opt_in|false"
  base_ib; ib b0 5537999990001 text 'oi' 0 >/dev/null; ib b2 5537999990001 text 'OFERTAS' 60 >/dev/null
  eq "V3 PARAR ATRASADO (30s, depois do OFERTAS de 60s, sem VOLTAR entre) revoga o aceite (P0-3)" \
     "$(ib b1 5537999990001 text 'PARAR' 30)" "registrada|opt_out|false"
  base_ib; ib c0 5537999990001 text 'oi' 0 >/dev/null; ib c1 5537999990001 text 'VOLTAR' 45 >/dev/null
  ib c2 5537999990001 text 'OFERTAS' 60 >/dev/null
  eq "V4 [decisão B, perda P4: o fato vale da DECISÃO — o aceite posterior cai] controle: com VOLTAR entre o PARAR atrasado e o OFERTAS, o aceite fica (o fato vale até 30s)" \
     "$(ib c3 5537999990001 text 'PARAR' 30)" "registrada|opt_out|false"
  base_ib; ib d1 5537999990001 image '' 0 >/dev/null
  eq "V5 PARAR reentregue (a 1ª gravação perdeu a legenda) ⇒ completa a revogação (P0-6)" \
     "$(ib d1 5537999990001 image 'PARAR' 0)/$(revs 37999990001)" "duplicata|opt_out|false/2|ofertas,status_pedido"
  eq "V5b ... e reentregar de novo não duplica nada" "$(ib d1 5537999990001 image 'PARAR' 0)/$(revs 37999990001)" "duplicata|opt_out|false/2|ofertas,status_pedido"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id = '$C1';
              INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', '(37) 99999-0001')" >/dev/null
  eq "V6 OFERTAS de telefone que é cadastro de C1 e contato comprador de C2 ⇒ aceite SEM cliente (P0-5)" \
     "$(ib e1 5537999990001 text 'OFERTAS' 0 >/dev/null; q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37999990001'")" "NULO"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', '(37) 9999-0001')" >/dev/null
  eq "V7 contato comprador de OUTRO cliente no telefone ⇒ telefone_compartilhado (P0-5)" "$(resv "$C1")" "telefone_compartilhado"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'(37) 99999-0001\\t')" >/dev/null
  eq "V7b o mesmo contato alheio com TAB no fim (o helper do contrato não o vê) ⇒ telefone_compartilhado (r11 P0-4)" "$(resv "$C1")" "telefone_compartilhado"
}
check_inbound_r8() { # Codex r7: a LINHA (par de variantes com/sem o 9) no inbound; instante ampliado só de ofertas; remetente íntegro
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('37998887777', '$C1', 'opt_in')" >/dev/null
  aceite "$C1" "$K1" "timestamptz '$T0' - interval '1 day'"
  eq "X1 PARAR pela variante CURTA do telefone antigo (ligado ao cliente pela conversa LONGA) revoga o OFERTAS do novo (r7 P0-1)" \
     "$(ib x1 553798887777 text 'PARAR' 0 >/dev/null; vig "$K1" "'$C1'")" "false"
  eq "X1b ... e a conversa longa (do cliente) também fica em opt_out" "$(estado 37998887777)" "opt_out|false"
  base_ib; ib y2 5537999990001 text 'OFERTAS' 60 >/dev/null; ib y1 553799990001 text 'PARAR' 0 >/dev/null
  ib y3 553799990001 text 'VOLTAR' 120 >/dev/null
  eq "X2 PARAR curto 0s · OFERTAS longo 60s · VOLTAR curto 120s, entregues OFERTAS→PARAR→VOLTAR ⇒ sem marketing (r7 P0-2)" \
     "$(vig 37999990001)" "false"
  base_ib; ib w1 553799990001 text 'PARAR' 0 >/dev/null; ib w2 553799990001 text 'VOLTAR' 30 >/dev/null
  eq "X3 controle: PARAR curto 0s · VOLTAR curto 30s · OFERTAS longo 60s ⇒ o aceite vale (o VOLTAR da outra variante conta)" \
     "$(ib w3 5537999990001 text 'OFERTAS' 60)" "registrada|opt_in|true"
  base_ib
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_inbound_registrar('z1', '553799990001', 'text', 'PARAR', NULL, timestamptz '$T0', NULL, true)" \
       -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  ib z2 5537999990001 text 'OFERTAS' 60 >/dev/null
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "X4 PARAR curto em voo quando o OFERTAS longo chega ⇒ o OFERTAS espera a LINHA e não vale (r7 P0-2)" "$(vig 37999990001)" "false"
  base_ib; ib s2 5537999990001 text 'OFERTAS' 120 >/dev/null
  q "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
     VALUES ('$C1', 'status_pedido', '+5537999990001', 'ficha assinada pelo cliente', timestamptz '$T0' + interval '60 seconds', '$S', 'staff')" >/dev/null
  ib s1 5537999990001 text 'PARAR' 0 >/dev/null
  eq "X5 [decisão B, perda P4: evento_em = decisão nas DUAS finalidades] PARAR atrasado (0s) revoga o OFERTAS de 120s, mas NÃO o aceite comprovado de status de 60s (r7 P1-5)" \
     "$(vig 37999990001)/$(q "SELECT public.whatsapp_consentimento_vigente('+5537999990001', 'status_pedido', '$C1')::text")" "false/false"
  base_ib
  eq "X6 remetente com ramal colado ('553799990001x9') ⇒ 22023, não vira outra chave (r7 P1-7)" \
     "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_registrar('r1', '553799990001x9', 'text', 'PARAR', NULL, now(), NULL, true)\$q\$)" | cut -d: -f1)" "22023"
  eq "X6b controle: o mesmo remetente íntegro (com '+') registra" \
     "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_registrar('r2', '+553799990001', 'text', 'oi', NULL, now(), NULL, true)\$q\$)")" "OK"
}
check_inbound_r9() { # Codex r8: coluna para o cliente descoberto, titular exato, VOLTAR pela variante sem conversa, try-lock da linha
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('37998887777', '$C1', 'opt_in');
              UPDATE public.profiles SET phone = '(37) 9888-7777' WHERE user_id = '$C2'" >/dev/null
  aceite "$C1" "$K1" "timestamptz '$T0' - interval '1 day'"
  eq "X10 PARAR curto: o cadastro (C2) o trigger já alcança — a coluna vai para C1, só ligado pela conversa longa (r8 P0-1)" \
     "$(ib xa 553798887777 text 'PARAR' 0 >/dev/null; vig "$K1" "'$C1'")" "false"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 6888-7777' WHERE user_id = '$C1'" >/dev/null
  eq "X7 OFERTAS do CELULAR (37) 96888-7777 com só o FIXO (37) 6888-7777 no cadastro ⇒ aceite SEM cliente (r8 P0-2)" \
     "$(ib xb 5537968887777 text 'OFERTAS' 0 >/dev/null; q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37968887777'")" "NULO"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 96888-7777' WHERE user_id = '$C1'" >/dev/null
  eq "X7b controle: o celular EXATO no cadastro ⇒ o aceite é do cliente" \
     "$(ib xc 5537968887777 text 'OFERTAS' 0 >/dev/null; q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37968887777'")" "$C1"
  base_ib; ib xd 553799990001 text 'PARAR' 0 >/dev/null
  eq "X8 VOLTAR pela variante LONGA ainda sem conversa desbloqueia a LINHA (a curta também) (r8 P1-3)" \
     "$(ib xe 5537999990001 text 'VOLTAR' 30 >/dev/null; estado 3799990001)" "opt_in|false"
  base_ib; ib xf 553799990001 text 'PARAR' 0 >/dev/null
  eq "X8b mensagem comum pela variante sem conversa NÃO promove a opt_in (a linha está em opt_out)" \
     "$(ib xg 5537999990001 text 'oi' 30)" "registrada|opt_out|false"
  base_ib
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '37999990001', NULL)" -c "SELECT pg_sleep(1.2)" \
       -c "SELECT private.whatsapp_consentimento_travar('ofertas', '3799990001', NULL)" \
       -c "INSERT INTO public.company_config VALUES ('marca_atendimento', '1')" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(ib xh 553799990001 text 'PARAR' 0 2>&1) || true  # o 40P01 é o vermelho, não aborto (set -e)
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "X9 PARAR curto × parada do atendimento pela LONGA (chaves opostas) ⇒ sem deadlock, os dois gravam (r8 P1-1)" \
     "$rb/$(q "SELECT count(*) FROM public.company_config WHERE key = 'marca_atendimento'")" "registrada|opt_out|false/1"
}
check_inbound_r10() { # Codex r9: titular lido sob a trava do telefone e relido após a do cliente; PARAR reentregue não desfaz VOLTAR
  base_ib; ib p1 5537999990001 text 'PARAR' 0 >/dev/null; ib p2 5537999990001 text 'VOLTAR' 30 >/dev/null
  eq "X11 PARAR reentregue depois do VOLTAR (fatos já gravados) ⇒ duplicata, a linha SEGUE em opt_in (r9 P1-2)" \
     "$(ib p1 5537999990001 text 'PARAR' 0)" "duplicata|opt_in|false"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 97777-6666' WHERE user_id = '$C1'" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '37977776666', NULL)" \
       -c "UPDATE public.profiles SET phone = '(37) 3222-0001' WHERE user_id = '$C1'" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo1', '5537977776666', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "X12 atendimento tira o telefone do cliente (trava do TELEFONE) enquanto o OFERTAS chega ⇒ aceite SEM titular (r9 P0-1)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977776666'")" "NULO"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 97777-5555' WHERE user_id = '$C1'" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', NULL, '$C1')" \
       -c "UPDATE public.profiles SET phone = '(37) 3222-0001' WHERE user_id = '$C1'" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo2', '5537977775555', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "X13 o vínculo some enquanto o OFERTAS espera a trava do CLIENTE ⇒ relido, aceite SEM titular (r9 P0-1)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977775555'")" "NULO"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 97777-5555' WHERE user_id = '$C1'" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo3', '5537977775555', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  eq "X13b controle: sem corrida, o titular exato fica" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977775555'")" "$C1"
}
check_inbound_r11() { # Codex r10: VOLTAR não reabre cliente descoberto (decisão B); contato com tab no fim
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status)
              VALUES ('3798887777', '$C1', 'opt_in'), ('37998887777', '$C2', 'opt_in')" >/dev/null
  aceite "$C1" "$K1" "timestamptz '$T0' - interval '1 day'"; aceite "$C2" "$K2" "timestamptz '$T0' - interval '1 day'"
  ib xh 553798887777 text 'PARAR' 0 >/dev/null; ib xi 553798887777 text 'VOLTAR' 30 >/dev/null
  eq "X14 2 clientes descobertos na linha: o VOLTAR NÃO reabre o fio do que o PARAR não cobriu (r10 P0-1, opção B)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37998887777'")" "opt_out"
  eq "X14b controle: o fio do cliente coberto (o da coluna) reabre" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '3798887777'")" "opt_in"
  ib xk 5537998887777 text 'VOLTAR' 60 >/dev/null
  eq "X14c nem o VOLTAR pelo PRÓPRIO fio do descoberto o reabre — só o atendimento (r10 P0-1)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37998887777'")" "opt_out"
  base_ib; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'(37) 9888-7777\\t')" >/dev/null
  aceite "$C2" "$K2" "timestamptz '$T0' - interval '1 day'"
  eq "X15 PARAR do comprador gravado com TAB no fim (o helper do contrato não o vê) revoga o aceite do cliente (r10 P1-5)" \
     "$(ib xj 553798887777 text 'PARAR' 0 >/dev/null; vig "$K2" "'$C2'")" "false"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 97777-4444' WHERE user_id = '$C1';
              INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'(37) 97777-4444\\t')" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo4', '5537977774444', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  eq "X16 o mesmo celular também no contato (com TAB) de OUTRO cliente ⇒ ambíguo, aceite SEM titular (r10 P1-5)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977774444'")" "NULO"
}
check_inbound_r12() { # Codex r11: veto do descoberto sem depender de aceite; descoberto SEM conversa primeiro; contato só veta
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status)
              VALUES ('3798887777', '$C1', 'opt_in'), ('37998887777', '$C2', 'opt_in')" >/dev/null
  aceite "$C1" "$K1" "timestamptz '$T0' - interval '1 day'"
  ib xl 553798887777 text 'PARAR' 0 >/dev/null; ib xm 553798887777 text 'VOLTAR' 30 >/dev/null
  eq "X14d o descoberto SEM aceite agora também segue vetado — um OFERTAS antigo entregue depois não acha o veto aberto (r11 P0-1)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37998887777'")" "opt_out"
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3798887777', '$C1', 'opt_in');
              INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'(37) 9888-7777\\t')" >/dev/null
  aceite "$C2" "$K2" "timestamptz '$T0' - interval '1 day'"
  eq "X15b conversa só de C1 + contato (TAB) de C2: a coluna vai para C2, que não tem conversa para o veto (r11 P0-3)" \
     "$(ib xn 553798887777 text 'PARAR' 0 >/dev/null; vig "$K2" "'$C2'")" "false"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 3222-0001' WHERE user_id = '$C1';
              INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', E'(37) 97777-3333\\t')" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo5', '5537977773333', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  eq "X17 só o contato com TAB (o contrato não o vê) NÃO cria titular — aceite SEM cliente (r11 P1-5)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977773333'")" "NULO"
}
check_inbound_r13() { # Codex r12: cadastro com TAB na coluna e na ambiguidade; prova positiva pela chave do contrato
  base_ib; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3798887777', '$C1', 'opt_in')" >/dev/null
  aceite "$C2" "$K2" "timestamptz '$T0' - interval '1 day'"
  q "UPDATE public.profiles SET phone = E'(37) 9888-7777\\t' WHERE user_id = '$C2'" >/dev/null
  eq "X15c PARAR pelo CADASTRO de C2 com TAB (sem conversa) revoga o aceite de C2 (r12 P0-2)" \
     "$(ib xp 553798887777 text 'PARAR' 0 >/dev/null; vig "$K2" "'$C2'")" "false"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 97777-2222' WHERE user_id = '$C1';
              UPDATE public.profiles SET phone = E'(37) 97777-2222\\t' WHERE user_id = '$C2'" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo6', '5537977772222', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  eq "X16b dois CADASTROS no celular (um com TAB) ⇒ ambíguo, aceite SEM titular (r12 P0-3)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977772222'")" "NULO"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 6888-7777' WHERE user_id = '$C1';
              INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', E'(37) 96888-7777\\t')" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo7', '5537968887777', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  eq "X7c fixo no cadastro + celular só no contato com TAB: o contato não é a prova POSITIVA ⇒ aceite SEM titular (r12 P1-5)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37968887777'")" "NULO"
  base
  ( P -q -c "SET deadlock_timeout = '10ms'" -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '3799990009', '$C1')" \
       -c "SELECT pg_sleep(1.2)" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '$K1', NULL)" \
       -c "INSERT INTO public.company_config VALUES ('marca_atendimento', '1')" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  resv "$C1" >/dev/null 2>&1 || true
  wait "$pa" || true
  eq "Y5 reserva INICIAL do motor (destino) não espera o cliente segurando o telefone: o atendimento termina (r12 P1-4)" \
     "$(q "SELECT count(*) FROM public.company_config WHERE key = 'marca_atendimento'")" "1"
}
check_r15() { # Codex r14: DDI sem + com TAB; horário futuro; VÓLTAR; cadência/teto relidos no motor
  base_ib; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'55 (37) 9888-7777\\t')" >/dev/null
  aceite "$C2" "$K2" "timestamptz '$T0' - interval '1 day'"
  eq "X15e comprador '55 (37) 9888-7777<TAB>' (DDI sem +): o PARAR revoga o aceite do cliente (r14 P0-1)" \
     "$(ib xq 553798887777 text 'PARAR' 0 >/dev/null; vig "$K2" "'$C2'")" "false"
  base_ib; q "UPDATE public.profiles SET phone = '(37) 97777-1111' WHERE user_id = '$C1';
              INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'55 (37) 97777-1111\\t')" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xo8', '5537977771111', 'text', 'OFERTAS', NULL, now(), NULL, true)" >/dev/null
  eq "X16c contato alheio '55 … <TAB>' no celular ⇒ ambíguo, aceite SEM titular (r14 P0-1)" \
     "$(q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_consentimentos WHERE phone_key = '37977771111'")" "NULO"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', E'55 (37) 99999-0001\\t')" >/dev/null
  eq "V7c contato alheio '55 … <TAB>' no destino ⇒ telefone_compartilhado (r14 P0-1)" "$(resv "$C1")" "telefone_compartilhado"
  base_ib; ib xr 5537999990001 text 'PARAR' 0 >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xs', '5537999990001', 'text', 'VOLTAR', NULL, now() + interval '1 hour', NULL, true)" >/dev/null
  eq "X18 VOLTAR com horário do provedor 1h no FUTURO não reabre (r14 P0-2)" "$(estado 37999990001)" "opt_out|false"
  base_ib
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('xt', '5537999990002', 'text', 'OFERTAS', NULL, now() + interval '1 hour', NULL, true)" >/dev/null 2>&1 || true
  eq "X18b OFERTAS com horário no FUTURO não vira aceite (r14 P0-2)" \
     "$(q "SELECT count(*) FROM public.whatsapp_consentimentos WHERE phone_key = '37999990002'")" "0"
  base_ib; ib xu 5537999990003 text 'PARAR' 0 >/dev/null; ib xv 5537999990003 text 'VÓLTAR' 30 >/dev/null
  ib xw 5537999990003 text 'OFERTAS' 40 >/dev/null
  eq "X19 PARAR → VÓLTAR (acento) → OFERTAS: o VOLTAR conta na prova temporal ⇒ aceite (r14 P2-5)" \
     "$(q "SELECT count(*) FROM public.whatsapp_consentimentos WHERE phone_key = '37999990003' AND revogado_em IS NULL")" "1"
  base; resv "$C1" >/dev/null
  q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K1', 'proposta:$C1:2026-01-01', 'sent')" >/dev/null
  eq "U12 proposta manual ENVIADA entre a vaga e o POST do motor ⇒ cadência relida, recusa (r14 P1-3)" "$(motor_final "$C1")" "vaga_recusada:cadencia_proposta"
  base; resv "$C1" >/dev/null; q "UPDATE public.whatsapp_disparo_rota_config SET max_envios_dia = 0" >/dev/null
  eq "U13 teto do dia zerado entre a vaga e o POST ⇒ cap_dia (r14 P1-4)" "$(motor_final "$C1")" "vaga_recusada:cap_dia"
  base
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '$(kd "$C1")', NULL)" \
       -c "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = false" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(resv "$C1" 2>&1) || true
  wait "$pa" || true
  eq "Y6 reserva INICIAL relê a configuração depois de esperar as travas do destino ⇒ chave_desligada (r14 P1-4)" "$rb" "chave_desligada"
}
check_reserva_r11() { # Codex r10: conversa relida após as travas; motor relê chave/janela depois da espera
  base
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '$K1', NULL)" \
       -c "UPDATE public.whatsapp_conversations SET customer_user_id = '$C2' WHERE phone_key = '$K1'" -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  ate_travado
  local rb; rb=$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "U10 a conversa troca de titular enquanto a proposta espera a trava ⇒ relida, conversa_divergente (r10 P1-7)" "$rb" "vaga_recusada:conversa_divergente"
  base; resv "$C1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '$(kd "$C1")', NULL)" \
       -c "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = false" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(motor_final "$C1")
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "U11 founder desliga o motor enquanto a vaga espera a trava ⇒ lido DEPOIS dela, chave_desligada (r10 P1-8)" "$rb" "vaga_recusada:chave_desligada"
}
check_deadlock_reserva() { # Codex r7 P1-4: troca de telefone do atendimento (tel(Y) → cli(C) → tel(X)) × reserva (tel(X) → cli(C))
  base; local k; k=$(stp 301)
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('status_pedido', '3799990009', '$C2')" -c "SELECT pg_sleep(1.2)" \
       -c "SELECT private.whatsapp_consentimento_travar('status_pedido', '$K2', NULL)" \
       -c "INSERT INTO public.company_config VALUES ('marca_atendimento', '1')" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido 2>&1) || true  # o 40P01 é o vermelho, não aborto (set -e)
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "Y1 aviso de pedido vítima do deadlock ⇒ solta, o atendimento termina e a reserva refaz (sem 500)" \
     "$rb/$(q "SELECT count(*) FROM public.company_config WHERE key = 'marca_atendimento'")" "reservado/1"
  base
  ( P -q -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '3799990009', '$C1')" -c "SELECT pg_sleep(1.2)" \
       -c "SELECT private.whatsapp_consentimento_travar('ofertas', '$K1', NULL)" \
       -c "INSERT INTO public.company_config VALUES ('marca_atendimento', '1')" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S" 2>&1) || true
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "Y2 ... e a proposta 1-toque também" "$rb/$(q "SELECT count(*) FROM public.company_config WHERE key = 'marca_atendimento'")" "reservado/1"
  base; local k3; k3=$(stp 303)
  ( P -q -c "SET deadlock_timeout = '10ms'" -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('status_pedido', '3799990009', '$C2')" \
       -c "SELECT pg_sleep(1.2)" -c "SELECT private.whatsapp_consentimento_travar('status_pedido', '$K2', NULL)" \
       -c "INSERT INTO public.company_config VALUES ('marca_atendimento', '1')" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(tpl "$k3" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido 2>&1) || true
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "Y3 o ATENDIMENTO detectaria o ciclo primeiro: a reserva nunca espera o cliente segurando o telefone (r10 P1-6)" \
     "$rb/$(q "SELECT count(*) FROM public.company_config WHERE key = 'marca_atendimento'")" "reservado/1"
  base
  ( P -q -c "SET deadlock_timeout = '10ms'" -c "BEGIN" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '3799990009', '$C1')" \
       -c "SELECT pg_sleep(1.2)" -c "SELECT private.whatsapp_consentimento_travar('ofertas', '$K1', NULL)" \
       -c "INSERT INTO public.company_config VALUES ('marca_atendimento', '1')" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S" 2>&1) || true
  wait "$pa" || true  # o atendimento abortado (40P01) é o vermelho, não aborto (set -e)
  eq "Y4 idem na proposta (r10 P1-6)" \
     "$rb/$(q "SELECT count(*) FROM public.company_config WHERE key = 'marca_atendimento'")" "reservado/1"
}
check_p0_cadastro_canonico() { # P0-6 r4: o fixo retirado do cadastro não passa por ser variante do celular novo
  base; q "UPDATE public.whatsapp_conversations SET phone_key = '3732220001' WHERE phone_key = '$K1';
           UPDATE public.profiles SET phone = '(37) 3222-0001' WHERE user_id = '$C1'" >/dev/null
  aceite "$C1" 3732220001; resv "$C1" "ARRAY['3732220001']" >/dev/null
  q "UPDATE public.profiles SET phone = '(37) 93222-0001' WHERE user_id = '$C1'" >/dev/null
  eq "P6 vaga cotada para o FIXO; cliente troca para o celular ⇒ a reserva final recusa" \
     "$(tpl "$(dk "$C1")" 3732220001 "+553732220001" proposta NULL)" "vaga_recusada:telefone_fora_do_cadastro"
  # o portão confere as variantes do BANCO, não as do chamador: legal hold só na variante
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status, legal_hold) VALUES ('37999990001', '$C1', 'opt_in', true)" >/dev/null
  eq "P6b chamador manda só a canônica; legal hold na variante ⇒ legal_hold" "$(resv "$C1" "ARRAY['$K1']")" "legal_hold"
}
check_janela_agenda() { # P1 r4: corte e agenda relidos na reserva comum, no instante do POST
  base; resv "$C1" >/dev/null
  q "UPDATE public.route_disparo_config SET disparo_inicio = '00:00', disparo_corte = '00:00'" >/dev/null
  eq "J1 corte passou entre a vaga e o POST ⇒ recusa, nenhum send" "$(motor_final "$C1")/$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "vaga_recusada:fora_da_janela/0"
  base; resv "$C1" >/dev/null
  q "INSERT INTO public.route_calendar_override (data, cancela_rota) VALUES ('$D', true)" >/dev/null
  eq "J2 rota cancelada depois da vaga ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:rota_cancelada"
  base; resv "$C1" >/dev/null
  q "UPDATE public.whatsapp_disparo_rota_log SET data_rota = (now() AT TIME ZONE 'America/Sao_Paulo')::date" >/dev/null
  eq "J3 rota de HOJE (a promessa de entrega venceu) ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:rota_fora_de_amanha"
  base; resv "$C1" >/dev/null
  q "UPDATE public.whatsapp_disparo_rota_log SET data_rota = data_rota + 2" >/dev/null
  eq "J3b rota DEPOIS de amanhã (a vaga não é a da próxima rota) ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:rota_fora_de_amanha"
  base; resv "$C1" >/dev/null
  q "UPDATE public.route_schedule SET ativo = false WHERE weekday = extract(dow FROM date '$D')" >/dev/null
  eq "J3c sem rota ATIVA no dia da semana de amanhã ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:rota_inativa"
  base; resv "$C1" >/dev/null
  q "UPDATE public.route_schedule SET is_daily = true WHERE weekday = extract(dow FROM date '$D')" >/dev/null
  eq "J3d só rota DIÁRIA (não é a de entrega) no dia ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:rota_inativa"
  base; resv "$C1" >/dev/null
  q "INSERT INTO public.route_calendar_override (data, cancela_rota) VALUES ('$D', false)" >/dev/null
  eq "J4 controle: exceção que NÃO cancela + janela aberta ⇒ reservado" "$(motor_final "$C1")" "reservado"
  base; resv "$C1" >/dev/null
  q "UPDATE public.route_schedule SET ativo = false WHERE city = 'FORMIGA' AND weekday = extract(dow FROM date '$D');
     INSERT INTO public.route_schedule (weekday, city) VALUES (extract(dow FROM date '$D'), 'PIMENTA')" >/dev/null
  eq "J6 a cidade do cliente saiu da agenda; OUTRA cidade segue no dia ⇒ recusa (r6 P1-8)" "$(motor_final "$C1")" "vaga_recusada:cidade_fora_da_rota"
  base; resv "$C1" >/dev/null
  q "UPDATE public.route_schedule SET is_daily = true, weekday = (extract(dow FROM date '$D')::int + 1) % 7 WHERE city = 'FORMIGA';
     INSERT INTO public.route_schedule (weekday, city) VALUES (extract(dow FROM date '$D'), 'PIMENTA')" >/dev/null
  eq "J7 controle: cidade DIÁRIA ativa vale em qualquer dia de rota" "$(motor_final "$C1")" "reservado"
  base; resv "$C1" >/dev/null; q "UPDATE public.whatsapp_disparo_rota_log SET rota_cidade = NULL" >/dev/null
  eq "J8 vaga sem a cidade da agenda gravada ⇒ recusa" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta NULL)" "vaga_recusada:cidade_fora_da_rota"
  base
  q "UPDATE public.route_disparo_config SET disparo_inicio = '00:00', disparo_corte = '00:00'" >/dev/null
  eq "J5 1-toque (autor humano) não é barrado pela janela do motor" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
}

# ── Decisão B (spec 2026-12-19): núcleo pessimista — permutação com oráculo independente, gates, gatilhos ──────────
# perm_b <verdade> <entrega>: verdade = ordem REAL de manifestação de P(ARAR)/V(OLTAR)/O(FERTAS) (instantes virtuais
# 10/20/30); entrega = "asap:<ordem>" (nessa ordem, cada uma assim que manifestada e depois da anterior — a ordem
# verdadeira é o tempo real) ou "late:<ordem>" (todas depois de 1000 s). Reentrega TUDO no fim. → status|marketing
perm_b() {
  base_ib
  local ordem="$1" ent i e pre s corpo
  ent="${2#*:}"; [ "${2%%:*}" = late ] && q "SELECT public.t_ts(100)" >/dev/null
  for _ in 1 2; do
    for i in 0 1 2; do
      e="${ent:$i:1}"; pre="${ordem%%"$e"*}"; s=$(( ${#pre} + 1 ))
      case "$e" in P) corpo=PARAR;; V) corpo=VOLTAR;; *) corpo=OFERTAS;; esac
      ib "pm$e" 5537999990001 text "$corpo" "$s" >/dev/null
    done
  done
  estado 37999990001
}
check_b_perm() {
  local viol="" ordem ent r pp pv
  for ordem in PVO POV VPO VOP OPV OVP; do
    for ent in asap:PVO asap:POV asap:VPO asap:VOP asap:OPV asap:OVP late:PVO late:POV late:VPO late:VOP late:OPV late:OVP; do
      r=$(perm_b "$ordem" "$ent")
      pp="${ordem%%P*}"; pv="${ordem%%V*}"
      # oráculo (verdade): aceite só se P < V < O; P depois de V ⇒ a linha TEM de terminar em opt_out
      if [ "${r#*|}" = true ] && [ "$ordem" != PVO ]; then viol="$viol $ordem/$ent:aceite"; fi
      if [ ${#pp} -gt ${#pv} ] && [ "${r%%|*}" != opt_out ]; then viol="$viol $ordem/$ent:sem-opt_out"; fi
      if [ "$ordem/$ent" = PVO/asap:PVO ] && [ "$r" != "opt_in|true" ]; then viol="$viol CONTROLE-PVO/tempo-real:$r"; fi
    done
  done
  eq "B1 permutação 6 verdades × 12 entregas (+reentrega): zero aceite que a verdade não permite; controle PVO em tempo real aceita" "${viol:-nenhuma}" "nenhuma"
}
check_b_casos() {
  base_ib; ib bv 5537999990001 text 'VOLTAR' 1 >/dev/null
  eq "B2 controle sem PARAR: VOLTAR e OFERTAS em tempo real ⇒ aceite" "$(ib bo 5537999990001 text 'OFERTAS' 2)" "registrada|opt_in|true"
  base_ib
  eq "B3 OFERTAS num lote 422 (admitir=false) ⇒ registrada SEM transição" "$(ib q1 5537999990001 text 'OFERTAS' 1 false)" "registrada|unknown|false"
  eq "B3b ... e a reentrega admitida é duplicata (não ganha validade)" "$(ib q1 5537999990001 text 'OFERTAS' 1 true)" "duplicata|unknown|false"
  base_ib
  eq "B4 PARAR sem horário ⇒ opt_out e os 2 fatos (relógio do banco)" \
     "$(q "SELECT r.opt_in_status FROM public.whatsapp_inbound_registrar('n1','5537999990001','text','PARAR',NULL,NULL,NULL,true) r")/$(revs 37999990001)" "opt_out/2|ofertas,status_pedido"
  base_ib
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('fu1','5537999990001','text','PARAR',NULL,now() + interval '1 hour',NULL,true)" >/dev/null
  eq "B5 PARAR com horário FUTURO: o corte vale até lá — VOLTAR agora não reabre (perda P7)" \
     "$(q "SELECT r.opt_in_status FROM public.whatsapp_inbound_registrar('fu2','5537999990001','text','VOLTAR',NULL,now() - interval '1 second',NULL,true) r")" "opt_out"
  base_ib
  eq "B6 parada ILEGÍVEL identificável (id sintético por ocorrência) ⇒ opt_out e os 2 fatos" \
     "$(q "SELECT r.opt_in_status FROM public.whatsapp_inbound_registrar('sem-id:00000000-0000-0000-0000-000000000001:0','5537999990001','system','PARAR',NULL,NULL,NULL,true) r")/$(revs 37999990001)" "opt_out/2|ofertas,status_pedido"
  base_ib
  eq "B7 OFERTAS com horário depois da 1ª recepção (relógio adiantado observável) ⇒ sem aceite" \
     "$(q "SELECT r.marketing::text FROM public.whatsapp_inbound_registrar('ad1','5537999990001','text','OFERTAS',NULL,now() + interval '2 seconds',NULL,true) r")" "false"

  base_ib; q "SELECT 1 FROM public.whatsapp_inbound_registrar('d1','5537999990001','text','PARAR',NULL,now(),NULL,true)" >/dev/null
  eq "B8 VOLTAR com horário a menos de δ da DECISÃO do PARAR não reabre (H1′, perda P1)" \
     "$(q "SELECT r.opt_in_status FROM public.whatsapp_inbound_registrar('d2','5537999990001','text','VOLTAR',NULL,now(),NULL,true) r")" "opt_out"
  # linha INCOERENTE (conversa em opt_in depois de um PARAR sem reabertura posterior — escrita de quem não segue o
  # núcleo): o OFERTAS ainda exige R > S e horário − δ > R (defesa em profundidade além do gate da reserva)
  base_ib; ib iv 5537999990001 text 'VOLTAR' 1 >/dev/null; ib ip 5537999990001 text 'PARAR' 2 >/dev/null
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_in'" >/dev/null
  eq "B9 linha incoerente com R anterior ao corte ⇒ OFERTAS sem aceite (exige R > S)" "$(ib io 5537999990001 text 'OFERTAS' 3)" "registrada|opt_in|false"
  base_ib; ib jp 5537999990001 text 'PARAR' 2 >/dev/null; ib jv 5537999990001 text 'VOLTAR' 1 >/dev/null
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_in'" >/dev/null
  eq "B10 VOLTAR atrasado não qualificado NÃO grava R (senão a linha incoerente aceitaria o OFERTAS)" "$(ib jo 5537999990001 text 'OFERTAS' 3)" "registrada|opt_in|false"
  base_ib
  # revogação de staff pela RPC do contrato (a tela): aceite de staff vigente, revogado agora. O id é lido FORA do papel
  # (como authenticated o RLS esconde a linha do employee e a RPC recebia NULL) e quem revoga é o master (carteira toda).
  aceite "$C1" 37999990001 "now() - interval '2 hours'"
  local idc; idc=$(q "SELECT id FROM public.whatsapp_consentimentos WHERE finalidade = 'ofertas' AND revogado_em IS NULL")
  comoval "$M" "SELECT public.whatsapp_consentimento_revogar('$idc', 'cliente pediu')" >/dev/null
  eq "B11a staff revoga o aceite pela RPC do contrato" \
     "$(q "SELECT count(*) FROM public.whatsapp_consentimentos WHERE finalidade = 'ofertas' AND revogado_em IS NOT NULL AND revogacao_origem = 'staff'")" "1"
  eq "B11 OFERTAS manifestado ANTES de uma revogação de staff ⇒ registrada sem aceite (nunca 503 permanente)" \
     "$(q "SELECT r.resultado || '|' || r.marketing FROM public.whatsapp_inbound_registrar('rs1','5537999990001','text','OFERTAS',NULL,now() - interval '1 hour',NULL,true) r")" "registrada|false"
  # serialização pela LINHA: PARAR pela variante longa em voo; VOLTAR (manifestado antes dele) pela curta espera e
  # vê o corte — sem a trava da linha leria a linha sem o PARAR e reabriria a curta depois do commit dele
  # Codex D4 (S78 verde): a conversa da variante curta NÃO existe ainda — se existisse, o FOR UPDATE da linha já
  # serializaria (o PARAR a põe em opt_out) e a trava da linha ficaria redundante. Nasce na espera: herda o veto.
  base_ib; ib la 5537999990001 text 'oi' 1 >/dev/null
  ( P -q -c "BEGIN" -c "SELECT 1 FROM public.whatsapp_inbound_registrar('lp','5537999990001','text','PARAR',NULL,now(),NULL,true)" \
       -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pl=$!
  ate_travado
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('lv','553799990001','text','VOLTAR',NULL,now() - interval '1 second',NULL,true)" >/dev/null 2>&1 || true
  wait "$pl" || true
  eq "B12 VOLTAR concorrente pela OUTRA variante espera o PARAR em voo e não reabre" \
     "$(q "SELECT string_agg(opt_in_status, ',' ORDER BY phone_key) FROM public.whatsapp_conversations")" "opt_out,opt_out"
}
check_b_gate() {
  # ── gate de prontidão (regra 6a) ──
  local br='{"entry":[{"changes":[{"value":{"messages":[{"from":"5537999990001","id":"w1","timestamp":"1","type":"text","text":{"body":"PARAR"}}]}}]}]}'
  base; q "UPDATE public.whatsapp_disparo_rota_config SET inbound_reconciliado_em = NULL" >/dev/null
  eq "G1 antes da reconciliação nenhum template reserva" "$(resv "$C1")" "inbound_nao_reconciliado"
  eq "G1b ... nem a reserva comum (1-toque)" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:inbound_nao_reconciliado"
  base; q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$br'::jsonb)" >/dev/null
  eq "G2 parada BR no BRUTO sem fato (registro abortado) ⇒ a linha não reserva" "$(resv "$C1")" "parada_sem_fato"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-0000');
           INSERT INTO public.whatsapp_webhook_events (payload) VALUES (replace('$br', '5537999990001', '5537988880000')::jsonb)" >/dev/null
  eq "G3 parada sem fato em OUTRO telefone do cliente ⇒ o cliente não reserva (alcance)" "$(resv "$C1")" "parada_sem_fato_cliente"
  base; q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES (replace('$br', '\"from\":\"5537999990001\"', '\"from_user_id\":\"BR.1\"')::jsonb)" >/dev/null
  eq "G4 parada SEM telefone (BSUID) ⇒ nenhum template reserva" "$(resv "$C1")" "parada_sem_telefone"
  base; q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$br'::jsonb)" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w1','5537999990001','text','PARAR',NULL,now(),NULL,true)" >/dev/null
  eq "G5 controle: a parada do bruto virou fato ⇒ sai a pendência, fica o opt_out" "$(resv "$C1")" "opt_out"
  local k1v; k1v=$(q "SELECT v FROM unnest(private.whatsapp_consentimento_variantes('$K1')) v WHERE v <> '$K1'")
  base; parar "$K1" gx >/dev/null; q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1';
           INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('$k1v', 'unknown')" >/dev/null
  eq "G6 conversa 'unknown' (send-template) na linha bloqueada não é incoerência" "$(q "SELECT COALESCE(public.whatsapp_inbound_pendencia_linha('$K1'), 'nada')")" "nada"
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_in' WHERE phone_key = '$k1v'" >/dev/null
  eq "G6b controle: 'opt_in' depois do corte sem reabertura É incoerência" "$(q "SELECT public.whatsapp_inbound_pendencia_linha('$K1')")" "linha_incoerente"

}
check_b_gatilhos() {
  # ── gatilhos de evidência ──
  base_ib; ib dm 5537999990001 text 'oi' 1 >/dev/null
  tem "E1 staff não apaga conversa com mensagem recebida" "$(como "$S" "DELETE FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "42501"
  q "INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('37911112222', 'unknown')" >/dev/null
  tem "E1b controle: conversa sem mensagem recebida se apaga" "$(como "$S" "DELETE FROM public.whatsapp_conversations WHERE phone_key = '37911112222'")" "OK"
  ib dp 5537999990001 text 'PARAR' 2 >/dev/null
  tem "E2 staff não troca o cliente de conversa em opt_out (o veto do cliente iria junto)" "$(como "$S" "UPDATE public.whatsapp_conversations SET customer_user_id = '$C2' WHERE phone_key = '37999990001'")" "42501"
  tem "E3 nem o service_role forja reabertura (UPDATE)" "$(comorole service_role "UPDATE public.whatsapp_messages SET reabertura_em = now() WHERE wa_message_id = 'dm'")" "42501"
  tem "E3b nem o service_role grava mensagem com reabertura (INSERT)" "$(comorole service_role "INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp, reabertura_em) SELECT id, 'fz', 'in', 'text', 'VOLTAR', now() - interval '1 minute', now() FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "42501"
  eq "E4 controle: status de entrega segue livre" "$(comorole service_role "UPDATE public.whatsapp_messages SET status = 'read' WHERE wa_message_id = 'dm'")" "OK"

}
check_b_prontidao() {
  local br='{"entry":[{"changes":[{"value":{"messages":[{"from":"5537999990001","id":"w1","timestamp":"1","type":"text","text":{"body":"PARAR"}}]}}]}]}'
  # ── prontidão: whatsapp_inbound_reconciliar (founder) ──
  base_ib; q "UPDATE public.whatsapp_disparo_rota_config SET inbound_desde = now() - interval '1 hour', inbound_reconciliado_em = NULL" >/dev/null
  tem "R1 sem o atestado do provedor não marca" "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_reconciliar(now() - interval '30 minutes', false)\$q\$)")" "22023"
  tem "R2 Publish recente demais (drenagem) não marca" "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_reconciliar(now() - interval '5 minutes', true)\$q\$)")" "22023"
  q "INSERT INTO public.whatsapp_webhook_events (payload, received_at) VALUES (replace('$br', 'PARAR', 'oi')::jsonb, now() - interval '50 minutes')" >/dev/null
  eq "R3 tráfego na troca ⇒ não pronto (e o marco segue nulo)" \
     "$(q "SELECT r.trafego_na_troca || '|' || r.pronto FROM public.whatsapp_inbound_reconciliar(now() - interval '30 minutes', true) r")/$(q "SELECT COALESCE(inbound_reconciliado_em::text, 'nulo') FROM public.whatsapp_disparo_rota_config")" "1|false/nulo"
  q "TRUNCATE public.whatsapp_webhook_events" >/dev/null
  eq "R4 controle: sem tráfego, sem parada descoberta ⇒ pronto e marcado" \
     "$(q "SELECT r.pronto::text FROM public.whatsapp_inbound_reconciliar(now() - interval '30 minutes', true) r")/$(q "SELECT (inbound_reconciliado_em IS NOT NULL)::text FROM public.whatsapp_disparo_rota_config")" "true/true"

}
check_b_posfato() {
  # ── conferência pós-fato (Codex D2 P0-6): vínculo editado entre a leitura e o congelamento do trigger ──
  base_ib
  q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 9888-7777');
     INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3798887777', '$C3', 'opt_in');
     CREATE FUNCTION public.t_edita_contato() RETURNS trigger LANGUAGE plpgsql AS \$f\$ BEGIN
       UPDATE public.customer_contacts SET phone = '(37) 9888-7777 (whats)' WHERE customer_user_id = '$C1'; RETURN NEW; END \$f\$;
     CREATE TRIGGER a0_t_edita_contato BEFORE INSERT ON public.whatsapp_consentimento_revogacoes
       FOR EACH ROW EXECUTE FUNCTION public.t_edita_contato();" >/dev/null
  tem "F1 contato editado no meio: o único descoberto sem conversa ficaria sem cobertura ⇒ 40001 (reentregue)" \
      "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_registrar('f1','553798887777','text','PARAR',NULL,now(),NULL,true)\$q\$)")" "40001"
  q "DROP TRIGGER a0_t_edita_contato ON public.whatsapp_consentimento_revogacoes; DROP FUNCTION public.t_edita_contato();
     UPDATE public.customer_contacts SET phone = '(37) 9888-7777 (whats)' WHERE customer_user_id = '$C1'" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('f1','553798887777','text','PARAR',NULL,now(),NULL,true)" >/dev/null
  eq "F1b na reentrega a coluna vai para o descoberto sem conversa" \
     "$(q "SELECT customer_user_id FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id = 'f1' AND finalidade = 'ofertas'")" "$C1"
}

# ── Decisão B, D4 (spec §9): a pendência de parada MATERIALIZADA ─────────────────────────────────────────────────────
# wbr <id> <from> <corpo> [received_at SQL]: o BRUTO de um webhook com 1 texto (o trigger grava a ocorrência de parada)
wbr() { q "INSERT INTO public.whatsapp_webhook_events (payload, received_at) VALUES (jsonb_build_object('entry', jsonb_build_array(jsonb_build_object('changes', jsonb_build_array(jsonb_build_object('value', jsonb_build_object('messages', jsonb_build_array(jsonb_build_object('id', '$1', 'from', '$2', 'timestamp', '1797688800', 'type', 'text', 'text', jsonb_build_object('body', '$3'))))))))), ${4:-now()})" >/dev/null; }
# reg <id> <from> <corpo> [ts SQL]: a edge chamando o registrar (lote limpo)
reg() { q "SELECT r.resultado FROM public.whatsapp_inbound_registrar('$1', '$2', 'text', '$3', NULL, ${4:-now()}, NULL, true) r"; }
abertas() { q "SELECT count(*) FROM public.whatsapp_inbound_paradas WHERE resolvida_em IS NULL"; }
# instr <s> <fuso>: reinstala a reserva (o corpo INSTALADO — o real ou o sabotado) com pg_sleep(<s>) logo depois de v_ref e,
# com <fuso> (segundos), um fuso de teste só nas DUAS reconferências da virada do dia (proposta e demais origens); desinstr devolve o corpo guardado.
instr() {
  q "CREATE TABLE IF NOT EXISTS public.t_def_reservar (def text); TRUNCATE public.t_def_reservar;
     INSERT INTO public.t_def_reservar SELECT pg_catalog.pg_get_functiondef('public.whatsapp_template_reservar'::regproc)" >/dev/null
  q "DO \$d\$ DECLARE d text := (SELECT def FROM public.t_def_reservar);
       a text := 'v_ref := pg_catalog.clock_timestamp();';
       v text := '(v_fim AT TIME ZONE ''America/Sao_Paulo'')::date <> (v_ref AT TIME ZONE ''America/Sao_Paulo'')::date';
     BEGIN
       IF (length(d) - length(replace(d, a, ''))) / length(a) IS DISTINCT FROM 1 OR (length(d) - length(replace(d, v, ''))) / length(v) IS DISTINCT FROM 2 THEN
         RAISE EXCEPTION 'instr: ancora ausente ou repetida';
       END IF;
       d := replace(d, a, a || ' PERFORM pg_catalog.pg_sleep($1);');
       IF '$2' <> '' THEN d := replace(d, v, replace(v, '''America/Sao_Paulo''', 'INTERVAL ''$2 seconds''')); END IF;
       EXECUTE d;
     END \$d\$" >/dev/null
}
desinstr() { q "DO \$d\$ BEGIN EXECUTE (SELECT def FROM public.t_def_reservar); END \$d\$" >/dev/null; }
# instr2 <s> <fuso>: reinstala a reserva (o corpo INSTALADO) com pg_sleep(<s>) ANTES de v_ref (depois do início da função)
# e um fuso de teste (segundos) nas DUAS janelas do prazo — a cedo (v_hoje) e a da consulta final (v_ref): a virada do
# dia entre o início e v_ref separa as duas camadas. desinstr devolve o corpo guardado.
instr2() {
  q "CREATE TABLE IF NOT EXISTS public.t_def_reservar (def text); TRUNCATE public.t_def_reservar;
     INSERT INTO public.t_def_reservar SELECT pg_catalog.pg_get_functiondef('public.whatsapp_template_reservar'::regproc)" >/dev/null
  q "DO \$d\$ DECLARE d text := (SELECT def FROM public.t_def_reservar);
       e text := '    EXECUTE \$locks\$';
       h text := 'v_hoje     date := (pg_catalog.clock_timestamp() AT TIME ZONE ''America/Sao_Paulo'')::date;';
       f1 text := 'v_data < (v_ref AT TIME ZONE ''America/Sao_Paulo'')::date';
       f2 text := 'v_data > (v_ref AT TIME ZONE ''America/Sao_Paulo'')::date + 60';
       f3 text := 'v_data <> (v_ref AT TIME ZONE ''America/Sao_Paulo'')::date + 1';
       z text := 'INTERVAL ''$2 seconds''';
     BEGIN
       IF (length(d) - length(replace(d, e, ''))) / length(e) IS DISTINCT FROM 1
          OR (length(d) - length(replace(d, h, ''))) / length(h) IS DISTINCT FROM 1
          OR (length(d) - length(replace(d, f1, ''))) / length(f1) IS DISTINCT FROM 1
          OR (length(d) - length(replace(d, f2, ''))) / length(f2) IS DISTINCT FROM 1
          OR (length(d) - length(replace(d, f3, ''))) / length(f3) IS DISTINCT FROM 1 THEN
         RAISE EXCEPTION 'instr2: ancora ausente ou repetida';
       END IF;
       d := replace(d, e, '    PERFORM pg_catalog.pg_sleep($1);' || chr(10) || e);
       d := replace(d, h, replace(h, '''America/Sao_Paulo''', z));
       d := replace(d, f1, replace(f1, '''America/Sao_Paulo''', z));
       d := replace(d, f2, replace(f2, '''America/Sao_Paulo''', z));
       d := replace(d, f3, replace(f3, '''America/Sao_Paulo''', z));
       EXECUTE d;
     END \$d\$" >/dev/null
}
# fuso_vespera: um fuso de teste (segundos) com a meia-noite ~6 s à frente; ate_vespera <fuso>: espera até ~1,2 s antes
# dela — a instalação da instrumentação não come a margem (Codex D4-r15 P2: a virada nunca cai antes da chamada)
fuso_vespera() { q "SELECT ((86400 - floor(extract(epoch FROM clock_timestamp()))::bigint % 86400 - 6 + 43200) % 86400) - 43200"; }
ate_vespera() { sleep "$(q "SELECT GREATEST(0, 86400 - extract(epoch FROM (clock_timestamp() AT TIME ZONE INTERVAL '$1 seconds')::time) - 1.2)::numeric(6,2)")"; }
# prz <fuso> <+dias>: a data (no fuso de teste, agora) + dias
prz() { q "SELECT ((clock_timestamp() AT TIME ZONE INTERVAL '$1 seconds')::date + $2)::text"; }
# tplp <data>: 1-toque de C1 com a chave e o rótulo dessa data
tplp() { tpl "proposta:$C1:$1" "$K1" "+55$K1" proposta "$S" colacor_proposta_recompra "jsonb_build_array('Fulano', to_char(date '$1', 'DD/MM'), 'itens')"; }
# tpla <data>: idem, com o rótulo 'amanhã (dd/mm)'
tpla() { tpl "proposta:$C1:$1" "$K1" "+55$K1" proposta "$S" colacor_proposta_recompra "jsonb_build_array('Fulano', 'amanhã (' || to_char(date '$1', 'DD/MM') || ')', 'itens')"; }
# prox <dow>: a próxima data com esse dia da semana, a partir de depois de amanhã (nunca depende do dia em que a prova roda)
prox() { q "SELECT (date '$D' + 1 + (($1 - extract(dow FROM date '$D' + 1)::int + 7) % 7))::text"; }
# agenda_prod: a FORMA da agenda de prod (psql-ro 24/12) — semanais de terça a sexta; as diárias numa linha weekday 0
agenda_prod() { q "TRUNCATE public.route_schedule;
  INSERT INTO public.route_schedule (weekday, city, is_daily) SELECT g, 'FORMIGA', false FROM generate_series(2, 5) g
  UNION ALL VALUES (0, 'DIVINOPOLIS', true), (0, 'CARMO DO CAJURU', true)" >/dev/null; }
feriado() { q "INSERT INTO public.route_calendar_override (data, cancela_rota) VALUES ('$1', ${2:-true})" >/dev/null; }
sends() { q "SELECT count(*) FROM public.whatsapp_template_sends"; }
teto_hoje() { q "SELECT COALESCE(sum(reservas), 0) FROM public.whatsapp_template_teto_diario"; }
check_calendario_manual() { # a MESMA regra de semEntregaAmanha (route-schedule.ts), agora também no banco
  local sab dom seg qua; sab=$(prox 6); dom=$(prox 0); seg=$(prox 1); qua=$(prox 3)
  base; agenda_prod
  eq "CAL1 sábado sem rota semanal ⇒ sem_entrega, nada reservado e teto intacto" "$(tplp "$sab")/$(sends)/$(teto_hoje)" "vaga_recusada:sem_entrega/0/0"
  eq "CAL2 domingo (só as diárias na linha weekday 0) ⇒ sem_entrega" "$(tplp "$dom")/$(sends)" "vaga_recusada:sem_entrega/0"
  eq "CAL3 controle: dia útil com rota ⇒ reservado" "$(tplp "$qua")" "reservado"
  base; agenda_prod
  eq "CAL4 controle: segunda sem rota semanal (as diárias entregam) ⇒ reservado" "$(tplp "$seg")" "reservado"
  base; agenda_prod; feriado "$qua"
  eq "CAL5 feriado em dia útil com rota ⇒ sem_entrega" "$(tplp "$qua")/$(sends)" "vaga_recusada:sem_entrega/0"
  base; agenda_prod; feriado "$qua" false
  eq "CAL6 controle: override que NÃO cancela ⇒ reservado" "$(tplp "$qua")" "reservado"
  base; agenda_prod; feriado "$qua"
  eq "CAL7 controle: o feriado é só do dia dele ⇒ a segunda segue reservando" "$(tplp "$seg")" "reservado"
  base; agenda_prod; q "INSERT INTO public.route_schedule (weekday, city) VALUES (6, 'FORMIGA')" >/dev/null
  eq "CAL8 sábado com rota semanal ATIVA ⇒ reservado" "$(tplp "$sab")" "reservado"
  base; agenda_prod; q "INSERT INTO public.route_schedule (weekday, city, ativo) VALUES (6, 'FORMIGA', false)" >/dev/null
  eq "CAL9 sábado com rota semanal INATIVA ⇒ sem_entrega" "$(tplp "$sab")" "vaga_recusada:sem_entrega"
  base; agenda_prod; q "INSERT INTO public.route_schedule (weekday, city) VALUES (6, 'FORMIGA')" >/dev/null; feriado "$sab"
  eq "CAL10 sábado com rota ativa, mas cancelado ⇒ sem_entrega" "$(tplp "$sab")" "vaga_recusada:sem_entrega"
  # o rótulo que a tela manda de verdade (formatarPrazoEntrega): 'amanhã (dd/mm)'; o controle sem feriado é o AM3
  base; feriado "$D"
  eq "CAL16 rótulo 'amanhã (dd/mm)' em feriado ⇒ sem_entrega" "$(tpla "$D")/$(sends)" "vaga_recusada:sem_entrega/0"
}
check_calendario_reenvio() { # reenvio de recusa provada: o calendário vale também no retry, e a recusa desfaz o claim
  local qua linha; qua=$(prox 3)
  linha="SELECT status || '|' || retry_seguro || '|' || COALESCE(erro, '-') FROM public.whatsapp_template_sends"
  base; agenda_prod; tplp "$qua" >/dev/null
  q "UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = true, erro = 'recusa meta'" >/dev/null
  feriado "$qua"
  eq "CAL11 reenvio de recusa em dia que virou feriado ⇒ sem_entrega e a linha volta ao que era" \
     "$(tplp "$qua")/$(q "$linha")/$(teto_hoje)" "vaga_recusada:sem_entrega/failed|true|recusa meta/1"
  q "DELETE FROM public.route_calendar_override" >/dev/null
  eq "CAL12 controle: sem o feriado, o MESMO reenvio passa na mesma linha" "$(tplp "$qua")/$(sends)/$(q "$linha")" "reservado/1/queued|false|-"
  base; agenda_prod; feriado "$qua"
  eq "CAL17 controle: o PRIMEIRO envio em feriado recusa (a SB98 só pode derrubar o reenvio)" "$(tplp "$qua")/$(sends)" "vaga_recusada:sem_entrega/0"
}
check_calendario_motor() { # o ramo do motor não muda: os motivos dele, não o novo
  base; resv "$C1" >/dev/null
  eq "CAL13 motor em dia com entrega ⇒ reservado" "$(motor_final "$C1")" "reservado"
  base; resv "$C1" >/dev/null; feriado "$D"
  eq "CAL14 motor em feriado ⇒ segue rota_cancelada" "$(motor_final "$C1")" "vaga_recusada:rota_cancelada"
}
check_calendario_espera() { # o feriado cadastrado DURANTE a espera pela trava do consentimento é visto
  local qua pa pb out="$SAB/cal-espera.out"; qua=$(prox 3)
  base; agenda_prod
  ( P -q -c "BEGIN" -c "SELECT pg_advisory_xact_lock(hashtextextended('wa_consentimento:tel:ofertas:$K1', 0))" \
       -c "SELECT pg_sleep(4)" -c "COMMIT" >/dev/null 2>&1 ) & pa=$!
  ate_travado
  ( tplp "$qua" > "$out" 2>&1 ) & pb=$!
  ate_na_espera; feriado "$qua"
  wait "$pa" || true; wait "$pb" || true
  eq "CAL15 feriado cadastrado durante a espera pelas travas ⇒ sem_entrega" "$(cat "$out")" "vaga_recusada:sem_entrega"
}
check_d4_paridade() { # o MESMO arquivo-ouro do vitest (ocorrenciasDeParada): o trigger grava o que a edge registra
  base
  python3 - "$REPO_ROOT/db/fixtures/whatsapp-paradas-paridade.json" > "$SAB/par.sql" <<'PY'
import json, sys
for c in json.load(open(sys.argv[1], encoding="utf-8")):
    j = json.dumps(c["payload"], ensure_ascii=False)
    nome = c["nome"].replace("'", "''")
    print("TRUNCATE public.whatsapp_inbound_paradas, public.whatsapp_webhook_events;")
    print(f"INSERT INTO public.whatsapp_webhook_events (payload) VALUES ($j${j}$j$::jsonb);")
    x = "replace(p.ocorrencia, p.evento_id::text, '<EV>') || '=' || COALESCE(p.chave, '-')"
    print(f"SELECT '{nome}' || '#' || COALESCE((SELECT string_agg({x}, ',' ORDER BY {x} COLLATE \"C\") FROM public.whatsapp_inbound_paradas p), '');")
PY
  local veio esperado
  veio=$(Pq -f "$SAB/par.sql" 2>&1 | grep '#' || true)
  esperado=$(python3 - "$REPO_ROOT/db/fixtures/whatsapp-paradas-paridade.json" <<'PY'
import json, sys
for c in json.load(open(sys.argv[1], encoding="utf-8")):
    xs = sorted({f"{e['ocorrencia']}={e['chave'] or '-'}" for e in c["esperado"]})
    print(c["nome"] + "#" + ",".join(xs))
PY
)
  eq "D4.P1 paridade edge × trigger: o arquivo-ouro inteiro (posição, validade, classificador, chave)" "$veio" "$esperado"
}
check_d4_fluxo() { # bruto → RPC → reentrega → reserva REAL do motor (D3 achados 1/5/6)
  base; wbr w1 553799990001 PARAR
  eq "D4.D1 bruto com PARAR e registro abortado (503) ⇒ a linha não reserva" "$(resv "$C1")" "parada_sem_fato"
  eq "D4.D1b ... nem o 1-toque" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:parada_sem_fato"
  eq "D4.D2 a reentrega registra: a ocorrência resolve pela IDENTIDADE, fica o opt_out" "$(reg w1 553799990001 PARAR)/$(abertas)/$(resv "$C1")" "registrada/0/opt_out"
  q "SELECT public.t_avancar(20)" >/dev/null
  eq "D4.D3 VOLTAR depois do corte (+δ) reabre" "$(reg w2 553799990001 VOLTAR "now() - interval '1 second'")/$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '$K1'")" "registrada/opt_in"
  q "SELECT public.t_avancar(20)" >/dev/null
  eq "D4.D4 OFERTAS depois da reabertura (+δ) aceita" "$(reg w3 553799990001 OFERTAS "now() - interval '1 second'")/$(vig "$K1" "'$C1'")" "registrada/true"
  q "SELECT public.t_avancar(90000)" >/dev/null   # 25 h: a janela de 24h fechou
  wbr w1 553799990001 PARAR
  eq "D4.D5 reentrega da MESMA mensagem 25 h depois, registro abortado ⇒ não reabre (achado 6) e o motor reserva" "$(abertas)/$(resv "$C1")" "0/reservado"
  eq "D4.D5b ... e se o registro vier, é duplicata sem transição" "$(reg w1 553799990001 PARAR "now() - interval '25 hours'")/$(abertas)" "duplicata/0"
  base
  q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"messages\":[{\"id\":\"wamid.test\",\"from\":\"553799990001\",\"timestamp\":\"1797688800\",\"type\":\"text\",\"text\":{\"body\":\"oi\"},\"image\":{\"id\":\"img\",\"caption\":\"PARAR\"}}]}}]}]}'::jsonb)" >/dev/null
  eq "D4.D6 legenda PARAR ao lado de texto 'oi' (achado 1) ⇒ ocorrência sintética aberta, a linha não reserva" "$(resv "$C1")" "parada_sem_fato"
  local oc; oc=$(q "SELECT ocorrencia FROM public.whatsapp_inbound_paradas")
  eq "D4.D6b a edge registra a ocorrência sintética ⇒ resolve" "$(q "SELECT r.resultado FROM public.whatsapp_inbound_registrar('$oc', '553799990001', 'system', 'PARAR', NULL, NULL, NULL, true) r")/$(abertas)/$(resv "$C1")" "registrada/0/opt_out"
  base
  q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"statuses\":[{\"id\":\"o1\",\"status\":\"delivered\"}]}}]}]}'::jsonb)" >/dev/null
  eq "D4.D7 webhook só de statuses (achado 5) ⇒ nada quebra, a reserva segue" "$(resv "$C1")" "reservado"
  base
  eq "D4.D7b messages que não é lista (estrutura errada) com statuses ⇒ o bruto grava (a edge responde 422)" \
     "$(q "SELECT public.t_trym(\$q\$INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"messages\":{\"id\":\"x\"},\"statuses\":[]}}]}]}'::jsonb)\$q\$)")" "OK"
}
check_d4_alcance() { # D3 achados 2 e 3: identidade da ocorrência e alcance congelado
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-7777')" >/dev/null
  wbr w20 5537988887777 PARAR
  eq "D4.A1 PARAR em OUTRO telefone do cliente, registro abortado ⇒ o cliente não reserva" "$(resv "$C1")" "parada_sem_fato_cliente"
  q "DELETE FROM public.customer_contacts WHERE customer_user_id = '$C1'" >/dev/null
  eq "D4.A2 o atendimento desfaz o vínculo durante o 503 ⇒ segue vetado (alcance CONGELADO)" "$(resv "$C1")" "parada_sem_fato_cliente"
  eq "D4.A3 a reentrega revoga o cliente congelado (coluna do fato) mesmo sem o vínculo" \
     "$(reg w20 5537988887777 PARAR)/$(q "SELECT customer_user_id FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id = 'w20' AND finalidade = 'ofertas'")/$(vig "$K1" "'$C1'")" "registrada/$C1/false"
  base
  wbr w30 5537988887777 PARAR; reg w30 5537988887777 PARAR >/dev/null
  q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-7777')" >/dev/null
  wbr w31 5537988887777 PARAR
  eq "D4.A4 PARAR novo com o cliente já ligado, registro abortado ⇒ o cliente não reserva" "$(resv "$C1")" "parada_sem_fato_cliente"
  wbr w30 5537988887777 PARAR; reg w30 5537988887777 PARAR >/dev/null
  eq "D4.A5 a reentrega de OUTRA ocorrência (w30, duplicata) não resolve a aberta (achado 2)" "$(q "SELECT string_agg(ocorrencia, ',') FROM public.whatsapp_inbound_paradas WHERE resolvida_em IS NULL")/$(resv "$C1")" "w31/parada_sem_fato_cliente"
  reg w32 5537988887777 PARAR >/dev/null
  eq "D4.A6 nem os fatos de um PARAR NOVO (w32) resolvem a aberta de w31" "$(q "SELECT string_agg(ocorrencia, ',') FROM public.whatsapp_inbound_paradas WHERE resolvida_em IS NULL")" "w31"
}
check_d4_espera() { # D3 achado 4: BSUID confirmado DURANTE a espera pelas travas (3 sessões), nos dois ramos
  local out="$SAB/espera.out" pa pb
  for modo in ${MODOS_ESPERA:-controle bsuid outro incerta teto janela proprio optout compra}; do
    base
    # Codex D4-r2 #2: o destino também é contato de C2; a parada do OUTRO telefone de C2 chega durante a espera
    [ "$modo" = outro ] && q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', '+55$K1')" >/dev/null
    # Codex D4-r3 #1: a proposta anterior 'sent' (não incerta) no início; o teto diário 2 com 1 reserva hoje
    [ "$modo" = incerta ] && q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K1', 'proposta:$C1:2026-01-01', 'sent')" >/dev/null
    [ "$modo" = teto ] && q "INSERT INTO public.company_config VALUES ('whatsapp_template_teto_diario', '2');
      INSERT INTO public.whatsapp_template_teto_diario (dia, reservas) VALUES ((now() AT TIME ZONE 'America/Sao_Paulo')::date, 1)" >/dev/null
    { [ "$modo" = janela ] || [ "$modo" = compra ]; } && resv "$C1" >/dev/null
    ( P -q -c "BEGIN" -c "SELECT pg_advisory_xact_lock(hashtextextended('wa_consentimento:tel:ofertas:$K1', 0))" \
         -c "SELECT pg_sleep(4)" -c "COMMIT" >/dev/null 2>&1 ) & pa=$!
    ate_travado
    if [ "$modo" = janela ] || [ "$modo" = compra ]; then
      ( motor_final "$C1" > "$out" 2>&1 ) & pb=$!
    else
      ( tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S" > "$out" 2>&1 ) & pb=$!
    fi
    sleep 1.2
    # durante a espera: o envio anterior falha SEM retry seguro (vira incerto); o master baixa o teto para 1; a janela
    # humana do CLIENTE abre em OUTRA linha dele (Codex D4-r3 L-motor)
    [ "$modo" = incerta ] && q "UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = false WHERE dedupe_key = 'proposta:$C1:2026-01-01'" >/dev/null
    [ "$modo" = teto ] && q "UPDATE public.company_config SET value = '1' WHERE key = 'whatsapp_template_teto_diario'" >/dev/null
    [ "$modo" = janela ] && q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status, last_inbound_at) VALUES ('37977776666', '$C1', 'opt_in', now())" >/dev/null
    [ "$modo" = bsuid ] && q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"messages\":[{\"id\":\"b1\",\"from_user_id\":\"BR.1\",\"type\":\"text\",\"text\":{\"body\":\"PARAR\"}}]}}]}]}'::jsonb)" >/dev/null
    [ "$modo" = outro ] && wbr wo1 "55$K2" PARAR
    # revisão do PR-6: o PRÓPRIO destino manda PARAR; a conversa vai a opt_out; o cliente COMPRA (motor) — tudo
    # durante a espera, relido pela consulta final depois das travas
    [ "$modo" = proprio ] && wbr wp1 "55$K1" PARAR
    [ "$modo" = optout ] && q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
    [ "$modo" = compra ] && q "INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi) VALUES ('$C1', 'faturado', (now() AT TIME ZONE 'America/Sao_Paulo')::date)" >/dev/null
    wait "$pa" || true; wait "$pb" || true
    case "$modo" in
      controle) eq "D4.W1 controle: 1-toque que espera as travas sem parada nova ⇒ reservado" "$(cat "$out")" "reservado";;
      bsuid) eq "D4.W2 parada SEM telefone confirmada durante a espera da proposta ⇒ recusa sob as travas" "$(cat "$out")" "vaga_recusada:parada_sem_telefone";;
      outro) eq "D4.W5 parada de OUTRO cliente alcançado pelo destino durante a espera ⇒ recusa no veto final (Codex D4-r2 #2)" "$(cat "$out")" "vaga_recusada:parada_sem_fato_cliente";;
      incerta) eq "D4.W6 proposta anterior virou INCERTA durante a espera ⇒ recusa na consulta final (Codex D4-r3 #1)" "$(cat "$out")" "vaga_recusada:proposta_incerta_em_voo";;
      proprio) eq "D4.W15 o PRÓPRIO destino manda PARAR durante a espera ⇒ recusa na consulta final (revisão PR-6)" "$(cat "$out")" "vaga_recusada:parada_sem_fato";;
      optout) eq "D4.W16 conversa do destino vai a opt_out durante a espera ⇒ recusa na consulta final (revisão PR-6)" "$(cat "$out")" "vaga_recusada:opt_out";;
      compra) eq "D4.W17 motor: o cliente compra durante a espera ⇒ supressão relida na consulta final (revisão PR-6)" "$(cat "$out")" "vaga_recusada:comprou_recente";;
      teto) eq "D4.W7 teto diário baixado durante a espera ⇒ o upsert usa o teto da consulta final (Codex D4-r3 #1)" "$(cat "$out")" "teto_excedido";;
      *) eq "D4.W9 motor: janela humana do cliente aberta durante a espera ⇒ recusa na consulta final (Codex D4-r3 L-motor)" "$(cat "$out")" "vaga_recusada:janela_aberta_com_humano";;
    esac
  done
  for modo in controle bsuid; do
    base; local k; k=$(stp 301)
    ( P -q -c "BEGIN" -c "SELECT pg_advisory_xact_lock(hashtextextended('wa_consentimento:tel:status_pedido:$K2', 0))" \
         -c "SELECT pg_sleep(4)" -c "COMMIT" >/dev/null 2>&1 ) & pa=$!
    ate_travado
    ( tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido > "$out" 2>&1 ) & pb=$!
    sleep 1.2
    [ "$modo" = bsuid ] && q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"messages\":[{\"id\":\"b2\",\"from_user_id\":\"BR.2\",\"type\":\"text\",\"text\":{\"body\":\"PARAR\"}}]}}]}]}'::jsonb)" >/dev/null
    wait "$pa" || true; wait "$pb" || true
    if [ "$modo" = controle ]; then eq "D4.W3 controle: aviso de pedido que espera as travas ⇒ reservado" "$(cat "$out")" "reservado"
    else eq "D4.W4 parada SEM telefone durante a espera do aviso de pedido ⇒ recusa sob as travas" "$(cat "$out")" "vaga_recusada:parada_sem_telefone"; fi
  done
}
# revisão do PR-6: só a releitura de consentimento (PARAR do próprio destino, opt_out) e da supressão por compra — cada
# sabotagem cai pelo SEU teste, com o controle na mesma invocação
check_d4_releitura_consent() { MODOS_ESPERA="controle proprio optout" check_d4_espera; }
check_d4_releitura_compra() { MODOS_ESPERA="controle compra" check_d4_espera; }
check_d4_reparos() { # D3 achados 8 e 9
  base
  q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id)
     VALUES ('ofertas', '37988887777', '2030-01-01', 'inbound_parar', 'lg1');
     INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-7777')" >/dev/null
  eq "D4.X1 fato legado só de 'ofertas' (futuro, congelado sem o cliente) ⇒ a reentrega completa sem 40001 (achado 8)" \
     "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_inbound_registrar('lg1', '5537988887777', 'text', 'PARAR', NULL, '2030-01-01', NULL, true)\$q\$)")/$(revs 37988887777)" "OK/2|ofertas,status_pedido"
  base
  q "INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('33987654321', 'opt_in');
     INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp)
       SELECT id, 'fr1', 'in', 'system', NULL, now() - interval '1 hour' FROM public.whatsapp_conversations WHERE phone_key = '33987654321'" >/dev/null
  wbr fr1 33987654321 STOP
  reg fr1 33987654321 STOP >/dev/null
  eq "D4.X2 reaplicação estrangeira em conversa antiga ⇒ a canônica existe e vai a opt_out (achado 9)" \
     "$(q "SELECT COALESCE(string_agg(phone_key || ':' || opt_in_status, ',' ORDER BY phone_key COLLATE \"C\"), '-') FROM public.whatsapp_conversations WHERE phone_key IN ('33987654321', '+33987654321')")/$(abertas)" "+33987654321:opt_out,33987654321:opt_out/0"
  base
  q "INSERT INTO public.whatsapp_conversations (phone_key, phone_e164, opt_in_status) VALUES ('33987654321', '', 'opt_in');
     INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp)
       SELECT id, 'fr1', 'in', 'system', NULL, now() - interval '1 hour' FROM public.whatsapp_conversations WHERE phone_key = '33987654321'" >/dev/null
  wbr fr1 33987654321 STOP; reg fr1 33987654321 STOP >/dev/null
  eq "D4.X2b ... o legado com E.164 VAZIO ('') também vai a opt_out (Codex D4-r6 #3)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '33987654321'")" "opt_out"
  eq "D4.X3 VOLTAR antigo inédito não reabre (o corte S vem da ocorrência resolvida)" "$(reg fr2 33987654321 VOLTAR "now() - interval '1 minute'")/$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '+33987654321'")" "registrada/opt_out"
  # Codex D4 #4 (inverso): reaberta depois (aqui à mão), a reentrega do fr1 JÁ RESOLVIDO na chave canônica é duplicata —
  # o corpo legado nulo não a faz reaplicar o opt_out
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_in' WHERE phone_key = '+33987654321'" >/dev/null
  wbr fr1 33987654321 STOP
  eq "D4.X4 reentrega estrangeira já resolvida na chave canônica ⇒ duplicata, não desfaz a reabertura (Codex D4 #4)" \
     "$(reg fr1 33987654321 STOP)/$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '+33987654321'")/$(abertas)" "duplicata/opt_in/0"
  # Codex D4 #4: a edge antiga gravou o STOP com corpo (chave antiga, sem a canônica): o corpo não prova a canônica
  base
  q "INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('447700900123', 'opt_out');
     INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp)
       SELECT id, 'fr3', 'in', 'text', 'STOP', now() - interval '1 hour' FROM public.whatsapp_conversations WHERE phone_key = '447700900123'" >/dev/null
  wbr fr3 447700900123 STOP
  reg fr3 447700900123 STOP >/dev/null
  eq "D4.X5 reentrega estrangeira com corpo STOP legado ⇒ a canônica existe em opt_out ANTES de resolver (Codex D4 #4)" \
     "$(q "SELECT COALESCE(string_agg(phone_key || ':' || opt_in_status, ',' ORDER BY phone_key COLLATE \"C\"), '-') FROM public.whatsapp_conversations WHERE phone_key IN ('447700900123', '+447700900123')")/$(abertas)" "+447700900123:opt_out,447700900123:opt_out/0"
}
check_d4_conflito() { # Codex D4 #2: o MESMO id em linhas diferentes são DUAS paradas
  local dois='{"entry":[{"changes":[{"value":{"messages":[{"id":"w11","from":"5537999990001","timestamp":"1797688800","type":"text","text":{"body":"PARAR"}},{"id":"w11","from":"5537977776666","timestamp":"1797688800","type":"text","text":{"body":"PARAR"}}]}}]}]}'
  local oc="SELECT string_agg(split_part(ocorrencia, ':', 1) || '@' || chave || '@' || (resolvida_em IS NULL)::text, ',' ORDER BY posicao) FROM public.whatsapp_inbound_paradas"
  base; q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$dois'::jsonb)" >/dev/null
  eq "D4.E1 mesmo id em outra linha no mesmo bruto ⇒ ocorrência própria 'conflito' (aberta)" "$(q "$oc")" "w11@37999990001@true,conflito@37977776666@true"
  eq "D4.E2 a 1ª linha resolve só a SUA ocorrência" "$(reg w11 5537999990001 PARAR)/$(q "$oc")" "registrada/w11@37999990001@false,conflito@37977776666@true"
  # Codex D4-r2 #7: a linha original reaberta depois (aqui à mão) não volta a opt_out pela parada conflitante
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_in' WHERE phone_key = '37999990001'" >/dev/null
  eq "D4.E3 a 2ª linha (duplicata pelo id) não resolve nada: o conflito segue aberto e veta a linha dela" \
     "$(reg w11 5537977776666 PARAR)/$(q "$oc")/$(q "SELECT public.whatsapp_inbound_pendencia('37977776666')")" "duplicata/w11@37999990001@false,conflito@37977776666@true/parada_sem_fato"
  eq "D4.E3b ... e não toca a linha ORIGINAL; a dela vai a opt_out (Codex D4-r2 #7)" \
     "$(q "SELECT string_agg(phone_key || ':' || opt_in_status, ',' ORDER BY phone_key COLLATE \"C\") FROM public.whatsapp_conversations WHERE phone_key IN ('37999990001', '37977776666')")" "37977776666:opt_out,37999990001:opt_in"
  # Codex D4-r2 #5: o conflito é SÓ manual — nem a chamada direta com a própria identidade dele o resolve (1ª e reentrega)
  local ocid; ocid=$(q "SELECT ocorrencia FROM public.whatsapp_inbound_paradas WHERE ocorrencia LIKE 'conflito:%'")
  [ -n "$ocid" ] || ocid='conflito:ausente:0'  # sem conflito (sabotagem do trigger): E1 já ficou vermelho
  reg "$ocid" 5537977776666 PARAR >/dev/null
  eq "D4.E9 registrar chamado com o id 'conflito:…' não resolve o conflito (Codex D4-r2 #5)" \
     "$(q "SELECT (resolvida_em IS NULL)::text FROM public.whatsapp_inbound_paradas WHERE ocorrencia = '$ocid'")" "true"
  reg "$ocid" 5537977776666 PARAR >/dev/null
  eq "D4.E9b ... nem a reentrega (duplicata antecipada)" \
     "$(q "SELECT (resolvida_em IS NULL)::text FROM public.whatsapp_inbound_paradas WHERE ocorrencia = '$ocid'")" "true"
  base; q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$dois'::jsonb)" >/dev/null
  reg w11 5537977776666 PARAR >/dev/null
  eq "D4.E4 ordem inversa: a 2ª linha não grava fatos do id nem resolve a ocorrência da 1ª" "$(q "$oc")/$(revs 37977776666)" "w11@37999990001@true,conflito@37977776666@true/0|-"
  eq "D4.E5 ... e a 1ª linha, depois, registra e resolve SÓ a sua (Codex D4-r2 #7: o conflito não ocupa os fatos)" "$(reg w11 5537999990001 PARAR)/$(abertas)" "registrada/1"
  # entre brutos: o 2º bruto traz o mesmo id por OUTRA linha
  base; wbr w12 5537999990001 PARAR; wbr w12 5537977776666 PARAR
  eq "D4.E6 mesmo id em outra linha em OUTRO bruto ⇒ conflito; o mesmo id na mesma linha (variante) é reentrega" \
     "$(q "$oc" | tr ',' '\n' | sort | tr '\n' ' ')/$(wbr w12 553799990001 PARAR; abertas)" "conflito@37977776666@true w12@37999990001@true /2"
  # fatos LEGADOS do mesmo id em outra linha (edge antiga) não cobrem a ocorrência desta
  base
  q "INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('37977776666', 'opt_out');
     INSERT INTO public.whatsapp_messages (conversation_id, wa_message_id, direction, type, body, wa_timestamp)
       SELECT id, 'lg9', 'in', 'text', 'PARAR', now() - interval '1 hour' FROM public.whatsapp_conversations WHERE phone_key = '37977776666';
     INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id)
       VALUES ('ofertas', '37977776666', now() - interval '1 hour', 'inbound_parar', 'lg9'),
              ('status_pedido', '37977776666', now() - interval '1 hour', 'inbound_parar', 'lg9')" >/dev/null
  wbr lg9 5537999990001 PARAR
  reg lg9 5537999990001 PARAR >/dev/null
  eq "D4.E8 fatos legados do id em OUTRA linha não resolvem a ocorrência desta (fica para o founder)" "$(abertas)" "1"
  # Codex D4-r3 #4: com o conflito ABERTO, um VOLTAR inédito (anterior ao PARAR) não reabre a linha conflitante
  base; q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$dois'::jsonb)" >/dev/null
  reg w11 5537977776666 PARAR >/dev/null; reg w11 5537999990001 PARAR >/dev/null
  reg v-ant 5537977776666 VOLTAR "now() - interval '60 seconds'" >/dev/null
  eq "D4.E10 VOLTAR anterior ao PARAR conflitante não reabre a linha enquanto o conflito está aberto (Codex D4-r3 #4)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37977776666'")" "opt_out"
  # Codex D4-r3 #6: a primária de chave NULL (DDD inexistente, P14) também é OUTRA linha — o desvio pega
  base
  q "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"messages\":[{\"id\":\"w13\",\"from\":\"552099990001\",\"timestamp\":\"1797688800\",\"type\":\"text\",\"text\":{\"body\":\"PARAR\"}},{\"id\":\"w13\",\"from\":\"553799990002\",\"timestamp\":\"1797688800\",\"type\":\"text\",\"text\":{\"body\":\"PARAR\"}}]}}]}]}'::jsonb)" >/dev/null
  eq "D4.E11 primária de chave NULL: a outra linha cai no desvio (sem ocupar os fatos do id) (Codex D4-r3 #6)" \
     "$(q "SELECT count(*) FILTER (WHERE chave IS NULL) || '/' || count(*) FILTER (WHERE ocorrencia LIKE 'conflito:%') FROM public.whatsapp_inbound_paradas")|$(reg w13 553799990002 PARAR)|$(revs 3799990002)" "1/1|duplicata|0|-"
  # Codex D4-r3 #7: a mensagem ORIGINAL do id não era parada (OFERTAS em A): a parada de B não leva A a opt_out
  base
  reg w14 5537999990001 OFERTAS >/dev/null
  local antes; antes=$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")
  wbr w14 5537977776666 PARAR; reg w14 5537977776666 PARAR >/dev/null
  eq "D4.E12 id de mensagem NÃO-parada de outra linha: só a linha da parada vai a opt_out (Codex D4-r3 #7)" \
     "$(q "SELECT string_agg(phone_key || ':' || opt_in_status, ',' ORDER BY phone_key COLLATE \"C\") FROM public.whatsapp_conversations WHERE phone_key IN ('37999990001', '37977776666')")" "37977776666:opt_out,37999990001:$antes"
  # Codex D4-r4 #4: ... nem quando a parada é de número ESTRANGEIRO (o reparo legado só vale para os dígitos sem '+')
  base
  reg w15 5537999990001 OFERTAS >/dev/null
  antes=$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")
  wbr w15 447700900123 PARAR; reg w15 447700900123 PARAR >/dev/null
  eq "D4.E13 STOP estrangeiro com o id de mensagem BR não-parada: a linha BR fica como estava (Codex D4-r4 #4)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "$antes"
  # Codex D4-r5 #3: '+55 33 98765-4321' (chave 33987654321, com E.164) × francês '+33987654321' (dígitos iguais à chave)
  base
  reg w16 5533987654321 OFERTAS >/dev/null
  antes=$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '33987654321'")
  wbr w16 33987654321 PARAR; reg w16 33987654321 PARAR >/dev/null
  eq "D4.E14 dígitos do estrangeiro = chave BR com E.164 gravado: não é o legado, a linha BR fica (Codex D4-r5 #3)" \
     "$(q "SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '33987654321'")" "$antes"
}
check_d4_snapshot() { # Codex D4 #1: a releitura final é UMA consulta num snapshot — tudo o que ela chama é STABLE/IMMUTABLE
  # Codex D4-r2 #8: presença E volatilidade (a consulta que falha devolve vazio ≠ "16/0")
  eq "D4.N1 veto final, gate e leitura do destino STABLE; nada VOLATILE na árvore de chamadas (22 funções presentes)" \
     "$(q "SELECT count(*) || '/' || count(*) FILTER (WHERE p.provolatile = 'v')
             FROM pg_catalog.pg_proc p
            WHERE p.oid IN ('public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz)'::regprocedure,
                            'public.whatsapp_reserva_gate_destino(text,uuid,uuid,boolean)'::regprocedure,
                            'public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)'::regprocedure,
                            'public.whatsapp_inbound_pendencia(text)'::regprocedure,
                            'public.whatsapp_inbound_pendencia_cliente(uuid)'::regprocedure,
                            'public.whatsapp_inbound_pendencia_linha(text)'::regprocedure,
                            'public.whatsapp_inbound_linha_descoberta(text)'::regprocedure,
                            'public.whatsapp_inbound_corte(text[],uuid[])'::regprocedure,
                            'public.whatsapp_vinculos_largos(text)'::regprocedure,
                            'public.whatsapp_tier_24h(text[],text,timestamptz)'::regprocedure,
                            'public.whatsapp_phone_candidates(text)'::regprocedure,
                            'public.whatsapp_chave_telefone(text)'::regprocedure,
                            'public.whatsapp_consentimento_vigente(text,text,uuid)'::regprocedure,
                            'private.whatsapp_consentimento_revogado(text,text,uuid,timestamptz)'::regprocedure,
                            'private.whatsapp_consentimento_variantes(text)'::regprocedure,
                            'private.whatsapp_consentimento_chave_e164(text)'::regprocedure,
                            'private.whatsapp_consentimento_chave(text)'::regprocedure,
                            'private.whatsapp_consentimento_clientes_do_telefone(text)'::regprocedure,
                            'public.wa_is_stop_keyword(text)'::regprocedure,
                            'public.whatsapp_disparo_rota_vaga_leitura(uuid,text,uuid,text,timestamptz)'::regprocedure,
                            'public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer,text)'::regprocedure,
                            'public.whatsapp_reserva_pedido_cliente(text,jsonb)'::regprocedure)")" "22/0"
  # Codex D4-r4 #1/#2: nenhum relógio próprio na árvore da consulta final (o instante é o p_ref, um só)
  eq "D4.N2 leitura da vaga, destino, tier, veto e elegibilidade sem now()/clock_timestamp() (só o instante passado)" \
     "$(q "SELECT count(*) FROM pg_catalog.pg_proc p
            WHERE p.oid IN ('public.whatsapp_disparo_rota_vaga_leitura(uuid,text,uuid,text,timestamptz)'::regprocedure,
                            'public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)'::regprocedure,
                            'public.whatsapp_tier_24h(text[],text,timestamptz)'::regprocedure,
                            'public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz)'::regprocedure,
                            'public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer,text)'::regprocedure)
              AND (p.prosrc ~* 'now\(\)|clock_timestamp|statement_timestamp|transaction_timestamp|current_(date|time)')")" "0"
  # Codex D4-r6 #1: a trava de relação da consulta final é tomada ANTES de v_ref — a espera fica antes do instante.
  # Desde a r9, reservado_em = v_fim (sai depois de qualquer espera), então o efeito observável é a JANELA do tier:
  # um envio de OUTRO destino que vence durante a espera não conta mais se v_ref vem depois dela (sem as pré-travas,
  # v_ref fica antes da espera e o envio ainda ocupa a única vaga ⇒ cap_meta: recusa falsa, custo de vivacidade).
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K2', 'status:k2', 'sent', clock_timestamp() - interval '24 hours' + interval '30 seconds',
                     clock_timestamp() - interval '24 hours' + interval '30 seconds')" >/dev/null
  eq "D4.W11 controle: envio de outro destino ainda na janela ocupa a única vaga ⇒ cap_meta" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "cap_meta"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K2', 'status:k2', 'sent', clock_timestamp() - interval '24 hours' + interval '1.5 seconds',
                     clock_timestamp() - interval '24 hours' + interval '1.5 seconds')" >/dev/null
  ( P -q -c "BEGIN" -c "LOCK TABLE public.route_disparo_config IN ACCESS EXCLUSIVE MODE" -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pl=$!
  sleep 0.6
  local rw; rw=$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")
  wait "$pl" || true
  eq "D4.W11b espera pela trava da consulta final fica ANTES do instante de referência ⇒ envio vencido na espera não conta (Codex D4-r6 #1)" \
     "$rw" "reservado"
  # Codex D4-r8: a inclusão do destino no tier que VENCE durante uma espera DEPOIS de v_ref (leitura aninhada travada)
  # deixa de dispensá-lo — v_fim reconfere a fronteira sobre o lido. 1-toque da proposta, com a espera injetada logo depois de v_ref
  # (até o lote 12 do scanner o caso usava um 3º template com origem 'rota', par que a lista fechada passou a recusar).
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:c2', 'sent');
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K1', 'status:k1', 'sent', now() - interval '24 hours' + interval '30 seconds',
                     now() - interval '24 hours' + interval '30 seconds')" >/dev/null
  eq "D4.W12 controle: o destino já contado (inclusão viva) não gasta vaga ⇒ reservado" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:c2', 'sent');
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K1', 'status:k1', 'sent', now() - interval '24 hours' + interval '3.5 seconds',
                     now() - interval '24 hours' + interval '3.5 seconds')" >/dev/null
  instr 5 ""
  rw=$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")
  desinstr
  eq "D4.W12b inclusão do destino vencida DURANTE a espera depois de v_ref ⇒ não dispensa mais ⇒ cap_meta (Codex D4-r8)" "$rw" "cap_meta"
  # revisão do PR-6: corte do motor e virada do dia, EXECUTANDO. A espera depois de v_ref é injetada (instr: pg_sleep logo
  # depois de v_ref — o cenário do Codex D4-r8); a virada usa um fuso de teste (INTERVAL) com a meia-noite ~1-2 s à
  # frente, só na linha da reconferência. Controle: a mesma instrumentação com a fronteira longe ⇒ reservado.
  base; resv "$C1" >/dev/null; instr 4 ""
  eq "D4.W13 controle: motor com espera pós-v_ref, corte longe ⇒ reservado" "$(motor_final "$C1")" "reservado"
  desinstr
  base; resv "$C1" >/dev/null
  q "UPDATE public.route_disparo_config SET disparo_corte = ((clock_timestamp() + interval '1.5 seconds') AT TIME ZONE 'America/Sao_Paulo')::time" >/dev/null
  instr 4 ""
  eq "D4.W13b motor: o corte da janela passa DURANTE a espera pós-v_ref ⇒ fora_da_janela (revisão PR-6)" "$(motor_final "$C1")" "vaga_recusada:fora_da_janela"
  desinstr
  base; instr 4 "$(q "SELECT ((86400 - floor(extract(epoch FROM clock_timestamp()))::bigint % 86400 - 3600 + 43200) % 86400) - 43200")"
  eq "D4.W14 controle: proposta com espera pós-v_ref, meia-noite (fuso de teste) longe ⇒ reservado" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  desinstr
  base; o=$(fuso_vespera); instr 4 "$o"; ate_vespera "$o"
  eq "D4.W14b proposta: o dia vira DURANTE a espera pós-v_ref ⇒ prazo_divergente (revisão PR-6)" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:prazo_divergente"
  desinstr
  # Codex D4-r10 #2: fora da proposta (hoje, só o aviso de pedido), a virada do dia na espera pós-v_ref recusa RETENTÁVEL — com motivo PRÓPRIO
  # (WT432 ⇒ virada_do_dia, migration 20261222030000; antes saía como teto_excedido)
  base; instr 4 "$(q "SELECT ((86400 - floor(extract(epoch FROM clock_timestamp()))::bigint % 86400 - 3600 + 43200) % 86400) - 43200")"
  k=$(stp 220)
  eq "D4.W20 controle: aviso de pedido com espera pós-v_ref, meia-noite (fuso de teste) longe ⇒ reservado" "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  desinstr
  base; k=$(stp 221); o=$(fuso_vespera); instr 4 "$o"; ate_vespera "$o"
  eq "D4.W20b aviso de pedido: o dia vira DURANTE a espera pós-v_ref ⇒ recusa retentável, nada gravado (Codex D4-r10 #2)" \
     "$(tpl "$k" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)/$(q "SELECT count(*) FROM public.whatsapp_template_sends WHERE dedupe_key = '$k'")" "virada_do_dia/0"
  desinstr
  # Codex D4-r10 #1: o portão do motor reconfere a dispensa pelo limite inferior (retry recente sobre 1ª reserva vencida)
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:c2', 'sent');
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K1', 'status:k1', 'sent', now() - interval '2 hours', now() - interval '1 hour')" >/dev/null
  eq "D4.W21 controle: portão do motor com a inclusão do destino viva ⇒ não cobra vaga nova" "$(resv "$C1")" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:c2', 'sent');
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K1', 'status:k1', 'sent', now() - interval '25 hours', now() - interval '1 hour')" >/dev/null
  eq "D4.W21b portão do motor: retry recente sobre 1ª reserva vencida ⇒ a dispensa não vale ⇒ cap_meta (Codex D4-r10 #1)" "$(resv "$C1")" "cap_meta"
  # Codex D4-r11 #2: a vaga do ledger conta pelo limite SUPERIOR (decidido_ate), não pelo início da transação
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null; resv "$C1" >/dev/null
  q "UPDATE public.whatsapp_disparo_rota_log SET criado_em = now() - interval '25 hours', decidido_ate = now() - interval '25 hours'" >/dev/null
  eq "D4.W22 controle: vaga do ledger com os dois limites há 25h ⇒ já saiu do tier ⇒ reservado" "$(resv "$C2")" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null; resv "$C1" >/dev/null
  q "UPDATE public.whatsapp_disparo_rota_log SET criado_em = now() - interval '25 hours', decidido_ate = now() - interval '23 hours'" >/dev/null
  eq "D4.W22b vaga do ledger iniciada há 25h mas decidida há 23h ⇒ ainda ocupa o tier ⇒ cap_meta (Codex D4-r11 #2)" "$(resv "$C2")" "cap_meta"
  # Codex D4-r11 #1: o portão lê o limite e a ocupação num SÓ snapshot. A contagem é instrumentada com uma espera; durante
  # ela o master baixa o tier e um envio vira recusa provada — o portão decide pelo estado ANTERIOR, inteiro (cap_meta).
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:b', 'sent'), ('+5537911112222', 'status:c', 'queued');
           CREATE TABLE IF NOT EXISTS public.t_def_tier (def text); TRUNCATE public.t_def_tier;
           INSERT INTO public.t_def_tier SELECT pg_catalog.pg_get_functiondef('public.whatsapp_tier_24h'::regproc)" >/dev/null
  q "DO \$d\$ BEGIN EXECUTE replace((SELECT def FROM public.t_def_tier), 'BEGIN
  RETURN QUERY', 'BEGIN
  PERFORM pg_catalog.pg_sleep(3);
  RETURN QUERY'); END \$d\$" >/dev/null
  ( resv "$C1" > "$SAB/w23.out" 2>&1 ) & pb=$!
  sleep 1.2
  q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
     UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = true WHERE dedupe_key = 'status:c'" >/dev/null
  wait "$pb" || true
  q "DO \$d\$ BEGIN EXECUTE (SELECT def FROM public.t_def_tier); END \$d\$" >/dev/null
  eq "D4.W23 portão: limite e ocupação do MESMO estado (2/2) apesar da mudança durante a leitura ⇒ cap_meta (Codex D4-r11 #1)" "$(cat "$SAB/w23.out")" "cap_meta"
  # Codex D4-r12 #1: a vaga em voo do motor OCUPA o tier mas não dispensa OUTRA dedupe do mesmo destino
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 3;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:b', 'sent')" >/dev/null
  resv "$C1" >/dev/null
  eq "D4.W24 controle: vaga em voo de A + B, tier 3 ⇒ outra dedupe de A cabe ⇒ reservado" "$(tplp "$(q "SELECT (date '$D' + 7)::text")")" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:b', 'sent')" >/dev/null
  resv "$C1" >/dev/null
  eq "D4.W24b vaga em voo de A não dispensa outra dedupe de A (tier 2 cheio com B + a vaga) ⇒ cap_meta (Codex D4-r12 #1)" "$(tplp "$(q "SELECT (date '$D' + 7)::text")")" "cap_meta"
  # Codex D4-r12 #2: o portão só cria vaga para a rota de AMANHÃ do dia da decisão
  base; D2=$(q "SELECT ((now() AT TIME ZONE 'America/Sao_Paulo')::date + 2)::text")
  eq "D4.W25 portão com rota que não é a de amanhã ⇒ data_divergente (Codex D4-r12 #2)" \
     "$(q "SELECT resultado FROM public.whatsapp_disparo_rota_reservar('$X', '$D2', '$C1', 'proposta:$C1:$D2', ARRAY['$(kd "$C1")'])")" "data_divergente"
  # Codex D4-r14: as DUAS janelas do prazo, cada uma decidindo um lado da virada do dia entre o início e v_ref
  base; o=$(q "SELECT ((86400 - floor(extract(epoch FROM clock_timestamp()))::bigint % 86400 - 3600 + 43200) % 86400) - 43200")
  instr2 3 "$o"; dt=$(prz "$o" 60)
  eq "D4.W26 controle: proposta no limite (hoje+60) sem virada ⇒ reservado" "$(tplp "$dt")" "reservado"
  desinstr
  base; o=$(fuso_vespera); instr2 3 "$o"; dt=$(prz "$o" 61); ate_vespera "$o"
  eq "D4.W26b hoje+61 do INÍCIO, o dia vira antes de v_ref (= hoje+60 de v_ref) ⇒ a janela CEDO recusa (Codex D4-r14)" "$(tplp "$dt")" "vaga_recusada:prazo_divergente"
  desinstr
  base; o=$(q "SELECT ((86400 - floor(extract(epoch FROM clock_timestamp()))::bigint % 86400 - 3600 + 43200) % 86400) - 43200")
  instr2 3 "$o"; dt=$(prz "$o" 0)
  eq "D4.W27 controle: proposta para hoje sem virada ⇒ reservado" "$(tplp "$dt")" "reservado"
  desinstr
  base; o=$(fuso_vespera); instr2 3 "$o"; dt=$(prz "$o" 0); ate_vespera "$o"
  eq "D4.W27b hoje do INÍCIO, o dia vira antes de v_ref (= ontem de v_ref) ⇒ a janela FINAL recusa (Codex D4-r14)" "$(tplp "$dt")" "vaga_recusada:prazo_divergente"
  desinstr
  # o rótulo 'amanhã' pelo dia de v_ref (migration 20261222180000): a véspera autoriza, a virada na espera recusa
  base; o=$(q "SELECT ((86400 - floor(extract(epoch FROM clock_timestamp()))::bigint % 86400 - 3600 + 43200) % 86400) - 43200")
  instr2 3 "$o"; dt=$(prz "$o" 1)
  eq "D4.W28 controle: 'amanhã' na véspera, sem virada ⇒ reservado" "$(tpla "$dt")" "reservado"
  desinstr
  base; o=$(fuso_vespera); instr2 3 "$o"; dt=$(prz "$o" 1); ate_vespera "$o"
  eq "D4.W28b 'amanhã' na véspera, o dia vira antes de v_ref (= hoje de v_ref) ⇒ prazo_divergente" "$(tpla "$dt")" "vaga_recusada:prazo_divergente"
  desinstr
  # Codex D4-r9 #1/#2: o que se GRAVA é o limite superior (v_fim): reservado_em (contagem das próximas decisões) e o dia
  # do contador; a dispensa do próprio destino usa o limite inferior (created_at)
  base; instr 2 ""
  eq "D4.W18 reserva com espera pós-v_ref grava reservado_em = v_fim (limite superior) (Codex D4-r9 #1)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")/$(q "SELECT reservado_em - created_at >= interval '1.5 seconds' FROM public.whatsapp_template_sends WHERE dedupe_key = '$(dk "$C1")'")" "reservado/t"
  desinstr
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K2', 'status:c2', 'sent');
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
             VALUES ('+55$K1', 'status:k1', 'sent', now() - interval '24 hours' + interval '1.5 seconds', now())" >/dev/null
  instr 3 ""
  eq "D4.W19 retry recente com 1ª reserva quase vencida: a dispensa do destino vale pelo limite INFERIOR ⇒ cap_meta (Codex D4-r9 #1)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "cap_meta"
  desinstr
  # Codex D4-r4 #5: no motor, os motivos da vaga precedem a proposta incerta (o classificador do lote depende deles)
  base; resv "$C1" >/dev/null
  q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55$K1', 'proposta:$C1:2026-01-01', 'queued');
     UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = false" >/dev/null
  eq "D4.W10 motor: chave desligada precede a proposta incerta do 1-toque (Codex D4-r4 #5)" "$(motor_final "$C1")" "vaga_recusada:chave_desligada"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-0000')" >/dev/null
  # até o lote 12 do scanner estes três usavam a origem 'manual' com um 3º template — par que a lista fechada recusa
  # (check_lista_fechada). O que eles guardavam segue valendo no 1-toque da proposta: parada aberta em outro telefone
  # do cliente e linha em opt_out barram a reserva.
  eq "D4.M0 controle: 1-toque sem pendência reserva" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-0000')" >/dev/null
  wbr wm1 5537988880000 PARAR
  eq "D4.M1 1-toque com parada aberta em OUTRO telefone do cliente ⇒ recusa (Codex D4 #6)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:parada_sem_fato_cliente"
  base; q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
  eq "D4.M2 1-toque na linha em opt_out (sem pendência: os fatos já resolveram) ⇒ recusa (Codex D4-r2 #6)" \
     "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "vaga_recusada:opt_out"
}
check_d4_congelado() { # Codex D4-r2 #1: o alcance de TODAS as paradas do bruto num snapshot (a espera no ON CONFLICT não o fura)
  local t0 t1 i
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 97777-6666')" >/dev/null
  local w='{"entry":[{"changes":[{"value":{"messages":[{"id":"cw","from":"553799990002","timestamp":"1797688800","type":"text","text":{"body":"PARAR"}}]}}]}]}'
  local tres='{"entry":[{"changes":[{"value":{"messages":[{"id":"cx","from":"5537988887777","timestamp":"1797688800","type":"text","text":{"body":"PARAR"}},{"id":"cw","from":"553799990002","timestamp":"1797688800","type":"text","text":{"body":"PARAR"}},{"id":"cy","from":"5537977776666","timestamp":"1797688800","type":"text","text":{"body":"PARAR"}}]}}]}]}'
  ( P -q -c "BEGIN" -c "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$w'::jsonb)" -c "SELECT pg_sleep(4)" -c "COMMIT" >/dev/null 2>&1 ) & t0=$!
  for i in $(seq 1 200); do
    [ "$(q "SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE query LIKE '%pg_sleep(4)%' AND pid <> pg_backend_pid()")" -gt 0 ] && break; sleep 0.05; done
  ( P -q -c "INSERT INTO public.whatsapp_webhook_events (payload) VALUES ('$tres'::jsonb)" >/dev/null 2>&1 ) & t1=$!
  for i in $(seq 1 200); do  # o bruto de 3 espera no ON CONFLICT de 'cw'
    [ "$(q "SELECT count(*) FROM pg_catalog.pg_locks WHERE NOT granted AND locktype = 'transactionid'")" -gt 0 ] && break; sleep 0.05; done
  q "UPDATE public.customer_contacts SET phone = '(37) 98888-7777' WHERE customer_user_id = '$C1' AND phone = '(37) 97777-6666'" >/dev/null
  wait "$t0" || true; wait "$t1" || true
  eq "D4.K1 correção cadastral (Y→X) durante a espera do bruto: a ocorrência de Y congelou C1 (Codex D4-r2 #1)" \
     "$(q "SELECT string_agg(ocorrencia || ':' || ('$C1' = ANY (alcance))::text, ',' ORDER BY posicao) FROM public.whatsapp_inbound_paradas WHERE ocorrencia IN ('cx', 'cy')")" "cx:false,cy:true"
}
check_d4_reconciliar() { # D4 §9.7: o reconciliar conta as ABERTAS (tráfego pela caminhada tipada)
  base_ib; q "UPDATE public.whatsapp_disparo_rota_config SET inbound_desde = now() - interval '1 hour', inbound_reconciliado_em = NULL" >/dev/null
  wbr w40 553799990001 PARAR "now() - interval '2 hours'"
  q "INSERT INTO public.whatsapp_webhook_events (payload, received_at) VALUES ('{\"entry\":[{\"changes\":[{\"value\":{\"statuses\":[{\"id\":\"o1\",\"status\":\"read\"}]}}]}]}'::jsonb, now() - interval '50 minutes')" >/dev/null
  eq "D4.C1 parada aberta (anterior ao marco) ⇒ não pronto; statuses na troca não é tráfego nem erro" \
     "$(q "SELECT r.trafego_na_troca || '|' || r.paradas_sem_fato || '|' || r.pronto FROM public.whatsapp_inbound_reconciliar(now() - interval '30 minutes', true) r")" "0|1|false"
  # Codex D4 #5: o procedimento da §9.7 — UMA ocorrência, a aberta, pelo id e pelo evento (nunca em massa)
  eq "D4.C2a resolução manual individual devolve a ocorrência resolvida" \
     "$(q "UPDATE public.whatsapp_inbound_paradas SET resolvida_em = now() WHERE ocorrencia = 'w40'
             AND evento_id = (SELECT evento_id FROM public.whatsapp_inbound_paradas WHERE ocorrencia = 'w40') AND resolvida_em IS NULL
           RETURNING ocorrencia")" "w40"
  eq "D4.C2 controle: o founder resolve à mão ⇒ pronto" "$(q "SELECT r.pronto::text FROM public.whatsapp_inbound_reconciliar(now() - interval '30 minutes', true) r")" "true"
}

TODOS=(check_lista_fechada check_calendario_manual check_calendario_reenvio check_calendario_motor check_calendario_espera check_feliz check_chave check_default_desligado check_template check_piloto check_cap_dia check_cap_meta
       check_tier_fino check_consentimento check_cap_meta_distinto check_dup check_concorrencia check_acl check_rls check_supressao check_cadencia
       check_conversa check_linhas check_cron check_candidatos check_p0_canonica check_p0_compartilhado check_p0_vaga
       check_p0_tier_comum check_p0_corrida_comum check_cadencia_retry check_chave_telefone check_inbound
       check_inbound_corrida check_p0_cadastro_canonico check_janela_agenda check_consentimento_reserva check_consentimento_corrida
       check_status_pedido check_proposta_cliente check_inbound_r7 check_inbound_r8 check_inbound_r9 check_inbound_r10 check_inbound_r11 check_inbound_r12 check_inbound_r13 check_r15 check_reserva_r11 check_deadlock_reserva check_b_perm check_b_casos check_b_gate check_b_gatilhos check_b_prontidao check_b_posfato check_d4_paridade check_d4_fluxo check_d4_alcance check_d4_espera check_d4_reparos check_d4_conflito check_d4_snapshot check_d4_congelado check_d4_reconciliar)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"
# iteração local: SO_CONTROLE=1 pula a falsificação (NUNCA é evidência de entrega — a prova é a invocação completa)
if [ "${SO_CONTROLE:-0}" = 1 ]; then [ "$FAIL" = 0 ] && exit 0 || exit 1; fi

# ══════════════════════════════════════════════════════════════════
# ZONA 5 — FALSIFICAÇÃO (espelho em $SAB; nunca supabase/migrations/). Controle verde na MESMA invocação.
# Cada sabotagem: UMA camada; o check-alvo TEM de ficar vermelho; restaura reaplicando a migration.
# O PRE recusaria o espelho (corpo ≠ md5 do arquivo): derrubo as 2 funções antes de aplicá-lo.
# ══════════════════════════════════════════════════════════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
# derruba: tira as funções deste arquivo e devolve a reserva comum ao corpo VIVO do PR-1 (o PRE só aceita ele)
derruba() { q "DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]);
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer,text);
               DROP FUNCTION IF EXISTS public.whatsapp_vinculos_largos(text);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_corte(text[],uuid[]);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_pendencia(text);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_pendencia_linha(text);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_reconciliar(timestamptz,boolean);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_pendencia_cliente(uuid);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_linha_descoberta(text);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_paradas_do_bruto() CASCADE;
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_eh_parada(jsonb);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_msg_valida(jsonb);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_itens(jsonb);
               DROP FUNCTION IF EXISTS public.whatsapp_messages_guarda_evidencia() CASCADE;
               DROP FUNCTION IF EXISTS public.whatsapp_conversations_guarda_evidencia() CASCADE;
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_destino(uuid,text[]);
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz);
               DROP FUNCTION IF EXISTS public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz);
               DROP FUNCTION IF EXISTS public.whatsapp_reserva_gate_destino(text,uuid,uuid,boolean);
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_vaga_leitura(uuid,text,uuid,text,timestamptz);
               DROP FUNCTION IF EXISTS public.whatsapp_reserva_pedido_cliente(text,jsonb);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_mesma_linha(text,text);
               DROP FUNCTION IF EXISTS public.whatsapp_tier_24h(text[],text,timestamptz);
               DROP FUNCTION IF EXISTS public.whatsapp_phone_candidates(text);
               DROP FUNCTION IF EXISTS public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean);
               DROP FUNCTION IF EXISTS public.whatsapp_chave_telefone(text);
               DROP FUNCTION IF EXISTS public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid);" >/dev/null
            P -q -f "$VELHA"; }
# restaura: os CINCO arquivos reais, na ordem de prod
restaura() { derruba; P -q -1 -f "$MIG" >/dev/null; P -q -1 -f "$MIG_VIRADA" >/dev/null; P -q -1 -f "$MIG_AMANHA" >/dev/null; P -q -1 -f "$MIG_CALENDARIO" >/dev/null; P -q -1 -f "$MIG_LISTA" >/dev/null; }
# aplica_espelho: $SAB/m.sql sem o PÓS (o md5 do corpo sabotado não bate, por desenho) sobre o banco sem as funções
aplica_espelho() {
  python3 - "$SAB/m.sql" <<'PY'
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
i = t.index("DO $pos$")
open(p, "w", encoding="utf-8").write(t[:i])
PY
  derruba
  P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1
}
# EXIGE=<rótulo>: o assert nomeado (rótulo INTEIRO: CAL1 não casa CAL10) TEM de estar entre os vermelhos
# VERDE=<rótulo>: o controle que a sabotagem NÃO pode derrubar (senão ela é mais larga do que diz)
sabota() { # rótulo check velho novo [velho2 novo2] — o 2º par é para camada que só cai com as DUAS peças
  local rot="$1" chk="$2"
  espelho "$3" "$4"
  if [ $# -ge 6 ]; then python3 - "$SAB/m.sql" "$5" "$6" <<'PY'
import sys
p, velho, novo = sys.argv[1:4]
t = open(p, encoding="utf-8").read()
if t.count(velho) != 1:
    sys.exit(f"espelho2: '{velho[:60]}' aparece {t.count(velho)}x (precisa 1)")
open(p, "w", encoding="utf-8").write(t.replace(velho, novo))
PY
  fi
  if ! aplica_espelho; then
    echo "  ⚠️  $rot: espelho não aplicou — $(grep -m1 ERROR "$SAB/s.log" | head -c 300)"; FAIL=$((FAIL+1)); restaura; return
  fi
  local f0=$FAIL p0=$PASS; VERMELHOS=""; QUIETO=1; "$chk"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then
    case "$VERMELHOS|" in
      *"|${VERDE:-nenhum}|"*) echo "  ❌ $rot: derrubou também o controle $VERDE (${VERMELHOS#|})"; FAIL=$((f0+1)); PASS=$p0;;
      *"|${EXIGE:+$EXIGE|}"*) echo "  ✅ $rot: $chk ficou VERMELHO em ${VERMELHOS#|}"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1));;
      *) echo "  ❌ $rot: vermelho em ${VERMELHOS#|}, mas não em $EXIGE"; FAIL=$((f0+1)); PASS=$p0;;
    esac
  else echo "  ❌ $rot: $chk continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  restaura
}
# parte da $MIG crua: a pós-condição sob prova é a dela, e o PÓS dela recusaria o corpo da virada (vermelho pelo motivo errado)
sabota_aplica() { # rótulo velho novo — a pós-condição TEM de abortar
  ORIGEM="$MIG" espelho "$2" "$3"
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1))
  else case "$(cat "$SAB/s.log")" in *"POS FALHOU"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: falhou por outro motivo — $(head -c 300 "$SAB/s.log")"; FAIL=$((FAIL+1));; esac; fi
}

# controle DENTRO da falsificação: a base sem sabotagem, pelo MESMO caminho (espelho + derruba), deixa TODOS os checks verdes.
# Sem ele, um assert vermelho por causa do espelho aprovaria qualquer sabotagem.
cp "$BASE" "$SAB/m.sql"
aplica_espelho || { echo "controle: a base sem sabotagem não aplicou — $(grep -m1 ERROR "$SAB/s.log" | head -c 300)"; exit 1; }
f0=$FAIL; p0=$PASS; VERMELHOS=""; QUIETO=1; for c in "${TODOS[@]}"; do "$c"; done; QUIETO=0
[ "$FAIL" = "$f0" ] || { echo "controle do espelho vermelho em ${VERMELHOS#|}: falsificação não roda"; exit 1; }
echo "  ✅ controle do espelho: base sem sabotagem, $((PASS-p0)) asserts verdes"; PASS=$p0
restaura

sabota "S1 portão ignora a chave" check_chave \
  "  IF v_cfg.envio_ativo IS NOT TRUE THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  SELECT t.ativo" "  IF false THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  SELECT t.ativo" \
  "  IF v_cfg.envio_ativo IS NOT TRUE THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  -- Revalida" "  IF false THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  -- Revalida"
sabota "S2 portão ignora o piloto" check_piloto "  IF (v_cfg.modo_geral OR p_customer_user_id = ANY (v_cfg.piloto_clientes)) IS NOT TRUE THEN" "  IF false THEN"
sabota "S3 portão sem trava advisory" check_concorrencia "  PERFORM pg_advisory_xact_lock(hashtextextended('whatsapp_disparo_rota_reservar', 0));" "  PERFORM 1;"
sabota "S4 tier ignora o envio incerto" check_cap_meta "       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe" "       AND t.status <> 'failed'
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe"
sabota "S5 tier ignora a vaga em voo" check_cap_meta "     WHERE l.decisao IN ('reservado','incerto') AND l.decidido_ate >= p_ref - interval '24 hours'" "     WHERE false"
sabota "S6 supressão fora do universo canônico (orçamento vira compra)" check_supressao \
  "     WHERE so.customer_user_id IN (SELECT cid FROM alvo)
       AND so.status NOT IN ('cancelado','rascunho','pendente','orcamento')" "     WHERE so.customer_user_id IN (SELECT cid FROM alvo)
       AND so.status NOT IN ('cancelado','rascunho','pendente')"
sabota "S7 supressão ignora venda sem data" check_supressao \
  "max(COALESCE(so.order_date_kpi, (so.created_at AT TIME ZONE 'America/Sao_Paulo')::date)) AS ultima" "max(so.order_date_kpi) AS ultima"
sabota "S8 cadência ignora o envio em voo (queued)" check_cadencia \
  "     WHERE NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       -- a reserva FINAL" \
  "     WHERE t.status IN ('sent','delivered','read')
       -- a reserva FINAL"
sabota "S9 cadência ignora a vaga do motor" check_cadencia \
  "       AND l.decisao IN ('reservado','enviado','incerto')
       AND l.dedupe_key IS DISTINCT FROM p_ignorar_dedupe" \
  "       AND false
       AND l.dedupe_key IS DISTINCT FROM p_ignorar_dedupe"
sabota "S10 portão não confere envio manual" check_dup "  IF EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key" "  IF false AND EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key"
sabota "S12 portão ignora o dono do telefone" check_consentimento \
  "WHERE c.phone_key = ANY (v_keys) AND c.customer_user_id IS DISTINCT FROM p_customer_user_id) THEN" "WHERE false) THEN"
sabota "S19 consentimento lido numa VARIANTE do telefone (P0-1)" check_p0_canonica \
  "  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[1], 'ofertas', p_customer_user_id) THEN" \
  "  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[cardinality(v_keys)], 'ofertas', p_customer_user_id) THEN"
sabota "S20 legal hold só na linha do opt-in (P0-1)" check_p0_canonica \
  "              WHERE c.phone_key = ANY (v_keys) AND c.legal_hold IS TRUE) THEN" "              WHERE false) THEN"
sabota "S21 dono só pela conversa, cadastro alheio em formato livre ignorado (P0-2)" check_p0_compartilhado \
  "         AND (public.whatsapp_phone_candidates(pr.phone) && v_var" \
  "         AND (false"
sabota "S22 reserva comum não relê a chave (P0-4)" check_p0_vaga "  ELSIF v_mcfg.envio_ativo IS NOT TRUE THEN" "  ELSIF false THEN"
sabota "S23 reserva comum não relê o piloto (P0-4)" check_p0_vaga \
  "  ELSIF (v_mcfg.modo_geral OR v_vaga.customer_user_id = ANY (v_mcfg.piloto_clientes)) IS NOT TRUE THEN" "  ELSIF false THEN"
sabota "S24 proposta automática não exige vaga (P0-4)" check_p0_vaga \
  "  v_motor    boolean := (p_origem = 'proposta' AND p_disparado_por IS NULL);" "  v_motor    boolean := false;"
sabota "S25 reserva comum não confere a conversa da vaga (P0-4)" check_p0_vaga \
  "          WHERE c.id = p_conversation_id AND c.phone_key = v_vaga.phone_key" "          WHERE true"
sabota "S26 portão de consentimento não confere o destino do POST (P0-4)" check_p0_vaga \
  "         OR pg_catalog.regexp_replace(COALESCE(p_phone_e164, ''), '\D', '', 'g') IS DISTINCT FROM ('55' || v_chave) THEN
        v_motivo := 'destino_divergente';
      ELSE" \
  "         THEN
        v_motivo := 'destino_divergente';
      ELSE"
sabota "S27 vaga consumida pode autorizar de novo (P0-4)" check_p0_vaga "      ELSIF v_vaga.send_id IS NOT NULL THEN" "      ELSIF false THEN"
sabota "S28 reserva comum fora do tier (P0-5)" check_p0_tier_comum "    IF p_origem IN ('proposta', 'rota') THEN
      IF v_cap IS NULL THEN" "    IF false THEN
      IF v_cap IS NULL THEN"
sabota "S29 reserva comum sem a trava do motor (P0-5)" check_p0_corrida_comum \
  "  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_disparo_rota_reservar', 0));" "  PERFORM 1;"
sabota "S31 normalizador não tira o 0055 (r3 P0-4)" check_candidatos "  d := regexp_replace(d, '^0+', '');
  IF length(d) > 11" "  IF length(d) > 11"
sabota "S33 reserva final ignora o PARAR por outro telefone (r3 P0-8)" check_p0_vaga \
  "              WHERE c.customer_user_id = p_customer_user_id AND c.opt_in_status = 'opt_out') THEN" "              WHERE false) THEN" \
  "WHERE c.customer_user_id = p_cliente AND c.opt_in_status = 'opt_out') THEN" "WHERE false) THEN"
sabota "S34 tier desconta por variante (r3 P0-6)" check_p0_tier_comum \
  "                 max(tudo.em_inf) FILTER (WHERE tudo.chave = p_phone_keys[1]) + interval '24 hours' AS ate" \
  "                 max(tudo.em_inf) FILTER (WHERE tudo.chave = ANY (p_phone_keys)) + interval '24 hours' AS ate"
sabota "S35 origem declarada dispensa vaga do template de proposta (r3 P0-5)" check_p0_vaga \
  "    IF ((p_template_nome = 'colacor_proposta_recompra' AND p_origem = 'proposta')" "    IF ((p_template_nome = 'colacor_proposta_recompra')"
sabota "S42 inbound sem dedupe (reentrega re-transiciona)" check_inbound \
  "  IF FOUND THEN
    -- Codex D4 #2: coberta" \
  "  IF false THEN
    -- Codex D4 #2: coberta"
sabota "S45 1ª conversa sem ON CONFLICT nem trava (r4 P0-1)" check_inbound_corrida \
  "  PERFORM pg_advisory_xact_lock(hashtextextended(
    'whatsapp_inbound:' || (SELECT min(k) FROM unnest(v_variantes) AS k), 0));" "  PERFORM 1;" \
  "    ON CONFLICT (phone_key) DO NOTHING;
    SELECT c.* INTO v_conv" ";
    SELECT c.* INTO v_conv"
sabota "S47 variantes do chamador (r4 P1)" check_p0_cadastro_canonico \
  "  v_keys := public.whatsapp_phone_candidates(p_phone_keys[1]);" "  v_keys := p_phone_keys;"
# S48 (reserva final sem a janela de disparo em v_ref) — APOSENTADA na revisão do PR-6: a camada de vaga_leitura
# (v_ref < corte) é IMPLICADA pela reconferência contra v_fim (v_fim ≥ v_ref ⇒ quem passa no v_fim passa no v_ref), então
# desligá-la sozinha nunca dá vermelho. A autoridade é a reconferência — SB70 (D4.W13b) a derruba sozinha.
sabota "S49 reserva final sem a agenda cancelada (r4 P1)" check_janela_agenda \
  "                 WHERE o.data = v_vaga.data_rota AND o.cancela_rota IS TRUE) THEN" "                 WHERE false) THEN"
sabota "S11 portão ignora o consentimento da tabela única" check_consentimento \
  "  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[1], 'ofertas', p_customer_user_id) THEN" "  IF false THEN"
sabota "S36 portão aceita o consentimento de QUALQUER cliente do telefone" check_consentimento \
  "  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[1], 'ofertas', p_customer_user_id) THEN" \
  "  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[1], 'ofertas', NULL) THEN"
sabota "S32 destino não confere o cadastro do próprio cliente (r3 P0-4)" check_p0_compartilhado \
  "                    AND public.whatsapp_chave_telefone(pr.phone) = v_keys[1]) THEN" "                    OR true) THEN"
sabota "S46 cadastro comparado com QUALQUER candidata (r4 P0-6)" check_p0_cadastro_canonico \
  "                    AND public.whatsapp_chave_telefone(pr.phone) = v_keys[1]) THEN" \
  "                    AND v_keys[1] = ANY (public.whatsapp_phone_candidates(pr.phone))) THEN"
sabota "S40 OFERTAS aceito com pontuação/emoji (r4 P0-3)" check_inbound \
  "    v_aceite := v_br AND v_status = 'opt_in' AND p_tipo = 'text' AND v_palavra = 'OFERTAS'" \
  "    v_aceite := v_br AND v_status = 'opt_in' AND p_tipo = 'text' AND regexp_replace(v_palavra, '[^A-Z]', '', 'g') = 'OFERTAS'"
# S41 VOLTAR sem ordem temporal (r4 P0-2) — APOSENTADA: decisão B eliminou a busca histórica de VOLTAR (SB1–SB7 cobrem o núcleo novo)
sabota "S43 PARAR não vira revogação na tabela única (r6)" check_inbound "  IF v_parar AND v_br THEN" "  IF false THEN"
sabota "S44 DDI estrangeiro vira número BR (r4 P0-5)" check_chave_telefone \
  "  IF (left(s, 1) = '+' OR left(d, 2) = '00') AND left(" "  IF false AND (left(s, 1) = '+' OR left(d, 2) = '00') AND left("
sabota "S51 OFERTAS antigo sem a pré-checagem de revogação (r6)" check_b_casos \
  "       AND NOT private.whatsapp_consentimento_revogado('ofertas', v_chave, v_dono, v_aceito) THEN" "       THEN"
sabota "S53 PARAR na legenda não vale (r6 grupo B)" check_inbound \
  "  v_parar := public.wa_is_stop_keyword(p_body);" "  v_parar := public.wa_is_stop_keyword(p_body) AND p_tipo = 'text';"
sabota "S54 OFERTAS sem dono inequívoco (cliente do cadastro ignorado) (r6)" check_inbound \
  "    IF cardinality(v_donos) = 1" "    IF false"
sabota "S61 chave com a variante do 9 em vez da regra da tabela única (r6)" check_chave_telefone \
  "  RETURN private.whatsapp_consentimento_chave(s);" "  RETURN (public.whatsapp_phone_candidates(s))[1];"
sabota "S50 reserva final aceita rota que não é a de amanhã (r6)" check_janela_agenda \
  "  ELSIF v_vaga.data_rota IS DISTINCT FROM ((p_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1) THEN" \
  "  ELSIF v_vaga.data_rota < ((p_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1) THEN"
sabota "S55 reserva final sem a agenda semanal (r6)" check_janela_agenda \
  "  ELSIF NOT EXISTS (SELECT 1 FROM public.route_schedule s
                     WHERE s.ativo IS TRUE AND s.is_daily IS NOT TRUE" "  ELSIF false AND NOT EXISTS (SELECT 1 FROM public.route_schedule s
                     WHERE s.ativo IS TRUE AND s.is_daily IS NOT TRUE"
sabota "S56 rota DIÁRIA conta como rota de entrega (r6)" check_janela_agenda \
  "                     WHERE s.ativo IS TRUE AND s.is_daily IS NOT TRUE" "                     WHERE s.ativo IS TRUE"
sabota "S57 reserva final sem o portão de consentimento (r6)" check_consentimento_reserva \
  "    IF p_origem = 'proposta' THEN
      -- Codex r7 P1-6" "    IF false THEN
      -- Codex r7 P1-6"
sabota "S58 consentimento só para o motor (1-toque livre) (r6)" check_consentimento_reserva \
  "    IF p_origem = 'proposta' THEN
      -- Codex r7 P1-6" "    IF v_motor THEN
      -- Codex r7 P1-6"
sabota "S59 reserva final lê o consentimento SEM travar (r6)" check_consentimento_corrida \
  "          PERFORM private.whatsapp_consentimento_travar('ofertas', v_chave, v_cliente);" "          PERFORM 1;" \
  "          FOR v_tent IN 1..60 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_chave, 0))" \
  "          FOR v_tent IN 1..0 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_chave, 0))"
sabota "S60 portão do motor lê o consentimento SEM travar (r6)" check_consentimento_corrida \
  "  PERFORM private.whatsapp_consentimento_travar('ofertas', v_keys[1], p_customer_user_id);" "  PERFORM 1;" \
  "  FOR v_tent IN 1..60 LOOP
    BEGIN
      IF NOT pg_catalog.pg_try_advisory_xact_lock(
               pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_keys[1]" \
  "  FOR v_tent IN 1..0 LOOP
    BEGIN
      IF NOT pg_catalog.pg_try_advisory_xact_lock(
               pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_keys[1]"
sabota "S62 destino STABLE (snapshot de antes da trava) (r6)" check_consentimento_corrida \
  "RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = public, pg_temp
AS \$fn\$
DECLARE
  v_keys text[];" "RETURNS text
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public, pg_temp
AS \$fn\$
DECLARE
  v_keys text[];"
sabota "S63 reserva final sem a cidade da agenda (r6 P1-8)" check_janela_agenda \
  "  ELSIF NOT EXISTS (SELECT 1 FROM public.route_schedule s
                     WHERE s.ativo IS TRUE AND s.city = v_vaga.rota_cidade" "  ELSIF false AND NOT EXISTS (SELECT 1 FROM public.route_schedule s
                     WHERE s.ativo IS TRUE AND s.city = v_vaga.rota_cidade"
sabota "S64 PARAR reentregue não completa a revogação (r6 P0-6)" check_inbound_r7 "    IF NOT v_parar
" "    IF true
"
sabota "S65 PARAR sem o cliente da conversa (r6 P0-2)" check_inbound_r7 \
  "    SELECT f.fin, v_chave, CASE WHEN f.fin = 'ofertas' THEN v_cli_parar END," "    SELECT f.fin, v_chave, NULL::uuid,"
# S66 OFERTAS sem VOLTAR entre o último PARAR e ele (r6 P0-3) — APOSENTADA: decisão B eliminou a busca de VOLTAR entre PARAR e OFERTAS (SB2/SB3)
# S67 PARAR atrasado não alcança o OFERTAS posterior sem VOLTAR (r6 P0-3) — APOSENTADA: decisão B eliminou v_evento_of: o fato vale da DECISÃO (SB5)
sabota "S68 titular do OFERTAS só pelo cadastro (r6 P0-5)" check_inbound_r7 \
  "      v_donos := ARRAY(SELECT DISTINCT u FROM unnest(private.whatsapp_consentimento_clientes_do_telefone(v_chave)" \
  "      v_donos := ARRAY(SELECT DISTINCT u FROM unnest(ARRAY(SELECT pr.user_id FROM public.profiles pr WHERE public.whatsapp_chave_telefone(pr.phone) = v_chave)" \
  "                         || public.whatsapp_vinculos_largos(v_chave)) AS u WHERE u IS NOT NULL ORDER BY u);" \
  "                         ) AS u WHERE u IS NOT NULL ORDER BY u);"
sabota "S69 compartilhado ignora contato/consentimento de terceiro (r6 P0-5)" check_inbound_r7 \
  "        CROSS JOIN LATERAL unnest(private.whatsapp_consentimento_clientes_do_telefone(vv.chave)) AS k(id)" \
  "        CROSS JOIN LATERAL unnest(ARRAY[]::uuid[]) AS k(id)" \
  "      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE cc.phone IS NOT NULL" \
  "      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE false"
sabota "S70 proposta de A no fio de B (r6 P0-1)" check_proposta_cliente \
  "        ELSIF p_dedupe_key !~ ('^proposta:' || v_cliente::text || ':[0-9]{4}-[0-9]{2}-[0-9]{2}\$') THEN" "        ELSIF false THEN"
sabota "S71 outra data compra 2º POST com o 1º incerto (r6 P0-1)" check_proposta_cliente \
  "':')
                         AND t.dedupe_key <> p_dedupe_key" "':')
                         AND false" \
  "
                                    AND t.dedupe_key <> p_dedupe_key" "
                                    AND false"
sabota "S72 aviso de pedido sem o consentimento status_pedido (r6 P0-4)" check_status_pedido \
  "    IF p_origem = 'status_pedido' THEN
      v_chave" "    IF false THEN
      v_chave"
sabota "S73 template de status com outra origem (r6 P0-4)" check_status_pedido \
  "        OR (p_template_nome = 'colacor_status_pedido' AND p_origem = 'status_pedido')) IS NOT TRUE THEN" "        OR (p_template_nome = 'colacor_status_pedido')) IS NOT TRUE THEN"
sabota "S74 PARAR curto não alcança o cliente da conversa da outra variante (r7 P0-1)" check_inbound_r8 \
  "        WHERE c.id = ANY (v_convs) AND c.customer_user_id IS NOT NULL
          AND NOT" "        WHERE false
          AND NOT" \
  "        WHERE c.id = ANY (v_convs) AND c.customer_user_id IS NOT NULL
        ORDER BY c.last_inbound_at" "        WHERE false
        ORDER BY c.last_inbound_at"
sabota "S75 PARAR/VOLTAR só na conversa da variante que chegou (r7 P0-1)" check_inbound_r8 \
  "  IF v_parar THEN
    UPDATE public.whatsapp_conversations AS c SET opt_in_status = 'opt_out'" \
  "  IF false THEN
    UPDATE public.whatsapp_conversations AS c SET opt_in_status = 'opt_out'" \
  "  ELSIF v_voltou THEN  -- só REABRE" \
  "  ELSIF false THEN  -- só REABRE"
# S76 PARAR atrasado procura aceite só na chave exata (r7 P0-2) — APOSENTADA: decisão B eliminou v_evento_of (SB5)
# S77 OFERTAS procura o VOLTAR só na própria conversa (r7 P0-2) — APOSENTADA: decisão B eliminou a busca de VOLTAR (SB2/SB3/SB7)
sabota "S78 inbound serializado pela chave exata, não pela linha (r7 P0-2)" check_b_casos \
  "    'whatsapp_inbound:' || (SELECT min(k) FROM unnest(v_variantes) AS k), 0));" "    'whatsapp_inbound:' || v_chave, 0));"
# S79 instante ampliado também em status_pedido (r7 P1-5) — APOSENTADA: decisão B eliminou o instante ampliado (as 2 finalidades valem da decisão — perda P4)
sabota "S80 remetente reduzido a dígitos antes de validar (r7 P1-7)" check_inbound_r8 \
  "     OR COALESCE(p_from, '') !~ '^[+]?[1-9][0-9]{7,14}\$' THEN" "     OR v_digitos !~ '^[0-9]{8,15}\$' THEN"
sabota "S81 qualquer sufixo de estado no aviso de pedido (r7 P0-3)" check_status_pedido \
  "      ELSIF p_dedupe_key !~ '^status_pedido:[^:]+:[0-9]+:faturado\$' THEN" "      ELSIF p_dedupe_key !~ '^status_pedido:[^:]+:[0-9]+:[a-z_]+\$' THEN"
sabota "S82 faturado não unânime entre as linhas vivas (r7 P0-3)" check_status_pedido \
  "                   AND bool_and(so.status = 'faturado')" "                   AND true"
sabota "S83 denylist antes da unicidade esconde o gêmeo (r7 P0-3)" check_status_pedido \
  "     AND so.deleted_at IS NULL
\$fn\$" "     AND so.deleted_at IS NULL AND so.status NOT IN ('cancelado','rascunho','pendente','orcamento')
\$fn\$"
sabota "S84 data da proposta sem conferência (r7 P1-6)" check_proposta_cliente \
  "          v_motivo := 'prazo_divergente';" "          v_motivo := NULL;"
sabota "S85 prazo do corpo não confere com a data da chave (r7 P1-6)" check_proposta_cliente \
  "              OR COALESCE(p_body_params ->> 1, '') NOT IN" "              OR false AND COALESCE(p_body_params ->> 1, '') NOT IN"
sabota "S86 janela CEDO do prazo (dia do início) (r7 P1-6; Codex D4-r14)" check_d4_snapshot \
  "              OR v_data < v_hoje OR v_data > v_hoje + 60" "              OR false"
sabota "SB82 janela FINAL do prazo (dia de v_ref) (Codex D4-r5 #2; D4-r14)" check_d4_snapshot \
  "               WHEN v_data IS NULL OR v_data < (v_ref AT TIME ZONE" "               WHEN false AND (v_data IS NULL OR v_data < (v_ref AT TIME ZONE" \
  "::date + 60 THEN 'prazo_divergente'" "::date + 60) THEN 'prazo_divergente'"
sabota "S87 aviso de pedido trava sem tentativa (espera o cliente segurando o telefone) (r10 P1-6)" check_deadlock_reserva \
  "          FOR v_tent IN 1..60 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'status_pedido' || ':' || v_chave, 0))" \
  "          FOR v_tent IN 1..0 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'status_pedido' || ':' || v_chave, 0))"
sabota "S88 proposta trava sem tentativa (r10 P1-6)" check_deadlock_reserva \
  "          FOR v_tent IN 1..60 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_chave, 0))" \
  "          FOR v_tent IN 1..0 LOOP
            BEGIN
              IF NOT pg_catalog.pg_try_advisory_xact_lock(
                       pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_chave, 0))"
sabota "S103 VOLTAR propaga ao fio do cliente descoberto (r10 P0-1)" check_inbound_r11 \
  "       AND (NOT v_br OR c.customer_user_id IS NULL" \
  "       AND (true OR c.customer_user_id IS NULL"
sabota "S104 VOLTAR pelo próprio fio do descoberto o reabre (r10 P0-1)" check_inbound_r11 \
  "    ELSIF (NOT v_br OR v_conv.customer_user_id IS NULL" \
  "    ELSIF (true OR v_conv.customer_user_id IS NULL"
sabota "S105 coluna da revogação ignora o contato com TAB (r10 P1-5)" check_inbound_r11 \
  "      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE cc.phone IS NOT NULL" \
  "      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE false"
# S106 ambiguidade do titular ignora o contato com TAB (r10 P1-5) — APOSENTADA: leitura larga unificada em whatsapp_vinculos_largos (S68/S69/S105 sabotam os ramos)
sabota "S107 proposta não relê a conversa após as travas (r10 P1-7)" check_reserva_r11 \
  "    IF v_ckey IS DISTINCT FROM p_chave OR v_cli IS DISTINCT FROM p_cliente THEN" \
  "    IF false THEN"
# S108 (motor valida antes das travas) — APOSENTADA na D4-r4: a leitura da vaga saiu daqui para a consulta final, que
# roda depois da trava da proposta (as MESMAS travas tel/cli, reentrantes) — U11 segue vermelho sem a leitura final
# (SB59); a trava do motor fica pela ordem tel→cli sem 40P01 antes do PERFORM do destino.
sabota "S89 coluna da revogação no cliente que o trigger já alcança (r8 P0-1)" check_inbound_r9 \
  "          AND NOT (c.customer_user_id = ANY (v_alcance))" \
  "          AND false"
sabota "S90 titular do OFERTAS pela variante do 9 (r8 P0-2)" check_inbound_r9 \
  "                     WHERE pr.user_id = v_donos[1] AND private.whatsapp_consentimento_chave(pr.phone) = v_chave)" \
  "                     WHERE pr.user_id = v_donos[1])"
sabota "S91 status inicial só da conversa que chegou (r8 P1-3)" check_inbound_r9 \
  "                                  WHERE c.phone_key = ANY (v_variantes) AND c.opt_in_status = 'opt_out')
                    THEN 'opt_out' ELSE v_conv.opt_in_status END;" "                                  WHERE false)
                    THEN 'opt_out' ELSE v_conv.opt_in_status END;"
sabota "S92 inbound sem o try-lock da linha (r8 P1-1)" check_inbound_r9 \
  "                  WHERE NOT pg_try_advisory_xact_lock(" "                  WHERE false AND NOT pg_try_advisory_xact_lock("
sabota "S93 proposta não relê o opt_out da linha depois das travas (r8 P0-5)" check_proposta_cliente \
  "                AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out';" "                AND false) THEN
    RETURN 'opt_out';"
sabota "S94 1-toque ignora o PARAR do cliente por outro telefone (r8 P0-1)" check_proposta_cliente \
  "WHERE c.customer_user_id = p_cliente AND c.opt_in_status = 'opt_out') THEN" "WHERE false) THEN"
sabota "S95 aviso de pedido não relê o opt_out da linha (r8 P0-5)" check_status_pedido \
  "                AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out';" "                AND false) THEN
    RETURN 'opt_out';"
sabota "S96 corpo do aviso não vinculado ao número do pedido (r8 P1-2)" check_status_pedido \
  "                   AND p_body_params ->> 1 = min(NULLIF(pg_catalog.btrim(" "                   AND true OR p_body_params ->> 1 = min(NULLIF(pg_catalog.btrim("
sabota "S97 texto do estado livre no aviso (r8 P1-2)" check_status_pedido \
  "                   AND p_body_params ->> 2 = 'foi faturado'" "                   AND true"
sabota "S98 pedido não relido depois da trava (r9 P1-3)" check_status_pedido \
  "        IF v_cliente IS NULL OR v_cliente2 IS DISTINCT FROM v_cliente THEN" "        IF v_cliente IS NULL THEN" \
  "    IF p_origem = 'status_pedido' AND v_cliente2 IS DISTINCT FROM v_cliente THEN" "    IF false THEN"
sabota "S99 unicidade do número antes de normalizar (r9 P2-1)" check_status_pedido \
  "count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]+', ' ', 'g')), '')) = 1" \
  "count(DISTINCT so.omie_numero_pedido) = 1"
sabota "S100 titular lido antes da trava do telefone, sem releitura (r9 P0-1; as duas peças)" check_inbound_r10 \
  "  IF v_br AND (v_parar OR v_aceite) THEN" "  IF v_br AND v_parar THEN" \
  "      ELSIF v_cand IS DISTINCT FROM v_dono THEN" "      ELSIF false THEN"
sabota "S101 titular não relido depois da trava do cliente (r9 P0-1)" check_inbound_r10 \
  "      ELSIF v_cand IS DISTINCT FROM v_dono THEN" "      ELSIF false THEN"
sabota "S102 PARAR reentregue já aplicado reabre o opt_out (r9 P1-2)" check_inbound_r10 \
  "       OR (v_br AND (SELECT count(DISTINCT r.finalidade)" "       OR false AND (v_br AND (SELECT count(DISTINCT r.finalidade)"
sabota "S109 VOLTAR reabre o descoberto sem aceite vigente (r11 P0-1)" check_inbound_r12 \
  "(NOT v_br OR c.customer_user_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r0" \
  "(NOT v_br OR c.customer_user_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimentos k WHERE k.customer_user_id = c.customer_user_id AND k.finalidade = 'ofertas' AND k.revogado_em IS NULL)
         OR NOT EXISTS (SELECT 1 FROM public.whatsapp_consentimento_revogacoes r0"
sabota "S110 coluna prefere o cliente da conversa ao descoberto sem conversa (r11 P0-3)" check_inbound_r12 \
  "    v_cli_parar := COALESCE(
" \
  "    v_cli_parar := COALESCE(v_conv.customer_user_id,
"
sabota "S111 contato com TAB cria titular sozinho (r11 P1-5)" check_inbound_r12 \
  "         AND v_donos[1] = ANY (private.whatsapp_consentimento_clientes_do_telefone(v_chave))
" \
  "" \
  "WHERE cc.customer_user_id = v_donos[1] AND private.whatsapp_consentimento_chave(cc.phone) = v_chave)" \
  "WHERE cc.customer_user_id = v_donos[1] AND public.whatsapp_chave_telefone(cc.phone) = v_chave)"
sabota "S112 destino do motor ignora contato alheio com TAB (r11 P0-4)" check_inbound_r7 \
  "      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE cc.phone IS NOT NULL" \
  "      SELECT cc.customer_user_id FROM public.customer_contacts cc
       WHERE false"
sabota "S113 gêmeo sem número recusa o aviso (r11 P1-6)" check_status_pedido \
  "AND count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]+', ' ', 'g')), '')) = 1
" \
  "AND count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]+', ' ', 'g')), '')) = 1 AND bool_and(so.omie_numero_pedido IS NOT NULL)
"
sabota "S114 coluna ignora o cadastro com TAB (r12 P0-2)" check_inbound_r13 \
  "      SELECT pr.user_id AS u FROM public.profiles pr
       WHERE pr.phone IS NOT NULL" \
  "      SELECT pr.user_id AS u FROM public.profiles pr
       WHERE false"
# S115 ambiguidade ignora o cadastro com TAB (r12 P0-3) — APOSENTADA: leitura larga unificada em whatsapp_vinculos_largos (S114 sabota o ramo do cadastro)
sabota "S116 contato com TAB como prova positiva do titular (r12 P1-5)" check_inbound_r13 \
  "WHERE cc.customer_user_id = v_donos[1] AND private.whatsapp_consentimento_chave(cc.phone) = v_chave)" \
  "WHERE cc.customer_user_id = v_donos[1] AND public.whatsapp_chave_telefone(cc.phone) = v_chave)"
sabota "S117 número em branco conta como outro número (r12 P1-6)" check_status_pedido \
  "count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]+', ' ', 'g')), '')) = 1" \
  "count(DISTINCT pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]+', ' ', 'g'))) = 1"
sabota "S118 destino trava sem tentativa (r12 P1-4)" check_inbound_r13 \
  "  FOR v_tent IN 1..60 LOOP
    BEGIN
      IF NOT pg_catalog.pg_try_advisory_xact_lock(
               pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_keys[1]" \
  "  FOR v_tent IN 1..0 LOOP
    BEGIN
      IF NOT pg_catalog.pg_try_advisory_xact_lock(
               pg_catalog.hashtextextended('wa_consentimento:tel:' || 'ofertas' || ':' || v_keys[1]"
sabota "S119 número normalizado pelo \\s do locale (r13 P1-4)" check_status_pedido \
  "count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]+', ' ', 'g')), '')) = 1" \
  "count(DISTINCT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(so.omie_numero_pedido, '\\s+', ' ', 'g')), '')) = 1"
# S120 coluna sem a leitura '+' do comprador (r14 P0-1) — APOSENTADA: leitura '+' é redundante com as variantes no helper (S105/SB8 sabotam o ramo/variantes)
# S121 ambiguidade sem a leitura '+' do contato (r14 P0-1) — APOSENTADA: leitura '+' é redundante com as variantes no helper
# S122 destino sem a leitura '+' do contato (r14 P0-1) — APOSENTADA: leitura '+' é redundante com as variantes no helper
# S123 VOLTAR futuro reabre (r14 P0-2) — APOSENTADA: decisão B: VOLTAR futuro coberto por v_ts_ok (SB1)
# S124 OFERTAS futuro com o LEAST de volta (r14 P0-2; as duas peças) — APOSENTADA: decisão B: aceito_em = horário − δ, futuro barrado por v_ts_ok (SB1/SB4)
# S125 prova temporal do VOLTAR sem normalizar acento (r14 P2-5) — APOSENTADA: decisão B eliminou a prova temporal do VOLTAR por histórico
sabota "S126 motor não relê a cadência (r14 P1-3)" check_r15 \
  "        v_motivo := 'cadencia_proposta';" \
  "        v_motivo := NULL;"
sabota "S127 reserva final sem o teto do dia (r14 P1-4)" check_r15 \
  ">= v_mcfg.max_envios_dia THEN" \
  ">= v_mcfg.max_envios_dia + 1000 THEN"
sabota "S128 reserva inicial não relê a chave depois do destino (r14 P1-4)" check_r15 \
  "  IF v_cfg.envio_ativo IS NOT TRUE THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  -- Revalida a elegibilidade" \
  "  IF false THEN
    RETURN QUERY SELECT 'chave_desligada'::text, NULL::uuid; RETURN;
  END IF;
  -- Revalida a elegibilidade"
sabota "S30 cadência pelo created_at (retry invisível)" check_cadencia_retry \
  "    SELECT a.cid, max(GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at))) AS em" "    SELECT a.cid, max(t.created_at) AS em"
sabota "S13 portão não revalida a compra" check_consentimento "  IF v_el.comprou_recente THEN" "  IF false THEN"
sabota "S14 portão ignora opt-out da variante" check_consentimento \
  "WHERE c.phone_key = ANY (v_keys) AND c.opt_in_status = 'opt_out') THEN" "WHERE false) THEN"
sabota "S15 tier pelo created_at (retry invisível)" check_tier_fino \
  "     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= p_ref - interval '24 hours'
       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe" "     WHERE t.created_at >= p_ref - interval '24 hours'
       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe"
sabota "S16 destinatário já contado consome vaga" check_tier_fino "  IF NOT v_contado AND v_24h >= v_cap_meta THEN" "  IF v_24h >= v_cap_meta THEN"
sabota "S17 recusa velha esconde a vaga em voo" check_tier_fino \
  "                        WHERE t.dedupe_key = l.dedupe_key AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE))" \
  "                        WHERE t.dedupe_key = l.dedupe_key)"
# S18: a CHECK do piloto é de TABELA (CREATE IF NOT EXISTS não a recria) — sabota direto no catálogo
q "ALTER TABLE public.whatsapp_disparo_rota_config DROP CONSTRAINT wdrc_piloto_sem_nulo" >/dev/null
f0=$FAIL; p0=$PASS; QUIETO=1; check_consentimento; QUIETO=0
if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ S18 piloto aceita NULL: check_consentimento ficou VERMELHO"; SABS=$((SABS+1)); FAIL=$f0
else echo "  ❌ S18 piloto aceita NULL: continuou VERDE"; FAIL=$((f0+1)); fi; PASS=$p0
q "UPDATE public.whatsapp_disparo_rota_config SET piloto_clientes = '{}';
   ALTER TABLE public.whatsapp_disparo_rota_config ADD CONSTRAINT wdrc_piloto_sem_nulo CHECK (array_position(piloto_clientes, NULL) IS NULL)" >/dev/null
derruba
sabota_aplica "P1 portão aberto a authenticated" \
  "REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]) FROM PUBLIC, anon, authenticated;" \
  "REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]) FROM PUBLIC, anon;"
derruba; P -q -1 -f "$MIG" >/dev/null
sabota_aplica "P2 cron sem timeout" "body:=jsonb_build_object('origem','cron'), timeout_milliseconds:=150000);" "body:=jsonb_build_object('origem','cron'));"
P -q -1 -f "$MIG" >/dev/null
sabota_aplica "P3 ledger com escrita aberta a authenticated" \
  "GRANT SELECT ON public.whatsapp_disparo_rota_log TO authenticated;" "GRANT SELECT, INSERT ON public.whatsapp_disparo_rota_log TO authenticated;"
P -q -1 -f "$MIG" >/dev/null
# a tabela tem de NASCER de novo para herdar o default ALL do Supabase (CREATE IF NOT EXISTS não recria)
q "DROP TABLE public.whatsapp_disparo_rota_config" >/dev/null
sabota_aplica "P4 service_role herda ALL na config (sem o REVOKE)" \
  "REVOKE ALL ON public.whatsapp_disparo_rota_config FROM PUBLIC, anon, authenticated, service_role;" \
  "REVOKE ALL ON public.whatsapp_disparo_rota_config FROM PUBLIC, anon, authenticated;"
P -q -1 -f "$MIG" >/dev/null
sabota_aplica "P5 portão sem search_path fixo" \
  "RETURNS TABLE (resultado text, log_id uuid)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp" "RETURNS TABLE (resultado text, log_id uuid)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER"
# a função tem de NASCER de novo (CREATE OR REPLACE preservaria o ACL já fechado) para herdar o default aberto
derruba
sabota_aplica "P6 registro do inbound aberto a authenticated" \
  "  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inbound_registrar" "  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whatsapp_inbound_registrar"
derruba; P -q -1 -f "$MIG" >/dev/null
sabota_aplica "P7 staff volta a gravar/truncar whatsapp_messages (r8 P0-3)" \
  "REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_messages FROM PUBLIC, anon, authenticated;" "GRANT ALL ON public.whatsapp_messages TO authenticated;"
sabota_aplica "P8 policy de escrita do staff em whatsapp_messages (r8 P0-3)" \
  "CREATE POLICY \"wa_msg_staff_read\" ON public.whatsapp_messages
  FOR SELECT TO authenticated" "CREATE POLICY \"wa_msg_staff_read\" ON public.whatsapp_messages
  FOR ALL TO authenticated"
P -q -1 -f "$MIG" >/dev/null

# volta ao estado verdadeiro e reconfirma o controle (o snapshot inclui o W20b, que só fica verde com a migration da virada)
restaura
check_feliz >/dev/null
f0=$FAIL; check_d4_snapshot >/dev/null
[ "$FAIL" = "$f0" ] || { echo "controle pós-restauração vermelho em ${VERMELHOS#|}"; exit 1; }
# decisão B — uma camada por vez (controle verde acima, na MESMA invocação)
sabota "SB1 positivo com horário depois da 1ª recepção" check_b_casos "  v_ts_ok := p_wa_timestamp IS NOT NULL AND p_wa_timestamp <= v_rec;" "  v_ts_ok := p_wa_timestamp IS NOT NULL;"
sabota "SB2 OFERTAS sem exigir R > S" check_b_casos "COALESCE(v_reaberta > v_corte AND p_wa_timestamp - c_delta > v_reaberta, false)" "COALESCE(p_wa_timestamp - c_delta > v_reaberta, false)"
sabota "SB3 OFERTAS sem exigir horário − δ > R" check_b_perm "COALESCE(v_reaberta > v_corte AND p_wa_timestamp - c_delta > v_reaberta, false)" "COALESCE(v_reaberta > v_corte, false)"
sabota "SB4 sem δ" check_b_casos "  c_delta    CONSTANT interval := interval '5 seconds';" "  c_delta    CONSTANT interval := interval '0 seconds';"
sabota "SB5 evento_em sem a decisão (só o horário do provedor)" check_b_perm "    v_evento := GREATEST(p_wa_timestamp, clock_timestamp());" "    v_evento := COALESCE(p_wa_timestamp, clock_timestamp());"
sabota "SB6 admitir ignorado" check_b_casos "  ELSIF NOT p_admitir THEN" "  ELSIF false THEN"
sabota "SB7 R gravado por VOLTAR não qualificado" check_b_casos "          CASE WHEN v_voltou THEN clock_timestamp() END);" "          CASE WHEN p_tipo = 'text' AND v_palavra = 'VOLTAR' AND v_ts_ok THEN clock_timestamp() END);"
sabota "SB8 vínculos largos sem as variantes do contato" check_b_posfato "         AND (public.whatsapp_phone_candidates(cc.phone) && v_var" "         AND (false"
sabota "SB9 conferência pós-fato desligada" check_b_posfato "    IF FOUND THEN
      v_largos := ARRAY(SELECT u FROM unnest(public.whatsapp_vinculos_largos(v_chave) || v_congelado) AS u" "    IF false THEN
      v_largos := ARRAY(SELECT u FROM unnest(public.whatsapp_vinculos_largos(v_chave) || v_congelado) AS u"
sabota "SB10 gate sem o marco de reconciliação" check_b_gate "    RETURN 'inbound_nao_reconciliado';" "    NULL;"
sabota "SB11 gate sem a parada aberta da linha" check_b_gate "                  WHERE p.chave = ANY (v_var) AND p.resolvida_em IS NULL)" "                  WHERE false)"
sabota "SB12 gate sem o alcance do cliente" check_b_gate "    RETURN 'parada_sem_fato_cliente';" "    RETURN NULL;"
sabota "SB13 gate sem a parada sem telefone" check_b_gate "    RETURN 'parada_sem_telefone';" "    NULL;"
sabota "SB14 gate sem a linha incoerente" check_b_gate "    RETURN 'linha_incoerente';" "    NULL;"
sabota "SB15 reserva 'manual' sem o gate da consulta final (Codex D4-r3: o gate é só o final)" check_d4_snapshot "             ELSE public.whatsapp_reserva_gate_destino(public.whatsapp_chave_telefone(p_phone_e164), p_conversation_id, NULL, true)" "             ELSE NULL"
sabota "SB16 gatilho: reabertura_em mutável" check_b_gatilhos "       OR NEW.reabertura_em IS DISTINCT FROM OLD.reabertura_em THEN" "       OR false THEN"
sabota "SB17 gatilho: reabertura_em forjável no INSERT" check_b_gatilhos "  IF NEW.reabertura_em IS NOT NULL THEN" "  IF false THEN"
sabota "SB18 gatilho: conversa com evidência apagável" check_b_gatilhos "  IF EXISTS (SELECT 1 FROM public.whatsapp_messages m WHERE m.conversation_id = OLD.id AND m.direction = 'in') THEN" "  IF false THEN"
sabota "SB19 gatilho: cliente de conversa em opt_out trocável" check_b_gatilhos "    IF OLD.opt_in_status = 'opt_out' AND NEW.customer_user_id IS DISTINCT FROM OLD.customer_user_id THEN" "    IF false THEN"
sabota "SB20 reconciliar sem o atestado" check_b_prontidao "  IF p_canal_conferido IS NOT TRUE THEN" "  IF false THEN"
sabota "SB21 reconciliar marca com tráfego" check_b_prontidao "  IF v_t = 0 AND v_p = 0 AND v_l = 0 THEN" "  IF true THEN"

# D4 (spec §9): uma sabotagem por camada nova — controle verde na MESMA invocação (acima)
sabota "SB22 classificador só no corpo do texto (a legenda some — achado 1)" check_d4_fluxo "                  WHERE jsonb_typeof(p_msg -> k.campo) = 'object'" "                  WHERE k.campo = 'text' AND jsonb_typeof(p_msg -> k.campo) = 'object'"
sabota "SB23 caminhada sem checar o tipo de messages (achado 5)" check_d4_fluxo "                     AND jsonb_typeof(c.v -> 'value' -> 'messages') = 'array'" "                     AND true"
sabota "SB24 posição fora da paridade com a edge" check_d4_paridade "  SELECT (row_number() OVER (ORDER BY e.o, c.o, m.o) - 1)::integer, m.v" "  SELECT (row_number() OVER (ORDER BY e.o, c.o, m.o))::integer, m.v"
sabota "SB25 id válido sem a regra ASCII (paridade)" check_d4_paridade "       AND jsonb_typeof(p_msg -> 'id') = 'string' AND (p_msg ->> 'id') ~ '^[\\x21-\\x7e]{1,200}\$'" "       AND jsonb_typeof(p_msg -> 'id') = 'string' AND (p_msg ->> 'id') ~ '^.{1,200}\$'"
sabota "SB26 alcance não congelado no bruto (achado 3)" check_d4_alcance "    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, x.alcance, NEW.received_at)" "    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, '{}'::uuid[], NEW.received_at)"
sabota "SB27 reentrega identificada REABRE a ocorrência (achado 6)" check_d4_fluxo "    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, x.alcance, NEW.received_at)
    ON CONFLICT (ocorrencia) DO NOTHING;" "    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, x.alcance, NEW.received_at)
    ON CONFLICT (ocorrencia) DO UPDATE SET resolvida_em = NULL;"
sabota "SB28 gate do cliente sem o alcance congelado" check_d4_alcance "              WHERE p.resolvida_em IS NULL AND p.alcance @> ARRAY[p_cliente])" "              WHERE false)"
sabota "SB29 coluna do fato sem o alcance congelado" check_d4_alcance "    v_largos := ARRAY(SELECT DISTINCT u FROM unnest(public.whatsapp_vinculos_largos(v_chave) || v_congelado) AS u" "    v_largos := ARRAY(SELECT DISTINCT u FROM unnest(public.whatsapp_vinculos_largos(v_chave)) AS u"
sabota "SB30 duplicata resolve pela LINHA, não pela ocorrência (achado 2)" check_d4_alcance "         WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
           AND p.ocorrencia !~ '^conflito:';" "         WHERE p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
           AND p.ocorrencia !~ '^conflito:';"
sabota "SB31 registro novo resolve pela LINHA, não pela ocorrência (achado 2)" check_d4_alcance "     WHERE p.ocorrencia = p_wa_message_id AND p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
       AND p.ocorrencia !~ '^conflito:';  -- Codex" "     WHERE p.chave = ANY (v_variantes) AND p.resolvida_em IS NULL
       AND p.ocorrencia !~ '^conflito:';  -- Codex"
sabota "SB32 proposta não relê a pendência global sob as travas (achado 4)" check_d4_espera "  v_pend := public.whatsapp_reserva_gate_destino(p_chave, p_conversa, p_cliente, false);" "  v_pend := public.whatsapp_inbound_pendencia_cliente(p_cliente);"
sabota "SB33 aviso de pedido não relê a pendência global sob as travas (achado 4)" check_d4_espera "  v_pend := public.whatsapp_reserva_gate_destino(p_chave, p_conversa, p_cliente, false);" "  v_pend := public.whatsapp_inbound_pendencia_cliente(p_cliente);"
# Codex D4 (rodada 2): conflito de id entre linhas (#2), estrangeiro (#4), snapshot único (#1), origens adicionais (#6)
# SB39 (resolução final sem a linha) — APOSENTADA na D4-r2: o desvio de conflito (#7) sai antes — com IS NOT TRUE desde a
# D4-r3 (#6: a primária de chave NULL também desvia, D4.E11/SB61); a ocorrência do id é única (PK), então a que chega à
# resolução é sempre desta linha (camada defensiva sem caminho que a alcance).
sabota "SB40 duplicata coberta pelos fatos de OUTRA linha (Codex D4 #2)" check_d4_conflito "                      WHERE r.wa_message_id = p_wa_message_id AND r.origem = 'inbound_parar'
                        AND r.phone_key = ANY (v_variantes)) = 2)
       OR (NOT v_br" "                      WHERE r.wa_message_id = p_wa_message_id AND r.origem = 'inbound_parar') = 2)
       OR (NOT v_br"
sabota "SB41 trigger sem ocorrência de conflito (Codex D4 #2)" check_d4_conflito "    IF NOT FOUND AND NOT EXISTS (" "    IF false AND NOT EXISTS ("
sabota "SB42 mesma linha ignora a variante do 9 (Codex D4 #2)" check_d4_conflito "      OR (p_a ~ '^[0-9]{10,11}\$' AND p_b" "      OR false AND (p_a ~ '^[0-9]{10,11}\$' AND p_b"
sabota "SB43 estrangeiro 'já processado' pelo corpo legado (Codex D4 #4)" check_d4_reparos "       OR (NOT v_br AND EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p
                                 WHERE p.ocorrencia = p_wa_message_id AND p.chave = v_chave
                                   AND p.resolvida_em IS NOT NULL)) THEN" "       OR (NOT v_br AND EXISTS (SELECT 1 FROM public.whatsapp_messages m
                                 WHERE m.wa_message_id = p_wa_message_id AND public.wa_is_stop_keyword(m.body))) THEN"
sabota "SB44 estrangeiro já resolvido reaplica na reentrega (Codex D4 #4)" check_d4_reparos "                                   AND p.resolvida_em IS NOT NULL)) THEN" "                                   AND false)) THEN"
sabota "SB45 veto final VOLATILE (leituras em snapshots distintos) (Codex D4 #1)" check_d4_snapshot "  p_finalidade text, p_conversa uuid, p_chave text, p_cliente uuid, p_motor boolean, p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE" "  p_finalidade text, p_conversa uuid, p_chave text, p_cliente uuid, p_motor boolean, p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql VOLATILE"
sabota "SB46 leitura do destino VOLATILE (Codex D4 #1)" check_d4_snapshot "public.whatsapp_disparo_rota_destino_leitura(p_customer_user_id uuid, v_keys text[], p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE" "public.whatsapp_disparo_rota_destino_leitura(p_customer_user_id uuid, v_keys text[], p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql VOLATILE"
sabota "SB47 gate do topo sem a pendência do cliente (origem manual) (Codex D4 #6)" check_d4_snapshot "    (SELECT min(public.whatsapp_inbound_pendencia_cliente(u.id))" "    (SELECT min(NULL::text)"
sabota "SB48 sem o desvio de conflito no registrar (Codex D4-r2 #7)" check_d4_conflito "  IF v_parar AND EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p" "  IF false AND EXISTS (SELECT 1 FROM public.whatsapp_inbound_paradas p"
sabota "SB49 alcance recalculado a cada INSERT do laço (Codex D4-r2 #1)" check_d4_congelado "    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, x.alcance, NEW.received_at)" "    VALUES (x.ocorrencia, NEW.id, x.posicao, x.chave, public.whatsapp_vinculos_largos(x.chave), NEW.received_at)"
# SB50 (gate final sem o opt_out para 'manual'/'rota', Codex D4-r2 #6) saiu no lote 12 do scanner: a lista fechada
# recusa 'manual' e 'rota' antes da consulta final, e o ramo que ela sabotava ficou inalcançável (medido: a sabotagem
# deixa de ficar vermelha). O opt_out do 1-toque segue provado em D4.M2; a recusa das duas origens, em L1/L2/L5.
sabota "SB51 veto final só com o cliente da proposta (Codex D4-r2 #2)" check_d4_espera "  v_pend := public.whatsapp_reserva_gate_destino(p_chave, p_conversa, p_cliente, false);" "  v_pend := COALESCE(public.whatsapp_inbound_pendencia(p_chave), public.whatsapp_inbound_pendencia_cliente(p_cliente));"
sabota "SB52 tier fora da consulta final (Codex D4-r2 #3 / D4-r3 #2)" check_p0_tier_comum "             p_dedupe_key, v_ref) tr ON p_origem IN ('proposta', 'rota')" "             p_dedupe_key, v_ref) tr ON false"
sabota "SB53 aviso de pedido sem o veto na consulta final (Codex D4-r2 #3)" check_status_pedido "               ELSE public.whatsapp_reserva_veto_final('status_pedido', p_conversation_id, v_chave, v_cliente, false, v_ref) END" "               ELSE NULL END"
sabota "SB54 id externo com prefixo interno aceito (Codex D4-r2 #5)" check_d4_paridade "       AND (p_msg ->> 'id') !~ '^(sem-id|conflito):'" "       AND true"
sabota "SB55 conflito resolvido pelo registrar (resolução final) (Codex D4-r2 #5)" check_d4_conflito "       AND p.ocorrencia !~ '^conflito:';  -- Codex D4-r2 #5: o conflito é SÓ manual" "       ;"
sabota "SB56 conflito resolvido pela duplicata antecipada (Codex D4-r2 #5)" check_d4_conflito "           AND p.ocorrencia !~ '^conflito:';
      END IF;" "           ;
      END IF;"
sabota "SB57 proposta incerta fora da consulta final (Codex D4-r3 #1)" check_d4_espera "               CASE WHEN EXISTS (SELECT 1 FROM public.whatsapp_template_sends t" "               CASE WHEN false AND EXISTS (SELECT 1 FROM public.whatsapp_template_sends t"
sabota "SB58 teto diário lido só no início (Codex D4-r3 #1)" check_d4_espera "    IF NOT v_cfg_existe THEN
      v_teto := 200;" "    IF v_teto IS NOT NULL THEN
      NULL;
    ELSIF NOT v_cfg_existe THEN
      v_teto := 200;"
sabota "SB59 motor sem a releitura da vaga na consulta final (Codex D4-r3 L-motor)" check_d4_espera "               CASE WHEN v_motor THEN public.whatsapp_disparo_rota_vaga_leitura(" "               CASE WHEN false THEN public.whatsapp_disparo_rota_vaga_leitura("
sabota "SB60 VOLTAR reabre com o conflito aberto (Codex D4-r3 #4)" check_d4_conflito "  ELSIF p_tipo = 'text' AND v_palavra = 'VOLTAR' AND v_ts_ok AND NOT v_conflito" "  ELSIF p_tipo = 'text' AND v_palavra = 'VOLTAR' AND v_ts_ok"
sabota "SB61 desvio de conflito NULL-cego (Codex D4-r3 #6)" check_d4_conflito "                            AND public.whatsapp_inbound_mesma_linha(p.chave, v_chave) IS NOT TRUE) THEN" "                            AND NOT public.whatsapp_inbound_mesma_linha(p.chave, v_chave)) THEN"
sabota "SB62 duplicata leva a conversa de OUTRA linha (mensagem original não-parada) (Codex D4-r3 #7 / D4-r4 #4)" check_d4_conflito "    IF public.whatsapp_inbound_mesma_linha(v_conv.phone_key, v_chave) IS NOT TRUE
       AND (v_conv.phone_key IS DISTINCT FROM v_digitos" "    IF false
       AND (v_conv.phone_key IS DISTINCT FROM v_digitos"
sabota "SB63 leitura da vaga com relógio próprio (Codex D4-r4 #1)" check_d4_snapshot "  ELSIF v_vaga.data_rota IS DISTINCT FROM ((p_ref AT TIME ZONE" "  ELSIF v_vaga.data_rota IS DISTINCT FROM ((pg_catalog.clock_timestamp() AT TIME ZONE"
sabota "SB64 tier com relógio próprio (Codex D4-r4 #2)" check_d4_snapshot "     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= p_ref - interval '24 hours'" "     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= now() - interval '24 hours'"
sabota "SB65 motor recusa cedo pela proposta incerta do 1-toque (Codex D4-r4 #5)" check_d4_snapshot "        ELSIF NOT v_motor AND EXISTS (SELECT 1 FROM public.whatsapp_template_sends t" "        ELSIF EXISTS (SELECT 1 FROM public.whatsapp_template_sends t"
sabota "SB66 travas da consulta final só depois do instante de referência (Codex D4-r6 #1)" check_d4_snapshot "        FROM public.route_disparo_config,
             public.company_config," "        FROM public.company_config,"
sabota "SB67 legado aceito com E.164 que o desmente (Codex D4-r5 #3)" check_d4_conflito "            OR regexp_replace(COALESCE(NULLIF(btrim(v_conv.phone_e164), ''), '+' || v_digitos), '\\D', '', 'g') IS DISTINCT FROM v_digitos) THEN" "            OR false) THEN"
sabota "SB68 E.164 vazio desmente o legado (Codex D4-r6 #3)" check_d4_reparos "COALESCE(NULLIF(btrim(v_conv.phone_e164), ''), '+' || v_digitos)" "COALESCE(v_conv.phone_e164, '+' || v_digitos)"
sabota "SB69 inclusão no tier não reconferida contra v_fim (Codex D4-r8)" check_d4_snapshot "    IF v_contado AND (v_contado_ate IS NULL OR v_contado_ate <= v_fim) THEN" "    IF false THEN"
sabota "SB70 corte do motor não reconferido contra v_fim (revisão PR-6)" check_d4_snapshot "       AND ((v_fim AT TIME ZONE 'America/Sao_Paulo')::time >= v_corte_disparo OR v_corte_disparo IS NULL) THEN" "       AND false THEN"
sabota "SB71 virada do dia não reconferida contra v_fim (revisão PR-6)" check_d4_snapshot "    IF v_motivo IS NULL AND p_origem = 'proposta'
       AND (v_fim" "    IF false AND v_motivo IS NULL AND p_origem = 'proposta'
       AND (v_fim"
sabota "SB72 proposta sem o veto de consentimento na consulta final (revisão PR-6)" check_d4_releitura_consent "               public.whatsapp_reserva_veto_final('ofertas', p_conversation_id, v_chave, v_cliente, v_motor, v_ref)," "               NULL,"
sabota "SB73 motor sem a supressão por compra relida na consulta final (revisão PR-6)" check_d4_releitura_compra "               CASE WHEN v_motor THEN public.whatsapp_disparo_rota_vaga_leitura(" "               CASE WHEN false THEN public.whatsapp_disparo_rota_vaga_leitura("
sabota "SB74 grava o limite inferior (v_ref) em reservado_em e no dia do contador (Codex D4-r9 #1/#2)" check_d4_snapshot "    v_instante := v_fim;" "    v_instante := v_ref;"
sabota "SB75 dispensa do destino pelo limite superior (Codex D4-r9 #1)" check_d4_snapshot "           t.created_at AS em_inf" "           GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) AS em_inf"
EXIGE=D4.W20b sabota "SB76 virada do dia fora da proposta não recusa (Codex D4-r10 #2)" check_d4_snapshot "    IF v_motivo IS NULL AND p_origem <> 'proposta'" "    IF false AND v_motivo IS NULL AND p_origem <> 'proposta'"
EXIGE=D4.W20b sabota "SB83 virada volta ao código do teto diário (#4735)" check_d4_snapshot "'virada do dia durante a decisão' USING ERRCODE = 'WT432'" "'virada do dia durante a decisão' USING ERRCODE = 'WT429'"
EXIGE=D4.W20b sabota "SB84 virada sem o handler próprio (#4735)" check_d4_snapshot "    WHEN SQLSTATE 'WT432' THEN" "    WHEN SQLSTATE 'WT499' THEN"
EXIGE=AM1 sabota "SB85 'amanhã' vale em qualquer data (corpo antigo)" check_proposta_cliente "                         AND v_data <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN" "                         AND false THEN"
EXIGE=AM4 sabota "SB86 conferência da véspera também no rótulo 'dd/mm'" check_proposta_cliente "               CASE WHEN p_body_params ->> 1 = 'amanhã (' || pg_catalog.to_char(v_data, 'DD/MM') || ')'" "               CASE WHEN true"
EXIGE=AM2 sabota "SB87 só barra a entrega de hoje, não a de depois de amanhã" check_proposta_cliente "v_data <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN" "v_data < (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN"
EXIGE=D4.W28b sabota "SB88 véspera medida pelo dia do INÍCIO, não pelo da decisão" check_d4_snapshot "AND v_data <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN" "AND v_data <> v_hoje + 1 AND v_data <> (v_ref AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN"
EXIGE=CAL5 sabota "SB89 1-toque ignora o dia cancelado" check_calendario_manual "                                       WHERE o.data = v_data AND o.cancela_rota IS TRUE)" "                                       WHERE false)"
EXIGE=CAL6 sabota "SB90 qualquer override conta como feriado" check_calendario_manual "                                       WHERE o.data = v_data AND o.cancela_rota IS TRUE)" "                                       WHERE o.data = v_data)"
EXIGE=CAL7 sabota "SB91 feriado de um dia bloqueia os outros" check_calendario_manual "                                       WHERE o.data = v_data AND o.cancela_rota IS TRUE)" "                                       WHERE o.cancela_rota IS TRUE)"
EXIGE=CAL1 sabota "SB92 sábado fora da regra" check_calendario_manual "v_data)::integer IN (0, 6)" "v_data)::integer IN (0)"
EXIGE=CAL2 sabota "SB93 domingo fora da regra" check_calendario_manual "v_data)::integer IN (0, 6)" "v_data)::integer IN (6)"
EXIGE=CAL4 sabota "SB94 dia útil sem rota semanal também recusa" check_calendario_manual "v_data)::integer IN (0, 6)" "v_data)::integer IN (0, 1, 6)"
EXIGE=CAL2 sabota "SB95 a linha das diárias (weekday 0) conta como rota de domingo" check_calendario_manual "                                                   WHERE s.is_daily IS NOT TRUE AND s.ativo IS TRUE
" "                                                   WHERE s.ativo IS TRUE
"
EXIGE=CAL9 sabota "SB96 rota inativa conta como rota" check_calendario_manual "                                                   WHERE s.is_daily IS NOT TRUE AND s.ativo IS TRUE
" "                                                   WHERE s.is_daily IS NOT TRUE
"
EXIGE=CAL8 sabota "SB97 sábado recusa mesmo com rota ativa" check_calendario_manual "                                  AND NOT EXISTS (SELECT 1 FROM public.route_schedule s
" "                                  AND NOT EXISTS (SELECT 1 FROM (SELECT * FROM public.route_schedule WHERE false) s
"
EXIGE=CAL11 VERDE=CAL17 sabota "SB98 reenvio sem o calendário" check_calendario_reenvio "               CASE WHEN NOT v_motor
                         AND (EXISTS" "               CASE WHEN NOT v_motor AND NOT EXISTS (SELECT 1 FROM public.whatsapp_template_sends z WHERE z.id = v_id AND z.created_at < pg_catalog.now())
                         AND (EXISTS"
EXIGE=CAL15 VERDE=ate_na_espera: sabota "SB99 calendário lido ANTES das travas" check_calendario_espera "          -- Codex r7 P1-4 / r10 P1-6: trava telefone → cliente; o atendimento pode" "          SELECT count(*) INTO v_n FROM public.route_calendar_override o WHERE o.data = v_data AND o.cancela_rota;
          -- Codex r7 P1-4 / r10 P1-6: trava telefone → cliente; o atendimento pode" "(EXISTS (SELECT 1 FROM public.route_calendar_override o
                                       WHERE o.data = v_data AND o.cancela_rota IS TRUE)" "(v_n > 0"
EXIGE=CAL16 sabota "SB101 calendário dispensado para o rótulo 'amanhã'" check_calendario_manual "               CASE WHEN NOT v_motor
                         AND (EXISTS" "               CASE WHEN NOT v_motor AND p_body_params ->> 1 NOT LIKE 'amanh%'
                         AND (EXISTS"
EXIGE=CAL13 sabota "SB100 motor recusado por 'sem_entrega' em todo dia" check_calendario_motor "               CASE WHEN NOT v_motor
                         AND (EXISTS" "               CASE WHEN v_motor OR NOT v_motor
                         AND (EXISTS"
sabota "SB77 portão do motor sem a reconferência da dispensa (Codex D4-r10 #1)" check_d4_snapshot "  IF v_contado AND (v_contado_ate IS NULL OR v_contado_ate <= pg_catalog.clock_timestamp()) THEN" "  IF false THEN"
sabota "SB78 vaga do ledger conta pelo início da transação (Codex D4-r11 #2)" check_d4_snapshot "    SELECT l.phone_key AS chave, l.decidido_ate AS em, NULL::timestamptz AS em_inf" "    SELECT l.phone_key AS chave, l.criado_em AS em, NULL::timestamptz AS em_inf" "     WHERE l.decisao IN ('reservado','incerto') AND l.decidido_ate >= p_ref - interval '24 hours'" "     WHERE l.decisao IN ('reservado','incerto') AND l.criado_em >= p_ref - interval '24 hours'"
sabota "SB79 portão lê o limite e a ocupação em consultas distintas (espera entre elas) (Codex D4-r11 #1)" check_d4_snapshot "  SELECT r.meta_tier_cap, tr.total, tr.contado, tr.contado_ate INTO v_cap_meta, v_24h, v_contado, v_contado_ate
    FROM (SELECT 1) AS um
    LEFT JOIN public.route_disparo_config r ON r.id
    LEFT JOIN LATERAL public.whatsapp_tier_24h(p_phone_keys, NULL, now()) tr ON true;" "  SELECT r.meta_tier_cap INTO v_cap_meta FROM public.route_disparo_config r WHERE r.id;
  PERFORM pg_catalog.pg_sleep(2);
  SELECT tr.total, tr.contado, tr.contado_ate INTO v_24h, v_contado, v_contado_ate
    FROM public.whatsapp_tier_24h(p_phone_keys, NULL, now()) tr;"
sabota "SB80 vaga em voo dispensa outra dedupe (Codex D4-r12 #1)" check_d4_snapshot "    SELECT l.phone_key AS chave, l.decidido_ate AS em, NULL::timestamptz AS em_inf" "    SELECT l.phone_key AS chave, l.decidido_ate AS em, l.criado_em AS em_inf"
sabota "SB81 portão sem o mesmo dia contábil / rota de amanhã (Codex D4-r12 #2)" check_d4_snapshot "     OR p_data_rota <> (v_fim_portao AT TIME ZONE 'America/Sao_Paulo')::date + 1 THEN" "     AND false THEN"
sabota "SB34 pós-fato confunde fato antigo com inserção nova (achado 8)" check_d4_reparos "    SELECT ins.* INTO v_fato FROM ins WHERE ins.finalidade = 'ofertas';" "    SELECT ins.* INTO v_fato FROM ins WHERE ins.finalidade = 'ofertas';
    SELECT r.* INTO v_fato FROM public.whatsapp_consentimento_revogacoes r WHERE r.wa_message_id = p_wa_message_id AND r.finalidade = 'ofertas';"
sabota "SB35 reaplicação sem a conversa canônica (achado 9)" check_d4_reparos "    VALUES (v_chave, '+' || v_digitos, p_contact_name, 'aberta', 'opt_out')
    ON CONFLICT (phone_key) DO UPDATE SET opt_in_status = 'opt_out';
" "    SELECT v_chave, '+' || v_digitos, p_contact_name, 'aberta', 'opt_out' WHERE false;
"
sabota "SB36 corte S sem as ocorrências resolvidas (achado 9)" check_d4_reparos "      WHERE p.chave = ANY (p_variantes) AND p.resolvida_em IS NOT NULL));" "      WHERE false));"
sabota "SB37 reconciliar sem as paradas abertas" check_d4_reconciliar "  v_p := (SELECT count(*) FROM public.whatsapp_inbound_paradas p WHERE p.resolvida_em IS NULL)" "  v_p := (SELECT 0)"
sabota "SB38 sem o trigger do bruto (pendência nunca nasce)" check_d4_fluxo "  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_inbound_paradas_do_bruto();" "  FOR EACH ROW WHEN (false) EXECUTE FUNCTION public.whatsapp_inbound_paradas_do_bruto();"
derruba; P -q -1 -f "$MIG" >/dev/null  # a pós-condição sob prova é a da $MIG (o PRE dela recusa o corpo da virada)
sabota_aplica "SBP4 pós-condição pega a tabela da pendência aberta ao service_role" "REVOKE ALL ON public.whatsapp_inbound_paradas FROM PUBLIC, anon, authenticated, service_role;" "REVOKE ALL ON public.whatsapp_inbound_paradas FROM PUBLIC, anon, authenticated, service_role; GRANT SELECT ON public.whatsapp_inbound_paradas TO service_role;"
EXIGE=L1 VERDE=L8 sabota "SL1 a lista volta a só amarrar os dois templates à origem: 3º template passa (lote 12)" check_lista_fechada \
  "        OR (p_template_nome = 'colacor_status_pedido' AND p_origem = 'status_pedido')) IS NOT TRUE THEN" \
  "        OR (p_template_nome = 'colacor_status_pedido' AND p_origem = 'status_pedido')) IS NULL
       OR (p_template_nome = 'colacor_proposta_recompra' AND p_origem IS DISTINCT FROM 'proposta')
       OR (p_template_nome = 'colacor_status_pedido' AND p_origem IS DISTINCT FROM 'status_pedido') THEN"
EXIGE=L3 VERDE=L8 sabota "SL2 a lista confere só a origem: 3º template passa como 'proposta' (lote 12)" check_lista_fechada \
  "    IF ((p_template_nome = 'colacor_proposta_recompra' AND p_origem = 'proposta')" "    IF ((p_origem = 'proposta')"
EXIGE=L5 VERDE=L9 sabota "SL3 a lista confere só o template: proposta passa com origem 'rota' (lote 12)" check_lista_fechada \
  "    IF ((p_template_nome = 'colacor_proposta_recompra' AND p_origem = 'proposta')" "    IF ((p_template_nome = 'colacor_proposta_recompra')"
echo "sabotagens vermelhas: $SABS"
echo "RESULTADO: PASS=$PASS FAIL=$FAIL locale=$LC_ALL datcollate=$(q "SELECT datcollate FROM pg_database WHERE datname = current_database()")"
[ "$FAIL" = 0 ] && echo "PROVA-WHATSAPP-DISPARO-ROTA-OK"
[ "$FAIL" = 0 ]
