#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════╗
# PROVA PG17 — Canal WhatsApp PR-6: motor de disparo por rota (portão de reserva + elegibilidade).
# Migration sob prova: 20261211150000_whatsapp_disparo_rota.sql.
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
CREATE TYPE public.app_role AS ENUM ('employee','customer','master');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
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
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, phone text);
CREATE TABLE public.whatsapp_conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), phone_key text UNIQUE, customer_user_id uuid,
  opt_in_status text NOT NULL DEFAULT 'unknown', last_inbound_at timestamptz, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.route_disparo_config (id boolean PRIMARY KEY DEFAULT true, meta_tier_cap integer NOT NULL DEFAULT 1000);
INSERT INTO public.route_disparo_config VALUES (true, 1000);
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, status text DEFAULT 'rascunho',
  deleted_at timestamptz, order_date_kpi date, created_at timestamptz NOT NULL DEFAULT now());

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

S=11111111-1111-1111-1111-111111111111     # staff (employee)
M=33333333-3333-3333-3333-333333333333     # master
U=22222222-2222-2222-2222-222222222222     # customer (não-staff)
C1=c1000000-0000-0000-0000-000000000001
C2=c2000000-0000-0000-0000-000000000002
C3=c3000000-0000-0000-0000-000000000003
X=e0000000-0000-0000-0000-00000000000e     # execução
K1=3799990001; K2=3799990002; K3=3799990003   # phone_key canônica (nacional) de C1/C2/C3
D=2026-12-15
P -q <<SQL
INSERT INTO auth.users(id) VALUES ('$S'),('$U'),('$M') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles VALUES ('$S','employee'),('$U','customer'),('$M','master');
SQL

MIG="$REPO_ROOT/supabase/migrations/20261211150000_whatsapp_disparo_rota.sql"
QUIETO=0; PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); [ "$QUIETO" = 1 ] || echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); [ "$QUIETO" = 1 ] || echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
tem() { case "$2" in *"$3"*) ok "$1 ($3)";; *) bad "$1 — esperado conter [$3], veio [$2]";; esac; }
q()  { Pq -c "$1"; }
como() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
            -c "SET ROLE authenticated;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" | tail -1; }
comoval() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
               -c "SET ROLE authenticated;" -c "$2" | tail -1; }
comorole() { Pq -c "SET ROLE $1;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" | tail -1; }

espelho() { python3 - "$MIG" "$SAB/m.sql" "$1" "$2" <<'PY'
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
else bad "A0 migration falhou: $(head -c 800 "$SAB/a.log")"; exit 1; fi
if P -q -1 -f "$MIG" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente (cron não duplica)"
else bad "A0b re-aplicação falhou: $(head -c 600 "$SAB/a2.log")"; fi
# corpo alheio já vivo ⇒ PRE aborta antes de sobrescrever
q "CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_reservar(p_execucao_id uuid, p_data_rota date, p_customer_user_id uuid, p_dedupe_key text, p_phone_keys text[]) RETURNS TABLE (resultado text, log_id uuid) LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS \$x\$ BEGIN RETURN QUERY SELECT 'reservado'::text, NULL::uuid; END \$x\$;" >/dev/null
if P -q -1 -f "$MIG" > "$SAB/g.log" 2>&1; then bad "G PRE não pegou corpo alheio"
else tem "G PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: public.whatsapp_disparo_rota_reservar"; fi
q "DROP FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text,text[]);" >/dev/null
P -q -1 -f "$MIG" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — SEEDS (base limpa por check)
# ══════════════════════════════════════════════════════════════════
base() {
  q "TRUNCATE public.whatsapp_disparo_rota_log, public.whatsapp_template_sends, public.whatsapp_conversations, public.sales_orders,
              public.profiles, public.whatsapp_template_teto_diario, public.company_config;
     UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = true, modo_geral = false, piloto_clientes = ARRAY['$C1','$C2']::uuid[],
            max_envios_dia = 5, supressao_compra_dias = 7, cadencia_proposta_dias = 14;
     UPDATE public.whatsapp_templates SET ativo = true WHERE nome = 'colacor_proposta_recompra';
     UPDATE public.route_disparo_config SET meta_tier_cap = 1000;
     INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status, marketing_opt_in_em) VALUES
       ('$K1', '$C1', 'opt_in', now()), ('$K2', '$C2', 'opt_in', now()), ('$K3', '$C3', 'opt_in', now());
     INSERT INTO public.profiles (user_id, phone) VALUES
       ('$C1', '(37) 9999-0001'), ('$C2', '(37) 9999-0002'), ('$C3', '(37) 9999-0003');" >/dev/null
}
dk() { echo "proposta:$1:$D"; }
kd() { case "$1" in "$C1") echo "$K1";; "$C2") echo "$K2";; *) echo "$K3";; esac; }
# resv <cliente> [array SQL de phone_keys] — default: a phone_key canônica do cliente
resv() {
  local keys="${2:-}"
  [ -n "$keys" ] || keys="ARRAY['$(kd "$1")']"
  q "SELECT resultado FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$1', '$(dk "$1")', $keys)"
}
eleg() { q "SELECT $2 FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$1']::uuid[], now(), 7, 14)"; }
conv() { echo "(SELECT id FROM public.whatsapp_conversations WHERE phone_key = '$1')"; }
# tpl <dedupe> <phone_key da conversa> <phone_e164> <origem> <autor|NULL> — a reserva comum (whatsapp-send-template)
tpl() {
  local autor="NULL"; [ "$5" = "NULL" ] || autor="'$5'"
  q "SELECT resultado FROM public.whatsapp_template_reservar('$1', '${6:-colacor_proposta_recompra}', $(conv "$2"), '$3', '[]'::jsonb, '$4', $autor)"
}
# motor_final <cliente>: a edge do motor chamando a reserva comum (service_role ⇒ sem autor) com a vaga
motor_final() { tpl "$(dk "$1")" "$(kd "$1")" "+55$(kd "$1")" proposta NULL; }

# ══════════════════════════════════════════════════════════════════
# ZONA 4 — ASSERTS
# ══════════════════════════════════════════════════════════════════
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
  base; q "UPDATE public.whatsapp_conversations SET opt_in_status = 'unknown' WHERE phone_key = '$K1'" >/dev/null
  eq "N1 consentimento 'unknown' ⇒ sem_opt_in_marketing" "$(resv "$C1")" "sem_opt_in_marketing"
  base; q "UPDATE public.whatsapp_conversations SET marketing_opt_in_em = NULL WHERE phone_key = '$K1'" >/dev/null
  eq "N1b conversa em opt_in SEM o aceite OFERTAS (só respondeu o atendimento) ⇒ sem_opt_in_marketing" "$(resv "$C1")" "sem_opt_in_marketing"
  base; q "DELETE FROM public.whatsapp_conversations WHERE phone_key = '$K1'" >/dev/null
  eq "N2 sem conversa nenhuma ⇒ sem_opt_in_marketing" "$(resv "$C1")" "sem_opt_in_marketing"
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
  wait "$pa"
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
  tem "R9k staff não forja o aceite de ofertas (guarda da coluna)" "$(como "$S" "UPDATE public.whatsapp_conversations SET marketing_opt_in_em = now()")" "42501"
  eq  "R9l service_role (whatsapp-inbound) grava o aceite" "$(comorole service_role "UPDATE public.whatsapp_conversations SET marketing_opt_in_em = now() WHERE false")" "OK"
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
  base; q "UPDATE public.whatsapp_conversations SET phone_key = '3732220001' WHERE phone_key = '$K1';
           UPDATE public.profiles SET phone = '(37) 93222-0001' WHERE user_id = '$C1'" >/dev/null
  eq "P0-1 opt-in só no FIXO (variante sem o 9) não autoriza o CELULAR" "$(resv "$C1" "$CEL")" "sem_opt_in_marketing"
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('37932220001', '$C1', 'unknown')" >/dev/null
  eq "P0-1b conversa canônica 'unknown' + variante opt_in ⇒ sem_opt_in_marketing" "$(resv "$C1" "$CEL")" "sem_opt_in_marketing"
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_in', marketing_opt_in_em = now() WHERE phone_key = '37932220001'" >/dev/null
  eq "P0-1c opt-in na chave CANÔNICA ⇒ reservado" "$(resv "$C1" "$CEL")" "reservado"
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
  eq "P0-4h destino (to) diferente de +55+chave da vaga ⇒ destino_divergente" "$(tpl "$(dk "$C1")" "$K1" "$K1" proposta NULL)" "vaga_recusada:destino_divergente"
  base
  eq "P0-4i proposta automática SEM vaga ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:vaga_ausente"
  eq "P0-4j 1-toque (autor humano) segue sem vaga" "$(tpl "$(dk "$C1")" "$K1" "+55$K1" proposta "$S")" "reservado"
  eq "P0-4k aviso de pedido (PR-5, service_role, sem vaga) segue" "$(tpl "status:$C2:1" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  eq "P0-4l template de PROPOSTA com origem declarada 'status_pedido' ⇒ recusa (não dispensa vaga/tier)" "$(tpl "status:$C2:2" "$K2" "+55$K2" status_pedido NULL)" "vaga_recusada:origem_incompativel"
  base; resv "$C1" >/dev/null
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status) VALUES ('3198887777', '$C1', 'opt_out')" >/dev/null
  eq "P0-4m PARAR por OUTRO telefone do cliente entre a vaga e o POST ⇒ recusa" "$(motor_final "$C1")" "vaga_recusada:opt_out_cliente"
}
check_p0_tier_comum() { # P0-5: motor e 1-toque disputam o MESMO tier
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  resv "$C1" >/dev/null
  eq "P0-5 vaga do motor em voo + 1-toque de OUTRO destinatário, tier 1 ⇒ cap_meta" "$(tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S")" "cap_meta"
  eq "P0-5b ... e o claim foi desfeito (nenhum send)" "$(q "SELECT count(*) FROM public.whatsapp_template_sends")" "0"
  eq "P0-5c o próprio motor consome a vaga (a vaga dele não conta contra ele)" "$(motor_final "$C1")" "reservado"
  eq "P0-5d transacional (status do pedido) não é barrado pelo tier" "$(tpl "status:$C2:2" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           UPDATE public.whatsapp_conversations SET phone_key = '37932220001' WHERE phone_key = '$K1';
           UPDATE public.profiles SET phone = '(37) 93222-0001' WHERE user_id = '$C1';
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55 37 3222-0001', 'status:fixo', 'sent');" >/dev/null
  eq "P0-5j aviso ao FIXO não conta como o CELULAR (variante ≠ destinatário) ⇒ cap_meta" "$(resv "$C1" "ARRAY['37932220001','3732220001']")" "cap_meta"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S" >/dev/null
  eq "P0-5e 1-toque primeiro ⇒ o portão do motor vê o send e dá cap_meta" "$(resv "$C1")" "cap_meta"
  q "UPDATE public.whatsapp_template_sends SET status = 'sent'" >/dev/null
  eq "P0-5f duplicata da MESMA chave segue 'duplicata' (não cap_meta) — o auto-conserto do 1-toque depende disso" \
     "$(tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S")" "duplicata"
  base; q "INSERT INTO public.company_config VALUES ('whatsapp_template_teto_diario', '1')" >/dev/null
  tpl "status:a" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido >/dev/null
  eq "P0-5g teto diário do PR-1 continua valendo" "$(tpl "status:b" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "teto_excedido"
}
check_p0_corrida_comum() { # P0-5 sob concorrência: os DOIS caminhos reais
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', '$(dk "$C1")', ARRAY['$K1'])" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(tpl "$(dk "$C2")" "$K2" "+55$K2" proposta "$S")
  wait "$pa"
  eq "P0-5h motor segura a última vaga do tier; o 1-toque concorrente espera e vê cap_meta" "$rb" "cap_meta"
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_template_reservar('$(dk "$C2")', 'colacor_proposta_recompra', $(conv "$K2"), '+55$K2', '[]'::jsonb, 'proposta', '$S')" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  pa=$!
  sleep 0.4
  rb=$(resv "$C1")
  wait "$pa"
  eq "P0-5i 1-toque segura a última vaga; o portão do motor concorrente espera e vê cap_meta" "$rb" "cap_meta"
}
check_cadencia_retry() { # P1: cadência pelo instante efetivo da tentativa
  base; q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at, reservado_em)
           VALUES ('1', 'proposta:$C1:2026-11-20', 'queued', now() - interval '20 days', now() - interval '1 hour')" >/dev/null
  eq "E2g proposta criada há 20 dias e REENVIADA agora conta na cadência" "$(eleg "$C1" proposta_recente)" "t"
}

TODOS=(check_feliz check_chave check_default_desligado check_template check_piloto check_cap_dia check_cap_meta
       check_tier_fino check_consentimento check_cap_meta_distinto check_dup check_concorrencia check_acl check_rls check_supressao check_cadencia
       check_conversa check_linhas check_cron check_candidatos check_p0_canonica check_p0_compartilhado check_p0_vaga
       check_p0_tier_comum check_p0_corrida_comum check_cadencia_retry)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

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
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer);
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_destino(uuid,text[]);
               DROP FUNCTION IF EXISTS public.whatsapp_tier_24h(text[],text);
               DROP FUNCTION IF EXISTS public.whatsapp_phone_candidates(text);
               DROP FUNCTION IF EXISTS public.whatsapp_conversations_guarda_marketing() CASCADE;
               DROP FUNCTION IF EXISTS public.whatsapp_template_reservar(text,text,uuid,text,jsonb,text,uuid);" >/dev/null
            P -q -f "$VELHA"; }
sabota() { # rótulo check velho novo
  local rot="$1" chk="$2"
  espelho "$3" "$4"
  # sem o PÓS (o md5 do corpo sabotado não bate, por desenho) — o corpo sabotado é o que importa aqui
  python3 - "$SAB/m.sql" <<'PY'
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
i = t.index("DO $pos$")
open(p, "w", encoding="utf-8").write(t[:i])
PY
  derruba
  if ! P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $rot: espelho não aplicou — $(head -c 300 "$SAB/s.log")"; FAIL=$((FAIL+1)); return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$chk"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $rot: $chk ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $rot: $chk continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  derruba; P -q -1 -f "$MIG" >/dev/null
}
sabota_aplica() { # rótulo velho novo — a pós-condição TEM de abortar
  espelho "$2" "$3"
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1))
  else case "$(cat "$SAB/s.log")" in *"POS FALHOU"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: falhou por outro motivo — $(head -c 300 "$SAB/s.log")"; FAIL=$((FAIL+1));; esac; fi
}

sabota "S1 portão ignora a chave" check_chave "  IF v_cfg.envio_ativo IS NOT TRUE THEN" "  IF false THEN"
sabota "S2 portão ignora o piloto" check_piloto "  IF (v_cfg.modo_geral OR p_customer_user_id = ANY (v_cfg.piloto_clientes)) IS NOT TRUE THEN" "  IF false THEN"
sabota "S3 portão sem trava advisory" check_concorrencia "  PERFORM pg_advisory_xact_lock(hashtextextended('whatsapp_disparo_rota_reservar', 0));" "  PERFORM 1;"
sabota "S4 tier ignora o envio incerto" check_cap_meta "       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe" "       AND t.status <> 'failed'
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe"
sabota "S5 tier ignora a vaga em voo" check_cap_meta "     WHERE l.decisao IN ('reservado','incerto') AND l.criado_em >= now() - interval '24 hours'" "     WHERE false"
sabota "S6 supressão fora do universo canônico (orçamento vira compra)" check_supressao \
  "       AND so.status NOT IN ('cancelado','rascunho','pendente','orcamento')" "       AND so.status NOT IN ('cancelado','rascunho','pendente')"
sabota "S7 supressão ignora venda sem data" check_supressao \
  "max(COALESCE(so.order_date_kpi, (so.created_at AT TIME ZONE 'America/Sao_Paulo')::date)) AS ultima" "max(so.order_date_kpi) AS ultima"
sabota "S8 cadência ignora o envio em voo (queued)" check_cadencia \
  "     WHERE NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
     GROUP BY a.cid" "     WHERE t.status IN ('sent','delivered','read')
     GROUP BY a.cid"
sabota "S9 cadência ignora a vaga do motor" check_cadencia "       AND l.decisao IN ('reservado','enviado','incerto')
     GROUP BY l.customer_user_id" "       AND false
     GROUP BY l.customer_user_id"
sabota "S10 portão não confere envio manual" check_dup "  IF EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key" "  IF false AND EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key"
sabota "S11 portão aceita consentimento desconhecido" check_consentimento \
  "                    AND c.opt_in_status = 'opt_in' AND c.marketing_opt_in_em IS NOT NULL) THEN" "                    AND true) THEN"
sabota "S12 portão ignora o dono do telefone" check_consentimento \
  "WHERE c.phone_key = ANY (p_phone_keys) AND c.customer_user_id IS DISTINCT FROM p_customer_user_id) THEN" "WHERE false) THEN"
sabota "S19 opt-in aceito em QUALQUER variante (P0-1)" check_p0_canonica \
  "                  WHERE c.phone_key = p_phone_keys[1] AND c.customer_user_id = p_customer_user_id" \
  "                  WHERE c.phone_key = ANY (p_phone_keys) AND c.customer_user_id = p_customer_user_id"
sabota "S20 legal hold só na linha do opt-in (P0-1)" check_p0_canonica \
  "              WHERE c.phone_key = ANY (p_phone_keys) AND c.legal_hold IS TRUE) THEN" "              WHERE false) THEN"
sabota "S21 dono só pela conversa, cadastro ignorado (P0-2)" check_p0_compartilhado \
  "                AND public.whatsapp_phone_candidates(pr.phone) && p_phone_keys) THEN" "                AND false) THEN"
sabota "S22 reserva comum não relê a chave (P0-4)" check_p0_vaga "        ELSIF v_mcfg.envio_ativo IS NOT TRUE THEN" "        ELSIF false THEN"
sabota "S23 reserva comum não relê o piloto (P0-4)" check_p0_vaga \
  "        ELSIF (v_mcfg.modo_geral OR v_vaga.customer_user_id = ANY (v_mcfg.piloto_clientes)) IS NOT TRUE THEN" "        ELSIF false THEN"
sabota "S24 proposta automática não exige vaga (P0-4)" check_p0_vaga \
  "  v_motor    boolean := (p_origem = 'proposta' AND p_disparado_por IS NULL);" "  v_motor    boolean := false;"
sabota "S25 reserva comum não confere a conversa da vaga (P0-4)" check_p0_vaga \
  "                WHERE c.id = p_conversation_id AND c.phone_key = v_vaga.phone_key" "                WHERE true"
sabota "S26 reserva comum não confere o destino do POST (P0-4)" check_p0_vaga \
  "          IF v_motivo IS NULL AND pg_catalog.regexp_replace(COALESCE(p_phone_e164, ''), '\D', '', 'g')" \
  "          IF false AND pg_catalog.regexp_replace(COALESCE(p_phone_e164, ''), '\D', '', 'g')"
sabota "S27 vaga consumida pode autorizar de novo (P0-4)" check_p0_vaga "      ELSIF v_vaga.send_id IS NOT NULL THEN" "      ELSIF false THEN"
sabota "S28 reserva comum fora do tier (P0-5)" check_p0_tier_comum "    IF p_origem IN ('proposta', 'rota') THEN" "    IF false THEN"
sabota "S29 reserva comum sem a trava do motor (P0-5)" check_p0_corrida_comum \
  "  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_disparo_rota_reservar', 0));" "  PERFORM 1;"
sabota "S31 normalizador não tira o 0055 (r3 P0-4)" check_candidatos "  d := regexp_replace(d, '^0+', '');
  IF length(d) > 11" "  IF length(d) > 11"
sabota "S32 destino não confere o cadastro do próprio cliente (r3 P0-4)" check_p0_compartilhado \
  "                    AND p_phone_keys[1] = ANY (public.whatsapp_phone_candidates(pr.phone))) THEN" "                    OR true) THEN"
sabota "S33 reserva final ignora o PARAR por outro telefone (r3 P0-8)" check_p0_vaga \
  "              WHERE c.customer_user_id = p_customer_user_id AND c.opt_in_status = 'opt_out') THEN" "              WHERE false) THEN"
sabota "S34 tier desconta por variante (r3 P0-6)" check_p0_tier_comum \
  "  SELECT count(*)::bigint, COALESCE(bool_or(tudo.chave = p_phone_keys[1]), false) FROM tudo;" \
  "  SELECT count(*)::bigint, COALESCE(bool_or(tudo.chave = ANY (p_phone_keys)), false) FROM tudo;"
sabota "S35 origem declarada dispensa vaga do template de proposta (r3 P0-5)" check_p0_vaga \
  "    IF p_template_nome = 'colacor_proposta_recompra' AND p_origem IS DISTINCT FROM 'proposta' THEN" "    IF false THEN"
sabota "S36 portão aceita opt-in de CONVERSA sem o aceite OFERTAS" check_consentimento \
  "                    AND c.opt_in_status = 'opt_in' AND c.marketing_opt_in_em IS NOT NULL) THEN" "                    AND c.opt_in_status = 'opt_in') THEN"
sabota "S37 guarda da coluna deixa staff gravar o aceite" check_acl \
  "  IF current_user IN ('service_role', 'postgres', 'supabase_admin') THEN
    RETURN NEW;" "  IF true THEN
    RETURN NEW;"
sabota "S30 cadência pelo created_at (retry invisível)" check_cadencia_retry \
  "    SELECT a.cid, max(GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at))) AS em" "    SELECT a.cid, max(t.created_at) AS em"
sabota "S13 portão não revalida a compra" check_consentimento "  IF v_el.comprou_recente THEN" "  IF false THEN"
sabota "S14 portão ignora opt-out da variante" check_consentimento \
  "WHERE c.phone_key = ANY (p_phone_keys) AND c.opt_in_status = 'opt_out') THEN" "WHERE false) THEN"
sabota "S15 tier pelo created_at (retry invisível)" check_tier_fino \
  "     WHERE GREATEST(t.created_at, COALESCE(t.reservado_em, t.created_at)) >= now() - interval '24 hours'
       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
       AND t.dedupe_key IS DISTINCT FROM p_ignorar_dedupe" "     WHERE t.created_at >= now() - interval '24 hours'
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
  "LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp" "LANGUAGE plpgsql VOLATILE SECURITY DEFINER"
P -q -1 -f "$MIG" >/dev/null

# volta ao estado verdadeiro e reconfirma o controle
check_feliz >/dev/null
echo "sabotagens vermelhas: $SABS"
echo "RESULTADO: PASS=$PASS FAIL=$FAIL locale=$LC_ALL datcollate=$(q "SELECT datcollate FROM pg_database WHERE datname = current_database()")"
[ "$FAIL" = 0 ] && echo "PROVA-WHATSAPP-DISPARO-ROTA-OK"
[ "$FAIL" = 0 ]
