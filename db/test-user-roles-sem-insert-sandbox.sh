#!/usr/bin/env bash
# Prova PG17 de db/2026-12-22-user-roles-sem-insert-sandbox.sql, com LOGIN REAL de sandbox_exec*.
# ANTES: o papel cria um master. DEPOIS: 42501, com a leitura dele e o caminho do app preservados.
#   bash db/test-user-roles-sem-insert-sandbox.sh      (rode com LC_ALL=C e com LC_ALL=pt_BR.UTF-8)
# Sabotagens INLINE, uma camada por vez, com controle verde antes e depois na mesma invocação.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/db/2026-12-22-user-roles-sem-insert-sandbox.sql"
export PGVER=17
PORT="${PGPORT_TEST:-6630}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
TMP="$(mktemp -d /tmp/pgtest-user-roles-sandbox.XXXXXX)"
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
ALVO=00000000-0000-0000-0000-00000000000a   # quem o atacante quer promover
MESTRE=00000000-0000-0000-0000-00000000000b
NOVATO=00000000-0000-0000-0000-00000000000c

PGOPTIONS="-c client_min_messages=warning" P -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
# ACL, RLS, policies e UNIQUE como na prod (psql-ro 2026-12-22). O gatilho de profiles é reduzido: o da prod sai
# cedo se o usuário já tem papel e também dispara em UPDATE; aqui só se usa usuário sem papel.
P <<SQL
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.uid', true), '')::uuid \$f\$;
GRANT USAGE ON SCHEMA auth, public TO PUBLIC;
ALTER ROLE service_role BYPASSRLS;
ALTER ROLE authenticated LOGIN;
CREATE ROLE $P1 LOGIN BYPASSRLS;
CREATE ROLE $P2 LOGIN BYPASSRLS;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO $P1, $P2;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role public.app_role NOT NULL DEFAULT 'customer',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, role));
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, is_employee boolean NOT NULL DEFAULT false, document text);
CREATE FUNCTION public.has_role(u uuid, r public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  AS \$f\$ SELECT EXISTS (SELECT 1 FROM user_roles WHERE user_id = u AND role = r) \$f\$;
CREATE FUNCTION public.auto_assign_user_role() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS \$f\$
BEGIN
  INSERT INTO user_roles (user_id, role)
  VALUES (NEW.user_id, CASE WHEN NEW.is_employee THEN 'employee' ELSE 'customer' END::app_role)
  ON CONFLICT (user_id, role) DO NOTHING;
  RETURN NEW;
END \$f\$;
CREATE TRIGGER on_profile_created_assign_role AFTER INSERT ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.auto_assign_user_role();
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY le_proprio ON public.user_roles FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY master_gere ON public.user_roles FOR ALL USING ((SELECT has_role(auth.uid(), 'master'))) WITH CHECK ((SELECT has_role(auth.uid(), 'master')));
INSERT INTO auth.users (id) VALUES ('$ALVO'), ('$MESTRE'), ('$NOVATO');
INSERT INTO public.user_roles (user_id, role) VALUES ('$MESTRE', 'master'), ('$ALVO', 'customer');
SQL

N=0
novo() { N=$((N+1)); BANCO="t$N"; "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T base "$BANCO"; }
aplica() { # <arquivo> → OK | a marca [x] da PÓS | ERRO:<início da mensagem>
  local s
  if s="$("$PGBIN/psql" -X -q -1 -p "$PORT" -h /tmp -U postgres -d "$BANCO" -v ON_ERROR_STOP=1 -f "$1" 2>&1)"; then echo OK
  else printf '%s' "$s" | grep -oE 'POS FALHOU \[[a-z]+\]' || printf 'ERRO:%s' "$s" | tr '\n' ' ' | cut -c1-160; fi; }
tenta() { # <papel> <sql> → OK ou a SQLSTATE
  local s
  if s="$(como "$1" -c "$2" 2>&1)"; then echo OK; else printf '%s' "$s" | grep -oE '[0-9A-Z]{5}$' | head -1; fi; }
promove() { echo "INSERT INTO public.user_roles (user_id, role) VALUES ('$ALVO', 'master')"; }
masters() { P -c "SELECT count(*) FROM public.user_roles WHERE role='master'"; }

echo "═══ ANTES da migration: a escalada é real (servidor em $LOC) ═══"
for p in "$P1" "$P2"; do
  novo
  eq "A1 $p promove um usuário a master" "$(tenta "$p" "$(promove)")" "OK"
  eq "A2 $p: agora há 2 masters" "$(masters)" "2"
done

echo "═══ DEPOIS da migration ═══"
novo
eq "B0 aplica" "$(aplica "$MIG")" "OK"
eq "B1 reaplica (idempotente)" "$(aplica "$MIG")" "OK"
for p in "$P1" "$P2"; do
  eq "B2 $p não cria master" "$(tenta "$p" "$(promove)")" "42501"
  eq "B3 $p não insere nenhum papel" "$(tenta "$p" "INSERT INTO public.user_roles (user_id) VALUES ('$NOVATO')")" "42501"
  eq "B4 $p ainda lê, ignorando a RLS" "$(como "$p" -c 'SELECT count(*) FROM public.user_roles')" "2"
  eq "B5 $p não altera nem apaga" "$(tenta "$p" "UPDATE public.user_roles SET role='master'") $(tenta "$p" "DELETE FROM public.user_roles")" "42501 42501"
done
eq "B6 continua 1 master só" "$(masters)" "1"
eq "B7 authenticated: master ainda concede papel pela RLS" "$(tenta authenticated "SET test.uid='$MESTRE'; INSERT INTO public.user_roles (user_id, role) VALUES ('$NOVATO', 'employee')")" "OK"
eq "B8 authenticated: cliente não se promove (RLS)" "$(tenta authenticated "SET test.uid='$ALVO'; $(promove)")" "42501"
novo; aplica "$MIG" >/dev/null
eq "B9 cadastro: profile novo ainda ganha customer pelo gatilho" "$(tenta postgres "SET ROLE service_role; INSERT INTO public.profiles (user_id) VALUES ('$NOVATO')") $(P -c "SELECT role FROM public.user_roles WHERE user_id='$NOVATO'")" "OK customer"
novo; aplica "$MIG" >/dev/null
# RESÍDUO conhecido e fora do escopo: fica registrado. Se um dia fechar, este assert avisa para atualizar o cabeçalho.
eq "B10 RESÍDUO: por profiles.is_employee ainda se obtém employee, nunca master" \
  "$(tenta "$P2" "INSERT INTO public.profiles (user_id, is_employee) VALUES ('$NOVATO', true)") $(P -c "SELECT role FROM public.user_roles WHERE user_id='$NOVATO'") $(masters)" "OK employee 1"

echo "═══ A PÓS recusa estado ruim ═══"
novo; P -c "GRANT INSERT ON public.user_roles TO PUBLIC"
eq "C1 INSERT por PUBLIC → aborta" "$(aplica "$MIG")" "POS FALHOU [escreve]"
eq "C2 abortou de verdade: o REVOKE também voltou atrás" "$(P -c "SELECT relacl::text ~ 'sandbox_exec=ar/' FROM pg_class WHERE oid='public.user_roles'::regclass")" "t"
novo; P -c "GRANT INSERT (role) ON public.user_roles TO $P1"
eq "C3 REVOKE de tabela também leva o grant por coluna" "$(aplica "$MIG")" "OK"
novo; P -c "ALTER TABLE public.user_roles DISABLE ROW LEVEL SECURITY"
eq "C4 sem RLS → aborta" "$(aplica "$MIG")" "POS FALHOU [rls]"
novo; P -c "CREATE ROLE sandbox_exec_novo LOGIN BYPASSRLS" -c "GRANT SELECT, INSERT ON public.user_roles TO sandbox_exec_novo"
eq "C5 papel sandbox_exec* que a lista não cita → aborta" "$(aplica "$MIG")" "POS FALHOU [escreve]"
P -c "DROP OWNED BY sandbox_exec_novo" -c "DROP ROLE sandbox_exec_novo"

echo "═══ FALSIFICAÇÃO (uma camada por vez) ═══"
SAB="$TMP/sabotada.sql"
sabota() { # <rótulo> <expressão sed> — a âncora tem de existir
  sed -e "$2" "$MIG" > "$SAB"
  if cmp -s "$MIG" "$SAB"; then bad "$1: a sabotagem não mudou o arquivo (âncora sumiu)"; return 1; fi; }
novo; eq "FC0 controle antes" "$(aplica "$MIG") $(tenta "$P1" "$(promove)")" "OK 42501"
if sabota F1 "s/ARRAY\['sandbox_exec', /ARRAY[/"; then novo; eq "F1 esquece $P1 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F2 "s/, 'sandbox_exec_fzvklzpomgnyikkfkzai'\]/]/"; then novo; eq "F2 esquece $P2 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F3 "s/'REVOKE INSERT ON/'REVOKE INSERT, SELECT ON/"; then novo; eq "F3 tira a leitura junto → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [leitura]"; fi
if sabota F4 "s/FROM %I', v_papel/FROM %I, service_role', v_papel/"; then novo; eq "F4 corta a edge → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [app]"; fi
if sabota F5 "s/FROM %I', v_papel/FROM %I, authenticated', v_papel/"; then novo; eq "F5 corta o app → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [app]"; fi
if sabota F6 "s/IF has_any_column_privilege(v_papel, 'public.user_roles', 'INSERT')/IF false/"; then
  novo; P -c "GRANT INSERT ON public.user_roles TO PUBLIC"
  eq "F6 PÓS sem a checagem de INSERT → aprova o furo do C1 e a escalada volta" "$(aplica "$SAB") $(tenta "$P1" "$(promove)")" "OK OK"
fi
if sabota F7 "s/::regclass) IS NOT TRUE THEN\$/::regclass) IS NULL THEN/"; then
  novo; P -c "ALTER TABLE public.user_roles DISABLE ROW LEVEL SECURITY"
  eq "F7 PÓS sem a checagem de RLS → aprova o furo do C4" "$(aplica "$SAB") $(tenta authenticated "$(promove)")" "OK OK"
fi
# Papel é global no cluster: renomeia por último e desfaz.
novo; P -c "ALTER ROLE $P1 RENAME TO x1" -c "ALTER ROLE $P2 RENAME TO x2"
eq "C6 nenhum papel sandbox_exec* → aborta em vez de aprovar no vazio" "$(aplica "$MIG")" "POS FALHOU [vazio]"
if sabota F8 "s/IF v_vistos = 0 THEN/IF false THEN/"; then eq "F8 PÓS sem a guarda do vazio → aprova sem verificar nada" "$(aplica "$SAB")" "OK"; fi
P -c "ALTER ROLE x1 RENAME TO $P1" -c "ALTER ROLE x2 RENAME TO $P2"
novo; eq "FC1 controle depois" "$(aplica "$MIG") $(tenta "$P1" "$(promove)") $(tenta "$P2" "$(promove)")" "OK 42501 42501"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
