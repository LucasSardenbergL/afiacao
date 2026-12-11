#!/usr/bin/env bash
# Prova PG17 da migration 20261211154117_call_log_backstop_religado (plano telefonia 2026-12-11, A3).
#   A1 aplicada: job ativo, agenda */5, comando IDÊNTICO ao de prod (alter_job não toca o comando)
#   A2 idempotente: re-aplicar não erra e não muda o estado
#   A3 job ausente: a migration aborta com BACKSTOP_AUSENTE (não recria em silêncio)
#   A4 o comando preservado fecha só o que deve: ringing>90s inbound→missed, outbound→failed;
#      ringing recente e linha já terminal ficam intactas
#   F1 FALSIFICAÇÃO (mesma invocação, depois do controle verde): um alter_job que ignora a agenda
#      tem de derrubar o apply com POST_BACKSTOP_FALHOU
#
#   bash db/test-call-log-backstop-religado.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261211154117_call_log_backstop_religado.sql"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-backstop.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS $1"; }
nok()  { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql()  { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

# Comando byte-a-byte como em prod (psql-ro, 2026-12-11).
CMD="UPDATE public.call_log
      SET status = CASE WHEN direction = 'inbound' THEN 'missed'::public.call_status ELSE 'failed'::public.call_status END,
          ended_at = COALESCE(ended_at, now())
      WHERE status = 'ringing'
        AND started_at < now() - interval '90 seconds'"

# $1 = banco · $2 = 'sim' semeia o job · $3 = 'sabotado' troca o alter_job por um que ignora a agenda
montar() {
  sql postgres -c "CREATE DATABASE $1" >/dev/null
  local agenda="COALESCE(alter_job.schedule, j.schedule)"
  [ "${3:-}" = "sabotado" ] && agenda="j.schedule"
  sql "$1" <<SQL
CREATE SCHEMA cron;
CREATE TABLE cron.job (jobid bigserial PRIMARY KEY, jobname text UNIQUE, schedule text NOT NULL,
  command text NOT NULL, active boolean NOT NULL DEFAULT true, username text NOT NULL DEFAULT 'postgres');
CREATE FUNCTION cron.alter_job(job_id bigint, schedule text DEFAULT NULL, command text DEFAULT NULL,
  database text DEFAULT NULL, username text DEFAULT NULL, active boolean DEFAULT NULL)
RETURNS void LANGUAGE sql AS \$\$
  UPDATE cron.job j SET schedule = $agenda,
                        command  = COALESCE(alter_job.command, j.command),
                        active   = COALESCE(alter_job.active, j.active)
   WHERE j.jobid = alter_job.job_id \$\$;
CREATE TYPE public.call_status AS ENUM ('ringing','answered','missed','rejected','busy','failed','canceled','ended');
CREATE TABLE public.call_log (id serial PRIMARY KEY, direction text NOT NULL, status public.call_status NOT NULL,
  started_at timestamptz NOT NULL, ended_at timestamptz);
SQL
  if [ "${2:-}" = "sim" ]; then
    sql "$1" -v cmd="$CMD" <<'SQL'
INSERT INTO cron.job (jobname, schedule, command, active) VALUES ('call-log-missed-backstop', '* * * * *', :'cmd', false);
SQL
  fi
}

# -1 = transação única, como o `db:aplicar` (o arquivo não traz BEGIN/COMMIT; sem isto o 1º DO
# ficaria gravado mesmo com a postcondição abortando — é o que o F1b vigia).
aplicar() { sql "$1" -1 -f "$MIG" 2>&1; }

# ── CONTROLE ─────────────────────────────────────────────────────────────
montar ctl sim
if aplicar ctl >/dev/null; then ok "A1a apply passou"; else nok "A1a apply falhou"; fi
EST="$(sql ctl -c "SELECT active||'|'||schedule FROM cron.job WHERE jobname='call-log-missed-backstop'")"
if [ "$EST" = "true|*/5 * * * *" ]; then ok "A1b ativo em */5"; else nok "A1b estado=$EST"; fi
IGUAL="$(printf '%s\n' "SELECT command = :'cmd' FROM cron.job WHERE jobname='call-log-missed-backstop';" | sql ctl -v cmd="$CMD")"
if [ "$IGUAL" = "t" ]; then ok "A1c comando preservado byte-a-byte"; else nok "A1c comando mudou"; fi

if aplicar ctl >/dev/null; then ok "A2a re-apply passou"; else nok "A2a re-apply falhou"; fi
EST2="$(sql ctl -c "SELECT count(*)||'|'||bool_and(active)||'|'||min(schedule) FROM cron.job")"
if [ "$EST2" = "1|true|*/5 * * * *" ]; then ok "A2b estado igual após re-apply"; else nok "A2b estado=$EST2"; fi

montar ausente nao
SAIDA="$(aplicar ausente || true)"
case "$SAIDA" in *BACKSTOP_AUSENTE*) ok "A3 job ausente aborta com BACKSTOP_AUSENTE";; *) nok "A3 saída: $SAIDA";; esac

sql ctl <<'SQL'
INSERT INTO public.call_log (direction, status, started_at) VALUES
  ('inbound',  'ringing', now() - interval '5 minutes'),
  ('outbound', 'ringing', now() - interval '5 minutes'),
  ('outbound', 'ringing', now() - interval '10 seconds'),
  ('outbound', 'ended',   now() - interval '5 minutes');
SQL
sql ctl -c "DO \$x\$ BEGIN EXECUTE (SELECT command FROM cron.job WHERE jobname='call-log-missed-backstop'); END \$x\$"
RES="$(sql ctl -c "SELECT string_agg(status::text, ',' ORDER BY id) FROM public.call_log")"
if [ "$RES" = "missed,failed,ringing,ended" ]; then ok "A4 comando fecha só ringing>90s (inbound→missed, outbound→failed)"; else nok "A4 resultado=$RES"; fi

echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne 7 ]; then echo "❌ controle vermelho — falsificação não roda"; exit 1; fi

# ── FALSIFICAÇÃO (só depois do controle verde) ───────────────────────────
montar sab sim sabotado
SAIDA="$(aplicar sab || true)"
case "$SAIDA" in *POST_BACKSTOP_FALHOU*) ok "F1 alter_job sabotado derruba o apply na postcondição";; *) nok "F1 sabotagem passou: $SAIDA";; esac
ATIVO="$(sql sab -c "SELECT active FROM cron.job")"
if [ "$ATIVO" = "f" ]; then ok "F1b rollback: job continua desligado"; else nok "F1b job ficou active=$ATIVO"; fi

echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 9 ] && echo "PROVA_OK"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 9 ]
