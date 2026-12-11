#!/usr/bin/env bash
# Prova PG17 da migration 20261211184357_retencao_lgpd_call_log (plano telefonia 2026-12-11, Tarefa 2.7).
#
# CONTROLE (precisa ficar verde ANTES de qualquer sabotagem, na MESMA invocação):
#   A0a o corpo do predecessor usado no stub tem o md5 de PROD (psql-ro)
#   A0 o md5 'este' gravado no arquivo é o md5(prosrc) real do corpo do arquivo
#   A1 apply sobre o predecessor de prod passa
#   A2 o apply não deixa as linhas de prova da postcondição no banco
#   A3 expurgo real: linha velha anulada (display_name/phone_raw/source_payload), o resto da linha fica;
#      linha nova intacta; linha velha em legal hold intacta; contagem = 1
#   A4 chamada repetida é idempotente (call_log_identificacao = 0, linhas iguais)
#   A5 o expurgo do predecessor continua (farmer_calls.transcript velho → NULL; novo fica)
#   A6 piso de 90 dias continua (22023)
#   A7 ACL: anon/authenticated sem EXECUTE
#   A8 re-apply da migration passa (PRE aceita 'este')
# FALSIFICAÇÃO (uma camada por vez, banco novo cada; a função sabotada recebe o md5 dela, para que a
# PÓS não pegue no lugar da camada sob teste):
#   F1 WHERE sem corte de prazo          → NOVA_TOCADA
#   F2 WHERE sem legal hold              → HOLD_TOCADA
#   F3 SET sem phone_raw                 → VELHA_NAO_ANULADA
#   F4 CHECK do motivo trocado por true  → HOLD_SEM_MOTIVO_ACEITO
#   F5 sub-bloco sem o RAISE de reverter → PROVA_NAO_REVERTIDA
#   F6 prod com corpo derivado           → PRE_RETENCAO_CALL_LOG_FALHOU (e o corpo derivado fica)
#   F7 md5 errado só na PÓS              → POS_RETENCAO_CALL_LOG_FALHOU
#
#   LC_ALL=C bash db/test-retencao-lgpd-call-log.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261211184357_retencao_lgpd_call_log.sql"
PRED="$REPO_ROOT/supabase/migrations/20261012205652_retencao_lgpd_conversas.sql"
MD5_PRED="5be240502d30b83ae10597ae2c616ef7"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-retencao-call-log.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;" >/dev/null

# Corpo do predecessor, byte-a-byte do M-36 (prod = repo, conferido via psql-ro em 2026-12-11).
# shellcheck disable=SC2016  # $function$ é o delimitador SQL literal, não expansão de shell
sed -n '/^CREATE OR REPLACE FUNCTION private.expurgar_conteudo_conversas/,/^\$function\$;/p' "$PRED" > "$DIR/pred.sql"

# md5(prosrc) do CREATE FUNCTION contido num arquivo de migration ($1).
md5_do_corpo() {
  local db="md5_$RANDOM$RANDOM"
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  # shellcheck disable=SC2016  # $function$ é o delimitador SQL literal, não expansão de shell
  sed -n '/^CREATE OR REPLACE FUNCTION private.expurgar_conteudo_conversas/,/^\$function\$;/p' "$1" > "$DIR/corpo.sql"
  sql "$db" -c "CREATE SCHEMA private" >/dev/null
  sql "$db" -f "$DIR/corpo.sql" >/dev/null
  sql "$db" -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)')"
}

# $1 = banco · $2 = 'deriva' semeia um corpo de prod diferente do predecessor revisado
montar() {
  sql postgres -c "CREATE DATABASE $1" >/dev/null
  sql "$1" >/dev/null <<'SQL'
CREATE SCHEMA private;
CREATE SCHEMA cron;
CREATE TABLE cron.job (jobid bigserial PRIMARY KEY, jobname text UNIQUE, schedule text NOT NULL,
  command text NOT NULL, active boolean NOT NULL DEFAULT true);
INSERT INTO cron.job (jobname, schedule, command)
  VALUES ('lgpd-expurgo-conversas-diario', '40 4 * * *', 'SELECT private.expurgar_conteudo_conversas(90);');
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL,
  transcript text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), started_at timestamptz NOT NULL,
  transcript_summary text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), session_id uuid,
  created_at timestamptz NOT NULL, transcript_snippet text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), conversation_id uuid,
  created_at timestamptz NOT NULL, body text, transcript text, media_url text, media_id text);
CREATE TABLE public.whatsapp_webhook_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  received_at timestamptz NOT NULL, processed_at timestamptz);
CREATE TYPE public.call_direction AS ENUM ('inbound','outbound');
CREATE TYPE public.call_status AS ENUM ('ringing','answered','missed','rejected','busy','failed','canceled','ended');
-- call_log com as colunas de prod (information_schema via psql-ro, 2026-12-11)
CREATE TABLE public.call_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  farmer_id uuid NOT NULL,
  direction public.call_direction NOT NULL,
  status public.call_status NOT NULL DEFAULT 'ringing',
  provider text NOT NULL CHECK (provider IN ('nvoip_click_to_call','nvoip_sip','manual')),
  provider_call_id text, sip_call_id text, customer_user_id uuid, matched_contact_id uuid,
  match_confidence text, display_name text, phone_normalized text, phone_raw text, caller_id_used text,
  recorded boolean NOT NULL DEFAULT false, started_at timestamptz NOT NULL DEFAULT now(),
  answered_at timestamptz, ended_at timestamptz, duration_seconds int NOT NULL DEFAULT 0,
  acknowledged_at timestamptz, source text NOT NULL DEFAULT 'app', source_payload jsonb,
  last_synced_at timestamptz, farmer_call_id uuid, created_at timestamptz NOT NULL DEFAULT now());
SQL
  sql "$1" -f "$DIR/pred.sql" >/dev/null
  sql "$1" -c "REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(int) FROM PUBLIC, anon, authenticated" >/dev/null
  if [ "${2:-}" = "deriva" ]; then
    sed 's/^  v_corte := now() - make_interval(days => p_dias);$/  v_corte := now() - make_interval(days => p_dias); -- deriva/' \
      "$DIR/pred.sql" > "$DIR/deriva.sql"
    sql "$1" -f "$DIR/deriva.sql" >/dev/null
  fi
}

# -1 = transação única, como o `db:aplicar` (o arquivo não traz BEGIN/COMMIT).
aplicar() { sql "$1" -1 -f "$2" 2>&1; }

MD5_ESTE="$(md5_do_corpo "$MIG")"
MD5_PRED_STUB="$(md5_do_corpo "$PRED")"

# ── CONTROLE ─────────────────────────────────────────────────────────────
if [ "$MD5_PRED_STUB" = "$MD5_PRED" ]; then ok "A0a predecessor do stub = md5 de prod ($MD5_PRED)"; else nok "A0a stub=$MD5_PRED_STUB prod=$MD5_PRED"; fi
N_ESTE="$(grep -c "'$MD5_ESTE'" "$MIG" || true)"
if [ "$N_ESTE" = "2" ]; then ok "A0 md5 este ($MD5_ESTE) gravado na PRE e na POS"; else nok "A0 md5 este=$MD5_ESTE ocorre $N_ESTE vez(es) no arquivo"; fi

montar ctl
if aplicar ctl "$MIG" >/dev/null; then ok "A1 apply sobre o predecessor passou"; else nok "A1 apply falhou: $(aplicar ctl "$MIG" || true)"; fi

if [ "$(sql ctl -c "SELECT count(*) FROM public.call_log")" = "0" ]; then ok "A2 linhas de prova revertidas"; else nok "A2 sobrou linha de prova"; fi

sql ctl >/dev/null <<'SQL'
INSERT INTO public.call_log (id, farmer_id, direction, provider, display_name, phone_raw, phone_normalized,
  customer_user_id, source_payload, started_at, duration_seconds, legal_hold, legal_hold_motivo) VALUES
  ('00000000-0000-0000-0000-00000000000a', gen_random_uuid(), 'inbound',  'manual', 'Ana',  '(11) 1', '111',
   '00000000-0000-0000-0000-0000000000c1', '{"x":1}', now() - interval '91 days', 42, false, NULL),
  ('00000000-0000-0000-0000-00000000000b', gen_random_uuid(), 'outbound', 'manual', 'Bia',  '(11) 2', '112',
   NULL, '{"x":2}', now() - interval '89 days', 7, false, NULL),
  ('00000000-0000-0000-0000-00000000000c', gen_random_uuid(), 'inbound',  'manual', 'Caio', '(11) 3', '113',
   NULL, '{"x":3}', now() - interval '300 days', 9, true, 'processo 123');
INSERT INTO public.farmer_calls (created_at, transcript) VALUES
  (now() - interval '100 days', 'fala velha'), (now() - interval '1 day', 'fala nova');
SQL
R1="$(sql ctl -c "SELECT private.expurgar_conteudo_conversas(90)->>'call_log_identificacao'")"
EST="$(sql ctl -c "SELECT string_agg(concat_ws('|', right(id::text,1), coalesce(display_name,'-'), coalesce(phone_raw,'-'),
  coalesce(source_payload::text,'-'), phone_normalized, coalesce(customer_user_id::text,'-'), duration_seconds), ';' ORDER BY id)
  FROM public.call_log")"
ESPERADO='a|-|-|-|111|00000000-0000-0000-0000-0000000000c1|42;b|Bia|(11) 2|{"x": 2}|112|-|7;c|Caio|(11) 3|{"x": 3}|113|-|9'
if [ "$R1" = "1" ] && [ "$EST" = "$ESPERADO" ]; then
  ok "A3 so a velha sem hold foi anulada; resto da linha, nova e hold intactos"
else
  nok "A3 r=$R1 estado=$EST"
fi

R2="$(sql ctl -c "SELECT private.expurgar_conteudo_conversas(90)->>'call_log_identificacao'")"
EST2="$(sql ctl -c "SELECT string_agg(concat_ws('|', right(id::text,1), coalesce(display_name,'-'), coalesce(phone_raw,'-'),
  coalesce(source_payload::text,'-'), phone_normalized, coalesce(customer_user_id::text,'-'), duration_seconds), ';' ORDER BY id)
  FROM public.call_log")"
if [ "$R2" = "0" ] && [ "$EST2" = "$ESPERADO" ]; then ok "A4 chamada repetida idempotente"; else nok "A4 r=$R2 estado=$EST2"; fi

FC="$(sql ctl -c "SELECT string_agg(coalesce(transcript,'-'), ',' ORDER BY created_at) FROM public.farmer_calls")"
if [ "$FC" = "-,fala nova" ]; then ok "A5 expurgo do predecessor (farmer_calls) preservado"; else nok "A5 farmer_calls=$FC"; fi

PISO="$(sql ctl -c "DO \$x\$ BEGIN PERFORM private.expurgar_conteudo_conversas(30); RAISE EXCEPTION 'PISO_ACEITO';
  EXCEPTION WHEN SQLSTATE '22023' THEN RAISE NOTICE 'PISO_OK'; END \$x\$" 2>&1 || true)"
case "$PISO" in *PISO_OK*) ok "A6 piso de 90 dias (22023)";; *) nok "A6 piso: $PISO";; esac

ACL="$(sql ctl -c "SELECT has_function_privilege('anon','private.expurgar_conteudo_conversas(integer)','EXECUTE')
  OR has_function_privilege('authenticated','private.expurgar_conteudo_conversas(integer)','EXECUTE')")"
if [ "$ACL" = "f" ]; then ok "A7 anon/authenticated sem EXECUTE"; else nok "A7 acl=$ACL"; fi

if aplicar ctl "$MIG" >/dev/null; then ok "A8 re-apply passou (PRE aceita este)"; else nok "A8 re-apply falhou"; fi

echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne 10 ]; then echo "CONTROLE_VERMELHO: falsificacao nao roda"; exit 1; fi

# ── FALSIFICAÇÃO (só depois do controle verde) ───────────────────────────
# $1 = rótulo · $2 = expressão perl (sabotagem) · $3 = marcador esperado · $4 = 'deriva' (opcional)
# A função sabotada recebe o PRÓPRIO md5 na PRE/PÓS, salvo quando a camada sob teste é a PÓS (F7).
falsificar() {
  local rot="$1" expr="$2" marca="$3" modo="${4:-}" sab="$DIR/sab_$1.sql" db md5s saida
  db="sab_$(printf %s "$1" | tr "[:upper:]" "[:lower:]")"
  perl -0pe "$expr" "$MIG" > "$sab"
  if cmp -s "$sab" "$MIG" && [ "$modo" != "deriva" ]; then nok "$rot sabotagem nao alterou o arquivo"; return; fi
  if [ "$modo" != "pos" ]; then
    md5s="$(md5_do_corpo "$sab")"
    perl -pi -e "s/\Q$MD5_ESTE\E/$md5s/g" "$sab"
  fi
  montar "$db" "$modo"
  saida="$(aplicar "$db" "$sab" || true)"
  case "$saida" in *"$marca"*) ok "$rot vermelho com $marca";; *) nok "$rot passou/errou: $saida";; esac
}

falsificar F1 's/   WHERE started_at < v_corte AND NOT legal_hold\n     AND \(display_name/   WHERE NOT legal_hold\n     AND (display_name/' NOVA_TOCADA
falsificar F2 's/   WHERE started_at < v_corte AND NOT legal_hold\n     AND \(display_name/   WHERE started_at < v_corte\n     AND (display_name/' HOLD_TOCADA
falsificar F3 's/SET display_name = NULL, phone_raw = NULL, source_payload = NULL/SET display_name = NULL, source_payload = NULL/' VELHA_NAO_ANULADA
falsificar F4 "s/CHECK \(NOT legal_hold OR nullif\(btrim\(legal_hold_motivo\), ''\) IS NOT NULL\);/CHECK (true);/" HOLD_SEM_MOTIVO_ACEITO
falsificar F5 "s/    RAISE EXCEPTION 'reverter' USING ERRCODE = 'RCL00';\n//" PROVA_NAO_REVERTIDA
falsificar F6 's/^//' PRE_RETENCAO_CALL_LOG_FALHOU deriva
DERIVA_FICOU="$(sql sab_f6 -c "SELECT prosrc LIKE '%-- deriva%' FROM pg_proc WHERE oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)')")"
if [ "$DERIVA_FICOU" = "t" ]; then ok "F6b rollback: corpo derivado de prod nao foi apagado"; else nok "F6b deriva=$DERIVA_FICOU"; fi
falsificar F7 "s/(IS DISTINCT FROM ')$MD5_ESTE'/\${1}00000000000000000000000000000000'/" POS_RETENCAO_CALL_LOG_FALHOU pos

echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 18 ] && echo "PROVA_OK"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 18 ]
