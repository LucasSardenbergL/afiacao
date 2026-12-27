#!/usr/bin/env bash
# PROVA PG17 — *_expurgo_trava_prospect.sql: o expurgo LGPD não anonimiza o prospect que está sendo vinculado a uma
# ligação nova, e não entra em impasse (40P01) com quem mexe em várias ligações do mesmo telefone.
#   bash db/test-expurgo-corrida-prospect.sh > /tmp/t.log 2>&1; echo "exit=$?"      (NÃO pipe pra tail)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-expurgo-corrida-prospect.sh
#
# Tabela, FK composta, guarda e RPC são as REAIS (extraídas de 20261212200000). Cenas de DUAS sessões, por SINAL:
#   V1 vínculo em voo (pela RPC e por UPDATE direto), prospect livre, preso por hold, e recente
#   V2 o vínculo é confirmado ENTRE o snapshot do comando que trava e a trava: só a reconferência posterior o vê
#   D1 impasse prospect × ligação: a RPC tem P e quer a ligação A; o expurgo tem A e quer P
#   D2 impasse entre ligações: a RPC tem X e quer A; o expurgo tem A e quer X
#   L1 retenção em voo numa ligação antiga, que só solta por sinal: não é esperada
#   L2 a mesma, que confirma assim que alguém a espera: não é apagada
#   X1 o expurgo chega primeiro: a RPC espera e cria um cadastro novo, nunca reusa o anonimizado
#   X2 LIMITE CONHECIDO: vínculo por UPDATE direto que chega depois da trava fica com o cadastro anonimizado (a FK aceita)
# FALSIFICAÇÃO: cada sabotagem do corpo tem o retrato EXATO esperado; controle verde na mesma invocação.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$(ls "$REPO_ROOT"/supabase/migrations/*_expurgo_trava_prospect.sql)"
PRED="$REPO_ROOT/supabase/migrations/20261227105113_expurgo_trava_retencao_legal.sql"
TEL="$REPO_ROOT/supabase/migrations/20261212200000_telefonia_prospects.sql"
HOLD="$REPO_ROOT/supabase/migrations/20261212092015_legal_hold_so_master.sql"
MD5_PRED="17f2ef5532c12ff8ba4fcbcf777ac635"   # o corpo de 20261227105113
MD5_RPC="c23011dc4d003c659a2b7e6baa695cf8"    # public.telefonia_cadastrar_prospect viva, psql-ro em 2026-12-27
MD5_HOLD="73015de4768b0aa7104011fb76ee79fb"   # idem, public.definir_legal_hold
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-exp-prospect.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR -c fsync=off -c deadlock_timeout=200ms -c listen_addresses=''" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS $1"
  else FAIL=$((FAIL+1)); printf 'FAIL %s\n   veio     [%s]\n   esperado [%s]\n' "$1" "$2" "$3"; fi; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -qAt "${@:2}"; }
clona() { sql postgres -c "CREATE DATABASE $1 TEMPLATE $2" >/dev/null; }

FN="private.expurgar_conteudo_conversas(integer)"
corpo() { sed -n "/^CREATE OR REPLACE FUNCTION private\\.expurgar_conteudo_conversas(/,/^\\\$function\\\$;/p" "$1"; }
corpo "$PRED" > "$DIR/pred.sql"; corpo "$MIG" > "$DIR/novo.sql"
# shellcheck disable=SC2016  # $function$ é o delimitador do SQL
sed -n '/^    CREATE FUNCTION public\.definir_legal_hold(/,/^    \$function\$;/p' "$HOLD" > "$DIR/hold.sql"
# tabela, RLS, FK, guarda e RPC reais: tudo que vem antes da seção do expurgo
sed -n '/^CREATE TABLE IF NOT EXISTS public\.telefonia_prospects/,/^-- 5) Expurgo LGPD/p' "$TEL" > "$DIR/tel.sql"

# ── banco-molde ANTES desta migration ─────────────────────────────────────────────────────────────
sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN" >/dev/null
clona antes template1
sql antes >/dev/null <<'SQL'
CREATE SCHEMA private; CREATE SCHEMA auth;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TYPE public.commercial_role AS ENUM ('gerencial', 'estrategico', 'super_admin');
CREATE TABLE public.commercial_roles (user_id uuid, commercial_role public.commercial_role);
-- ids curtos: u(1) = …0001; a vendedora é a u(999)
CREATE FUNCTION public.u(n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT lpad(n::text, 32, '0')::uuid $$;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$ SELECT public.u(999) $$;
CREATE FUNCTION public.has_role(uuid, public.app_role) RETURNS boolean LANGUAGE sql AS $$ SELECT true $$;
CREATE FUNCTION public.resolver_cliente_por_telefone(text) RETURNS TABLE (id uuid) LANGUAGE sql AS $$ SELECT NULL::uuid WHERE false $$;
CREATE TABLE public.legal_hold_auditoria (tabela text, registro_id uuid, hold_antes boolean, hold_depois boolean, motivo text, autor uuid);
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  transcript text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY, started_at timestamptz NOT NULL DEFAULT now(),
  transcript_summary text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz DEFAULT now(),
  session_id uuid NOT NULL REFERENCES public.farmer_copilot_sessions ON DELETE CASCADE, transcript_snippet text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations ON DELETE CASCADE,
  body text, transcript text, media_url text, media_id text);
CREATE TABLE public.whatsapp_webhook_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), received_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.call_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), farmer_id uuid NOT NULL DEFAULT public.u(999), customer_user_id uuid,
  display_name text, phone_raw text, phone_normalized text, source_payload jsonb, started_at timestamptz NOT NULL DEFAULT now(),
  legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text,
  CONSTRAINT call_log_legal_hold_motivo_chk CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL));
CREATE TABLE public.agente_pedido_entrada (id uuid PRIMARY KEY, conversation_id uuid NOT NULL, criada_em timestamptz NOT NULL, contato_nome text);
CREATE TABLE public.agente_pedido_linha (entrada_id uuid NOT NULL, trecho_original text);
CREATE TABLE public.agente_pedido_mensagem_destino (message_id uuid PRIMARY KEY, entrada_id uuid);
CREATE TABLE public.t_sinal (x int);
-- avisa que chegou (advisory) e segura até o SINAL, ou (sem p_so_sinal) até alguém esperar uma trava nossa; teto de 30 s, e estourar é
-- erro (pg_locks e não pg_stat_activity: este fica congelado na transação)
CREATE FUNCTION public.t_ate(p_so_sinal boolean DEFAULT false) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_advisory_xact_lock_shared(4711);
  FOR i IN 1..1500 LOOP
    IF EXISTS (SELECT 1 FROM public.t_sinal)
       OR NOT p_so_sinal AND EXISTS (SELECT 1 FROM pg_locks l WHERE NOT l.granted AND l.transactionid = pg_current_xact_id_if_assigned()::xid) THEN RETURN true; END IF;
    PERFORM pg_sleep(0.02);
  END LOOP;
  RAISE EXCEPTION 'SEM_SINAL';
END $$;
SQL
sql antes -f "$DIR/tel.sql" >/dev/null 2>&1
sql antes >/dev/null <<'SQL'
-- pausa a RPC REAL no meio (prospect já gravado, ligações ainda não), só na sessão que pedir
CREATE FUNCTION public.t_pausa() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN IF current_setting('test.pausa', true) = 'sim' THEN PERFORM public.t_ate(); END IF; RETURN NULL; END $$;
CREATE TRIGGER t_pausa AFTER INSERT OR UPDATE ON public.telefonia_prospects FOR EACH ROW EXECUTE FUNCTION public.t_pausa();
SQL
sql antes -f "$DIR/pred.sql" -f "$DIR/hold.sql" >/dev/null
sql antes -c "REVOKE ALL ON FUNCTION $FN FROM PUBLIC" >/dev/null
md5_vivo() { sql "$1" -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$2'::regprocedure"; }
# -1 = transação única, como o db:aplicar. Marcador só vale com exit 0; erro só com exit diferente de 0.
aplica() { local o rc=0; o="$(sql "$1" -1 -f "${2:-$MIG}" 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$o" | grep -o 'POS_EXPURGO_PROSPECT_OK' || echo "exit 0 sem marcador"
  else printf '%s\n' "$o" | grep -oE '(PRE|POS)_EXPURGO_PROSPECT_FALHOU: [a-z_]+' || echo "exit=$rc $o"; fi; }

# ══ APLICAÇÃO ═════════════════════════════════════════════════════════════════════════════════════
eq "A0 corpos de partida: o expurgo de 20261227105113, e a RPC e a retenção vivas em produção" \
  "$(md5_vivo antes "$FN")|$(md5_vivo antes 'public.telefonia_cadastrar_prospect(uuid,text,text)')|$(md5_vivo antes 'public.definir_legal_hold(text,uuid,boolean,text)')" "$MD5_PRED|$MD5_RPC|$MD5_HOLD"
clona base antes
eq "A1 aplica sobre o corpo anterior" "$(aplica base)" "POS_EXPURGO_PROSPECT_OK"
eq "A2 reaplica" "$(aplica base)" "POS_EXPURGO_PROSPECT_OK"

# ══ SEM CONCORRÊNCIA: mesmo retorno e mesmo estado que o corpo anterior ═══════════════════════════
misto() { sql "$1" >/dev/null <<'SQL'
INSERT INTO public.whatsapp_conversations (id, legal_hold) SELECT public.u(g), g % 5 = 0 FROM generate_series(1, 20) g;
INSERT INTO public.whatsapp_messages (id, conversation_id, created_at, body) SELECT public.u(g), public.u(1 + g % 20), now() - make_interval(days => g, hours => 1), 'b' FROM generate_series(1, 180) g;
INSERT INTO public.farmer_copilot_sessions (id, started_at, transcript_summary, legal_hold) SELECT public.u(g), now() - make_interval(days => g * 10, hours => 1), 's', g % 6 = 0 FROM generate_series(1, 20) g;
INSERT INTO public.farmer_copilot_events (id, session_id, created_at, transcript_snippet) SELECT public.u(g), public.u(1 + g % 20), now() - make_interval(days => g, hours => 1), 'e' FROM generate_series(1, 180) g;
INSERT INTO public.farmer_calls (id, created_at, transcript, legal_hold) SELECT public.u(g), now() - make_interval(days => g * 10, hours => 1), 'c', g % 4 = 0 FROM generate_series(1, 20) g;
INSERT INTO public.telefonia_prospects (id, criado_por, nome, empresa, telefone_normalizado, created_at) SELECT public.u(g), public.u(999), 'pp', 'q', (3700000000 + g)::text, now() - make_interval(days => 60 + g * 2) FROM generate_series(1, 40) g;
INSERT INTO public.call_log (id, display_name, phone_raw, phone_normalized, source_payload, prospect_id, started_at, legal_hold, legal_hold_motivo)
  SELECT public.u(g), CASE WHEN g % 2 = 0 THEN 'd' END, CASE WHEN g % 3 = 0 THEN 'r' END, CASE WHEN g % 5 > 0 THEN 'z' END, CASE WHEN g % 7 = 0 THEN '{"a":1}'::jsonb END,
         CASE WHEN g % 3 > 0 THEN public.u(1 + g % 30) END, now() - make_interval(days => g * 2, hours => 1), g % 11 = 0, 'm' FROM generate_series(1, 90) g;
INSERT INTO public.whatsapp_webhook_events (id, received_at) SELECT public.u(g), now() - make_interval(days => g * 10, hours => 1) FROM generate_series(1, 20) g;
INSERT INTO public.agente_pedido_entrada SELECT public.u(g), public.u(g), now() - make_interval(days => g * 10, hours => 1), 'n' FROM generate_series(1, 20) g;
INSERT INTO public.agente_pedido_linha SELECT public.u(g), 'l' FROM generate_series(1, 20) g;
SQL
  sql "$1" -c "SELECT private.expurgar_conteudo_conversas(90) - 'corte'" -c "SELECT md5(string_agg(x, '~' ORDER BY x COLLATE \"C\")) FROM (
    SELECT concat_ws('|', 'm', id, body) x FROM public.whatsapp_messages UNION ALL SELECT concat_ws('|', 'e', id, transcript_snippet) FROM public.farmer_copilot_events
    UNION ALL SELECT concat_ws('|', 's', id, transcript_summary) FROM public.farmer_copilot_sessions UNION ALL SELECT concat_ws('|', 'c', id, transcript) FROM public.farmer_calls
    UNION ALL SELECT concat_ws('|', 'l', id, display_name, '.', phone_raw, '.', phone_normalized, '.', source_payload, '.', prospect_id) FROM public.call_log
    UNION ALL SELECT concat_ws('|', 'w', id) FROM public.whatsapp_webhook_events
    UNION ALL SELECT concat_ws('|', 'p', id, nome, '.', empresa, '.', telefone_normalizado, '.', anonimizado_em IS NULL) FROM public.telefonia_prospects
    UNION ALL SELECT concat_ws('|', 'a', id, contato_nome) FROM public.agente_pedido_entrada UNION ALL SELECT concat_ws('|', 'i', entrada_id, trecho_original) FROM public.agente_pedido_linha) t"; }
clona mv antes; clona mn base
VELHO="$(misto mv)"; NOVO="$(misto mn)"
eq "B1 sem concorrência: retorno e estado final idênticos aos do corpo anterior" "$NOVO" "$VELHO"
eq "B2 e a comparação não é vazia: os 9 contadores passaram de zero" "$(printf '%s' "$VELHO" | head -1 | grep -oE '": [1-9]' | grep -c . || true)" "9"

# ══ CENAS DE DUAS SESSÕES ═════════════════════════════════════════════════════════════════════════
ate_travar() { local _; for _ in $(seq 1 600); do
  [ "$(sql "$1" -c "SELECT count(*) FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.locktype = 'advisory' AND l.granted")" -ge "${2:-1}" ] && return 0; sleep 0.05
  done; echo "SESSAO_CONCORRENTE_NAO_TRAVOU"; return 1; }
# espera o processo $2 terminar OU ficar preso numa trava do banco; PAROU diz qual dos dois
ate_parar() { local _; PAROU=acabou; for _ in $(seq 1 600); do kill -0 "$2" 2>/dev/null || return 0
  [ "$(sql "$1" -c "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE NOT l.granted AND a.datname = current_database()")" = 0 ] || { PAROU=esperou; return 0; }; sleep 0.05
  done; echo "NAO_PAROU"; return 1; }
sinal() { sql "$1" -c "INSERT INTO public.t_sinal VALUES (1)"; }
EXP="SELECT (x->>'call_log_identificacao') || '/' || (x->>'telefonia_prospects_anonimizados') FROM (SELECT private.expurgar_conteudo_conversas(90) x) s"
rpc() { printf "SELECT linhas FROM public.telefonia_cadastrar_prospect(public.u(%s), 'Fulano', NULL)" "$1"; }
# resultado de uma sessão: a última linha, ou a SQLSTATE
fim() { grep -oE 'ERROR:  [0-9A-Z]{5}' "$1" | sed 's/ERROR:  //' | head -1 | grep . || tail -1 "$1"; }
# prospects: '+' vivo, '-' anonimizado. vinc = a que prospect cada ligação aponta ('.' nenhum, 'n' cadastro novo).
# vazias = ligações com vínculo para cadastro anonimizado
estado() { sql "$1" -c "SELECT 'pros ' || (SELECT string_agg(CASE WHEN anonimizado_em IS NULL THEN '+' ELSE '-' END, '' ORDER BY created_at DESC, id) FROM public.telefonia_prospects)
  || ' lig ' || (SELECT string_agg(CASE WHEN phone_normalized IS NULL THEN '-' ELSE '+' END, '' ORDER BY id) FROM public.call_log)
  || ' vinc ' || (SELECT string_agg(CASE WHEN prospect_id IS NULL THEN '.' WHEN prospect_id <= public.u(9) THEN right(prospect_id::text, 1) ELSE 'n' END, '' ORDER BY id) FROM public.call_log)
  || ' vazias=' || (SELECT count(*) FROM public.call_log c JOIN public.telefonia_prospects p ON p.id = c.prospect_id WHERE p.anonimizado_em IS NOT NULL)"; }
# prospect n, telefone 370000000n; idade em dias
pros() { printf "INSERT INTO public.telefonia_prospects (id, criado_por, nome, telefone_normalizado, created_at) SELECT public.u(g), public.u(999), 'Velho', (3700000000 + g)::text, now() - make_interval(days => %s) FROM unnest(ARRAY[%s]) g;" "$2" "$1"; }
# ligação id, telefone do prospect n, idade, vínculo (n ou NULL), hold
liga() { printf "INSERT INTO public.call_log (id, phone_normalized, started_at, prospect_id, legal_hold, legal_hold_motivo) VALUES (public.u(%s), (3700000000 + %s)::text, now() - make_interval(days => %s), public.u(%s), %s, 'm');" "$@"; }

# prospects: 1 vínculo em voo pela RPC, ligação nova em retenção · 2 livre · 3 preso por ligação antiga em retenção
#            4 recente · 5 vínculo em voo por UPDATE direto (só a trava da FK, a mais fraca)
cena_v1() { local db=$1 a b e; sql "$db" -c "$(pros 1,2,3,5 120) $(pros 4 10)
    $(liga 11 1 100 1 false) $(liga 12 1 1 NULL true) $(liga 21 2 100 2 false) $(liga 31 3 100 3 true) $(liga 51 5 1 NULL false)" >/dev/null
  sql "$db" -c "BEGIN" -c "$(rpc 12)" -c "SELECT public.t_ate()" -c "COMMIT" > "$DIR/$db.a" 2>&1 & a=$!
  sql "$db" -c "BEGIN" -c "UPDATE public.call_log SET prospect_id = public.u(5) WHERE id = public.u(51)" -c "SELECT public.t_ate()" -c "COMMIT" > "$DIR/$db.b" 2>&1 & b=$!
  ate_travar "$db" 2; sql "$db" -c "$EXP" > "$DIR/$db.e" 2>&1 & e=$!
  ate_parar "$db" "$e"; sinal "$db"; wait "$a" "$b" "$e" || true
  echo "V1 $(fim "$DIR/$db.a") $(fim "$DIR/$db.b") exp $(fim "$DIR/$db.e") $(estado "$db")"
  echo "V1b $(sql "$db" -c "$EXP") $(estado "$db")"; }
# t_ate dentro do WHERE que varre os prospects: o snapshot do comando já foi tirado quando a RPC inteira roda e confirma
cena_v2() { local db=$1 e r
  sql "$db" -c "SELECT pg_get_functiondef('$FN'::regprocedure)" > "$DIR/$db.def"
  python3 - "$DIR/$db.def" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read(); a = "p.anonimizado_em IS NULL AND"
if t.count(a) != 1: sys.exit(f"ancora aparece {t.count(a)}x: {a}")
open(sys.argv[1], "w", encoding="utf-8").write(t.replace(a, a + " public.t_ate() AND"))
PY
  sql "$db" -f "$DIR/$db.def" >/dev/null; sql "$db" -c "$(pros 1 120) $(liga 12 1 1 NULL true)" >/dev/null
  sql "$db" -c "$EXP" > "$DIR/$db.e" 2>&1 & e=$!
  ate_travar "$db"; r="$(sql "$db" -c "$(rpc 12)")"; sinal "$db"; wait "$e" || true
  echo "V2 $r exp $(fim "$DIR/$db.e") $(estado "$db")"; }
# a RPC real pausa com o prospect gravado e as ligações ainda não
impasse() { local db=$1 a e; sql "$db" -c "SET test.pausa = 'sim'" -c "$(rpc "$2")" > "$DIR/$db.a" 2>&1 & a=$!
  ate_travar "$db"; sql "$db" -c "$EXP" > "$DIR/$db.e" 2>&1 & e=$!
  ate_parar "$db" "$e"; sinal "$db"; wait "$a" "$e" || true
  # a vítima do impasse é escolha do Postgres: o retrato diz só que houve
  if grep -q 'ERROR:  40P01' "$DIR/$db.a" "$DIR/$db.e"; then echo "$3 IMPASSE"; else echo "$3 $(fim "$DIR/$db.a") exp $(fim "$DIR/$db.e") $(estado "$db") depois $(sql "$db" -c "$EXP") $(sql "$db" -c "$EXP")"; fi; }
cena_d1() { sql "$1" -c "$(pros 1 120) $(liga 11 1 100 NULL false) $(liga 12 1 1 NULL false)" >/dev/null; impasse "$1" 12 D1; }
cena_d2() { sql "$1" -c "$(liga 11 1 100 NULL false) $(liga 12 1 100 NULL false)" >/dev/null; impasse "$1" 12 D2; }
# $3 = só sinal? Quem espera cai no lock_timeout (55P03)
retencao() { local db=$1 a e; sql "$db" -c "$(pros 1,2 120) $(liga 11 1 100 1 false) $(liga 21 2 100 2 false)" >/dev/null
  sql "$db" -c "BEGIN" -c "SELECT public.definir_legal_hold('call_log', public.u(11), true, 'processo')" -c "SELECT public.t_ate($3)" -c "COMMIT" > "$DIR/$db.a" 2>&1 & a=$!
  ate_travar "$db"; sql "$db" -c "SET lock_timeout = '${4}'" -c "$EXP" > "$DIR/$db.e" 2>&1 & e=$!
  wait "$e" || true; sinal "$db"; wait "$a" || true
  echo "$2 exp $(fim "$DIR/$db.e") $(estado "$db")"; }
cena_l1() { retencao "$1" L1 true 700ms; }
cena_l2() { retencao "$1" L2 false 20s; }
# o expurgo termina o trabalho e não confirma; a outra sessão chega depois, e tem de ESPERAR por ele
depois() { local db=$1 a e; sql "$db" -c "$(pros 1 120) $(liga 12 1 1 NULL false)" >/dev/null
  sql "$db" -c "BEGIN" -c "$EXP" -c "SELECT public.t_ate(true)" -c "COMMIT" > "$DIR/$db.e" 2>&1 & e=$!
  ate_travar "$db"; sql "$db" -c "$3" > "$DIR/$db.a" 2>&1 & a=$!
  ate_parar "$db" "$a"; sinal "$db"; wait "$e" "$a" || true
  echo "$2 $PAROU $(fim "$DIR/$db.a") $(estado "$db")"; }
cena_x1() { depois "$1" X1 "$(rpc 12)"; }
cena_x2() { depois "$1" X2 "UPDATE public.call_log SET prospect_id = public.u(1) WHERE id = public.u(12) RETURNING 1"; }

CENAS="v1 v2 d1 d2 l1 l2 x1 x2"
roda() { local c; for c in $CENAS; do clona "$1_$c" base; [ "$2" = - ] || sql "$1_$c" -f "$2" >/dev/null; done
  for c in $CENAS; do cena_"$c" "$1_$c" > "$DIR/$1.$c" 2>&1 & done; wait; }
retrato() { local c; for c in $CENAS; do cat "$DIR/$1.$c"; done; }


# sabota <nome> <bloco: ligacoes|prospects_livres> <âncora 1x> <novo> → escreve $DIR/<nome>.sql
sabota() { python3 - "$DIR/novo.sql" "$DIR/$1.sql" "$2" "$3" "$4" <<'PY'
import sys
s, d, bloco, a, b = sys.argv[1:]
t = open(s, encoding="utf-8").read()
ini = t.index(f"  v_{bloco} := ARRAY("); fim = t.index("GET DIAGNOSTICS", ini)
p = t[ini:fim]
if p.count(a) != 1: sys.exit(f"ancora aparece {p.count(a)}x em {bloco}: {a}")
open(d, "w", encoding="utf-8").write(t[:ini] + p.replace(a, b) + t[fim:])
PY
}
cp "$DIR/pred.sql" "$DIR/h0.sql"
sabota h1 prospects_livres " FOR UPDATE SKIP LOCKED" ""
sabota h2 prospects_livres "ANY (v_prospects_livres)
     AND NOT EXISTS (SELECT 1 FROM public.call_log c WHERE c.prospect_id = p.id)" "ANY (v_prospects_livres)"
sabota h3 prospects_livres "FOR UPDATE SKIP LOCKED" "FOR UPDATE"
sabota h4 prospects_livres "FOR UPDATE SKIP LOCKED" "FOR NO KEY UPDATE SKIP LOCKED"
sabota h5 ligacoes " FOR UPDATE SKIP LOCKED" ""
sabota h6 ligacoes "FOR UPDATE SKIP LOCKED" "FOR UPDATE"
sabota h7 ligacoes "AND NOT c.legal_hold" ""
for leva in "ok h0 h1" "h2 h3 h4" "h5 h6 h7" "fim"; do
  for n in $leva; do ( f="$DIR/$n.sql"; [ -f "$f" ] || f=-; roda "$n" "$f" ) & done; wait
done

# retrato esperado: o do controle, trocando só as linhas passadas (chave = 1ª palavra)
V1OK="V1 t t exp 2/1 pros ++-++ lig -+-++ vinc .1.35 vazias=0"
V1BOK="V1b 0/0 pros ++-++ lig -+-++ vinc .1.35 vazias=0"
V2OK="V2 1 exp 0/0 pros + lig + vinc 1 vazias=0"
D1OK="D1 1 exp 1/0 pros + lig -+ vinc .1 vazias=0 depois 0/0 0/0"
# a ligação ocupada fica com o número nesta noite e sai na seguinte
D2OK="D2 1 exp 1/0 pros + lig -+ vinc .n vazias=0 depois 1/0 0/0"
L1OK="L1 exp 1/1 pros +- lig +- vinc 1. vazias=0"
L2OK="L2 exp 1/1 pros +- lig +- vinc 1. vazias=0"
L1ESP="L1 exp 55P03 pros ++ lig ++ vinc 12 vazias=0"   # esperou a retenção: a noite inteira cai
X1OK="X1 esperou 1 pros +- lig + vinc n vazias=0"
X2OK="X2 esperou 1 pros - lig + vinc 1 vazias=1"
espera() { local l t; for l in "$V1OK" "$V1BOK" "$V2OK" "$D1OK" "$D2OK" "$L1OK" "$L2OK" "$X1OK" "$X2OK"; do
  for t in "$@"; do [ "${t%% *}" != "${l%% *}" ] || l="$t"; done; printf '%s\n' "$l"; done; }
eq "C1 controle: quem está sendo vinculado fica, o livre sai, sem impasse, sem esperar retenção em voo" "$(retrato ok)" "$(espera)"
# h0: os DEFEITOS reproduzidos com o corpo anterior
eq "H0 corpo anterior: cadastro vazio nas duas ligações novas, e dois impasses" "$(retrato h0)" "$(espera "V1 t t exp 2/3 pros +--+- lig -+-++ vinc .1.35 vazias=2" "V1b 0/0 pros +--+- lig -+-++ vinc .1.35 vazias=2" "V2 1 exp 0/1 pros - lig + vinc 1 vazias=1" "D1 IMPASSE" "D2 IMPASSE" "$L1ESP")"
eq "H1 prospects sem trava" "$(retrato h1)" "$(espera "V1 t t exp 2/3 pros +--+- lig -+-++ vinc .1.35 vazias=2" "V1b 0/0 pros +--+- lig -+-++ vinc .1.35 vazias=2" "D1 IMPASSE")"
eq "H2 trava, mas não reconfere o vínculo num comando posterior" "$(retrato h2)" "$(espera "V2 1 exp 0/1 pros - lig + vinc 1 vazias=1")"
eq "H3 prospects: espera o ocupado" "$(retrato h3)" "$(espera "D1 IMPASSE")"
eq "H4 trava fraca nos prospects: não barra o vínculo feito por UPDATE direto" "$(retrato h4)" "$(espera "V1 t t exp 2/2 pros ++-+- lig -+-++ vinc .1.35 vazias=1" "V1b 0/0 pros ++-+- lig -+-++ vinc .1.35 vazias=1")"
eq "H5 ligações sem trava: apaga a que está entrando em retenção, e o impasse volta" "$(retrato h5)" "$(espera "D2 IMPASSE" "$L1ESP" "L2 exp 2/2 pros -- lig -- vinc .. vazias=0")"
eq "H6 ligações: espera a ocupada" "$(retrato h6)" "$(espera "D2 IMPASSE" "$L1ESP")"
eq "H7 ligações sem olhar a retenção" "$(retrato h7)" "$(espera "V1 t t exp 3/2 pros ++--+ lig -+--+ vinc .1..5 vazias=0" "V1b 0/0 pros ++--+ lig -+--+ vinc .1..5 vazias=0")"
eq "C2 controle de novo, na última leva" "$(retrato fim)" "$(espera)"

# ══ SABOTAGEM DO ARQUIVO: PRE e PÓS abortam, e o rollback preserva o corpo que estava lá ══════════
clona s1 antes; corpo "$REPO_ROOT/supabase/migrations/20261226233915_agente_pedido_fundacao.sql" > "$DIR/vivo.sql"; sql s1 -f "$DIR/vivo.sql" >/dev/null
VIVO="$(md5_vivo s1 "$FN")"
eq "S1 sem a 20261227105113 aplicada (corpo vivo em 2026-12-27): a PRE aborta e nada muda" "$(aplica s1)|$(md5_vivo s1 "$FN")|$VIVO" "PRE_EXPURGO_PROSPECT_FALHOU: corpo|$VIVO|74fe49d483af913234dee13a5647fe3e"
clona s2 antes; sed 's/^     ORDER BY p\.id FOR UPDATE SKIP LOCKED);/     ORDER BY p.id);/' "$MIG" > "$DIR/s2.sql"
eq "S2 arquivo com o corpo trocado: a PÓS aborta e o anterior fica" "$(aplica s2 "$DIR/s2.sql")|$(md5_vivo s2 "$FN")" "POS_EXPURGO_PROSPECT_FALHOU: corpo|$MD5_PRED"
clona s3 antes; sql s3 -c "GRANT EXECUTE ON FUNCTION $FN TO service_role" >/dev/null; grep -v '^REVOKE ALL ON FUNCTION' "$MIG" > "$DIR/s3.sql"
eq "S3 papel da API com EXECUTE e sem o REVOKE: a PÓS aborta" "$(aplica s3 "$DIR/s3.sql")" "POS_EXPURGO_PROSPECT_FALHOU: service_role"
eq "S4 com o REVOKE do arquivo, o mesmo banco aplica" "$(aplica s3)" "POS_EXPURGO_PROSPECT_OK"

# a TRAVA: outra sessão recria a função depois da PRE e antes do REPLACE. Com ela, a outra espera e falha alto; sem ela,
# a outra confirma, e some sob o nosso REPLACE com a PÓS aprovando.
corrida_apply() { local db=$1 a b rb=0; clona "$db" antes
  sed 's/^CREATE OR REPLACE FUNCTION/SELECT public.t_ate(true);\n&/' "$2" > "$DIR/$db.sql"
  if [ "$(grep -c '^SELECT public.t_ate(true);$' "$DIR/$db.sql")" != 1 ]; then echo "PAUSA_NAO_ENTROU"; return; fi
  aplica "$db" "$DIR/$db.sql" > "$DIR/$db.a" 2>&1 & a=$!
  ate_travar "$db"; sql "$db" -f "$DIR/deriva.sql" > "$DIR/$db.b" 2>&1 & b=$!
  ate_parar "$db" "$b"; sinal "$db"; wait "$a" || true; wait "$b" || rb=$?
  echo "outra: $PAROU exit=$rb | $(cat "$DIR/$db.a") final=$(md5_vivo "$db" "$FN")"; }
sed 's/received_at < v_corte/received_at <  v_corte/' "$DIR/pred.sql" > "$DIR/deriva.sql"
python3 - "$MIG" "$DIR/semtrava.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read(); a = "  ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;"
if t.count(a) != 1: sys.exit(f"ancora aparece {t.count(a)}x: {a}")
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(a, "  NULL;"))
PY
MD5_NOVO="$(md5_vivo base "$FN")"
eq "S5 com a TRAVA: quem recria a função no meio do apply espera e falha alto" "$(corrida_apply s5 "$MIG")" "outra: esperou exit=3 | POS_EXPURGO_PROSPECT_OK final=$MD5_NOVO"
eq "S6 sem a TRAVA: a outra confirma e é apagada em silêncio" "$(corrida_apply s6 "$DIR/semtrava.sql")" "outra: acabou exit=0 | POS_EXPURGO_PROSPECT_OK final=$MD5_NOVO"

echo; echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_EXPURGO_PROSPECT_OK"
[ "$FAIL" -eq 0 ]
