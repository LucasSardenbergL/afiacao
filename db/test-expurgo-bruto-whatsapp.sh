#!/usr/bin/env bash
# PROVA PG17 — 20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql (agente de pedido, fatia F0.1)
#   bash db/test-expurgo-bruto-whatsapp.sh > /tmp/t.log 2>&1; echo "exit=$?"
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-expurgo-bruto-whatsapp.sh  (as sentinelas são ASCII, caixa fixa)
# (NÃO pipe pra tail — engole o exit≠0.)
#
# CONTROLE (banco novo, predecessor = corpo VIVO do expurgo, md5 24b4f36d… lido via psql-ro 2026-12-25):
#   A0  os md5 gravados no arquivo são os md5(prosrc) reais (predecessor e este)
#   A1  apply sobre o predecessor, em transação única (como o db:aplicar)
#   E1  bruto de 100 dias sai COM e SEM a marca de processamento; o de 10 e o de 89 dias ficam
#   E2  a parada materializada que aponta para o bruto apagado continua (não há FK)
#   E3  expurgar(89) é recusado com 22023 (qualquer outro erro é re-lançado)
#   E4  os demais efeitos seguem: mensagem de 100 dias perde o conteúdo, a de conversa em legal_hold e a
#       recente ficam
#   E5  o contador do retorno conta os 2 apagados   E6  repetir é idempotente
#   A2  ACL fechado   A3  re-apply idempotente (a PRE aceita este corpo)
# FALSIFICAÇÃO (uma camada por vez, banco novo cada, CONTROLE verde na MESMA invocação):
#   F1 corpo com a condição antiga de volta (aplicado por cima da migration) → SÓ o E1 e o E5 ficam vermelhos
#   F2 a mesma sabotagem dentro do arquivo, com os md5 recalculados → a PÓS aborta o apply
#   F3 corpo vivo derivado → a PRE aborta e o rollback preserva o corpo derivado
#   F4 EXECUTE dado ao JWT antes do apply → a PÓS aborta
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql"
PRED="$REPO_ROOT/supabase/migrations/20261212200000_telefonia_prospects.sql"
MD5_PRED="24b4f36d1de44e6554752b412b16dff8"
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-expurgo-bruto.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;" >/dev/null

FN="private.expurgar_conteudo_conversas"
# Corpo da função contido num arquivo ($1).
corpo() { sed -n "/^CREATE OR REPLACE FUNCTION ${FN//./\\.}(/,/^\\\$function\\\$;/p" "$1"; }

# md5(prosrc) do corpo contido no arquivo ($1), compilado num banco descartável.
md5_de() {
  local db="md5_$RANDOM$RANDOM"
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  sql "$db" -c "CREATE SCHEMA private" >/dev/null
  corpo "$1" > "$DIR/corpo.sql"
  sql "$db" -f "$DIR/corpo.sql" >/dev/null
  sql "$db" -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = '${FN#*.}'"
  sql postgres -c "DROP DATABASE $db" >/dev/null
}

corpo "$PRED" > "$DIR/pred.sql"

# $1 = banco · $2 = 'deriva' semeia um corpo vivo diferente do predecessor revisado
# · 'grant' abre o EXECUTE ao JWT antes do apply.
# As tabelas trazem só as colunas que o expurgo toca; whatsapp_inbound_paradas tem as colunas da
# migration real (20261213120000), sem FK para o bruto — como em produção (pg_constraint, 2026-12-25).
montar() {
  sql postgres -c "CREATE DATABASE $1" >/dev/null
  sql "$1" >/dev/null <<'SQL'
CREATE SCHEMA private;
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  transcript text, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), started_at timestamptz NOT NULL DEFAULT now(),
  transcript_summary text, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), session_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(), transcript_snippet text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.whatsapp_messages (id text PRIMARY KEY, conversation_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(), body text, transcript text, media_url text, media_id text);
CREATE TABLE public.whatsapp_webhook_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), payload jsonb NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(), processed_at timestamptz);
CREATE TABLE public.whatsapp_inbound_paradas (ocorrencia text PRIMARY KEY, evento_id uuid NOT NULL, posicao integer NOT NULL,
  chave text, alcance uuid[] NOT NULL DEFAULT '{}', recebido_em timestamptz NOT NULL, resolvida_em timestamptz);
CREATE TABLE public.telefonia_prospects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nome text, empresa text,
  telefone_normalizado text, anonimizado_em timestamptz, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.call_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), display_name text, phone_raw text,
  phone_normalized text, source_payload jsonb, prospect_id uuid, started_at timestamptz NOT NULL DEFAULT now(),
  legal_hold boolean NOT NULL DEFAULT false);
SQL
  sql "$1" -f "$DIR/pred.sql" >/dev/null
  sql "$1" -c "REVOKE ALL ON FUNCTION $FN(int) FROM PUBLIC, anon, authenticated" >/dev/null
  case "${2:-}" in
    deriva)
      sed 's/^  v_corte := now() - make_interval(days => p_dias);$/  v_corte := now() - make_interval(days => p_dias); -- deriva/' \
        "$DIR/pred.sql" > "$DIR/deriva.sql"
      sql "$1" -f "$DIR/deriva.sql" >/dev/null;;
    grant) sql "$1" -c "GRANT EXECUTE ON FUNCTION $FN(int) TO authenticated" >/dev/null;;
  esac
}

# -1 = transação única, como o `db:aplicar` (o arquivo não traz BEGIN/COMMIT).
aplicar() { sql "$1" -1 -f "$2" 2>&1; }

# Bruto: a = 100 dias sem marca · b = 100 dias com marca · c = 10 dias sem marca · d = 89 dias com marca.
# Mensagens: velha (100 dias) · hold (100 dias, conversa em legal_hold) · nova (10 dias).
semear() {
  sql "$1" >/dev/null <<'SQL'
INSERT INTO public.whatsapp_webhook_events (id, payload, received_at, processed_at) VALUES
  ('00000000-0000-0000-0000-00000000000a', '{"k":"a"}', now() - interval '100 days', NULL),
  ('00000000-0000-0000-0000-00000000000b', '{"k":"b"}', now() - interval '100 days', now() - interval '99 days'),
  ('00000000-0000-0000-0000-00000000000c', '{"k":"c"}', now() - interval '10 days', NULL),
  ('00000000-0000-0000-0000-00000000000d', '{"k":"d"}', now() - interval '89 days', now() - interval '89 days');
INSERT INTO public.whatsapp_inbound_paradas (ocorrencia, evento_id, posicao, recebido_em) VALUES
  ('wamid.parada-a', '00000000-0000-0000-0000-00000000000a', 0, now() - interval '100 days');
INSERT INTO public.whatsapp_conversations (id, legal_hold) VALUES
  ('00000000-0000-0000-0000-0000000000c1', false), ('00000000-0000-0000-0000-0000000000c2', true);
INSERT INTO public.whatsapp_messages (id, conversation_id, created_at, body) VALUES
  ('velha', '00000000-0000-0000-0000-0000000000c1', now() - interval '100 days', 'texto'),
  ('hold',  '00000000-0000-0000-0000-0000000000c2', now() - interval '100 days', 'texto'),
  ('nova',  '00000000-0000-0000-0000-0000000000c1', now() - interval '10 days',  'texto');
SQL
}

# ── Checagens: cada uma imprime UM marcador; quem chama compara com o esperado ─────────────────────
# Roda o expurgo uma vez e devolve o contador do bruto (E5); as leituras abaixo olham o estado que ficou.
C_RODAR()   { sql "$1" -c "SELECT 'N=' || ($FN(90)->>'whatsapp_webhook_events_apagados')"; }
C_BRUTO()   { sql "$1" -c "SELECT 'B=' || coalesce(string_agg(payload->>'k', ',' ORDER BY payload->>'k'), '-') FROM public.whatsapp_webhook_events"; }
C_PARADA()  { sql "$1" -c "SELECT 'P=' || count(*) FROM public.whatsapp_inbound_paradas WHERE evento_id = '00000000-0000-0000-0000-00000000000a'"; }
C_MINIMO()  { sql "$1" -c "DO \$x\$ BEGIN PERFORM $FN(89); RAISE NOTICE 'PASSOU_SEM_ERRO';
                           EXCEPTION WHEN SQLSTATE '22023' THEN RAISE NOTICE 'OK_ESTADO'; END \$x\$" 2>&1 || true; }
C_MSGS()    { sql "$1" -c "SELECT 'M=' || string_agg(id || ':' || coalesce(body, '-'), ',' ORDER BY id) FROM public.whatsapp_messages"; }
C_REPETIR() { sql "$1" -c "SELECT 'N2=' || ($FN(90)->>'whatsapp_webhook_events_apagados')"; }

VERDE_RODAR="N=2"
VERDE_BRUTO="B=c,d"
VERDE_PARADA="P=1"
VERDE_MSGS="M=hold:texto,nova:texto,velha:-"

# ── CONTROLE ─────────────────────────────────────────────────────────────
MD5_ESTE="$(md5_de "$MIG")"
MD5_PRED_STUB="$(md5_de "$PRED")"
if [ "$MD5_PRED_STUB" = "$MD5_PRED" ]; then ok "A0a predecessor do stub = md5 de prod ($MD5_PRED)"; else nok "A0a stub=$MD5_PRED_STUB prod=$MD5_PRED"; fi
N="$(grep -c "'$MD5_ESTE'" "$MIG" || true)/$(grep -c "'$MD5_PRED'" "$MIG" || true)"
if [ "$N" = "2/1" ]; then ok "A0 md5 gravados = corpos reais (este na PRE e na POS; predecessor na PRE)"; else nok "A0 ocorrencias este/predecessor=$N (md5 deste=$MD5_ESTE)"; fi

montar ctl
S="$(aplicar ctl "$MIG" || true)"
case "$S" in *ERROR*) nok "A1 apply falhou: $S";; *POS_EXPURGO_BRUTO_OK*) ok "A1 apply sobre o predecessor (marcador da POS presente)";; *) nok "A1 apply sem o marcador da POS: $S";; esac
semear ctl

R="$(C_RODAR ctl)";  B="$(C_BRUTO ctl)"
if [ "$B" = "$VERDE_BRUTO" ]; then ok "E1 bruto de 100 dias sai com e sem marca; 10 e 89 dias ficam"; else nok "E1 $B"; fi
if [ "$(C_PARADA ctl)" = "$VERDE_PARADA" ]; then ok "E2 parada que aponta para o bruto apagado continua"; else nok "E2 $(C_PARADA ctl)"; fi
case "$(C_MINIMO ctl)" in *OK_ESTADO*) ok "E3 expurgar(89) recusado com 22023";; *) nok "E3 $(C_MINIMO ctl)";; esac
if [ "$(C_MSGS ctl)" = "$VERDE_MSGS" ]; then ok "E4 mensagem velha perde conteudo; legal_hold e recente ficam"; else nok "E4 $(C_MSGS ctl)"; fi
if [ "$R" = "$VERDE_RODAR" ]; then ok "E5 retorno conta os 2 apagados"; else nok "E5 $R"; fi
if [ "$(C_REPETIR ctl)" = "N2=0" ] && [ "$(C_BRUTO ctl)" = "$VERDE_BRUTO" ]; then ok "E6 repetir e idempotente"; else nok "E6 $(C_REPETIR ctl) $(C_BRUTO ctl)"; fi

ACL="$(sql ctl -c "SELECT has_function_privilege('public','$FN(integer)','EXECUTE')
  OR has_function_privilege('anon','$FN(integer)','EXECUTE')
  OR has_function_privilege('authenticated','$FN(integer)','EXECUTE')")"
if [ "$ACL" = "f" ]; then ok "A2 PUBLIC, anon e JWT sem EXECUTE"; else nok "A2 acl=$ACL"; fi
S="$(aplicar ctl "$MIG" || true)"
case "$S" in *ERROR*) nok "A3 re-apply falhou: $S";; *POS_EXPURGO_BRUTO_OK*) ok "A3 re-apply idempotente (PRE aceita este; marcador da POS presente)";; *) nok "A3 re-apply sem o marcador da POS: $S";; esac

CONTROLE_ESPERADO=11
echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne "$CONTROLE_ESPERADO" ]; then echo "CONTROLE_VERMELHO: falsificacao nao roda"; exit 1; fi

# ── FALSIFICAÇÃO ─────────────────────────────────────────────────────────
# A sabotagem é a condição antiga de volta. Vive num espelho em tmpdir: supabase/migrations/ não é tocado.
SAB="$DIR/sabotada.sql"
perl -0pe 's/\n   WHERE received_at < v_corte;/\n   WHERE received_at < v_corte AND processed_at IS NOT NULL;/' "$MIG" > "$SAB"
if cmp -s "$SAB" "$MIG"; then nok "F0 sabotagem nao alterou o arquivo"; else ok "F0 sabotagem alterou o arquivo"; fi

# F1 — o corpo sabotado entra POR CIMA da migration aplicada (sem a PÓS no caminho): só E1 e E5 mudam.
montar sab_f1
aplicar sab_f1 "$MIG" >/dev/null
corpo "$SAB" > "$DIR/corpo_sab.sql"
sql sab_f1 -f "$DIR/corpo_sab.sql" >/dev/null
semear sab_f1
R="$(C_RODAR sab_f1)"; B="$(C_BRUTO sab_f1)"
case "$B" in
  "$VERDE_BRUTO") nok "F1 E1 continuou verde com a condicao antiga";;
  "B=a,c,d") ok "F1 E1 vermelho pelo motivo certo (o bruto sem marca ficou: $B)";;
  *) nok "F1 E1 vermelho pelo motivo errado: $B";;
esac
case "$R" in
  "$VERDE_RODAR") nok "F1b E5 continuou verde";;
  "N=1") ok "F1b E5 vermelho pelo motivo certo ($R)";;
  *) nok "F1b E5 vermelho pelo motivo errado: $R";;
esac
OUTROS="$(C_PARADA sab_f1)|$(C_MSGS sab_f1)|$(C_MINIMO sab_f1 | grep -o 'OK_ESTADO' || true)"
if [ "$OUTROS" = "$VERDE_PARADA|$VERDE_MSGS|OK_ESTADO" ]; then ok "F1c E2, E3 e E4 seguem verdes: a sabotagem e de UMA camada"; else nok "F1c $OUTROS"; fi

# F2 — a mesma sabotagem no ARQUIVO, com os md5 recalculados para a PÓS de md5 não mascarar: a PÓS
# de conteúdo tem de abortar o apply, e o corpo vivo tem de continuar o predecessor (rollback).
MD5_SAB="$(md5_de "$SAB")"
perl -pe "s/\Q$MD5_ESTE\E/$MD5_SAB/g" "$SAB" > "$DIR/sab_f2.sql"
montar sab_f2
S="$(aplicar sab_f2 "$DIR/sab_f2.sql" || true)"
case "$S" in *"POS_EXPURGO_BRUTO_FALHOU: o corpo ainda condiciona"*) ok "F2 POS aborta o corpo com a condicao antiga";; *) nok "F2 apply passou/errou: $S";; esac
V="$(sql sab_f2 -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('$FN(integer)')")"
if [ "$V" = "$MD5_PRED" ]; then ok "F2b rollback: o corpo vivo segue o predecessor"; else nok "F2b md5 vivo=$V"; fi

# F3 — corpo vivo derivado: a PRE aborta e não apaga o que outra sessão aplicou.
montar sab_f3 deriva
S="$(aplicar sab_f3 "$MIG" || true)"
case "$S" in *PRE_EXPURGO_BRUTO_FALHOU*) ok "F3 PRE aborta sobre corpo derivado";; *) nok "F3 apply passou/errou: $S";; esac
V="$(sql sab_f3 -c "SELECT prosrc LIKE '%-- deriva%' FROM pg_proc WHERE oid = to_regprocedure('$FN(integer)')")"
if [ "$V" = "t" ]; then ok "F3b rollback: corpo derivado nao foi apagado"; else nok "F3b deriva=$V"; fi

# F4 — ACL aberto antes do apply: a PÓS de ACL aborta.
montar sab_f4 grant
S="$(aplicar sab_f4 "$MIG" || true)"
case "$S" in *"POS_EXPURGO_BRUTO_FALHOU: PUBLIC, anon ou authenticated"*) ok "F4 POS aborta com EXECUTE aberto ao JWT";; *) nok "F4 apply passou/errou: $S";; esac

TOTAL_ESPERADO=$((CONTROLE_ESPERADO + 9))
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] && echo "PROVA_OK"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
