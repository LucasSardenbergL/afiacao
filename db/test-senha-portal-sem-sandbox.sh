#!/usr/bin/env bash
# Prova PG17 de db/2026-12-22-senha-portal-sem-sandbox.sql, com LOGIN REAL de sandbox_exec* e as migrations REAIS
# da senha do portal (20261120130000 e 20261120160000) sobre um Vault simulado. A senha daqui é fictícia.
#   bash db/test-senha-portal-sem-sandbox.sh      (rode com LC_ALL=C e com LC_ALL=pt_BR.UTF-8)
# Sabotagens INLINE, uma camada por vez, com controle verde antes e depois na mesma invocação.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/db/2026-12-22-senha-portal-sem-sandbox.sql"
export PGVER=17
PORT="${PGPORT_TEST:-6631}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
TMP="$(mktemp -d /tmp/pgtest-senha-portal-sandbox.XXXXXX)"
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
MESTRE=00000000-0000-0000-0000-0000000000aa
UUID=00000000-0000-0000-0000-000000000001

PGOPTIONS="-c client_min_messages=warning" P -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
# Default ACL dos papéis como na prod (psql-ro 2026-12-22): EXECUTE só ao papel com ref; SELECT+INSERT aos dois.
P <<SQL
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.uid', true), '')::uuid \$f\$;
GRANT USAGE ON SCHEMA auth, public TO PUBLIC;
ALTER ROLE service_role BYPASSRLS LOGIN;
ALTER ROLE authenticated LOGIN;
CREATE ROLE $P1 LOGIN BYPASSRLS;
CREATE ROLE $P2 LOGIN BYPASSRLS;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
  AS \$f\$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) \$f\$;
INSERT INTO public.user_roles VALUES ('$MESTRE', 'master');
CREATE TABLE public.pedido_compra_sugerido (id bigint PRIMARY KEY, status_envio_portal text, portal_tentativas integer,
  portal_proximo_retry_em timestamptz, portal_erro text, portal_protocolo text);
CREATE TABLE public.pedidos_portal_tentativas (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), pedido_id bigint, iniciado_em timestamptz, evidence jsonb);
CREATE SCHEMA vault;
CREATE TABLE vault.secrets (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text UNIQUE, secret text, description text);
CREATE VIEW vault.decrypted_secrets AS SELECT id, name, description, secret AS decrypted_secret FROM vault.secrets;
CREATE FUNCTION vault.create_secret(new_secret text, new_name text DEFAULT NULL, new_description text DEFAULT '', new_key_id uuid DEFAULT NULL)
RETURNS uuid LANGUAGE sql AS \$f\$ INSERT INTO vault.secrets (name, secret, description) VALUES (new_name, new_secret, new_description) RETURNING id \$f\$;
CREATE FUNCTION vault.update_secret(secret_id uuid, new_secret text DEFAULT NULL, new_name text DEFAULT NULL, new_description text DEFAULT NULL, new_key_id uuid DEFAULT NULL)
RETURNS void LANGUAGE sql AS \$f\$ UPDATE vault.secrets SET secret = coalesce(new_secret, secret), name = coalesce(new_name, name), description = coalesce(new_description, description) WHERE id = secret_id \$f\$;
INSERT INTO vault.secrets (name, secret) VALUES ('sayerlack_portal_pass', 'ficticia-1'), ('outro_segredo', 'ficticia-2');
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role, $P2;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO $P1, $P2;
SQL
for m in 20261120130000_sayerlack_senha_portal_vault 20261120160000_sayerlack_senha_portal_copiar; do
  PGOPTIONS="-c client_min_messages=warning" P -f "$REPO_ROOT/supabase/migrations/$m.sql" >/dev/null
done

N=0
novo() { N=$((N+1)); BANCO="t$N"; "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T base "$BANCO"; }
aplica() { # <arquivo> → OK | a marca [x] da PRE/PÓS | ERRO:<início da mensagem>
  local s
  if s="$("$PGBIN/psql" -X -q -1 -p "$PORT" -h /tmp -U postgres -d "$BANCO" -v ON_ERROR_STOP=1 -f "$1" 2>&1)"; then echo OK
  else printf '%s' "$s" | grep -oE '(PRE|POS) FALHOU \[[a-z]+\]' || printf 'ERRO:%s' "$s" | tr '\n' ' ' | cut -c1-160; fi; }
tenta() { # <papel> <sql> → OK ou a SQLSTATE
  local s
  if s="$(como "$1" -c "$2" 2>&1)"; then echo OK; else printf '%s' "$s" | grep -oE '[0-9A-Z]{5}$' | head -1; fi; }
le() { como "$1" -c "$2" 2>/dev/null || echo NEGADO; }
ativa() { P -c "SELECT secret FROM vault.secrets WHERE name='sayerlack_portal_pass'"; }
LER="SELECT valor FROM public._sayerlack_vault_ler('outro_segredo')"
CRED="SELECT senha FROM public.sayerlack_senha_portal_credencial()"
GRAVAR="SELECT public._sayerlack_vault_gravar('sayerlack_portal_pass', 'trocada', 'x')"
PEDIR="INSERT INTO public.sayerlack_senha_rotacao (status) VALUES ('solicitada')"
COPIAR="SET test.uid='$MESTRE'; SELECT senha FROM public.sayerlack_senha_portal_copiar() AS senha"
LEITURA="INSERT INTO public.sayerlack_senha_portal_leituras DEFAULT VALUES"

# Toda a família, com argumentos válidos de tipo. Com o uid do master na sessão: sem isso, copiar() daria 42501 pelo
# gate do corpo, e o assert ficaria verde com o EXECUTE aberto.
CHAMADAS=(
  "_sayerlack_vault_ler('x')" "_sayerlack_vault_gravar('x','y','z')" "sayerlack_senha_portal_credencial()"
  "sayerlack_senha_portal_solicitar('x')" "sayerlack_senha_portal_assumir()" "sayerlack_senha_portal_etapa('$UUID','x',NULL)"
  "sayerlack_senha_portal_gravar_candidata('$UUID','12345678')" "sayerlack_senha_portal_promover('$UUID')"
  "sayerlack_senha_portal_falhar('$UUID','x',false)" "sayerlack_senha_portal_marcar_ambigua('$UUID','x',NULL)"
  "sayerlack_senha_portal_adotar('12345678','x')" "sayerlack_senha_portal_email_pendente()"
  "sayerlack_senha_portal_email_enviado('$UUID')" "sayerlack_senha_portal_copiar()")
negadas() { local c n=0; for c in "${CHAMADAS[@]}"; do [ "$(tenta "$1" "SET test.uid='$MESTRE'; SELECT * FROM public.$c")" = 42501 ] && n=$((n+1)); done; echo "$n"; }

echo "═══ ANTES da migration: o acesso é real (servidor em $LOC) ═══"
novo
eq "A0 a família tem 14 funções, todas na lista da prova" "$(P -c "SELECT count(*) FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname ~ '^(_sayerlack_vault|sayerlack_senha_portal)_'") ${#CHAMADAS[@]}" "14 14"
eq "A1 $P2 lê qualquer segredo pelo helper" "$(le "$P2" "$LER")" "ficticia-2"
eq "A2 $P2 lê a senha ativa por credencial()" "$(le "$P2" "$CRED")" "ficticia-1"
eq "A2b $P2, com o uid do master na sessão, copia a senha" "$(le "$P2" "$COPIAR")" "ficticia-1"
eq "A3 $P2 sobrescreve a senha" "$(tenta "$P2" "$GRAVAR") $(ativa)" "OK trocada"
eq "A4 $P1 já não executa os helpers" "$(tenta "$P1" "$LER")" "42501"
for p in "$P1" "$P2"; do
  novo
  eq "A5 $p abre um pedido de rotação que a edge assume" "$(tenta "$p" "$PEDIR") $(le service_role "SELECT modo FROM public.sayerlack_senha_portal_assumir()")" "OK trocar"
done

echo "═══ DEPOIS da migration ═══"
novo
eq "B0 aplica" "$(aplica "$MIG")" "OK"
eq "B1 reaplica (idempotente)" "$(aplica "$MIG")" "OK"
for p in "$P1" "$P2"; do
  eq "B2 $p é negado nas 14 funções" "$(negadas "$p")" "14"
  eq "B3 $p não pede rotação nem forja leitura" "$(tenta "$p" "$PEDIR") $(tenta "$p" "$LEITURA")" "42501 42501"
  eq "B4 $p ainda lê o log da rotação" "$(le "$p" "SELECT count(*) FROM public.sayerlack_senha_rotacao")" "0"
  eq "B5 $p não lê o vault direto" "$(tenta "$p" "SELECT * FROM vault.decrypted_secrets")" "42501"
done
eq "B6 a senha não mudou" "$(ativa)" "ficticia-1"
eq "B7 edge: service_role lê a credencial" "$(le service_role "$CRED")" "ficticia-1"
eq "B8 botão: o master copia a senha" "$(le authenticated "SET test.uid='$MESTRE'; SELECT count(*) FROM public.sayerlack_senha_portal_copiar()")" "1"
eq "B9 botão: sem login continua negado" "$(tenta authenticated "SELECT * FROM public.sayerlack_senha_portal_copiar()")" "42501"
R="$(le service_role "SELECT public.sayerlack_senha_portal_solicitar('prova')")"
eq "B10 edge: a rotação inteira ainda funciona" \
  "$(le service_role "SELECT modo FROM public.sayerlack_senha_portal_assumir()") $(tenta service_role "SELECT public.sayerlack_senha_portal_gravar_candidata('$R','nova-ficticia')") $(tenta service_role "SELECT * FROM public.sayerlack_senha_portal_promover('$R')") $(ativa)" \
  "trocar OK OK nova-ficticia"

echo "═══ A PRE e a PÓS recusam estado ruim ═══"
novo; P -c "GRANT EXECUTE ON FUNCTION public.sayerlack_senha_portal_credencial() TO PUBLIC"
eq "C1 EXECUTE por PUBLIC → aborta" "$(aplica "$MIG")" "POS FALHOU [executa]"
eq "C2 abortou de verdade: o REVOKE também voltou atrás" "$(le "$P2" "$LER")" "ficticia-2"
ATALHO="CREATE FUNCTION public.atalho() RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS \$f\$ SELECT valor FROM public._sayerlack_vault_ler('outro_segredo') \$f\$"
novo; P -c "$ATALHO"
eq "C3 função de outro nome que chama o helper → aborta" "$(aplica "$MIG")" "POS FALHOU [executa]"
EMBRULHO="CREATE FUNCTION public.embrulho() RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS \$f\$ SELECT senha FROM public.sayerlack_senha_portal_credencial() \$f\$"
DIRETO="CREATE FUNCTION public.direto() RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS \$f\$ SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'sayerlack_portal_pass' \$f\$"
novo; P -c "$EMBRULHO"
eq "C3b função que embrulha credencial() → aborta" "$(aplica "$MIG")" "POS FALHOU [executa]"
novo; P -c "$DIRETO"
eq "C3c função que lê este segredo direto do vault → aborta" "$(aplica "$MIG")" "POS FALHOU [executa]"
novo; P -c "GRANT USAGE ON SCHEMA vault TO $P1"
eq "C4 USAGE direto no vault → aborta" "$(aplica "$MIG")" "POS FALHOU [direto]"
novo; P -c "GRANT INSERT ON public.sayerlack_senha_rotacao TO PUBLIC"
eq "C5 INSERT por PUBLIC → aborta" "$(aplica "$MIG")" "POS FALHOU [escreve]"
novo; P -c "DROP FUNCTION public.sayerlack_senha_portal_copiar()"
eq "C6 falta função da família → aborta" "$(aplica "$MIG")" "PRE FALHOU [funcao]"

echo "═══ FALSIFICAÇÃO (uma camada por vez) ═══"
SAB="$TMP/sabotada.sql"
sabota() { # <rótulo> <expressão sed> — a âncora tem de existir
  sed -e "$2" "$MIG" > "$SAB"
  if cmp -s "$MIG" "$SAB"; then bad "$1: a sabotagem não mudou o arquivo (âncora sumiu)"; return 1; fi; }
novo; eq "FC0 controle antes" "$(aplica "$MIG") $(negadas "$P2")" "OK 14"
if sabota F1 "s/ARRAY\['sandbox_exec', /ARRAY[/"; then novo; eq "F1 esquece $P1 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F2 "s/, 'sandbox_exec_fzvklzpomgnyikkfkzai'\]/]/"; then novo; eq "F2 esquece $P2 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [executa]"; fi
if sabota F3 "/^      FOR v_func IN/,/^      LOOP/s/(_sayerlack_vault|sayerlack_senha_portal)_/_sayerlack_vault_/"; then
  novo; eq "F3 fecha só os helpers → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [executa]"; fi
if sabota F4 "/REVOKE INSERT ON public.sayerlack_senha_rotacao/d"; then novo; eq "F4 deixa o pedido de rotação → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F5 "/REVOKE INSERT ON public.sayerlack_senha_portal_leituras/d"; then novo; eq "F5 deixa forjar leitura → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F6 "s/%s FROM %I', v_func/%s FROM %I, service_role', v_func/"; then novo; eq "F6 corta a edge → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [app]"; fi
if sabota F7 "s/%s FROM %I', v_func/%s FROM %I, authenticated', v_func/"; then novo; eq "F7 corta o botão do master → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [app]"; fi
if sabota F8 "/v_vistos + 1/,/has_schema_privilege/s/IF v_func IS NOT NULL THEN/IF false THEN/"; then
  novo; P -c "GRANT EXECUTE ON FUNCTION public.sayerlack_senha_portal_credencial() TO PUBLIC"
  eq "F8 PÓS sem a checagem de EXECUTE → aprova o furo do C1 e a senha vaza" "$(aplica "$SAB") $(le "$P2" "$CRED")" "OK ficticia-1"; fi
if sabota F9 "s/ OR p.prosrc ~ '[^']*'//"; then
  novo; P -c "$ATALHO"
  eq "F9 PÓS sem olhar o corpo → aprova o furo do C3" "$(aplica "$SAB") $(le "$P2" "SELECT public.atalho()")" "OK ficticia-2"; fi
if sabota F10 "s/IF has_schema_privilege(v_papel, 'vault', 'USAGE')/IF false/"; then
  novo; P -c "GRANT USAGE ON SCHEMA vault TO $P1"; eq "F10 PÓS sem a checagem do schema → aprova o furo do C4" "$(aplica "$SAB")" "OK"; fi
if sabota F11 "s/IF has_any_column_privilege(v_papel, v_tab, 'INSERT')/IF false/"; then
  novo; P -c "GRANT INSERT ON public.sayerlack_senha_rotacao TO PUBLIC"
  eq "F11 PÓS sem a checagem de INSERT → aprova o furo do C5" "$(aplica "$SAB") $(tenta "$P1" "$PEDIR")" "OK OK"; fi
if sabota F9b "s/|sayerlack_senha_portal_|sayerlack_portal_pass'/'/"; then
  novo; P -c "$EMBRULHO" -c "$DIRETO"
  eq "F9b PÓS que só procura o helper → aprova os furos do C3b e C3c" "$(aplica "$SAB") $(le "$P2" "SELECT public.embrulho()") $(le "$P2" "SELECT public.direto()")" "OK ficticia-1 ficticia-1"; fi
# Aqui copiar() some do REVOKE e das duas checagens da PÓS ([executa] e [app]), de propósito: mede se a contagem das 14 percebe copiar() aberto.
if sabota F13 "s/WHERE p.pronamespace = 'public'::regnamespace\$/& AND p.proname <> 'sayerlack_senha_portal_copiar'/;s/WHERE (p.proname/WHERE p.proname <> 'sayerlack_senha_portal_copiar' AND (p.proname/"; then
  novo; eq "F13 copiar() esquecido no REVOKE e na PÓS → a prova vê 13 de 14" "$(aplica "$SAB") $(negadas "$P2") $(le "$P2" "$COPIAR")" "OK 13 ficticia-1"; fi
# Papel é global no cluster: renomeia por último e desfaz.
novo; P -c "ALTER ROLE $P1 RENAME TO x1" -c "ALTER ROLE $P2 RENAME TO x2"
eq "C7 nenhum papel sandbox_exec* → aborta em vez de aprovar no vazio" "$(aplica "$MIG")" "POS FALHOU [vazio]"
if sabota F12 "s/IF v_vistos = 0 THEN/IF false THEN/"; then eq "F12 PÓS sem a guarda do vazio → aprova sem verificar nada" "$(aplica "$SAB")" "OK"; fi
P -c "ALTER ROLE x1 RENAME TO $P1" -c "ALTER ROLE x2 RENAME TO $P2"
novo; eq "FC1 controle depois" "$(aplica "$MIG") $(negadas "$P1") $(negadas "$P2")" "OK 14 14"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
