#!/usr/bin/env bash
# PROVA PG17 — 20261212200000_telefonia_prospects.sql (Telefonia Fase 3.5, "cadastrar prospect")
#   bash db/test-telefonia-prospects.sh > /tmp/t.log 2>&1; echo "exit=$?"
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-telefonia-prospects.sh  (as sentinelas são ASCII, caixa fixa)
# (NÃO pipe pra tail — engole o exit≠0.)
#
# CONTROLE (banco novo, predecessor = corpo VIVO do expurgo, md5 8db94421… lido via psql-ro 2026-12-12):
#   A0  os 3 md5 gravados no arquivo são os md5(prosrc) reais dos corpos (expurgo 2×, RPC, guarda)
#   A1  apply sobre o predecessor; C* comportamento como `authenticated` (o db:aplicar não troca de papel);
#   E*  expurgo: vínculo some com o número, prospect sem ligação vira anonimizado, hold preserva.
# FALSIFICAÇÃO (uma camada por vez, banco novo cada, CONTROLE verde na MESMA invocação; os md5 do arquivo
# sabotado são recalculados para que a PÓS não mascare a camada sob teste):
#   F1 FK simples no lugar da composta   F2 guarda sem a checagem de prospect_id   F3 RPC sem o resolver
#   F4 RPC sem gate de staff              F5 expurgo sem anular prospect_id          F6 expurgo sem anonimizar
#   F7 corpo vivo derivado → PRE          F8 grant de INSERT ao JWT → PÓS
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261212200000_telefonia_prospects.sql"
PRED="$REPO_ROOT/supabase/migrations/20261212092015_legal_hold_so_master.sql"
MD5_PRED="8db9442161758cce59c33ce6005515cb"
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-telefonia-prospects.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;" >/dev/null

# Atores fixos
VA="aaaaaaaa-0000-0000-0000-000000000001"   # vendedora A (employee)
VB="bbbbbbbb-0000-0000-0000-000000000002"   # vendedora B (employee)
GE="cccccccc-0000-0000-0000-000000000003"   # gestora (employee + commercial_role gerencial)
CU="dddddddd-0000-0000-0000-000000000004"   # customer (não staff)

# Corpo de uma função ($2 = nome qualificado) contido num arquivo ($1).
corpo() { sed -n "/^CREATE OR REPLACE FUNCTION ${2//./\\.}(/,/^\\\$function\\\$;/p" "$1"; }

# md5(prosrc) do corpo ($2) contido no arquivo ($1), compilado num banco descartável.
md5_de() {
  local db="md5_$RANDOM$RANDOM"
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  sql "$db" -c "CREATE SCHEMA private" >/dev/null
  corpo "$1" "$2" > "$DIR/corpo.sql"
  sql "$db" -f "$DIR/corpo.sql" >/dev/null
  sql "$db" -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = '${2#*.}'"
  sql postgres -c "DROP DATABASE $db" >/dev/null
}

corpo "$PRED" private.expurgar_conteudo_conversas > "$DIR/pred.sql"

# $1 = banco · $2 = 'deriva' semeia um corpo vivo de expurgo diferente do predecessor revisado
montar() {
  sql postgres -c "CREATE DATABASE $1" >/dev/null
  sql "$1" >/dev/null <<'SQL'
CREATE SCHEMA private;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid', true), '')::uuid $f$;
GRANT USAGE ON SCHEMA auth TO authenticated, anon;
GRANT EXECUTE ON FUNCTION auth.uid() TO authenticated, anon;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) TO authenticated;
CREATE TYPE public.commercial_role AS ENUM ('gerencial', 'estrategico', 'super_admin', 'farmer');
CREATE TABLE public.commercial_roles (user_id uuid UNIQUE, commercial_role public.commercial_role);
GRANT SELECT ON public.commercial_roles TO authenticated;
-- Stub do resolver: conhece os sufixos de 8 dígitos semeados em stub_clientes (dono ou ambíguo).
CREATE TABLE public.stub_clientes (sufixo text);
CREATE FUNCTION public.resolver_cliente_por_telefone(p_telefone text)
  RETURNS TABLE(customer_user_id uuid, contato_nome text, contato_cargo text, fonte text, candidatos integer)
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT NULL::uuid, NULL::text, NULL::text, 'perfil'::text, 2
        FROM public.stub_clientes WHERE sufixo = right(p_telefone, 8) LIMIT 1 $f$;
GRANT EXECUTE ON FUNCTION public.resolver_cliente_por_telefone(text) TO authenticated;
-- Tabelas que o expurgo toca (as de fora da telefonia, mínimas)
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  transcript text, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), started_at timestamptz NOT NULL DEFAULT now(),
  transcript_summary text, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), session_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(), transcript_snippet text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), conversation_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(), body text, transcript text, media_url text, media_id text);
CREATE TABLE public.whatsapp_webhook_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  received_at timestamptz NOT NULL DEFAULT now(), processed_at timestamptz);
-- call_log com as colunas de prod (information_schema via psql-ro, 2026-12-12) e a RLS own/team de prod
CREATE TABLE public.call_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), farmer_id uuid NOT NULL, direction text NOT NULL DEFAULT 'inbound',
  status text NOT NULL DEFAULT 'missed', provider text NOT NULL DEFAULT 'nvoip_sip', customer_user_id uuid,
  display_name text, phone_normalized text, phone_raw text, source_payload jsonb,
  started_at timestamptz NOT NULL DEFAULT now(), legal_hold boolean NOT NULL DEFAULT false, legal_hold_motivo text);
ALTER TABLE public.call_log ENABLE ROW LEVEL SECURITY;
CREATE POLICY "call_log own select" ON public.call_log FOR SELECT TO authenticated USING (farmer_id = auth.uid());
CREATE POLICY "call_log own insert" ON public.call_log FOR INSERT TO authenticated WITH CHECK (farmer_id = auth.uid());
CREATE POLICY "call_log own update" ON public.call_log FOR UPDATE TO authenticated USING (farmer_id = auth.uid());
GRANT SELECT, INSERT, UPDATE ON public.call_log TO authenticated;
SQL
  sql "$1" -c "INSERT INTO public.user_roles VALUES ('$VA','employee'),('$VB','employee'),('$GE','employee'),('$CU','customer');
               INSERT INTO public.commercial_roles VALUES ('$GE','gerencial');" >/dev/null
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

# Roda SQL como `authenticated` com o uid dado. $1 banco · $2 uid · $3 sql
como() { sql "$1" -c "SET ROLE authenticated; SET test.uid = '$2'; $3" 2>&1; }

# Bloco que só imprime OK_<rotulo> se o SQL ($4) levantar EXATAMENTE a SQLSTATE $3; outra é re-lançada.
espera_estado() {
  como "$1" "$2" "DO \$x\$ BEGIN $4; RAISE NOTICE 'PASSOU_SEM_ERRO'; EXCEPTION WHEN SQLSTATE '$3' THEN RAISE NOTICE 'OK_ESTADO'; END \$x\$" || true
}

semear() {
  sql "$1" >/dev/null <<SQL
INSERT INTO public.call_log (id, farmer_id, phone_normalized, phone_raw, display_name, started_at) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '$VA', '11987654321', '(11) 98765-4321', NULL, now() - interval '2 days'),
  ('00000000-0000-0000-0000-0000000000a2', '$VA', '11987654321', '(11) 98765-4321', NULL, now() - interval '1 day'),
  ('00000000-0000-0000-0000-0000000000a3', '$VA', '11912345678', '(11) 91234-5678', NULL, now()),
  ('00000000-0000-0000-0000-0000000000a4', '$VA', '11955554444', NULL, NULL, now()),
  ('00000000-0000-0000-0000-0000000000a5', '$VA', '11999999999', NULL, NULL, now()),
  ('00000000-0000-0000-0000-0000000000a6', '$VA', NULL, NULL, NULL, now()),
  ('00000000-0000-0000-0000-0000000000b1', '$VB', '11987654321', NULL, NULL, now());
INSERT INTO public.stub_clientes VALUES ('55554444');
SQL
}

# ── Checagens de comportamento (cada uma imprime um marcador; o chamador casa o marcador) ──────────
C_FELIZ()   { como "$1" "$VA" "SELECT concat_ws('|', novo, linhas) FROM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000a1', ' Joao ', 'ACME')"; }
C_CRUZADA() { sql "$1" -c "DO \$x\$ BEGIN
                 UPDATE public.call_log SET prospect_id = (SELECT id FROM public.telefonia_prospects WHERE criado_por = '$VA' LIMIT 1)
                  WHERE id = '00000000-0000-0000-0000-0000000000b1';
                 RAISE NOTICE 'CRUZADA_ACEITA';
               EXCEPTION WHEN SQLSTATE '23503' THEN RAISE NOTICE 'OK_FK_COMPOSTA'; END \$x\$" 2>&1 || true; }
C_DIRETO()  { espera_estado "$1" "$VA" 42501 "UPDATE public.call_log SET prospect_id = NULL::uuid WHERE false; UPDATE public.call_log SET prospect_id = (SELECT id FROM public.telefonia_prospects LIMIT 1) WHERE id = '00000000-0000-0000-0000-0000000000a3'"; }
C_CLIENTE() { espera_estado "$1" "$VA" TP005 "PERFORM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000a4', 'Ze', NULL)"; }
C_STAFF()   { sql "$1" -c "INSERT INTO public.call_log (id, farmer_id, phone_normalized) VALUES ('00000000-0000-0000-0000-0000000000d1', '$CU', '11911112222')" >/dev/null
              espera_estado "$1" "$CU" 42501 "PERFORM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000d1', 'Ze', NULL)"; }
C_EXPURGO() {
  sql "$1" >/dev/null <<SQL
INSERT INTO public.telefonia_prospects (id, criado_por, nome, telefone_normalizado, created_at) VALUES
  ('00000000-0000-0000-0000-0000000000e1', '$VB', 'Velho', '21900000001', now() - interval '100 days'),
  ('00000000-0000-0000-0000-0000000000e2', '$VB', 'Ativo', '21900000002', now() - interval '100 days'),
  ('00000000-0000-0000-0000-0000000000e3', '$VB', 'Hold',  '21900000003', now() - interval '100 days');
INSERT INTO public.call_log (id, farmer_id, phone_normalized, started_at, prospect_id, legal_hold, legal_hold_motivo) VALUES
  ('00000000-0000-0000-0000-0000000000f1', '$VB', '21900000001', now() - interval '95 days', '00000000-0000-0000-0000-0000000000e1', false, NULL),
  ('00000000-0000-0000-0000-0000000000f2', '$VB', '21900000002', now() - interval '95 days', '00000000-0000-0000-0000-0000000000e2', false, NULL),
  ('00000000-0000-0000-0000-0000000000f3', '$VB', '21900000002', now() - interval '10 days', '00000000-0000-0000-0000-0000000000e2', false, NULL),
  ('00000000-0000-0000-0000-0000000000f4', '$VB', '21900000003', now() - interval '95 days', '00000000-0000-0000-0000-0000000000e3', true, 'processo');
SQL
  sql "$1" -c "SELECT 'R=' || (private.expurgar_conteudo_conversas(90)->>'telefonia_prospects_anonimizados')"
  # Join do call_log expurgado com o prospect: nenhum número volta.
  sql "$1" -c "SELECT 'VAZA=' || count(*) FROM public.call_log c JOIN public.telefonia_prospects p ON p.id = c.prospect_id
                WHERE c.id = '00000000-0000-0000-0000-0000000000f1'"
  sql "$1" -c "SELECT 'P=' || string_agg(coalesce(nome,'-') || ':' || coalesce(telefone_normalizado,'-') || ':' || (anonimizado_em IS NOT NULL), ',' ORDER BY id)
                FROM public.telefonia_prospects WHERE criado_por = '$VB'"
  sql "$1" -c "SELECT 'V=' || string_agg(right(id::text,2) || ':' || coalesce(right(prospect_id::text,2),'-'), ',' ORDER BY id)
                FROM public.call_log WHERE id::text LIKE '%0000000000f%'"
}
ESPERADO_EXPURGO="R=1
VAZA=0
P=-:-:true,Ativo:21900000002:false,Hold:21900000003:false
V=f1:-,f2:-,f3:e2,f4:e3"

# ── CONTROLE ─────────────────────────────────────────────────────────────
MD5_ESTE="$(md5_de "$MIG" private.expurgar_conteudo_conversas)"
MD5_RPC="$(md5_de "$MIG" public.telefonia_cadastrar_prospect)"
MD5_GUARDA="$(md5_de "$MIG" private.guarda_prospect_call_log)"
MD5_PRED_STUB="$(md5_de "$PRED" private.expurgar_conteudo_conversas)"
if [ "$MD5_PRED_STUB" = "$MD5_PRED" ]; then ok "A0a predecessor do stub = md5 de prod ($MD5_PRED)"; else nok "A0a stub=$MD5_PRED_STUB prod=$MD5_PRED"; fi
N="$(grep -c "'$MD5_ESTE'" "$MIG" || true)/$(grep -c "'$MD5_RPC'" "$MIG" || true)/$(grep -c "'$MD5_GUARDA'" "$MIG" || true)"
if [ "$N" = "2/1/1" ]; then ok "A0 md5 gravados = corpos reais (expurgo PRE+POS, RPC, guarda)"; else nok "A0 ocorrencias expurgo/rpc/guarda=$N"; fi

montar ctl
if aplicar ctl "$MIG" >/dev/null; then ok "A1 apply sobre o predecessor"; else nok "A1 apply falhou: $(aplicar ctl "$MIG" || true)"; fi
semear ctl

R="$(C_FELIZ ctl)"
P="$(sql ctl -c "SELECT concat_ws('|', nome, empresa, telefone_normalizado) FROM public.telefonia_prospects WHERE criado_por = '$VA'")"
L="$(sql ctl -c "SELECT string_agg(right(id::text,2), ',' ORDER BY id) FROM public.call_log WHERE prospect_id IS NOT NULL")"
if [ "$R" = "t|2" ] && [ "$P" = "Joao|ACME|11987654321" ] && [ "$L" = "a1,a2" ]; then
  ok "C1 cadastra e vincula as 2 ligacoes do numero (so da propria vendedora)"
else nok "C1 r=$R p=$P l=$L"; fi

R="$(como ctl "$VA" "SELECT concat_ws('|', novo, linhas) FROM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000a2', 'Joao Silva', NULL)")"
P="$(sql ctl -c "SELECT count(*) || '|' || max(nome) || '|' || coalesce(max(empresa),'-') FROM public.telefonia_prospects WHERE criado_por = '$VA'")"
if [ "$R" = "f|0" ] && [ "$P" = "1|Joao Silva|-" ]; then ok "C2 repetir reusa o prospect e corrige nome/empresa"; else nok "C2 r=$R p=$P"; fi

case "$(C_CLIENTE ctl)" in *OK_ESTADO*) ok "C3 numero que o resolver conhece -> TP005";; *) nok "C3 $(C_CLIENTE ctl)";; esac
if [ "$(sql ctl -c "SELECT count(*) FROM public.telefonia_prospects")" = "1" ]; then ok "C3b nada persistido na recusa"; else nok "C3b sobrou prospect"; fi
case "$(espera_estado ctl "$VA" TP004 "PERFORM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000a5', 'Ze', NULL)")" in
  *OK_ESTADO*) ok "C4 placeholder de digito repetido -> TP004";; *) nok "C4";; esac
case "$(espera_estado ctl "$VA" TP001 "PERFORM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000b1', 'Ze', NULL)")" in
  *OK_ESTADO*) ok "C5 ligacao de outra vendedora -> TP001";; *) nok "C5";; esac
case "$(espera_estado ctl "$VA" TP003 "PERFORM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000a6', 'Ze', NULL)")" in
  *OK_ESTADO*) ok "C6 ligacao sem numero (expurgada) -> TP003";; *) nok "C6";; esac
case "$(espera_estado ctl "$VA" TP006 "PERFORM public.telefonia_cadastrar_prospect('00000000-0000-0000-0000-0000000000a3', ' x ', NULL)")" in
  *OK_ESTADO*) ok "C7 nome curto -> TP006";; *) nok "C7";; esac
case "$(C_STAFF ctl)" in *OK_ESTADO*) ok "C8 customer (nao staff) -> 42501";; *) nok "C8 $(C_STAFF ctl)";; esac
case "$(C_DIRETO ctl)" in *OK_ESTADO*) ok "C9 JWT escrevendo prospect_id direto -> 42501";; *) nok "C9 $(C_DIRETO ctl)";; esac
case "$(espera_estado ctl "$VA" 42501 "UPDATE public.call_log SET phone_normalized = '11900000000' WHERE id = '00000000-0000-0000-0000-0000000000a1'")" in
  *OK_ESTADO*) ok "C10 JWT trocando telefone de ligacao vinculada -> 42501";; *) nok "C10";; esac
case "$(espera_estado ctl "$VA" 42501 "INSERT INTO public.telefonia_prospects (criado_por, nome, telefone_normalizado) VALUES (auth.uid(), 'Ze', '11900000001')")" in
  *OK_ESTADO*) ok "C11 JWT inserindo prospect direto -> 42501";; *) nok "C11";; esac
case "$(C_CRUZADA ctl)" in *OK_FK_COMPOSTA*) ok "C12 FK composta recusa ligacao de B no prospect de A (23503)";; *) nok "C12 $(C_CRUZADA ctl)";; esac
V="$(como ctl "$VB" "SELECT count(*) FROM public.telefonia_prospects")/$(como ctl "$GE" "SELECT count(*) FROM public.telefonia_prospects")"
if [ "$V" = "0/1" ]; then ok "C13 RLS: B nao ve o prospect de A; gestora ve"; else nok "C13 b/gestora=$V"; fi
# Ligação comum do JWT (sem prospect) segue gravando — a guarda não trava o fluxo normal.
if como ctl "$VA" "INSERT INTO public.call_log (farmer_id, phone_normalized) VALUES (auth.uid(), '11977776666'); UPDATE public.call_log SET status = 'ended' WHERE id = '00000000-0000-0000-0000-0000000000a3'" >/dev/null; then
  ok "C14 insert/update comum do JWT segue passando"; else nok "C14 guarda travou o fluxo normal"; fi

EXP="$(C_EXPURGO ctl)"
if [ "$EXP" = "$ESPERADO_EXPURGO" ]; then ok "E1 expurgo: vinculo some com o numero, prospect sem ligacao anonimizado, ativo e hold preservados, join nao vaza"
else nok "E1 expurgo: $EXP"; fi
R2="$(sql ctl -c "SELECT private.expurgar_conteudo_conversas(90)->>'telefonia_prospects_anonimizados'")"
if [ "$R2" = "0" ]; then ok "E2 expurgo repetido idempotente"; else nok "E2 r=$R2"; fi

ACL="$(sql ctl -c "SELECT has_function_privilege('anon','public.telefonia_cadastrar_prospect(uuid,text,text)','EXECUTE')
  OR has_table_privilege('anon','public.telefonia_prospects','SELECT')
  OR has_function_privilege('authenticated','private.expurgar_conteudo_conversas(integer)','EXECUTE')")"
if [ "$ACL" = "f" ]; then ok "A2 anon sem RPC/tabela; JWT sem expurgo"; else nok "A2 acl=$ACL"; fi
if aplicar ctl "$MIG" >/dev/null; then ok "A3 re-apply idempotente (PRE aceita este)"; else nok "A3 re-apply falhou: $(aplicar ctl "$MIG" || true)"; fi

CONTROLE_ESPERADO=22
echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne "$CONTROLE_ESPERADO" ]; then echo "CONTROLE_VERMELHO: falsificacao nao roda"; exit 1; fi

# ── FALSIFICAÇÃO ─────────────────────────────────────────────────────────
# $1 rótulo · $2 expressão perl · $3 função de checagem · $4 marcador do VERDE da checagem (tem de SUMIR)
# · $5 marcador do VERMELHO esperado (tem de APARECER: vermelho pelo motivo certo, não por erro qualquer)
# · $6 modo: '' (apply tem de passar e a checagem ficar vermelha), 'apply:<marca>' (o apply tem de falhar
# com <marca>), 'deriva' (banco com corpo vivo derivado).
falsificar() {
  local rot="$1" expr="$2" chk="$3" verde="$4" vermelho="$5" modo="${6:-}" sab="$DIR/sab_$1.sql" db saida m
  db="sab_$(printf %s "$1" | tr "[:upper:]" "[:lower:]")"
  perl -0pe "$expr" "$MIG" > "$sab"
  if cmp -s "$sab" "$MIG" && [ "$modo" != "deriva" ]; then nok "$rot sabotagem nao alterou o arquivo"; return; fi
  for par in "private.expurgar_conteudo_conversas:$MD5_ESTE" "public.telefonia_cadastrar_prospect:$MD5_RPC" "private.guarda_prospect_call_log:$MD5_GUARDA"; do
    m="$(md5_de "$sab" "${par%%:*}")"
    perl -pi -e "s/\Q${par#*:}\E/$m/g" "$sab"
  done
  montar "$db" "$( [ "$modo" = deriva ] && echo deriva )"
  saida="$(aplicar "$db" "$sab" || true)"
  case "$modo" in
    apply:*|deriva)
      m="${modo#apply:}"; [ "$modo" = deriva ] && m=PRE_PROSPECT_EXPURGO_FALHOU
      case "$saida" in *"$m"*) ok "$rot vermelho no apply com $m";; *) nok "$rot apply passou/errou: $saida";; esac
      return;;
  esac
  case "$saida" in *ERROR*) nok "$rot apply quebrou (sabotagem errada): $saida"; return;; esac
  semear "$db"; C_FELIZ "$db" >/dev/null || true
  saida="$("$chk" "$db")"
  case "$saida" in
    *"$verde"*) nok "$rot checagem continuou verde";;
    *"$vermelho"*) ok "$rot checagem vermelha com $vermelho";;
    *) nok "$rot vermelho pelo motivo errado: $saida";;
  esac
}

# shellcheck disable=SC2016
falsificar F1 's/FOREIGN KEY \(farmer_id, prospect_id\)\n      REFERENCES public.telefonia_prospects \(criado_por, id\)/FOREIGN KEY (prospect_id)\n      REFERENCES public.telefonia_prospects (id)/' C_CRUZADA OK_FK_COMPOSTA CRUZADA_ACEITA
falsificar F2 's/  IF NEW.prospect_id IS DISTINCT FROM OLD.prospect_id THEN\n/  IF false THEN\n/' C_DIRETO OK_ESTADO PASSOU_SEM_ERRO
falsificar F3 's/  IF EXISTS \(SELECT 1 FROM public.resolver_cliente_por_telefone\(v_tel\)\) THEN/  IF false THEN/' C_CLIENTE OK_ESTADO PASSOU_SEM_ERRO
falsificar F4 's/  IF v_uid IS NULL OR NOT \(COALESCE/  IF v_uid IS NULL OR false AND NOT (COALESCE/' C_STAFF OK_ESTADO PASSOU_SEM_ERRO
falsificar F5 's/source_payload = NULL, prospect_id = NULL/source_payload = NULL/' C_EXPURGO "VAZA=0" "VAZA=1"
falsificar F6 's/SET nome = NULL, empresa = NULL, telefone_normalizado = NULL, anonimizado_em = now\(\)\n   WHERE p.anonimizado_em IS NULL/SET nome = nome\n   WHERE false AND p.anonimizado_em IS NULL/' C_EXPURGO "R=1" "R=0"
falsificar F7 's/^//' C_FELIZ x x deriva
DERIVA_FICOU="$(sql sab_f7 -c "SELECT prosrc LIKE '%-- deriva%' FROM pg_proc WHERE oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)')")"
if [ "$DERIVA_FICOU" = "t" ]; then ok "F7b rollback: corpo derivado de prod nao foi apagado"; else nok "F7b deriva=$DERIVA_FICOU"; fi
falsificar F8 's/GRANT SELECT ON TABLE public.telefonia_prospects TO authenticated;/GRANT SELECT, INSERT ON TABLE public.telefonia_prospects TO authenticated;/' C_FELIZ x x apply:POS_PROSPECT_FALHOU

TOTAL_ESPERADO=$((CONTROLE_ESPERADO + 9))
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] && echo "PROVA_OK"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
