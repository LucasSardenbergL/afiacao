#!/usr/bin/env bash
# PROVA PG17 — *_expurgo_trava_retencao_legal.sql: o expurgo LGPD não apaga conteúdo de quem está entrando em
# retenção legal, não espera linha-mãe ocupada, e sem concorrência faz o mesmo que o corpo anterior.
#   bash db/test-expurgo-corrida-legal-hold.sh > /tmp/t.log 2>&1; echo "exit=$?"      (NÃO pipe pra tail)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-expurgo-corrida-legal-hold.sh
#   MODO=medir bash db/test-expurgo-corrida-legal-hold.sh   → só mede por quanto tempo as conversas ficam travadas
#
# Três cenas de DUAS sessões, cada uma em banco próprio. Quem segura a trava só solta por SINAL (não por sleep):
#   R1 retenção em voo (pela RPC real e por UPDATE direto), conversa recebendo mensagem, e uma livre
#   R2 retenção em voo nas três tabelas cujo hold está na própria linha: cada UPDATE espera e reavalia
#   R3 retenção pedida DURANTE o expurgo espera o commit dele e então vale; o FOR UPDATE do whatsapp_inbound_registrar
#      também espera (só o INSERT solto da mensagem não)
# FALSIFICAÇÃO: cada sabotagem do corpo tem o retrato EXATO esperado; controle verde na mesma invocação.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$(ls "$REPO_ROOT"/supabase/migrations/*_expurgo_trava_retencao_legal.sql)"
PRED="$REPO_ROOT/supabase/migrations/20261226233915_agente_pedido_fundacao.sql"
HOLD="$REPO_ROOT/supabase/migrations/20261212092015_legal_hold_so_master.sql"
MD5_PRED="74fe49d483af913234dee13a5647fe3e"   # corpo vivo em produção, lido via psql-ro em 2026-12-27
MD5_HOLD="73015de4768b0aa7104011fb76ee79fb"   # idem, public.definir_legal_hold
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-exp-corrida.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR -c fsync=off -c listen_addresses=''" -l "$DIR/pg.log" -w start >/dev/null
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

# ── banco-molde ANTES desta migration ─────────────────────────────────────────────────────────────
sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN" >/dev/null
clona antes template1
sql antes >/dev/null <<'SQL'
CREATE SCHEMA private; CREATE SCHEMA auth;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$ SELECT '00000000-0000-0000-0000-00000000000a'::uuid $$;
CREATE FUNCTION public.has_role(uuid, public.app_role) RETURNS boolean LANGUAGE sql AS $$ SELECT true $$;
CREATE TABLE public.legal_hold_auditoria (tabela text, registro_id uuid, hold_antes boolean, hold_depois boolean, motivo text, autor uuid);
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  transcript text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text,
  CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL));
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY, started_at timestamptz NOT NULL DEFAULT now(),
  transcript_summary text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text,
  CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL));
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz DEFAULT now(),
  session_id uuid NOT NULL REFERENCES public.farmer_copilot_sessions ON DELETE CASCADE, transcript_snippet text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text,
  CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL));
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations ON DELETE CASCADE,
  body text, transcript text, media_url text, media_id text);
CREATE INDEX idx_wa_msg_conv ON public.whatsapp_messages (conversation_id, created_at);
CREATE TABLE public.whatsapp_webhook_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), received_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.telefonia_prospects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nome text, empresa text,
  telefone_normalizado text, anonimizado_em timestamptz, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.call_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), display_name text, phone_raw text,
  phone_normalized text, source_payload jsonb, prospect_id uuid, started_at timestamptz NOT NULL DEFAULT now(),
  legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text,
  CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL));
CREATE TABLE public.agente_pedido_entrada (id uuid PRIMARY KEY, conversation_id uuid NOT NULL, criada_em timestamptz NOT NULL, contato_nome text);
CREATE TABLE public.agente_pedido_linha (entrada_id uuid NOT NULL, trecho_original text);
CREATE TABLE public.agente_pedido_mensagem_destino (message_id uuid PRIMARY KEY, entrada_id uuid);
-- ids curtos: u(1) = …0001
CREATE FUNCTION public.u(n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT lpad(n::text, 32, '0')::uuid $$;
CREATE TABLE public.t_sinal (x int);
-- segura a transação até o SINAL (ou até alguém esperar uma trava nossa); teto de 30 s, e estourar é erro
-- (pg_locks e não pg_stat_activity: este fica congelado na transação e não mostraria quem chegou depois)
CREATE FUNCTION public.t_ate(p_espera boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_advisory_xact_lock_shared(4711);
  FOR i IN 1..1500 LOOP
    IF (CASE WHEN p_espera THEN EXISTS (SELECT 1 FROM pg_locks l WHERE NOT l.granted AND l.transactionid = pg_current_xact_id()::xid)
            ELSE EXISTS (SELECT 1 FROM public.t_sinal) END) THEN RETURN; END IF;
    PERFORM pg_sleep(0.02);
  END LOOP;
  RAISE EXCEPTION 'SEM_SINAL';
END $$;
-- só devolve estado; quem chama compara com o esperado exato
CREATE FUNCTION public.t_rec(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE; END $$;
SQL
sql antes -f "$DIR/pred.sql" -f "$DIR/hold.sql" >/dev/null
sql antes -c "REVOKE ALL ON FUNCTION $FN FROM PUBLIC" >/dev/null
md5_vivo() { sql "$1" -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$2'::regprocedure"; }
# -1 = transação única, como o db:aplicar. Marcador só vale com exit 0; erro só com exit diferente de 0.
aplica() { local o rc=0; o="$(sql "$1" -1 -f "${2:-$MIG}" 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$o" | grep -o 'POS_EXPURGO_CORRIDA_OK' || echo "exit 0 sem marcador"
  else printf '%s\n' "$o" | grep -oE '(PRE|POS)_EXPURGO_CORRIDA_FALHOU: [a-z_]+' || echo "exit=$rc $o"; fi; }

# ══ MODO=medir ════════════════════════════════════════════════════════════════════════════════════
if [ "${MODO:-}" = medir ]; then
  python3 - "$DIR/novo.sql" "$DIR/medido.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
for a, m in (("  v_conversas_livres := ARRAY(", "T0"), ("  RETURN jsonb_build_object(", "T1")):
    assert t.count(a) == 1, a
    t = t.replace(a, f"  RAISE NOTICE '{m} %', extract(epoch FROM clock_timestamp());\n" + a)
open(sys.argv[2], "w", encoding="utf-8").write(t)
PY
  for par in "100 20" "1000 20" "2000 20"; do
    read -r nc nm <<< "$par"; db="m$nc"; clona "$db" antes; sql "$db" -f "$DIR/medido.sql" >/dev/null
    # as antigas e, na mesma tabela, 10x mais mensagens recentes que não saem
    sql "$db" >/dev/null -c "INSERT INTO public.whatsapp_conversations (id) SELECT public.u(g) FROM generate_series(1, $nc * 5) g;
      INSERT INTO public.whatsapp_messages (conversation_id, created_at, body) SELECT public.u(c), now() - interval '100 days', repeat('x', 200) FROM generate_series(1, $nc) c, generate_series(1, $nm);
      INSERT INTO public.whatsapp_messages (conversation_id, body) SELECT public.u(1 + g % ($nc * 5)), repeat('y', 200) FROM generate_series(1, $nc * $nm * 10) g"
    sql "$db" -c "VACUUM ANALYZE public.whatsapp_messages" -c "VACUUM ANALYZE public.whatsapp_conversations" >/dev/null
    sql "$db" -c "SELECT private.expurgar_conteudo_conversas(90)->>'whatsapp_messages_conteudo'" > "$DIR/m.log" 2>&1
    awk -v c="$nc" '/T0 /{sub(/.*T0 /,"");a=$1} /T1 /{sub(/.*T1 /,"");b=$1} /^[0-9]+$/{n=$1} END{printf "MEDIDA conversas=%s mensagens_expurgadas=%s travadas_por_ms=%.0f\n", c, n, (b-a)*1000}' "$DIR/m.log"
  done
  exit 0
fi

# ══ APLICAÇÃO ═════════════════════════════════════════════════════════════════════════════════════
eq "A0 os corpos de partida são os vivos em produção" "$(md5_vivo antes "$FN")|$(md5_vivo antes 'public.definir_legal_hold(text,uuid,boolean,text)')" "$MD5_PRED|$MD5_HOLD"
clona base antes
eq "A1 aplica sobre o corpo vivo" "$(aplica base)" "POS_EXPURGO_CORRIDA_OK"
eq "A2 reaplica" "$(aplica base)" "POS_EXPURGO_CORRIDA_OK"

# ══ SEM CONCORRÊNCIA: mesmo retorno e mesmo estado que o corpo anterior ═══════════════════════════
semeia_misto() { sql "$1" >/dev/null <<'SQL'
INSERT INTO public.whatsapp_conversations (id, legal_hold, legal_hold_motivo) SELECT public.u(g), g % 5 = 0, 'm' FROM generate_series(1, 40) g;
INSERT INTO public.whatsapp_messages (id, conversation_id, created_at, body, transcript, media_url, media_id)
  SELECT public.u(g), public.u(1 + g % 40), now() - make_interval(days => g % 180, hours => 1), CASE WHEN g % 4 = 0 THEN 'b' END,
         CASE WHEN g % 7 = 0 THEN 't' END, CASE WHEN g % 11 = 0 THEN 'u' END, CASE WHEN g % 3 = 0 THEN 'i' END FROM generate_series(1, 900) g;
INSERT INTO public.farmer_copilot_sessions (id, started_at, transcript_summary, legal_hold, legal_hold_motivo)
  SELECT public.u(g), now() - make_interval(days => g * 5), CASE WHEN g % 2 = 0 THEN 's' END, g % 6 = 0, 'm' FROM generate_series(1, 36) g;
INSERT INTO public.farmer_copilot_events (id, session_id, created_at, transcript_snippet)
  SELECT public.u(g), public.u(1 + g % 36), CASE WHEN g % 50 > 0 THEN now() - make_interval(days => g % 180, hours => 1) END, CASE WHEN g % 3 > 0 THEN 'e' END FROM generate_series(1, 400) g;
INSERT INTO public.farmer_calls (id, created_at, transcript, legal_hold, legal_hold_motivo) SELECT public.u(g), now() - make_interval(days => g * 10, hours => 1), 'c', g % 4 = 0, 'm' FROM generate_series(1, 20) g;
INSERT INTO public.telefonia_prospects (id, nome, empresa, telefone_normalizado, created_at) SELECT public.u(g), 'p', 'q', 't', now() - interval '120 days' FROM generate_series(1, 20) g;
INSERT INTO public.call_log (id, display_name, phone_raw, phone_normalized, source_payload, prospect_id, started_at, legal_hold, legal_hold_motivo)
  SELECT public.u(g), 'd', 'r', 'z', '{"a":1}', public.u(g), now() - make_interval(days => g * 10, hours => 1), g % 4 = 0, 'm' FROM generate_series(1, 20) g;
INSERT INTO public.whatsapp_webhook_events (id, received_at) SELECT public.u(g), now() - make_interval(days => g * 10, hours => 1) FROM generate_series(1, 20) g;
INSERT INTO public.agente_pedido_entrada SELECT public.u(g), public.u(g), now() - make_interval(days => g * 10, hours => 1), 'n' FROM generate_series(1, 20) g;
INSERT INTO public.agente_pedido_linha SELECT public.u(g), 'l' FROM generate_series(1, 20) g;
INSERT INTO public.agente_pedido_mensagem_destino SELECT public.u(g), public.u(g) FROM generate_series(1, 20) g;
SQL
}
misto() { semeia_misto "$1"
  sql "$1" -c "SELECT private.expurgar_conteudo_conversas(90) - 'corte'" -c "SELECT md5(string_agg(x, '~' ORDER BY x COLLATE \"C\")) FROM (
    SELECT concat_ws('|', 'm', id, body, '.', transcript, '.', media_url, '.', media_id) x FROM public.whatsapp_messages
    UNION ALL SELECT concat_ws('|', 'e', id, transcript_snippet) FROM public.farmer_copilot_events UNION ALL SELECT concat_ws('|', 's', id, transcript_summary) FROM public.farmer_copilot_sessions
    UNION ALL SELECT concat_ws('|', 'c', id, transcript) FROM public.farmer_calls UNION ALL SELECT concat_ws('|', 'l', id, display_name, '.', phone_raw, '.', phone_normalized, '.', source_payload, '.', prospect_id) FROM public.call_log
    UNION ALL SELECT concat_ws('|', 'w', id) FROM public.whatsapp_webhook_events
    UNION ALL SELECT concat_ws('|', 'p', id, nome, '.', empresa, '.', telefone_normalizado, '.', anonimizado_em IS NULL) FROM public.telefonia_prospects
    UNION ALL SELECT concat_ws('|', 'a', id, contato_nome) FROM public.agente_pedido_entrada UNION ALL SELECT concat_ws('|', 'i', entrada_id, trecho_original) FROM public.agente_pedido_linha) t"; }
clona mv antes; clona mn base
VELHO="$(misto mv)"; NOVO="$(misto mn)"
eq "B1 sem concorrência: retorno e estado final idênticos aos do corpo anterior" "$NOVO" "$VELHO"
eq "B2 e a comparação não é vazia: os 9 contadores passaram de zero" "$(printf '%s' "$VELHO" | head -1 | grep -oE '": [1-9]' | grep -c . || true)" "9"
eq "B3 p_dias < 90 segue recusado" "$(sql base -c "SELECT public.t_rec('SELECT private.expurgar_conteudo_conversas(89)')")" "22023"

# ══ CENAS DE DUAS SESSÕES ═════════════════════════════════════════════════════════════════════════
# mães 1 = retenção em voo pela RPC · 2 = ocupada por outra coisa (FOR UPDATE, como whatsapp_inbound_registrar)
#      3 = livre · 4 = retenção já confirmada · 5 = retenção em voo por UPDATE direto (SQL Editor)
semeia() { sql "$1" >/dev/null <<'SQL'
INSERT INTO public.whatsapp_conversations (id, legal_hold, legal_hold_motivo) SELECT public.u(g), g = 4, 'm' FROM generate_series(1, 5) g;
INSERT INTO public.whatsapp_messages (conversation_id, created_at, body, transcript, media_url, media_id) SELECT public.u(g), now() - interval '100 days', 'texto', 't', 'u', 'i' FROM generate_series(1, 5) g;
INSERT INTO public.whatsapp_messages (conversation_id, created_at, body) VALUES (public.u(3), now() - interval '10 days', 'nova');
-- resumo já nulo: o UPDATE da sessão não a trava antes, e só a trava nova protege o evento
INSERT INTO public.farmer_copilot_sessions (id, started_at, legal_hold, legal_hold_motivo) SELECT public.u(g), now() - interval '100 days', g = 4, 'm' FROM generate_series(1, 5) g;
INSERT INTO public.farmer_copilot_events (session_id, created_at, transcript_snippet) SELECT public.u(g), now() - interval '100 days', 'texto' FROM generate_series(1, 5) g;
INSERT INTO public.farmer_copilot_events (session_id, created_at, transcript_snippet) VALUES (public.u(3), now() - interval '10 days', 'nova');
SQL
}
# '+' = conteúdo inteiro, '-' = todo apagado, '?' = pela metade; mães 1..5 e a recente
sobrou() { sql "$1" -c "SELECT 'msg ' || (SELECT string_agg(CASE num_nonnulls(body, transcript, media_url, media_id) WHEN 0 THEN '-' WHEN CASE body WHEN 'nova' THEN 1 ELSE 4 END THEN '+' ELSE '?' END, '' ORDER BY created_at, conversation_id) FROM public.whatsapp_messages)
  || ' evt ' || (SELECT string_agg(CASE WHEN transcript_snippet IS NULL THEN '-' ELSE '+' END, '' ORDER BY created_at, session_id) FROM public.farmer_copilot_events)"; }
ate_travar() { local _; for _ in $(seq 1 600); do
  [ "$(sql "$1" -c "SELECT count(*) FROM pg_locks l JOIN pg_database d ON d.oid = l.database WHERE d.datname = current_database() AND l.locktype = 'advisory' AND l.granted")" -ge "${2:-1}" ] && return 0; sleep 0.05
  done; echo "SESSAO_CONCORRENTE_NAO_TRAVOU"; return 1; }
sinal() { sql "$1" -c "INSERT INTO public.t_sinal VALUES (1)"; }
EXP="SELECT (x->>'whatsapp_messages_conteudo') || '/' || (x->>'copilot_events_snippet') FROM (SELECT private.expurgar_conteudo_conversas(90) x) s"
expurga() { local o rc=0; o="$(sql "$1" -c "SET lock_timeout = '700ms'" -c "$EXP" 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then echo "$o"; else printf '%s\n' "$o" | grep -oE 'ERROR:  [0-9A-Z]{5}' | sed 's/ERROR:  //'; fi; }

cena_r1() { local db=$1 pid r fundo=0; semeia "$db"
  sql "$db" -c "BEGIN" -c "SELECT public.definir_legal_hold(t, public.u(1), true, 'processo') FROM unnest(ARRAY['whatsapp_conversations', 'farmer_copilot_sessions']) t" \
    -c "SELECT 1 FROM public.whatsapp_conversations WHERE id = public.u(2) FOR UPDATE" -c "SELECT 1 FROM public.farmer_copilot_sessions WHERE id = public.u(2) FOR UPDATE" \
    -c "UPDATE public.whatsapp_conversations SET legal_hold = true WHERE id = public.u(5)" -c "UPDATE public.farmer_copilot_sessions SET legal_hold = true WHERE id = public.u(5)" \
    -c "SELECT public.t_ate(false)" -c "COMMIT" >/dev/null 2>&1 & pid=$!
  ate_travar "$db"; r="$(expurga "$db")"; sinal "$db"; wait "$pid" || fundo=$?
  echo "R1 $r $(sobrou "$db") fundo=$fundo"; echo "R1b $(expurga "$db") $(sobrou "$db")"; }
cena_r2() { local db=$1 pid pids="" tb fundo=0
  sql "$db" >/dev/null -c "INSERT INTO public.farmer_calls (id, created_at, transcript) SELECT public.u(g), now() - interval '100 days', 'x' FROM generate_series(1, 2) g;
    INSERT INTO public.farmer_copilot_sessions (id, started_at, transcript_summary) SELECT public.u(g), now() - interval '100 days', 'x' FROM generate_series(1, 2) g;
    INSERT INTO public.call_log (id, started_at, display_name) SELECT public.u(g), now() - interval '100 days', 'x' FROM generate_series(1, 2) g"
  # uma transação por tabela, e cada uma só confirma quando o expurgo a espera: são três reavaliações, não uma
  for tb in farmer_calls farmer_copilot_sessions call_log; do
    sql "$db" -c "BEGIN" -c "SELECT public.definir_legal_hold('$tb', public.u(1), true, 'processo')" -c "SELECT public.t_ate(true)" -c "COMMIT" >/dev/null 2>&1 & pids="$pids $!"
  done
  ate_travar "$db" 3; sql "$db" -c "SELECT private.expurgar_conteudo_conversas(90)" >/dev/null
  for pid in $pids; do wait "$pid" || fundo=$?; done
  echo "R2 $(sql "$db" -c "SELECT concat_ws(' ', (SELECT string_agg(COALESCE(transcript, '-'), '' ORDER BY id) FROM public.farmer_calls),
    (SELECT string_agg(COALESCE(transcript_summary, '-'), '' ORDER BY id) FROM public.farmer_copilot_sessions), (SELECT string_agg(COALESCE(display_name, '-'), '' ORDER BY id) FROM public.call_log))") fundo=$fundo"; }
cena_r3() { local db=$1 pid pid2 r fundo=0; semeia "$db"
  sql "$db" -c "BEGIN" -c "$EXP" -c "SELECT public.t_ate(false)" -c "COMMIT" >/dev/null 2>&1 & pid=$!
  ate_travar "$db"
  r="$(sql "$db" -c "SET lock_timeout = '300ms'" -c "SELECT concat_ws(' ', public.t_rec(\$q\$SELECT public.definir_legal_hold('whatsapp_conversations', public.u(3), true, 'p')\$q\$),
     public.t_rec(\$q\$SELECT public.definir_legal_hold('farmer_copilot_sessions', public.u(3), true, 'p')\$q\$), public.t_rec(\$q\$INSERT INTO public.whatsapp_messages (conversation_id, body) VALUES (public.u(3), 'chegou')\$q\$),
     public.t_rec(\$q\$SELECT 1 FROM public.whatsapp_conversations WHERE id = public.u(2) FOR UPDATE\$q\$))")"
  # sem limite de espera: a retenção pedida durante o expurgo é confirmada (e auditada) assim que ele termina
  sql "$db" -c "SELECT public.definir_legal_hold('whatsapp_conversations', public.u(1), true, 'p')" >/dev/null 2>&1 & pid2=$!
  for _ in $(seq 1 100); do
    if [ "$(sql "$db" -c "SELECT count(*) FROM pg_locks WHERE NOT granted")" != 0 ] || ! kill -0 "$pid2" 2>/dev/null; then break; fi; sleep 0.05
  done
  sinal "$db"; wait "$pid" || fundo=$?; wait "$pid2" || fundo=$?
  echo "R3 $r $(sql "$db" -c "SELECT c.legal_hold || '/' || (SELECT count(*) FROM public.legal_hold_auditoria a WHERE a.registro_id = c.id) FROM public.whatsapp_conversations c WHERE c.id = public.u(1)") fundo=$fundo"; }
# roda <nome> <arquivo sql da função | -> : as três cenas em bancos próprios, ao mesmo tempo
roda() { local n=$1 c; for c in r1 r2 r3; do cena_"$c" "${n}_$c" > "$DIR/$n.$c" 2>&1 & done; wait; }
prepara() { local c; for c in r1 r2 r3; do clona "$1_$c" base; [ "$2" = - ] || sql "$1_$c" -f "$2" >/dev/null; done; }
retrato() { cat "$DIR/$1.r1" "$DIR/$1.r2" "$DIR/$1.r3"; }

R1OK="R1 1/1 msg ++-+++ evt ++-+++ fundo=0"
R1BOK="R1b 1/1 msg +--+++ evt +--+++"
R2OK="R2 x- x- x- fundo=0"
R3OK="R3 55P03 55P03 OK 55P03 true/1 fundo=0"

# sabota <nome> <âncora 1x> <novo> [ocorrência do bloco: conversas|sessoes] → escreve $DIR/<nome>.sql
sabota() { python3 - "$DIR/novo.sql" "$DIR/$1.sql" "$2" "$3" "$4" <<'PY'
import sys
s, d, bloco, a, b = sys.argv[1:]
t = open(s, encoding="utf-8").read()
ini = t.index(f"  v_{bloco}_livres := ARRAY("); fim = t.index("GET DIAGNOSTICS", ini)
p = t[ini:fim]
if p.count(a) != 1: sys.exit(f"ancora aparece {p.count(a)}x em {bloco}: {a}")
open(d, "w", encoding="utf-8").write(t[:ini] + p.replace(a, b) + t[fim:])
PY
}
sabota h1 conversas " FOR SHARE SKIP LOCKED" ""
sabota h2 sessoes   " FOR SHARE SKIP LOCKED" ""
sabota h3 conversas "FOR SHARE SKIP LOCKED" "FOR SHARE"
sabota h4 sessoes   "FOR SHARE SKIP LOCKED" "FOR SHARE"
sabota h5 conversas "FOR SHARE SKIP LOCKED" "FOR KEY SHARE SKIP LOCKED"
sabota h6 sessoes   "FOR SHARE SKIP LOCKED" "FOR KEY SHARE SKIP LOCKED"
sabota h7 conversas "WHERE m.conversation_id = ANY (v_conversas_livres)" "WHERE NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c WHERE c.id = m.conversation_id AND c.legal_hold)"
sabota h8 conversas "NOT c.legal_hold" "true"
sabota h9 sessoes   "NOT s.legal_hold" "true"
cp "$DIR/pred.sql" "$DIR/h0.sql"
for leva in "ok h0 h1" "h2 h3 h4" "h5 h6 h7" "h8 h9 fim"; do
  for n in $leva; do ( f="$DIR/$n.sql"; [ -f "$f" ] || f=-; prepara "$n" "$f"; roda "$n" ) & done; wait
done

junta() { printf '%s\n' "$@"; }
eq "C1 controle: preserva a retenção em voo, não espera a ocupada, apaga a livre, e a ocupada sai na noite seguinte" "$(retrato ok)" "$(junta "$R1OK" "$R1BOK" "$R2OK" "$R3OK")"
# h0: o DEFEITO reproduzido com o corpo de produção: 1, 2 e 5 perdem o texto; sem trava, a retenção é confirmada no meio (OK)
eq "H0 corpo anterior: apaga o que está entrando em retenção" "$(retrato h0)" "$(junta "R1 4/4 msg ---+-+ evt ---+-+ fundo=0" "R1b 0/0 msg ---+-+ evt ---+-+" "$R2OK" "R3 OK OK OK OK true/1 fundo=0")"
eq "H1 mensagens sem trava" "$(retrato h1)" "$(junta "R1 4/1 msg ---+-+ evt ++-+++ fundo=0" "R1b 0/1 msg ---+-+ evt +--+++" "$R2OK" "R3 OK 55P03 OK OK true/1 fundo=0")"
eq "H2 eventos sem trava" "$(retrato h2)" "$(junta "R1 1/4 msg ++-+++ evt ---+-+ fundo=0" "R1b 1/0 msg +--+++ evt ---+-+" "$R2OK" "R3 55P03 OK OK 55P03 true/1 fundo=0")"
eq "H3 mensagens: espera a ocupada (com o lock_timeout da prova, a noite inteira cai)" "$(retrato h3)" "$(junta "R1 55P03 msg ++++++ evt ++++++ fundo=0" "R1b 2/2 msg +--+++ evt +--+++" "$R2OK" "$R3OK")"
eq "H4 eventos: idem" "$(retrato h4)" "$(junta "R1 55P03 msg ++++++ evt ++++++ fundo=0" "R1b 2/2 msg +--+++ evt +--+++" "$R2OK" "$R3OK")"
eq "H5 trava fraca nas conversas: perde a retenção feita por UPDATE direto" "$(retrato h5)" "$(junta "R1 2/1 msg ++-+-+ evt ++-+++ fundo=0" "R1b 1/1 msg +--+-+ evt +--+++" "$R2OK" "$R3OK")"
eq "H6 trava fraca nas sessões: idem" "$(retrato h6)" "$(junta "R1 1/2 msg ++-+++ evt ++-+-+ fundo=0" "R1b 1/1 msg +--+++ evt +--+-+" "$R2OK" "$R3OK")"
eq "H7 trava, mas apaga além do que travou" "$(retrato h7)" "$(junta "R1 4/1 msg ---+-+ evt ++-+++ fundo=0" "R1b 0/1 msg ---+-+ evt +--+++" "$R2OK" "$R3OK")"
eq "H8 mensagens sem olhar a retenção" "$(retrato h8)" "$(junta "R1 2/1 msg ++--++ evt ++-+++ fundo=0" "R1b 3/1 msg -----+ evt +--+++" "$R2OK" "$R3OK")"
eq "H9 eventos sem olhar a retenção" "$(retrato h9)" "$(junta "R1 1/2 msg ++-+++ evt ++--++ fundo=0" "R1b 1/3 msg +--+++ evt -----+" "$R2OK" "$R3OK")"
eq "C2 controle de novo, na última leva" "$(retrato fim)" "$(retrato ok)"

# ══ SABOTAGEM DO ARQUIVO: PRE e PÓS abortam, e o rollback preserva o corpo que estava lá ══════════
clona s1 antes; sed 's/received_at < v_corte/received_at <  v_corte/' "$DIR/pred.sql" > "$DIR/deriva.sql"; sql s1 -f "$DIR/deriva.sql" >/dev/null
DERIVA="$(md5_vivo s1 "$FN")"
eq "S1 corpo vivo alheio: a PRE aborta e nada muda" "$(aplica s1)|$(md5_vivo s1 "$FN")" "PRE_EXPURGO_CORRIDA_FALHOU: corpo|$DERIVA"
clona s2 antes; sed 's/^     ORDER BY c\.id FOR SHARE SKIP LOCKED);/     ORDER BY c.id);/' "$MIG" > "$DIR/s2.sql"
eq "S2 arquivo com o corpo trocado: a PÓS aborta e o anterior fica" "$(aplica s2 "$DIR/s2.sql")|$(md5_vivo s2 "$FN")" "POS_EXPURGO_CORRIDA_FALHOU: corpo|$MD5_PRED"
clona s3 antes; sql s3 -c "GRANT EXECUTE ON FUNCTION $FN TO service_role" >/dev/null; grep -v '^REVOKE ALL ON FUNCTION' "$MIG" > "$DIR/s3.sql"
eq "S3 papel da API com EXECUTE e sem o REVOKE: a PÓS aborta" "$(aplica s3 "$DIR/s3.sql")" "POS_EXPURGO_CORRIDA_FALHOU: service_role"
eq "S4 com o REVOKE do arquivo, o mesmo banco aplica" "$(aplica s3)" "POS_EXPURGO_CORRIDA_OK"

echo; echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_EXPURGO_CORRIDA_OK"
[ "$FAIL" -eq 0 ]
