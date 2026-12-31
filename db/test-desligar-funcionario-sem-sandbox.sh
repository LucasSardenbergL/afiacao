#!/usr/bin/env bash
# LOCAL ATÉ A MIGRATION SER APLICADA (o repositório é público).
# Prova PG17 de db/2026-12-27-desligar-funcionario-sem-sandbox.sql, com LOGIN REAL de sandbox_exec* e a função REAL
# (corpo do lote 10, o mesmo de produção). ANTES: o papel se declara master e desliga outro master. DEPOIS: 42501.
#   bash db/test-desligar-funcionario-sem-sandbox.sh      (rode com LC_ALL=C e com LC_ALL=pt_BR.UTF-8)
# Sabotagens INLINE, uma camada por vez (F5 desliga duas: [executa] e [alheio] se cobrem de propósito), com controle verde antes e depois na mesma invocação.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/db/2026-12-27-desligar-funcionario-sem-sandbox.sql"
FONTE="$REPO_ROOT/supabase/migrations/20261224150000_seg_scanner_lote10.sql"
export PGVER=17
PORT="${PGPORT_TEST:-6641}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
TMP="$(mktemp -d /tmp/pgtest-desligar-sandbox.XXXXXX)"
DATA="$TMP/data"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C --lc-messages="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres base

BANCO=base
como() { local u="$1"; shift; "$PGBIN/psql" -X -q -tA -p "$PORT" -h /tmp -U "$u" -d "$BANCO" -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate "$@"; }
P() { como postgres "$@"; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

P1=sandbox_exec; P2=sandbox_exec_fzvklzpomgnyikkfkzai
M1=00000000-0000-0000-0000-0000000000a1   # master que o papel finge ser
M2=00000000-0000-0000-0000-0000000000a2   # master que ele quer derrubar
F=00000000-0000-0000-0000-0000000000f1    # funcionário com carteira

PGOPTIONS="-c client_min_messages=warning" P -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
# shellcheck disable=SC2016  # $function$ é o delimitador do SQL
sed -n '/^CREATE OR REPLACE FUNCTION public\.desligar_funcionario(/,/^\$function\$;/p' "$FONTE" > "$TMP/funcao.sql"
[ "$(grep -c 'DELETE FROM public.user_roles' "$TMP/funcao.sql")" = 1 ] || { echo "INFRA: não extraí a função real"; exit 3; }
P <<SQL
GRANT USAGE ON SCHEMA auth, public TO PUBLIC;
ALTER ROLE service_role LOGIN BYPASSRLS;
ALTER ROLE authenticated LOGIN;
CREATE ROLE $P1 LOGIN BYPASSRLS;
CREATE ROLE $P2 LOGIN BYPASSRLS;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL, UNIQUE (user_id, role));
CREATE FUNCTION public.has_role(u uuid, r public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
  AS \$f\$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = u AND role = r) \$f\$;
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, is_employee boolean, is_approved boolean);
CREATE TABLE public.commercial_roles (user_id uuid, commercial_role text);
CREATE TABLE public.fin_permissoes (user_id uuid);
CREATE TABLE public.omie_vendedor_map (user_id uuid);
CREATE TABLE public.carteira_assignments (owner_user_id uuid, updated_at timestamptz);
CREATE TABLE public.company_config (key text, value text);
CREATE TABLE public.carteira_coverage (covering_user_id uuid, covered_user_id uuid, valid_until timestamptz, active boolean);
CREATE TABLE public.cobranca_caso (dona_user_id uuid, atualizado_em timestamptz, atualizado_por uuid, fechado_em timestamptz);
CREATE TABLE public.tarefas (assigned_to uuid, status text, updated_at timestamptz);
CREATE TABLE public.vendor_sip_credentials (user_id uuid);
CREATE TABLE public.sync_state (entity_type text, account text, status text, last_sync_at timestamptz);
CREATE TABLE public.funcionario_desligamentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid, desligado_por uuid,
  novo_dono_user_id uuid, motivo text, papeis_removidos text[], commercial_role text, resumo jsonb, criado_em timestamptz DEFAULT now());
INSERT INTO public.user_roles VALUES ('$M1','master'), ('$M2','master'), ('$F','employee');
INSERT INTO public.profiles VALUES ('$M1',false,true), ('$M2',false,true), ('$F',true,true);
INSERT INTO public.carteira_assignments VALUES ('$F', now()), ('$F', now());
INSERT INTO public.sync_state VALUES ('carteira_rebuild','global','success', now() - interval '1 hour');
\i $TMP/funcao.sql
-- ACL medido em produção (psql-ro 2026-12-27).
REVOKE ALL ON FUNCTION public.desligar_funcionario(uuid,uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.desligar_funcionario(uuid,uuid,text) TO authenticated, service_role, $P2;
SQL

N=0
novo() { N=$((N+1)); BANCO="t$N"; "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T base "$BANCO"; }
aplica() { # <arquivo> → OK | a marca [x] | ERRO:<início>. A marca sai da MESMA execução que falhou.
  local s
  if s="$("$PGBIN/psql" -X -q -1 -p "$PORT" -h /tmp -U postgres -d "$BANCO" -v ON_ERROR_STOP=1 -f "$1" 2>&1)"; then echo OK
  else printf '%s' "$s" | grep -oE '(PRE|POS) FALHOU \[[a-z]+\]' || printf 'ERRO:%s' "$s" | tr '\n' ' ' | cut -c1-200; fi; }
tenta() { # <papel> <sql> → OK ou a SQLSTATE
  local s
  if s="$(como "$1" -c "$2" 2>&1)"; then echo OK; else printf '%s' "$s" | grep -oE '[0-9A-Z]{5}$' | head -1; fi; }
FN="public.desligar_funcionario(uuid,uuid,text)"
golpe()  { echo "SET request.jwt.claim.sub = '$M1'; SELECT public.desligar_funcionario('$M2', NULL, 'prova')"; }
carteira() { echo "SET request.jwt.claim.sub = '$M1'; SELECT public.desligar_funcionario('$F', '$M1', 'prova')"; }
masters() { P -c "SELECT count(*) FROM public.user_roles WHERE role='master'"; }
dono()   { P -c "SELECT count(*) FROM public.carteira_assignments WHERE owner_user_id='$1'"; }

echo "═══ ANTES da migration: o acesso é real (servidor em $LOC) ═══"
novo
eq "A1 $P2 finge ser master e derruba outro master" "$(tenta "$P2" "$(golpe)") $(masters)" "OK 1"
eq "A2 $P2 transfere a carteira de um funcionário" "$(tenta "$P2" "$(carteira)") $(dono "$M1") $(dono "$F")" "OK 2 0"
novo
eq "A3 sem se declarar master, o gate da função barra" "$(tenta "$P2" "SELECT public.desligar_funcionario('$M2', NULL, 'prova')") $(masters)" "42501 2"
eq "A4 $P1 já não executa" "$(P -c "SELECT has_function_privilege('$P1','$FN','EXECUTE')")" "f"

echo "═══ DEPOIS da migration ═══"
novo
eq "B0 aplica" "$(aplica "$MIG")" "OK"
eq "B1 reaplica (idempotente)" "$(aplica "$MIG")" "OK"
for p in "$P1" "$P2"; do
  eq "B2 $p não derruba master, com o MESMO comando do A1" "$(tenta "$p" "$(golpe)")" "42501"
  eq "B3 $p não transfere carteira" "$(tenta "$p" "$(carteira)")" "42501"
done
# 42501 é também o código do gate da função: o privilégio diz qual das duas barreiras respondeu.
eq "B4 a barreira é o EXECUTE" "$(P -c "SELECT has_function_privilege('$P1','$FN','EXECUTE'), has_function_privilege('$P2','$FN','EXECUTE')")" "f|f"
eq "B5 nada mudou" "$(masters) $(dono "$F")" "2 2"
eq "B6 app: funcionário comum segue barrado" "$(tenta authenticated "SET request.jwt.claim.sub='$F'; SELECT public.desligar_funcionario('$M2', NULL, 'prova')") $(masters)" "42501 2"
eq "B7 app: o master ainda desliga pela tela" "$(tenta authenticated "$(carteira)") $(dono "$M1")" "OK 2"
eq "B8 service_role mantém o EXECUTE" "$(P -c "SELECT has_function_privilege('service_role','$FN','EXECUTE')")" "t"
novo
P -c "SET search_path = pg_catalog, public, pg_temp" -c "DO \$x\$ BEGIN EXECUTE pg_read_file('$MIG'); END \$x\$" >/dev/null
eq "B9 aplica dentro de um EXECUTE, como o executor real" "$(tenta "$P2" "$(golpe)") $(masters)" "42501 2"

# O sandbox_exec não tem o grant em produção: B2/B3 dele são controle. Aqui ele ganha o grant antes, e o REVOKE morde.
novo; P -c "GRANT EXECUTE ON FUNCTION $FN TO $P1"
eq "B10 com grant prévio, $P1 dava o golpe" "$(tenta "$P1" "$(golpe)") $(masters)" "OK 1"
novo; P -c "GRANT EXECUTE ON FUNCTION $FN TO $P1"
eq "B11 a migration também fecha o $P1" "$(aplica "$MIG") $(tenta "$P1" "$(golpe)") $(masters)" "OK 42501 2"

echo "═══ A PRE e a PÓS recusam estado ruim ═══"
recusa() { novo; P -c "$3"; eq "$1" "$(aplica "$MIG")" "$2"; }
SD="RETURNS void LANGUAGE sql SECURITY DEFINER"
recusa "C1 EXECUTE por PUBLIC" "POS FALHOU [executa]" "GRANT EXECUTE ON FUNCTION $FN TO PUBLIC"
eq "C2 abortou de verdade: o REVOKE voltou atrás" "$(P -c "SELECT proacl::text ~ '$P2=X' FROM pg_proc WHERE oid='$FN'::regprocedure")" "t"
recusa "C3 função que chama esta, em MAIÚSCULAS" "POS FALHOU [atalho]" "CREATE FUNCTION public.atalho() $SD AS 'SELECT PUBLIC.DESLIGAR_FUNCIONARIO(NULL,NULL,NULL)'"
recusa "C4 função que grava em user_roles, com espaço no nome e outro schema" "POS FALHOU [atalho]" "CREATE SCHEMA outro; CREATE FUNCTION outro.atalho() $SD AS 'DELETE FROM public . user_roles'"
recusa "C5 idem, com corpo SQL padrão (prosqlbody)" "POS FALHOU [atalho]" "CREATE FUNCTION public.atalho() $SD BEGIN ATOMIC DELETE FROM public.user_roles; END"
recusa "C6 authenticated sem EXECUTE" "POS FALHOU [app]" "REVOKE EXECUTE ON FUNCTION $FN FROM authenticated"
recusa "C7 sem a função" "PRE FALHOU [funcao]" "DROP FUNCTION $FN"
novo; P -c "CREATE FUNCTION public.leitora() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM public.user_roles'"
eq "C8 função que só lê user_roles não é acusada" "$(aplica "$MIG")" "OK"
# Papel é do cluster: cria/renomeia e desfaz.
novo; P -c "CREATE ROLE sandbox_exec_novo LOGIN" -c "GRANT EXECUTE ON FUNCTION $FN TO sandbox_exec_novo"
eq "C9 papel sandbox_exec* fora da lista" "$(aplica "$MIG")" "POS FALHOU [executa]"
P -c "DROP OWNED BY sandbox_exec_novo" -c "DROP ROLE sandbox_exec_novo"
novo; P -c "CREATE ROLE outro_nome LOGIN" -c "GRANT EXECUTE ON FUNCTION $FN TO outro_nome"
eq "C10 papel de outro nome com EXECUTE" "$(aplica "$MIG")" "POS FALHOU [alheio]"
P -c "DROP OWNED BY outro_nome" -c "DROP ROLE outro_nome"
novo; P -c "GRANT authenticated TO $P1 WITH INHERIT FALSE, SET TRUE"
eq "C12 membro sem herança (alcança por SET ROLE)" "$(aplica "$MIG")" "POS FALHOU [membro]"
if perl -0pe 's/IF v_sobra IS NOT NULL THEN\n      RAISE EXCEPTION .POS FALHOU \[membro\]/IF false THEN\n      RAISE EXCEPTION \x27POS FALHOU [membro]/' "$MIG" > "$TMP/f11.sql" && ! cmp -s "$MIG" "$TMP/f11.sql"; then
  eq "F11 PÓS sem a checagem de membro → aprova, e o golpe passa por SET ROLE" "$(aplica "$TMP/f11.sql") $(tenta "$P1" "SET ROLE authenticated; $(golpe)")" "OK OK"
else bad "F11: a sabotagem não mudou o arquivo"; fi
P -c "REVOKE authenticated FROM $P1"
for p in "$P1" "$P2"; do
  novo; P -c "ALTER ROLE $p RENAME TO x9"
  eq "C11 $p renomeado: aborta em vez de pular" "$(aplica "$MIG")" "PRE FALHOU [papel]"
  P -c "ALTER ROLE x9 RENAME TO $p"
done

echo "═══ FALSIFICAÇÃO (uma camada por vez) ═══"
SAB="$TMP/sabotada.sql"
sabota() { # <rótulo> <perl -0> — a âncora tem de existir
  perl -0pe "$2" "$MIG" > "$SAB"
  if cmp -s "$MIG" "$SAB"; then bad "$1: a sabotagem não mudou o arquivo (âncora sumiu)"; return 1; fi; }
# shellcheck disable=SC2016  # $pos$ é o delimitador do SQL, não variável
SEM_POS='s/DO \$pos\$.*\$pos\$;//s;'
SO_P1="s/FOREACH v_papel IN ARRAY c_papeis LOOP\n    EXECUTE/FOREACH v_papel IN ARRAY c_papeis[1:1] LOOP\n    EXECUTE/;"
novo; eq "FC0 controle antes" "$(aplica "$MIG") $(tenta "$P2" "$(golpe)")" "OK 42501"
if sabota F1 "$SO_P1"; then novo; eq "F1 esquece o ref → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [executa]"; fi
if sabota F10 "s/IN ARRAY c_papeis LOOP\n    EXECUTE/IN ARRAY c_papeis[2:2] LOOP\n    EXECUTE/"; then
  novo; P -c "GRANT EXECUTE ON FUNCTION $FN TO $P1"; eq "F10 esquece o $P1 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [executa]"; fi
if sabota F2 "$SEM_POS $SO_P1"; then novo; eq "F2 esquece o ref e sem PÓS → aplica e o golpe volta" "$(aplica "$SAB") $(tenta "$P2" "$(golpe)") $(masters)" "OK OK 1"; fi
if sabota F3 "s/(FROM %I)', v_papel/\$1, service_role', v_papel/"; then novo; eq "F3 corta a service_role → aborta" "$(aplica "$SAB")" "POS FALHOU [acl]"; fi
if sabota F4 "s/(FROM %I)', v_papel/\$1, authenticated', v_papel/; s/v_depois IS DISTINCT FROM v_antes/false/"; then novo; eq "F4 corta o app, sem o antes × depois → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [app]"; fi
if sabota F5 "s/IF has_function_privilege\(v_papel, c_func, 'EXECUTE'\) IS NOT FALSE/IF false/; s/IF v_sobra IS NOT NULL THEN\n    RAISE EXCEPTION 'POS FALHOU \[alheio\]/IF false THEN\n    RAISE EXCEPTION 'POS FALHOU [alheio]/"; then
  novo; P -c "GRANT EXECUTE ON FUNCTION $FN TO PUBLIC"; eq "F5 PÓS cega → aprova o furo do C1 e o golpe volta" "$(aplica "$SAB") $(tenta "$P2" "$(golpe)")" "OK OK"; fi
if sabota F6 "s/IF v_sobra IS NOT NULL THEN\n      RAISE EXCEPTION 'POS FALHOU \[atalho\]/IF false THEN\n      RAISE EXCEPTION 'POS FALHOU [atalho]/"; then
  novo; P -c "CREATE FUNCTION public.atalho() $SD AS 'DELETE FROM public.user_roles'"
  eq "F6 PÓS sem a busca de atalho → aprova, e o papel apaga os papéis" "$(aplica "$SAB") $(tenta "$P2" "SELECT public.atalho()") $(masters)" "OK OK 0"; fi
if sabota F7 "s/ ~\*\n/ ~\n/"; then
  novo; P -c "CREATE FUNCTION public.atalho() $SD AS 'SELECT PUBLIC.DESLIGAR_FUNCIONARIO(NULL,NULL,NULL)'"; eq "F7 busca sensível a caixa → aprova o furo do C3" "$(aplica "$SAB")" "OK"; fi
if sabota F8 "s/IF v_sobra IS NOT NULL THEN\n    RAISE/IF false THEN\n    RAISE/"; then
  novo; P -c "CREATE ROLE outro_nome LOGIN" -c "GRANT EXECUTE ON FUNCTION $FN TO outro_nome"
  eq "F8 PÓS sem a lista exata → aprova o furo do C10" "$(aplica "$SAB") $(tenta outro_nome "$(golpe)")" "OK OK"
  P -c "DROP OWNED BY outro_nome" -c "DROP ROLE outro_nome"; fi
if sabota F9 "s/IF NOT EXISTS \(SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel\)/IF false/"; then
  novo; P -c "ALTER ROLE $P1 RENAME TO x9"
  r="$(aplica "$SAB")"; P -c "ALTER ROLE x9 RENAME TO $P1"
  case "$r" in ERRO:*x9*|ERRO:*"$P1"*) ok "F9 sem a PRE do papel → nem assim aprova (o REVOKE falha)";; *) bad "F9 veio [$r]";; esac; fi
novo; eq "FC1 controle depois" "$(aplica "$MIG") $(tenta "$P1" "$(golpe)") $(tenta "$P2" "$(golpe)")" "OK 42501 42501"

echo "──────────────────────────────"
echo "RESULTADO ($LOC): $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
