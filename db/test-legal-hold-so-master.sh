#!/usr/bin/env bash
# Prova PG17 da migration 20261212092015_legal_hold_so_master (LGPD: legal hold só master + phone_normalized).
#
# CONTROLE (verde ANTES de qualquer sabotagem, na MESMA invocação):
#   A0a o predecessor do stub tem o md5 de PROD · A0 o md5 'este' gravado = md5 real do corpo
#   A1 apply passa · A2 sem linha de prova sobrando
#   A3 expurgo: velha perde phone_normalized (e o resto), nova e hold intactas
#   A4 app (authenticated, dona) no call_log: hold/relógio recusados no UPDATE e no INSERT; uso normal passa
#   A5 as outras 3 tabelas: app não marca hold; relógio do copilot imutável
#   A6 RPC: não-master recusado; master marca e libera com motivo, auditado; sem motivo/tabela/registro → erro
#   A7 trilha: não-master não lê, master lê, app não grava · A8 anon não executa a RPC · A9 re-apply passa
# FALSIFICAÇÃO (uma camada por vez, banco novo cada; função sabotada recebe o PRÓPRIO md5):
#   F1 guarda sem a checagem de hold no UPDATE     → HOLD_PELO_APP_ACEITO (postcondição)
#   F2 guarda sem a checagem de relógio no UPDATE  → RELOGIO_PELO_APP_ACEITO (postcondição)
#   F3 expurgo sem phone_normalized                → VELHA_COM_PHONE_NORMALIZED (postcondição)
#   F4 sub-bloco sem o RAISE de reverter           → ROLE_NAO_RESTAURADO (1ª a disparar; PROVA_NAO_REVERTIDA fica de reserva)
#   F5 trigger do whatsapp_conversations ausente   → POS guardas ativas=3
#   F6 trilha gravável pelo app                    → POS trilha
#   F7 prod com corpo derivado                     → PRE_LEGAL_HOLD_FALHOU
#   F8 RPC sem o gate de master                    → apply passa, mas o check A6a fica VERMELHO
#
#   LC_ALL=C bash db/test-legal-hold-so-master.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261212092015_legal_hold_so_master.sql"
PRED="$REPO_ROOT/supabase/migrations/20261211184357_retencao_lgpd_call_log.sql"
MD5_PRED="535c0ac47ab3da4596b3865dda9cace3"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-legal-hold.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

DONA="00000000-0000-0000-0000-0000000000d1"
MASTER="00000000-0000-0000-0000-0000000000f1"

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;" >/dev/null

extrair_corpo() {
  # shellcheck disable=SC2016  # $function$ é o delimitador SQL literal, não expansão de shell
  sed -n '/^CREATE OR REPLACE FUNCTION private.expurgar_conteudo_conversas/,/^\$function\$;/p' "$1"
}
extrair_corpo "$PRED" > "$DIR/pred.sql"

md5_do_corpo() {
  local db
  db="md5_$RANDOM$RANDOM"
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  extrair_corpo "$1" > "$DIR/corpo.sql"
  sql "$db" -c "CREATE SCHEMA private" >/dev/null
  sql "$db" -f "$DIR/corpo.sql" >/dev/null
  sql "$db" -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)')"
}

# $1 = banco · $2 = 'deriva' semeia um corpo de prod diferente do predecessor revisado
montar() {
  sql postgres -c "CREATE DATABASE $1" >/dev/null
  sql "$1" >/dev/null <<SQL
CREATE SCHEMA private; CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA private, auth TO authenticated, anon;
-- auth.uid() byte-a-byte como em prod (psql-ro, 2026-12-12)
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$
  select coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
    (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid \$f\$;
CREATE TYPE public.app_role AS ENUM ('employee','customer','master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
INSERT INTO public.user_roles VALUES ('$MASTER','master'), ('$DONA','employee');
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS \$f\$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) \$f\$;
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  transcript text, notes text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), started_at timestamptz NOT NULL DEFAULT now(),
  transcript_summary text, result text, legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), session_id uuid,
  created_at timestamptz NOT NULL, transcript_snippet text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), status text,
  legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), conversation_id uuid,
  created_at timestamptz NOT NULL, body text, transcript text, media_url text, media_id text);
CREATE TABLE public.whatsapp_webhook_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  received_at timestamptz NOT NULL, processed_at timestamptz);
CREATE TYPE public.call_direction AS ENUM ('inbound','outbound');
CREATE TYPE public.call_status AS ENUM ('ringing','answered','missed','rejected','busy','failed','canceled','ended');
CREATE TABLE public.call_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), farmer_id uuid NOT NULL,
  direction public.call_direction NOT NULL, status public.call_status NOT NULL DEFAULT 'ringing',
  provider text NOT NULL CHECK (provider IN ('nvoip_click_to_call','nvoip_sip','manual')),
  sip_call_id text, customer_user_id uuid, display_name text, phone_normalized text, phone_raw text,
  started_at timestamptz NOT NULL DEFAULT now(), source_payload jsonb,
  legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text,
  CONSTRAINT call_log_legal_hold_motivo_chk CHECK (NOT legal_hold OR nullif(btrim(legal_hold_motivo), '') IS NOT NULL));
-- RLS do call_log como em prod (pg_policies via psql-ro, 2026-12-12)
ALTER TABLE public.call_log ENABLE ROW LEVEL SECURITY;
CREATE POLICY "call_log own select" ON public.call_log FOR SELECT USING (farmer_id = auth.uid());
CREATE POLICY "call_log own insert" ON public.call_log FOR INSERT WITH CHECK (farmer_id = auth.uid());
CREATE POLICY "call_log own update" ON public.call_log FOR UPDATE USING (farmer_id = auth.uid());
-- Privilégios de tabela como em prod: authenticated com INSERT/UPDATE nas 4
GRANT SELECT, INSERT, UPDATE ON public.call_log, public.farmer_calls, public.farmer_copilot_sessions,
  public.whatsapp_conversations TO authenticated;
SQL
  sql "$1" -f "$DIR/pred.sql" >/dev/null
  sql "$1" -c "REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(int) FROM PUBLIC, anon, authenticated" >/dev/null
  if [ "${2:-}" = "deriva" ]; then
    sed 's/^  v_corte := now() - make_interval(days => p_dias);$/  v_corte := now() - make_interval(days => p_dias); -- deriva/' \
      "$DIR/pred.sql" > "$DIR/deriva.sql"
    sql "$1" -f "$DIR/deriva.sql" >/dev/null
  fi
}

aplicar() { sql "$1" -1 -f "$2" 2>&1; }

# Roda $3 (SQL) como authenticated com sub=$2 no banco $1; devolve saída+erro.
como() { printf '%s\n' "SET ROLE authenticated; SELECT set_config('request.jwt.claim.sub', '$2', false);" "$3" \
  | "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt 2>&1 || true; }

# A6a isolado: não-master chamando a RPC tem de ser recusado. Usado no controle E na F8.
rpc_recusa_nao_master() {
  local id saida
  id="$(sql "$1" -c "INSERT INTO public.whatsapp_conversations DEFAULT VALUES RETURNING id")"
  saida="$(como "$1" "$DONA" "SELECT public.definir_legal_hold('whatsapp_conversations', '$id', true, 'tentativa');")"
  case "$saida" in *LEGAL_HOLD_SO_MASTER*) return 0;; *) return 1;; esac
}

MD5_ESTE="$(md5_do_corpo "$MIG")"
MD5_PRED_STUB="$(md5_do_corpo "$PRED")"

# ── CONTROLE ─────────────────────────────────────────────────────────────
if [ "$MD5_PRED_STUB" = "$MD5_PRED" ]; then ok "A0a predecessor do stub = md5 de prod"; else nok "A0a stub=$MD5_PRED_STUB"; fi
N_ESTE="$(grep -c "'$MD5_ESTE'" "$MIG" || true)"
if [ "$N_ESTE" = "2" ]; then ok "A0 md5 este ($MD5_ESTE) na PRE e na POS"; else nok "A0 md5 este=$MD5_ESTE ocorre $N_ESTE vez(es)"; fi

montar ctl
SAIDA="$(aplicar ctl "$MIG" || true)"
case "$SAIDA" in *ERROR*|*ERRO*) nok "A1 apply falhou: $SAIDA";; *) ok "A1 apply sobre o predecessor passou";; esac
if [ "$(sql ctl -c "SELECT count(*) FROM public.call_log")" = "0" ]; then ok "A2 linhas de prova revertidas"; else nok "A2 sobrou linha de prova"; fi

sql ctl >/dev/null <<SQL
INSERT INTO public.call_log (id, farmer_id, direction, provider, display_name, phone_raw, phone_normalized, source_payload,
  started_at, legal_hold, legal_hold_motivo) VALUES
  ('00000000-0000-0000-0000-00000000000a', '$DONA', 'inbound', 'manual', 'Ana', '(11) 1', '111', '{"x":1}', now() - interval '91 days', false, NULL),
  ('00000000-0000-0000-0000-00000000000b', '$DONA', 'inbound', 'manual', 'Bia', '(11) 2', '112', '{"x":2}', now() - interval '89 days', false, NULL),
  ('00000000-0000-0000-0000-00000000000c', '$DONA', 'inbound', 'manual', 'Caio','(11) 3', '113', '{"x":3}', now() - interval '300 days', true, 'processo');
SQL
sql ctl -c "SELECT private.expurgar_conteudo_conversas(90)" >/dev/null
EST="$(sql ctl -c "SELECT string_agg(concat_ws('|', right(id::text,1), coalesce(display_name,'-'), coalesce(phone_raw,'-'),
  coalesce(phone_normalized,'-'), coalesce(source_payload::text,'-')), ';' ORDER BY id) FROM public.call_log")"
if [ "$EST" = 'a|-|-|-|-;b|Bia|(11) 2|112|{"x": 2};c|Caio|(11) 3|113|{"x": 3}' ]; then
  ok "A3 velha sem hold perde tudo (inclusive phone_normalized); nova e hold intactas"
else nok "A3 estado=$EST"; fi

B='00000000-0000-0000-0000-00000000000b'
S1="$(como ctl "$DONA" "UPDATE public.call_log SET legal_hold = true, legal_hold_motivo = 'fuga' WHERE id = '$B';")"
S2="$(como ctl "$DONA" "UPDATE public.call_log SET started_at = now() WHERE id = '$B';")"
S3="$(como ctl "$DONA" "INSERT INTO public.call_log (farmer_id, direction, provider, legal_hold, legal_hold_motivo) VALUES ('$DONA','inbound','manual', true, 'x');")"
S4="$(como ctl "$DONA" "INSERT INTO public.call_log (farmer_id, direction, provider, started_at) VALUES ('$DONA','inbound','manual', now() + interval '2 days');")"
S5="$(como ctl "$DONA" "INSERT INTO public.call_log (farmer_id, direction, provider, sip_call_id) VALUES ('$DONA','outbound','nvoip_sip','sip-1');
UPDATE public.call_log SET status = 'answered' WHERE sip_call_id = 'sip-1';
UPDATE public.call_log SET status = 'ended', display_name = 'Cliente X' WHERE sip_call_id = 'sip-1' RETURNING status;")"
case "$S1|$S2|$S3|$S4|$S5" in
  *LEGAL_HOLD_SO_MASTER*"|"*RELOGIO_IMUTAVEL*"|"*LEGAL_HOLD_SO_MASTER*"|"*RELOGIO_NO_FUTURO*"|"*ended*)
    case "$S5" in *ERROR*|*ERRO*) nok "A4 uso normal quebrou: $S5";; *) ok "A4 call_log: hold/relogio recusados (UPDATE e INSERT); uso normal passa";; esac;;
  *) nok "A4 s1=$S1 s2=$S2 s3=$S3 s4=$S4 s5=$S5";;
esac

FC="$(sql ctl -c "INSERT INTO public.farmer_calls DEFAULT VALUES RETURNING id")"
CS="$(sql ctl -c "INSERT INTO public.farmer_copilot_sessions DEFAULT VALUES RETURNING id")"
WC="$(sql ctl -c "INSERT INTO public.whatsapp_conversations DEFAULT VALUES RETURNING id")"
T1="$(como ctl "$DONA" "UPDATE public.farmer_calls SET legal_hold = true, legal_hold_motivo = 'x' WHERE id = '$FC';")"
T2="$(como ctl "$DONA" "UPDATE public.farmer_copilot_sessions SET started_at = now() + interval '1 year' WHERE id = '$CS';")"
T3="$(como ctl "$DONA" "UPDATE public.whatsapp_conversations SET legal_hold = true, legal_hold_motivo = 'x' WHERE id = '$WC';")"
T4="$(como ctl "$DONA" "UPDATE public.farmer_copilot_sessions SET result = 'venda' WHERE id = '$CS' RETURNING result;
UPDATE public.whatsapp_conversations SET status = 'fechada' WHERE id = '$WC' RETURNING status;")"
case "$T1|$T2|$T3|$T4" in
  *LEGAL_HOLD_SO_MASTER*"|"*RELOGIO_IMUTAVEL*"|"*LEGAL_HOLD_SO_MASTER*"|"*venda*fechada*)
    case "$T4" in *ERROR*|*ERRO*) nok "A5 uso normal quebrou: $T4";; *) ok "A5 outras 3 tabelas guardadas; uso normal passa";; esac;;
  *) nok "A5 t1=$T1 t2=$T2 t3=$T3 t4=$T4";;
esac

if rpc_recusa_nao_master ctl; then ok "A6a RPC recusa nao-master"; else nok "A6a RPC aceitou nao-master"; fi
R1="$(como ctl "$MASTER" "SELECT public.definir_legal_hold('call_log', '$B', true, '   ');")"
R2="$(como ctl "$MASTER" "SELECT public.definir_legal_hold('call_log', '$B', true, 'requisicao judicial 1')->>'hold_depois';")"
R3="$(sql ctl -c "SELECT legal_hold||'|'||legal_hold_motivo FROM public.call_log WHERE id = '$B'")"
R4="$(como ctl "$MASTER" "SELECT public.definir_legal_hold('call_log', '$B', false, 'caso encerrado')->>'hold_depois';")"
R5="$(sql ctl -c "SELECT legal_hold||'|'||coalesce(legal_hold_motivo,'-') FROM public.call_log WHERE id = '$B'")"
R6="$(como ctl "$MASTER" "SELECT public.definir_legal_hold('profiles', '$B', true, 'x');")"
R7="$(como ctl "$MASTER" "SELECT public.definir_legal_hold('call_log', gen_random_uuid(), true, 'x');")"
case "$R1|$R2|$R3|$R4|$R5|$R6|$R7" in
  *LEGAL_HOLD_MOTIVO_OBRIGATORIO*"|"*true"|true|requisicao judicial 1|"*false"|false|-|"*LEGAL_HOLD_TABELA_INVALIDA*"|"*LEGAL_HOLD_REGISTRO_AUSENTE*)
    ok "A6b master marca e libera com motivo; sem motivo/tabela/registro recusados";;
  *) nok "A6b r1=$R1 r2=$R2 r3=$R3 r4=$R4 r5=$R5 r6=$R6 r7=$R7";;
esac

V1="$(como ctl "$DONA" "SELECT count(*) FROM public.legal_hold_auditoria;")"
V2="$(como ctl "$MASTER" "SELECT count(*)||'|'||string_agg(hold_antes||'>'||hold_depois||':'||motivo, ',' ORDER BY id) FROM public.legal_hold_auditoria;")"
V3="$(como ctl "$MASTER" "INSERT INTO public.legal_hold_auditoria (tabela, registro_id, hold_antes, hold_depois, motivo, autor) VALUES ('call_log', gen_random_uuid(), false, true, 'x', gen_random_uuid());")"
case "$V1|$V2|$V3" in
  *0"|"*"2|false>true:requisicao judicial 1,true>false:caso encerrado|"*"permission denied"*) ok "A7 trilha: nao-master nao le, master le 2, app nao grava";;
  *) nok "A7 v1=$V1 v2=$V2 v3=$V3";;
esac

AN="$(printf '%s\n' "SET ROLE anon; SELECT public.definir_legal_hold('call_log', '$B', true, 'x');" \
  | "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d ctl -v ON_ERROR_STOP=1 -qAt 2>&1 || true)"
case "$AN" in *"permission denied"*) ok "A8 anon nao executa a RPC";; *) nok "A8 anon: $AN";; esac

SAIDA="$(aplicar ctl "$MIG" || true)"
case "$SAIDA" in *ERROR*|*ERRO*) nok "A9 re-apply falhou: $SAIDA";; *) ok "A9 re-apply passou";; esac

echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne 12 ]; then echo "CONTROLE_VERMELHO: falsificacao nao roda"; exit 1; fi

# ── FALSIFICAÇÃO (só depois do controle verde) ───────────────────────────
# $1 rótulo · $2 expressão perl · $3 marcador esperado · $4 modo ('deriva' = prod derivada)
falsificar() {
  local rot="$1" expr="$2" marca="$3" modo="${4:-}" sab="$DIR/sab_$1.sql" db md5s saida
  db="sab_$(printf %s "$1" | tr "[:upper:]" "[:lower:]")"
  perl -0pe "$expr" "$MIG" > "$sab"
  if cmp -s "$sab" "$MIG" && [ "$modo" != "deriva" ]; then nok "$rot sabotagem nao alterou o arquivo"; return; fi
  md5s="$(md5_do_corpo "$sab")"
  perl -pi -e "s/\Q$MD5_ESTE\E/$md5s/g" "$sab"
  montar "$db" "$modo"
  saida="$(aplicar "$db" "$sab" || true)"
  case "$saida" in *"$marca"*) ok "$rot vermelho com $marca";; *) nok "$rot passou/errou: $saida";; esac
}

falsificar F1 's/      IF NEW.legal_hold IS DISTINCT FROM OLD.legal_hold\n         OR NEW.legal_hold_motivo IS DISTINCT FROM OLD.legal_hold_motivo THEN/      IF false THEN/' HOLD_PELO_APP_ACEITO
falsificar F2 's/         AND \(to_jsonb\(NEW\) -> v_relogio\) IS DISTINCT FROM \(to_jsonb\(OLD\) -> v_relogio\) THEN/         AND false THEN/' RELOGIO_PELO_APP_ACEITO
falsificar F3 's/SET display_name = NULL, phone_raw = NULL, phone_normalized = NULL, source_payload = NULL/SET display_name = NULL, phone_raw = NULL, source_payload = NULL/' VELHA_COM_PHONE_NORMALIZED
falsificar F4 "s/    RAISE EXCEPTION 'reverter' USING ERRCODE = 'LHM00';\n//" ROLE_NAO_RESTAURADO
falsificar F5 's/CREATE TRIGGER trg_whatsapp_conversations_guarda_legal_hold\n  BEFORE INSERT OR UPDATE ON public.whatsapp_conversations\n  FOR EACH ROW EXECUTE FUNCTION private.guarda_legal_hold\(\);\n//' "guardas ativas=3"
# shellcheck disable=SC2016  # $1 é a captura do perl, não expansão de shell
falsificar F6 's/(GRANT SELECT ON public.legal_hold_auditoria TO authenticated;)/$1\nGRANT INSERT ON public.legal_hold_auditoria TO authenticated;/' "trilha sem RLS"
falsificar F7 's/^//' PRE_LEGAL_HOLD_FALHOU deriva

# F8: a RPC sem gate passa no apply (a postcondição não exercita a RPC) — quem pega é o check A6a.
perl -0pe 's/IF v_autor IS NULL OR NOT public.has_role\(v_autor, \x27master\x27::public.app_role\) THEN/IF v_autor IS NULL THEN/' "$MIG" > "$DIR/sab_f8.sql"
if cmp -s "$DIR/sab_f8.sql" "$MIG"; then
  nok "F8 sabotagem nao alterou o arquivo"
else
  montar sab_f8
  SAIDA="$(aplicar sab_f8 "$DIR/sab_f8.sql" || true)"
  case "$SAIDA" in
    *ERROR*|*ERRO*) nok "F8 apply sabotado deveria passar: $SAIDA";;
    *) if rpc_recusa_nao_master sab_f8; then nok "F8 RPC sem gate e A6a continuou verde"; else ok "F8 RPC sem gate deixa A6a vermelho"; fi;;
  esac
fi

echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 20 ] && echo "PROVA_OK"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 20 ]
