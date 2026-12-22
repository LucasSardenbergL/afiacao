#!/usr/bin/env bash
# PROVA PG17: segunda tentativa condicional do omie-sync-metadados.
# migration: 20261222230000_cron_metadados_segunda_tentativa.sql
#   bash db/test-cron-metadados-segunda-tentativa.sh [--falsificar]
# EXECUTA o comando guardado em cron.job contra um net.http_post que registra as chamadas.
# --falsificar: controle verde + 4 sabotagens (uma por vez), na MESMA invocação; cada uma
# precisa derrubar o assert NOMEADO, senão a prova é teatro.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="/opt/homebrew/opt/postgresql@17/bin"
PORT="${PGPORT_TEST:-5497}"
MIG="$REPO_ROOT/supabase/migrations/20261222230000_cron_metadados_segunda_tentativa.sql"
[ -x "$PGBIN/initdb" ] || { echo "postgresql@17 ausente"; exit 1; }
[ -f "$MIG" ] || { echo "migration ausente: $MIG"; exit 1; }

RODADA="$(mktemp -d "/tmp/pgtest-metadados2a.XXXXXX")"
export LC_ALL="${LC_ALL:-C}"
cleanup() {
  "$PGBIN/pg_ctl" -D "$RODADA/data" stop -m immediate >/dev/null 2>&1 || true
  rm -rf "$RODADA"
}
trap cleanup EXIT
"$PGBIN/initdb" -D "$RODADA/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$RODADA/data" -o "-p $PORT -k $RODADA -c listen_addresses=''" -l "$RODADA/pg.log" -w start >/dev/null

FALHOS=""; TOTAL=0
eq() {
  TOTAL=$((TOTAL+1))
  if [ "$2" = "$3" ]; then echo "  ok $1"; else echo "  FALHOU $1: esperado [$3], veio [$2]"; FALHOS="$FALHOS $1"; fi
}

prova() { # <migration> <db>
  local mig="$1" db="$2"
  FALHOS=""; TOTAL=0
  "$PGBIN/createdb" -p "$PORT" -h "$RODADA" -U postgres "$db"
  P() { "$PGBIN/psql" -X -q -tA -p "$PORT" -h "$RODADA" -U postgres -d "$db" -v ON_ERROR_STOP=1 "$@"; }
  P <<'SQL'
CREATE SCHEMA cron; CREATE SCHEMA net; CREATE SCHEMA vault;
CREATE TABLE cron.job(jobid bigserial PRIMARY KEY, jobname text UNIQUE, schedule text, command text, active boolean DEFAULT true);
CREATE FUNCTION cron.schedule(n text, s text, c text) RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO cron.job(jobname,schedule,command) VALUES(n,s,c)
  ON CONFLICT(jobname) DO UPDATE SET schedule=excluded.schedule, command=excluded.command RETURNING jobid $f$;
CREATE TABLE vault.decrypted_secrets(name text, decrypted_secret text);
INSERT INTO vault.decrypted_secrets VALUES('CRON_SECRET','segredo-de-teste');
CREATE TABLE net.chamadas(id bigserial PRIMARY KEY, url text, body jsonb, headers jsonb, t int);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds int DEFAULT 5000)
RETURNS bigint LANGUAGE sql VOLATILE AS $f$
  INSERT INTO net.chamadas(url,body,headers,t) VALUES($1,$2,$4,$5) RETURNING id $f$;
CREATE TABLE public.sync_state(entity_type text NOT NULL, account text NOT NULL, status text, last_sync_at timestamptz, UNIQUE(entity_type,account));
INSERT INTO cron.job(jobname,schedule,command) VALUES
  ('omie-sync-metadados-daily','30 8 * * *','diario'),('omie-sync-metadados-colacor-daily','45 8 * * *','diario');
SQL
  P -f "$mig" >/dev/null
  P -f "$mig" >/dev/null   # re-aplicar não pode duplicar

  eq IDEMPOTENTE "$(P -c "select count(*) from cron.job")" 4
  eq DIARIOS_INTACTOS "$(P -c "select string_agg(schedule||command,',' order by jobid) from cron.job where jobname like '%daily'")" "30 8 * * *diario,45 8 * * *diario"

  # dispara <conta>: executa o comando REAL do cron e devolve "n|corpos"
  dispara() {
    P -c "truncate net.chamadas" >/dev/null
    P -c "select command from cron.job where jobname='omie-sync-metadados-$1-2a-tentativa'" > "$RODADA/cmd.sql"
    [ -s "$RODADA/cmd.sql" ] || { echo SEM_COMANDO; return 0; }
    P -f "$RODADA/cmd.sql" >/dev/null
    P -c "select count(*)||'|'||coalesce(string_agg(body::text,','),'') from net.chamadas"
  }
  estado() { # <oben> <colacor>, cada um "status,idade"
    P -c "truncate public.sync_state" >/dev/null
    P -c "insert into public.sync_state values
      ('products_metadados','oben','${1%%,*}',now()-interval '${1##*,}'),
      ('products_metadados','colacor','${2%%,*}',now()-interval '${2##*,}'),
      ('products_metadados_ausentes','oben','complete',now()),
      ('products_metadados_ausentes','colacor','complete',now())" >/dev/null
  }
  local OB='1|{"accounts": ["vendas"]}' CO='1|{"accounts": ["colacor_vendas"]}'

  # dia normal: os diários completaram há ~2h
  estado 'complete,2 hours 13 minutes' 'complete,2 hours'
  eq NORMAL_OBEN "$(dispara oben)" '0|'
  eq NORMAL_COLACOR "$(dispara colacor)" '0|'
  # 22/12: só a colacor perdeu a execução; o marcador fresco da oben não pode calá-la
  estado 'complete,2 hours 13 minutes' 'complete,26 hours'
  eq PERDEU_COLACOR "$(dispara colacor)" "$CO"
  eq PERDEU_COLACOR_OBEN_QUIETA "$(dispara oben)" '0|'
  # o inverso
  estado 'complete,26 hours 13 minutes' 'complete,2 hours'
  eq PERDEU_OBEN "$(dispara oben)" "$OB"
  eq PERDEU_OBEN_COLACOR_QUIETA "$(dispara colacor)" '0|'
  # marcador recente que não é sucesso
  estado 'erro,2 hours' 'erro,2 hours'
  eq NAO_COMPLETE_OBEN "$(dispara oben)" "$OB"
  eq NAO_COMPLETE_COLACOR "$(dispara colacor)" "$CO"
  # ausente e nulo contam como não rodou
  P -c "truncate public.sync_state" >/dev/null
  eq AUSENTE_OBEN "$(dispara oben)" "$OB"
  P -c "insert into public.sync_state values('products_metadados','colacor','complete',null)" >/dev/null
  eq NULO_COLACOR "$(dispara colacor)" "$CO"
  eq TRANSPORTE "$(P -c "select t||'|'||url||'|'||(headers->>'x-cron-secret') from net.chamadas")" \
    '240000|https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-sync-metadados|segredo-de-teste'
}

echo "== controle"
prova "$MIG" controle
[ -z "$FALHOS" ] && [ "$TOTAL" = 13 ] || { echo "VERMELHO: total=$TOTAL falhos=$FALHOS"; exit 1; }

if [ "${1:-}" = "--falsificar" ]; then
  sabota() { # <nome> <assert esperado> <sed>
    sed -e "$3" "$MIG" > "$RODADA/$1.sql"
    cmp -s "$MIG" "$RODADA/$1.sql" && { echo "SABOTAGEM INERTE: $1"; exit 1; }
    echo "== sabotagem $1"
    prova "$RODADA/$1.sql" "$1"
    case " $FALHOS " in *" $2 "*) echo "  detectada por $2" ;; *) echo "NAO DETECTADA: $1 (falhos:$FALHOS)"; exit 1 ;; esac
  }
  sabota s1_condicao_invertida NORMAL_COLACOR 's/^WHERE NOT EXISTS (/WHERE EXISTS ( -- WHERE NOT EXISTS/'
  sabota s2_janela_larga PERDEU_COLACOR "s/interval '6 hours'/interval '30 hours'/"
  sabota s3_sem_status NAO_COMPLETE_OBEN "s/AND status='complete' AND/AND/"
  sabota s4_sem_entidade PERDEU_COLACOR "s/entity_type='products_metadados' AND/entity_type LIKE 'products_metadados%' AND/"
fi
echo "PROVA_OK"
