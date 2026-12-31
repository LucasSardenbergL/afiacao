#!/usr/bin/env bash
# LOCAL ATÉ A MIGRATION SER APLICADA (o repositório é público).
# Prova PG17 de db/2026-12-31-acesso-sem-insert-sandbox.sql, com LOGIN REAL de sandbox_exec*. fin_permissoes,
# funcionario_desligamentos e as funções vêm das migrations; commercial_roles e profiles são réplicas mínimas.
# ANTES: o papel dá o financeiro, o super_admin comercial e o employee, e falsifica a auditoria. DEPOIS: 42501.
#   bash db/test-acesso-sem-insert-sandbox.sh      (rode com LC_ALL=C e com LC_ALL=pt_BR.UTF-8)
# Sabotagens INLINE, uma camada por vez (as que se cobrem estão ditas no rótulo), com controle verde antes e depois.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/db/2026-12-31-acesso-sem-insert-sandbox.sql"
F_TAB="$REPO_ROOT/supabase/migrations/20260328200500_financeiro_v2.sql"
F_FN="$REPO_ROOT/supabase/migrations/20260512021259_fbd14c5b-5766-4115-b796-3cfc56212905.sql"
F_DES="$REPO_ROOT/supabase/migrations/20261127120000_desligamento_funcionario.sql"
F_AUTO="$REPO_ROOT/supabase/migrations/20260613170000_fix_auto_assign_master_escalation.sql"
export PGVER=17
PORT="${PGPORT_TEST:-6643}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
TMP="$(mktemp -d /tmp/pgtest-finperm-sandbox.XXXXXX)"
DATA="$TMP/data"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C --lc-messages="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -F" -l "$TMP/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres base

BANCO=base
como() { local u="$1"; shift; "$PGBIN/psql" -X -q -tA -p "$PORT" -h /tmp -U "$u" -d "$BANCO" -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate "$@"; }
P() { como postgres "$@"; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

P1=sandbox_exec; P2=sandbox_exec_fzvklzpomgnyikkfkzai
E=00000000-0000-0000-0000-0000000000e1    # funcionário
U=00000000-0000-0000-0000-0000000000c1    # usuário comum, sem acesso ao financeiro
V=00000000-0000-0000-0000-0000000000c2    # outro usuário comum, com permissão legítima

X=00000000-0000-0000-0000-0000000000d1    # usuário novo, ainda sem perfil nem papel
D=00000000-0000-0000-0000-0000000000dd    # desligamento real na auditoria

PGOPTIONS="-c client_min_messages=warning" P -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
sed -n '/^CREATE TABLE IF NOT EXISTS fin_permissoes (/,/^);/p' "$F_TAB" > "$TMP/tabela.sql"
# shellcheck disable=SC2016  # $fn$ é o delimitador do SQL
sed -n '/^CREATE OR REPLACE FUNCTION public\.fin_user_can_access(/,/^\$fn\$;/p' "$F_FN" > "$TMP/funcao.sql"
sed -n '/^CREATE TABLE IF NOT EXISTS public\.funcionario_desligamentos (/,/^);/p' "$F_DES" > "$TMP/audit.sql"
# shellcheck disable=SC2016
sed -n '/^CREATE OR REPLACE FUNCTION public\.registrar_ban_desligamento(/,/^\$fn\$;/p' "$F_DES" > "$TMP/ban.sql"
sed -n '/^CREATE OR REPLACE FUNCTION public\.auto_assign_user_role(/,/^\$[a-z]*\$;/p' "$F_AUTO" > "$TMP/auto.sql"
if [ "$(grep -c 'ban_status' "$TMP/audit.sql")" != 1 ] || ! grep -q 'UPDATE public.funcionario_desligamentos' "$TMP/ban.sql" || ! grep -q "'employee'" "$TMP/auto.sql"; then
  echo "INFRA: não extraí a auditoria ou as funções reais"; exit 3; fi
if [ "$(grep -c 'UNIQUE(user_id)' "$TMP/tabela.sql")" != 1 ] || [ "$(grep -c 'FROM fin_permissoes WHERE user_id = auth.uid()' "$TMP/funcao.sql")" != 1 ]; then
  echo "INFRA: não extraí a tabela ou a função real"; exit 3; fi
P <<SQL
GRANT USAGE ON SCHEMA auth, public TO PUBLIC;
ALTER ROLE service_role LOGIN BYPASSRLS;
ALTER ROLE authenticated LOGIN;
ALTER ROLE anon LOGIN;
CREATE ROLE $P1 LOGIN BYPASSRLS;
CREATE ROLE $P2 LOGIN BYPASSRLS;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL, UNIQUE (user_id, role));
INSERT INTO public.user_roles VALUES ('$E','employee'), ('$U','customer'), ('$V','customer');
\i $TMP/tabela.sql
\i $TMP/funcao.sql
ALTER TABLE public.fin_permissoes ENABLE ROW LEVEL SECURITY;
CREATE POLICY fin_perm_service ON public.fin_permissoes FOR ALL USING (auth.role() = 'service_role');
CREATE POLICY fin_perm_user ON public.fin_permissoes FOR SELECT USING (user_id = auth.uid() OR public.fin_user_can_access());
-- Uma tabela do financeiro com a MESMA política das de produção: o dano medido é o usuário comum LER daqui.
CREATE TABLE public.fin_numeros (company text, valor numeric);
INSERT INTO public.fin_numeros VALUES ('oben', 1), ('colacor', 2);
ALTER TABLE public.fin_numeros ENABLE ROW LEVEL SECURITY;
CREATE POLICY fin_numeros_user ON public.fin_numeros FOR SELECT USING (public.fin_user_can_access(company));
GRANT SELECT ON public.fin_numeros TO authenticated;
-- ACL medido em produção (psql-ro 2026-12-31).
GRANT ALL ON public.fin_permissoes TO anon, authenticated, service_role;
GRANT SELECT, INSERT ON public.fin_permissoes TO $P1, $P2;

CREATE SCHEMA private;
CREATE TYPE public.commercial_role AS ENUM ('farmer', 'master', 'super_admin');
CREATE TABLE public.commercial_roles (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL UNIQUE,
  commercial_role public.commercial_role NOT NULL DEFAULT 'farmer');
-- Corpo igual ao de produção (psql-ro 2026-12-31).
CREATE FUNCTION private.is_super_admin(_user_id uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
  AS \$f\$ SELECT EXISTS (SELECT 1 FROM public.commercial_roles WHERE user_id = _user_id AND commercial_role = 'super_admin') \$f\$;
ALTER TABLE public.commercial_roles ENABLE ROW LEVEL SECURITY;
GRANT ALL ON public.commercial_roles TO anon, authenticated, service_role;
GRANT SELECT, INSERT ON public.commercial_roles TO $P1, $P2;

CREATE TABLE public.profiles (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL UNIQUE, name text, document text, is_employee boolean);
\i $TMP/auto.sql
CREATE TRIGGER on_profile_created_assign_role AFTER INSERT ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.auto_assign_user_role();
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
GRANT ALL ON public.profiles TO anon, authenticated, service_role;
REVOKE SELECT ON public.profiles FROM anon, authenticated;
GRANT SELECT (id, user_id, name) ON public.profiles TO anon, authenticated;
GRANT SELECT ON public.profiles TO $P1, $P2;   -- o INSERT já saiu de produção; o A4 e o B9b o devolvem
-- A única view gravável que cita uma das quatro em produção: grava em sales_orders e só LÊ profiles no filtro.
CREATE TABLE public.sales_orders (id uuid, customer_user_id uuid);
CREATE VIEW public.v_pedido_snapshot_proprio WITH (security_barrier = true) AS SELECT id, customer_user_id FROM public.sales_orders so
  WHERE NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = so.customer_user_id AND p.is_employee IS TRUE);

\i $TMP/audit.sql
\i $TMP/ban.sql
ALTER TABLE public.funcionario_desligamentos ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.funcionario_desligamentos TO authenticated;
GRANT SELECT, INSERT ON public.funcionario_desligamentos TO $P1, $P2;
REVOKE ALL ON FUNCTION public.registrar_ban_desligamento(uuid,boolean,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.registrar_ban_desligamento(uuid,boolean,text) TO service_role, $P2;
INSERT INTO public.funcionario_desligamentos (id, user_id, desligado_por, motivo) VALUES ('$D', '$E', '$E', 'real');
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
T=public.fin_permissoes
golpe() { echo "INSERT INTO $T (user_id, perfil, pode_ver_todas_empresas) VALUES ('$U', 'cfo', true)"; }
ve()    { como authenticated -c "SET request.jwt.claim.sub = '$1'" -c "SELECT count(*) FROM public.fin_numeros"; }

CR=public.commercial_roles; PF=public.profiles; FD=public.funcionario_desligamentos
BAN="public.registrar_ban_desligamento(uuid,boolean,text)"
g_super() { echo "INSERT INTO $CR (user_id, commercial_role) VALUES ('$U', 'super_admin')"; }
g_perfil() { echo "INSERT INTO $PF (user_id, is_employee) VALUES ('$X', true)"; }
g_audit() { echo "INSERT INTO $FD (user_id, desligado_por, motivo, criado_em) VALUES ('$V', '$E', 'forjado', now())"; }
g_ban()   { echo "SELECT public.registrar_ban_desligamento('$D', true, NULL)"; }
super() { P -c "SELECT private.is_super_admin('$U')"; }
ban()   { P -c "SELECT ban_status FROM $FD WHERE id='$D'"; }

echo "═══ ANTES da migration: o acesso é real (servidor em $LOC) ═══"
for p in "$P1" "$P2"; do
  novo
  eq "A1 o usuário comum não vê o financeiro; $p insere a linha; passa a ver tudo" "$(ve "$U") $(tenta "$p" "$(golpe)") $(ve "$U")" "0 OK 2"
done
novo
eq "A2 o próprio usuário não consegue se dar a permissão (RLS)" "$(tenta authenticated "SET request.jwt.claim.sub='$U'; $(golpe)") $(ve "$U")" "42501 0"

for p in "$P1" "$P2"; do
  novo
  eq "A3 $p cria um super_admin comercial" "$(super) $(tenta "$p" "$(g_super)") $(super)" "f OK t"
  eq "A4 $p forja um desligamento na auditoria" "$(tenta "$p" "$(g_audit)") $(P -c "SELECT count(*) FROM $FD")" "OK 2"
  P -c "GRANT INSERT ON $PF TO $p"
  eq "A5 com o INSERT de volta em profiles, $p cria um funcionário, que vê o financeiro" "$(ve "$X") $(tenta "$p" "$(g_perfil)") $(ve "$X")" "0 OK 2"
done
eq "A6 $P2 muda o resultado do bloqueio de login na auditoria" "$(ban) $(tenta "$P2" "$(g_ban)") $(ban)" "pendente OK aplicado"

echo "═══ DEPOIS da migration ═══"
novo
P -c "INSERT INTO $T (user_id, perfil) VALUES ('$V', 'analista')"
eq "B0 aplica" "$(aplica "$MIG")" "OK"
eq "B1 reaplica (idempotente)" "$(aplica "$MIG")" "OK"
for p in "$P1" "$P2"; do
  eq "B2 $p não insere, com o MESMO comando do A1" "$(tenta "$p" "$(golpe)") $(ve "$U")" "42501 0"
  eq "B3 $p não troca nem apaga permissão" "$(tenta "$p" "UPDATE $T SET perfil='cfo'") $(tenta "$p" "DELETE FROM $T")" "42501 42501"
  eq "B4 $p ainda lê a tabela" "$(como "$p" -c "SELECT count(*) FROM $T")" "1"
done
for p in "$P1" "$P2"; do
  eq "B4b $p: os mesmos comandos do A3 ao A6 são negados" "$(tenta "$p" "$(g_super)") $(tenta "$p" "$(g_perfil)") $(tenta "$p" "$(g_audit)") $(tenta "$p" "$(g_ban)")" "42501 42501 42501 42501"
done
eq "B4c nada mudou" "$(super) $(ve "$X") $(P -c "SELECT count(*) FROM $FD") $(ban)" "f 0 1 pendente"
eq "B4d app: service_role ainda grava nas outras, o gatilho dispara e a edge registra o bloqueio" "$(tenta service_role "$(g_super)") $(super) $(tenta service_role "$(g_perfil)") $(ve "$X") $(tenta service_role "$(g_ban)") $(ban)" "OK t OK 2 OK aplicado"
eq "B5 app: quem já tinha permissão continua vendo; funcionário também" "$(ve "$V") $(ve "$E")" "2 2"
eq "B6 app: a service_role ainda concede, e vale" "$(tenta service_role "$(golpe)") $(ve "$U")" "OK 2"
novo
P -c "SET search_path = pg_catalog, public, pg_temp" -c "DO \$x\$ BEGIN EXECUTE pg_read_file('$MIG'); END \$x\$" >/dev/null
eq "B7 aplica dentro de um EXECUTE, como o executor real" "$(tenta "$P1" "$(golpe)") $(tenta "$P2" "$(golpe)")" "42501 42501"
novo; P -c "REVOKE INSERT ON $T FROM $P1, $P2" -c "GRANT INSERT (user_id, perfil, pode_ver_todas_empresas) ON $T TO $P1, $P2"
eq "B8 grant por COLUNA: dava o golpe" "$(tenta "$P1" "$(golpe)")" "OK"
P -c "DELETE FROM $T"
eq "B9 grant por COLUNA: a migration também fecha" "$(aplica "$MIG") $(tenta "$P1" "$(golpe)") $(tenta "$P2" "$(golpe)")" "OK 42501 42501"

novo; P -c "GRANT INSERT ON $PF TO $P1, $P2" -c "GRANT EXECUTE ON FUNCTION $BAN TO $P1"
eq "B9b profiles reaberta e função aberta ao $P1: a migration fecha" "$(aplica "$MIG") $(tenta "$P1" "$(g_perfil)") $(tenta "$P2" "$(g_perfil)") $(tenta "$P1" "$(g_ban)")" "OK 42501 42501 42501"

echo "═══ A PRE e a PÓS recusam estado ruim ═══"
recusa() { novo; P -c "$3"; eq "$1" "$(aplica "$MIG")" "$2"; }
SD="LANGUAGE sql SECURITY DEFINER"
INS="INSERT INTO public.fin_permissoes (user_id, perfil) VALUES (gen_random_uuid(), ''cfo'')"
recusa "C1 INSERT por PUBLIC" "POS FALHOU [escreve]" "GRANT INSERT ON $T TO PUBLIC"
# Pela ACL DIRETA, não pelo golpe: com o INSERT de PUBLIC do C1, o golpe passaria mesmo se o REVOKE tivesse ficado.
direto() { P -c "SELECT count(*) FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid='$T'::regclass AND a.grantee='$P1'::regrole AND a.privilege_type='INSERT'"; }
eq "C2 abortou de verdade: o REVOKE voltou atrás" "$(direto)" "1"
recusa "C3 UPDATE por coluna" "POS FALHOU [escreve]" "GRANT UPDATE (user_id) ON $T TO $P2"
recusa "C4 função em MAIÚSCULAS, com espaço no nome e em outro schema" "POS FALHOU [atalho]" "CREATE SCHEMA outro; CREATE FUNCTION outro.f() RETURNS void $SD AS 'DELETE FROM PUBLIC . FIN_PERMISSOES'"
recusa "C5 função com corpo SQL padrão (prosqlbody)" "POS FALHOU [atalho]" "CREATE FUNCTION public.f() RETURNS void $SD BEGIN ATOMIC DELETE FROM public.fin_permissoes; END"
TRG="CREATE FUNCTION public.g() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS 'BEGIN $INS; RETURN NEW; END'; REVOKE ALL ON FUNCTION public.g() FROM PUBLIC; CREATE TABLE public.isca (a int); GRANT INSERT ON public.isca TO $P1; CREATE TRIGGER g AFTER INSERT ON public.isca FOR EACH ROW EXECUTE FUNCTION public.g()"
recusa "C6 trigger de outra tabela que grava aqui, sem EXECUTE" "POS FALHOU [atalho]" "$TRG"
VIEW="CREATE VIEW public.v AS SELECT * FROM public.fin_permissoes; GRANT INSERT ON public.v TO $P1"
recusa "C7 view gravável" "POS FALHOU [view]" "$VIEW"
recusa "C8 regra de outra tabela que grava aqui" "POS FALHOU [view]" "CREATE TABLE public.isca (a int); CREATE RULE r AS ON INSERT TO public.isca DO ALSO INSERT INTO public.fin_permissoes (user_id, perfil) VALUES (gen_random_uuid(), 'cfo')"
recusa "C9 service_role sem INSERT" "POS FALHOU [app]" "REVOKE INSERT ON $T FROM service_role"
recusa "C10 tabela sem RLS" "POS FALHOU [rls]" "ALTER TABLE $T DISABLE ROW LEVEL SECURITY"
POL="CREATE POLICY aberta ON $T FOR INSERT TO authenticated WITH CHECK (true)"
recusa "C10b política que deixa qualquer um inserir" "POS FALHOU [politica]" "$POL"
PAI="CREATE TABLE public.pai (LIKE $T) PARTITION BY LIST (perfil); ALTER TABLE public.pai ATTACH PARTITION $T DEFAULT; GRANT INSERT ON public.pai TO $P1"
recusa "C10c a tabela virou partição de outra, gravável" "POS FALHOU [particao]" "$PAI"
recusa "C11 papel sem leitura" "POS FALHOU [leitura]" "REVOKE SELECT ON $T FROM $P1"
recusa "C12 sem a tabela" "PRE FALHOU [tabela]" "DROP TABLE $T CASCADE"
novo; P -c "CREATE FUNCTION public.leitora() RETURNS bigint $SD AS 'SELECT count(*) FROM public.fin_permissoes'" \
        -c "CREATE FUNCTION public.fechada() RETURNS void $SD AS 'DELETE FROM public.fin_permissoes'" -c "REVOKE ALL ON FUNCTION public.fechada() FROM PUBLIC" \
        -c "CREATE VIEW public.resumo AS SELECT count(*) FROM public.fin_permissoes"
eq "C13 leitora, escritora que o papel não executa e view só de leitura não são acusadas" "$(aplica "$MIG")" "OK"
# As mesmas recusas, nas outras três tabelas (a PÓS é um laço: cada uma prova que está DENTRO dele).
for t in "$CR" "$PF" "$FD"; do
  recusa "C18 $t: INSERT por PUBLIC" "POS FALHOU [escreve]" "GRANT INSERT ON $t TO PUBLIC"
  recusa "C19 $t: função do dono que grava" "POS FALHOU [atalho]" "CREATE FUNCTION public.f() RETURNS void $SD AS 'DELETE FROM $t'"
  recusa "C20 $t: view gravável" "POS FALHOU [view]" "CREATE VIEW public.v AS SELECT * FROM $t"
  recusa "C21 $t: sem RLS" "POS FALHOU [rls]" "ALTER TABLE $t DISABLE ROW LEVEL SECURITY"
  recusa "C22 $t: papel sem leitura" "POS FALHOU [leitura]" "REVOKE SELECT ON $t FROM $P2"
  recusa "C23 sem $t" "PRE FALHOU [tabela]" "DROP TABLE $t CASCADE"
done
recusa "C24 auditoria: nem a service_role insere direto" "POS FALHOU [alheio]" "GRANT INSERT ON $FD TO service_role"
recusa "C25 profiles: service_role sem INSERT" "POS FALHOU [app]" "REVOKE INSERT ON $PF FROM service_role"
recusa "C26 profiles: authenticated sem as colunas" "POS FALHOU [app]" "REVOKE SELECT (id, user_id, name) ON $PF FROM authenticated"
recusa "C27 função aberta a PUBLIC" "POS FALHOU [executa]" "GRANT EXECUTE ON FUNCTION $BAN TO PUBLIC"
recusa "C28 função aberta a authenticated" "POS FALHOU [estranho]" "GRANT EXECUTE ON FUNCTION $BAN TO authenticated"
recusa "C29 função fechada para a edge" "POS FALHOU [edge]" "REVOKE EXECUTE ON FUNCTION $BAN FROM service_role"
recusa "C30 sem a função" "PRE FALHOU [funcao]" "DROP FUNCTION $BAN"
recusa "C31 view de mesmo nome da exceção, mas sobre outra tabela das quatro" "POS FALHOU [view]" "DROP VIEW public.v_pedido_snapshot_proprio; CREATE VIEW public.v_pedido_snapshot_proprio AS SELECT * FROM $CR"
VP="DROP VIEW public.v_pedido_snapshot_proprio; CREATE VIEW public.v_pedido_snapshot_proprio AS SELECT * FROM $PF; GRANT INSERT ON public.v_pedido_snapshot_proprio TO $P1"
recusa "C32 a view da exceção passou a gravar em profiles" "POS FALHOU [view]" "$VP"
recusa "C33 a view da exceção ganhou uma regra que grava em profiles" "POS FALHOU [view]" "CREATE RULE r AS ON INSERT TO public.v_pedido_snapshot_proprio DO INSTEAD INSERT INTO $PF (user_id, is_employee) VALUES (NEW.customer_user_id, true)"
# Papel é do cluster: cria/renomeia e desfaz.
novo; P -c "CREATE ROLE sandbox_exec_novo LOGIN" -c "GRANT SELECT, INSERT ON $T TO sandbox_exec_novo"
eq "C14 papel sandbox_exec* fora da lista" "$(aplica "$MIG")" "POS FALHOU [escreve]"
P -c "DROP OWNED BY sandbox_exec_novo" -c "DROP ROLE sandbox_exec_novo"
novo; P -c "CREATE ROLE outro_nome LOGIN BYPASSRLS" -c "GRANT INSERT (user_id, perfil, pode_ver_todas_empresas) ON $T TO outro_nome"
eq "C15 papel de outro nome com INSERT por coluna" "$(aplica "$MIG")" "POS FALHOU [alheio]"
P -c "DROP OWNED BY outro_nome" -c "DROP ROLE outro_nome"
novo; P -c "GRANT service_role TO $P1 WITH INHERIT FALSE, SET TRUE"
eq "C16 membro sem herança (alcança por SET ROLE)" "$(aplica "$MIG")" "POS FALHOU [membro]"
P -c "REVOKE service_role FROM $P1"
for p in "$P1" "$P2"; do
  novo; P -c "ALTER ROLE $p RENAME TO x9"
  eq "C17 $p renomeado: aborta em vez de pular" "$(aplica "$MIG")" "PRE FALHOU [papel]"
  P -c "ALTER ROLE x9 RENAME TO $p"
done

echo "═══ FALSIFICAÇÃO (uma camada por vez) ═══"
SAB="$TMP/sabotada.sql"
sabota() { # <rótulo> <perl -0> — a âncora tem de existir
  perl -0pe "$2" "$MIG" > "$SAB"
  if cmp -s "$MIG" "$SAB"; then bad "$1: a sabotagem não mudou o arquivo (âncora sumiu)"; return 1; fi; }
cega() { printf '%s' "s/IF v_sobra IS NOT NULL THEN\n(\s+)RAISE EXCEPTION 'POS FALHOU \[$1\]/IF false THEN\n\$1RAISE EXCEPTION 'POS FALHOU [$1]/;"; }
# shellcheck disable=SC2016  # $pos$ é o delimitador do SQL, não variável
SEM_POS='s/DO \$pos\$.*\$pos\$;//s;'
SO="s/FOREACH v_papel IN ARRAY c_papeis LOOP\n    FOREACH v_tab/FOREACH v_papel IN ARRAY c_papeis"
novo; aplica "$MIG" >/dev/null; eq "FC2 a medida do C2 enxerga o REVOKE que fica" "$(direto)" "0"
novo; eq "FC0 controle antes" "$(aplica "$MIG") $(tenta "$P1" "$(golpe)") $(tenta "$P2" "$(golpe)")" "OK 42501 42501"
if sabota F1 "${SO}[1:1] LOOP\n    FOREACH v_tab/;"; then novo; eq "F1 esquece o $P2 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F2 "${SO}[2:2] LOOP\n    FOREACH v_tab/;"; then novo; eq "F2 esquece o $P1 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
if sabota F3 "$SEM_POS ${SO}[1:1] LOOP\n    FOREACH v_tab/;"; then novo; eq "F3 esquece o $P2 e sem PÓS → aplica e o golpe volta" "$(aplica "$SAB") $(tenta "$P2" "$(golpe)") $(ve "$U")" "OK OK 2"; fi
if sabota F4 "s/(TABLE %s FROM %I)'/\$1, anon'/"; then novo; eq "F4 corta o anon → aborta" "$(aplica "$SAB")" "POS FALHOU [acl]"; fi
if sabota F5 "s/(TABLE %s FROM %I)'/\$1, service_role'/; s/v_depois IS DISTINCT FROM v_antes/false/"; then novo; eq "F5 corta a service_role, sem o antes × depois → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [app]"; fi
if sabota F6 "s/IF has_any_column_privilege\(v_papel, v_tab, 'INSERT'\).*?THEN/IF false THEN/s; $(cega alheio)"; then
  novo; P -c "GRANT INSERT ON $T TO PUBLIC"; eq "F6 sem [escreve] e sem [alheio] (cobrem-se) → aprova o C1 e o golpe volta" "$(aplica "$SAB") $(tenta "$P1" "$(golpe)")" "OK OK"; fi
if sabota F7 "$(cega atalho)"; then
  novo; P -c "$TRG"; eq "F7 sem [atalho] → aprova o C6, e o papel concede pela isca" "$(aplica "$SAB") $(tenta "$P1" "INSERT INTO public.isca VALUES (1)") $(P -c "SELECT count(*) FROM $T")" "OK OK 1"; fi
if sabota F8 "s/p\.prorettype = 'trigger'::regtype OR //"; then novo; P -c "$TRG"; eq "F8 busca sem as de trigger → aprova o C6" "$(aplica "$SAB")" "OK"; fi
if sabota F9 "s/ ~\*\n/ ~\n/"; then
  novo; P -c "CREATE FUNCTION public.f() RETURNS void $SD AS 'DELETE FROM PUBLIC.FIN_PERMISSOES'"; eq "F9 busca sensível a caixa → aprova o furo do C4" "$(aplica "$SAB")" "OK"; fi
if sabota F10 "$(cega view)"; then
  novo; P -c "$VIEW"; eq "F10 sem [view] → aprova o C7, e o golpe passa pela view" "$(aplica "$SAB") $(tenta "$P1" "INSERT INTO public.v (user_id, perfil, pode_ver_todas_empresas) VALUES ('$U','cfo',true)") $(ve "$U")" "OK OK 2"; fi
if sabota F11 "$(cega membro)"; then
  novo; P -c "GRANT service_role TO $P1 WITH INHERIT FALSE, SET TRUE"
  eq "F11 sem [membro] → aprova o C16, e o golpe passa por SET ROLE" "$(aplica "$SAB") $(tenta "$P1" "SET ROLE service_role; $(golpe)")" "OK OK"
  P -c "REVOKE service_role FROM $P1"; fi
if sabota F12 "$(cega alheio)"; then
  novo; P -c "CREATE ROLE outro_nome LOGIN BYPASSRLS" -c "GRANT INSERT (user_id, perfil, pode_ver_todas_empresas) ON $T TO outro_nome"
  eq "F12 sem [alheio] → aprova o C15 e o golpe volta" "$(aplica "$SAB") $(tenta outro_nome "$(golpe)")" "OK OK"
  P -c "DROP OWNED BY outro_nome" -c "DROP ROLE outro_nome"; fi
if sabota F13 "s/IF \(SELECT relrowsecurity.*?\) IS NOT TRUE THEN/IF false THEN/s"; then
  novo; P -c "ALTER TABLE $T DISABLE ROW LEVEL SECURITY"; eq "F13 sem [rls] → aprova o C10, e o próprio usuário se dá a permissão" "$(aplica "$SAB") $(tenta authenticated "SET request.jwt.claim.sub='$U'; $(golpe)")" "OK OK"; fi
if sabota F14 "s/REVOKE INSERT ON/REVOKE ALL ON/; "; then novo; eq "F14 tira também a leitura → aborta" "$(aplica "$SAB")" "POS FALHOU [leitura]"; fi
if sabota F15 "$(cega politica)"; then
  novo; P -c "$POL"; eq "F15 sem [politica] → aprova o C10b, e o próprio usuário se dá a permissão" "$(aplica "$SAB") $(tenta authenticated "SET request.jwt.claim.sub='$U'; $(golpe)") $(ve "$U")" "OK OK 2"; fi
if sabota F16 "s/IF EXISTS \(SELECT 1 FROM pg_catalog.pg_inherits/IF false AND EXISTS (SELECT 1 FROM pg_catalog.pg_inherits/"; then
  novo; P -c "$PAI"; eq "F16 sem [particao] → aprova o C10c, e o golpe passa pela mãe" "$(aplica "$SAB") $(tenta "$P1" "INSERT INTO public.pai (id, user_id, perfil, empresas, pode_ver_todas_empresas) VALUES (gen_random_uuid(), '$U', 'cfo', '{}', true)") $(ve "$U")" "OK OK 2"; fi
if sabota F17 "s/ OR has_any_column_privilege\(v_papel, v_tab, 'UPDATE'\)//"; then
  novo; P -c "GRANT UPDATE (user_id) ON $T TO $P2" -c "INSERT INTO $T (user_id, perfil) VALUES ('$V','cfo')"
  eq "F17 [escreve] sem o UPDATE → aprova o C3, e o papel passa a permissão de um para outro" "$(aplica "$SAB") $(tenta "$P2" "UPDATE $T SET user_id='$U'") $(ve "$U")" "OK OK 2"; fi
esquece() { # <tabela> <golpe> — fora da lista do REVOKE, a PÓS aborta; sem PÓS, o golpe volta
  local a="s/(c_tabelas constant text\\[\\] := ARRAY\\[[^;]*?),\\s*'$1'/\$1/;" abre="GRANT INSERT ON $1 TO $P1"
  if sabota "F18 $1" "$a"; then novo; P -c "$abre"; eq "F18 esquece $1 → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [escreve]"; fi
  if sabota "F19 $1" "$a $SEM_POS"; then novo; P -c "$abre"; eq "F19 esquece $1 e sem PÓS → o golpe volta" "$(aplica "$SAB") $(tenta "$P1" "$2")" "OK OK"; fi; }
esquece "$CR" "$(g_super)"; esquece "$PF" "$(g_perfil)"; esquece "$FD" "$(g_audit)"
SO_FN="s/    EXECUTE format\('REVOKE EXECUTE[^\n]*\n//;"
if sabota F20 "$SO_FN"; then novo; eq "F20 esquece a função → a PÓS aborta" "$(aplica "$SAB")" "POS FALHOU [executa]"; fi
if sabota F21 "$SO_FN s/IF has_function_privilege\(v_papel, c_funcao, 'EXECUTE'\) IS NOT FALSE/IF false/; $(cega atalho) $(cega estranho)"; then
  novo; eq "F21 idem, sem [executa], [atalho] e [estranho] (cobrem-se) → o golpe volta" "$(aplica "$SAB") $(tenta "$P2" "$(g_ban)") $(ban)" "OK OK aplicado"; fi
if sabota F22 "$(cega estranho)"; then
  novo; P -c "GRANT EXECUTE ON FUNCTION $BAN TO authenticated"; eq "F22 sem [estranho] → aprova o C28, e um usuário comum muda a auditoria" "$(aplica "$SAB") $(tenta authenticated "$(g_ban)") $(ban)" "OK OK aplicado"; fi
if sabota F23 "s/AND NOT \(v_tab = 'public.profiles'.*?WHERE.{2}'\)//s"; then novo; eq "F23 sem a exceção da view de pedidos → aborta à toa no estado de produção" "$(aplica "$SAB")" "POS FALHOU [view]"; fi
if sabota F25 "s/\n\s+AND pg_get_viewdef.*?WHERE.{2}'\)/)/s"; then
  novo; P -c "$VP"; eq "F25 exceção só pelo nome → aprova o C32, e o papel cria funcionário pela view" "$(aplica "$SAB") $(tenta "$P1" "INSERT INTO public.v_pedido_snapshot_proprio (user_id, is_employee) VALUES ('$X', true)") $(ve "$X")" "OK OK 2"; fi
if sabota F26 "s/ AND w\.rulename = '_RETURN'//"; then
  novo; P -c "CREATE RULE r AS ON INSERT TO public.v_pedido_snapshot_proprio DO INSTEAD INSERT INTO $PF (user_id, is_employee) VALUES (NEW.customer_user_id, true)" -c "GRANT INSERT ON public.v_pedido_snapshot_proprio TO $P1"
  eq "F26 exceção sem olhar a regra → aprova o C33, e o papel cria funcionário por ela" "$(aplica "$SAB") $(tenta "$P1" "INSERT INTO public.v_pedido_snapshot_proprio (customer_user_id) VALUES ('$X')") $(ve "$X")" "OK OK 2"; fi
if sabota F24 "s/IF has_function_privilege\('service_role'/IF false AND has_function_privilege('service_role'/"; then
  novo; P -c "REVOKE EXECUTE ON FUNCTION $BAN FROM service_role"; eq "F24 sem [edge] → aprova a edge quebrada do C29" "$(aplica "$SAB") $(tenta service_role "$(g_ban)")" "OK 42501"; fi
novo; eq "FC1 controle depois" "$(aplica "$MIG") $(tenta "$P1" "$(golpe)") $(tenta "$P2" "$(golpe)")" "OK 42501 42501"

echo "──────────────────────────────"
echo "RESULTADO ($LOC): $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
