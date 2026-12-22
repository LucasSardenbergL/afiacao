#!/usr/bin/env bash
# Prova PG17 de db/2026-12-22-default-acl-sem-escrita-sandbox.sql, com LOGIN REAL de sandbox_exec*.
# ANTES: tabela, view e função novas nascem abertas para eles. DEPOIS: 42501, com a leitura deles, o app, o claude_ro e
# os objetos que já existiam preservados. O limite (EXECUTE via PUBLIC) também é provado: G1.
#   bash db/test-default-acl-sem-escrita-sandbox.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-22-default-acl-sem-escrita-sandbox.sql"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
[ -f "$MIG" ] || { echo "INFRA: ausente $MIG"; exit 3; }
export PGVER=17
PORT="${PGPORT_TEST:-6641}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
WORK="$(mktemp -d /tmp/pgtest-default-acl.XXXXXX)"
DATA="$WORK/data"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$RAIZ/db/lib/pg-harness.sh"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C --lc-messages="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$WORK/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres molde

BANCO=molde
como() { local u="$1"; shift; "$PGBIN/psql" -X -q -tA -p "$PORT" -h /tmp -U "$u" -d "$BANCO" -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate "$@"; }
P() { PGOPTIONS="-c client_min_messages=warning" como postgres "$@"; }
PASS=0; FAIL=0; FALHAS=""
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok   $1"; else FAIL=$((FAIL+1)); FALHAS="$FALHAS ${1%% *}"; echo "  FAIL $1 — esperado [$3], veio [$2]"; fi; }

P1=sandbox_exec; P2=sandbox_exec_fzvklzpomgnyikkfkzai
# Default ACL da prod (psql-ro 2026-12-22), nas quatro schemas em que o postgres concede a sandbox_exec*, mais `private`.
P <<SQL
CREATE ROLE anon LOGIN; CREATE ROLE authenticated LOGIN; CREATE ROLE service_role LOGIN BYPASSRLS;
CREATE ROLE claude_ro LOGIN BYPASSRLS; CREATE ROLE $P1 LOGIN BYPASSRLS; CREATE ROLE $P2 LOGIN BYPASSRLS;
CREATE SCHEMA auth; CREATE SCHEMA storage; CREATE SCHEMA extensions; CREATE SCHEMA private;
GRANT USAGE ON SCHEMA public, extensions TO anon, authenticated, service_role, claude_ro, $P1, $P2;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, storage GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, storage GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, storage GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, private GRANT SELECT ON TABLES TO claude_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, auth, storage, extensions GRANT SELECT, INSERT ON TABLES TO $P1, $P2;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, auth, storage, extensions GRANT SELECT, USAGE ON SEQUENCES TO $P1, $P2;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, auth, storage, extensions GRANT EXECUTE ON FUNCTIONS TO $P2;
SQL
# Cria um jogo de objetos em public, como uma migration nova criaria.
#   f_fechada: o ritual de database.md §4 sem citar sandbox_exec* · f_app: só tira o PUBLIC · f_crua: nenhum REVOKE.
objetos() { # <sufixo>
  P <<SQL
CREATE TABLE public.t_$1 (id int); CREATE VIEW public.v_$1 AS SELECT id FROM public.t_$1; CREATE SEQUENCE public.s_$1;
CREATE FUNCTION public.f_fechada_$1() RETURNS void LANGUAGE sql SECURITY DEFINER AS 'INSERT INTO public.t_$1 VALUES (9)';
REVOKE EXECUTE ON FUNCTION public.f_fechada_$1() FROM PUBLIC, anon, authenticated;
CREATE FUNCTION public.f_app_$1() RETURNS int LANGUAGE sql AS 'SELECT 1';
REVOKE EXECUTE ON FUNCTION public.f_app_$1() FROM PUBLIC;
CREATE FUNCTION public.f_crua_$1() RETURNS int LANGUAGE sql AS 'SELECT 1';
SQL
}
objetos velho

N=0
novo() { N=$((N+1)); BANCO="t$N"; "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T molde "$BANCO"; }
tenta() { # <papel> <sql> → OK ou a SQLSTATE
  local s
  if s="$(como "$1" -c "$2" 2>&1)"; then echo OK; else printf '%s' "$s" | grep -oE '[0-9A-Z]{5}$' | head -1 || echo "?$s"; fi; }
aplica() { # <arquivo> → OK | a marca [x] | ERRO
  if P -1 -f "$1" > "$WORK/mig.log" 2>&1; then echo OK; return; fi
  # VERBOSITY=sqlstate esconde a mensagem: a marca sai de uma 2ª rodada, também desfeita.
  "$PGBIN/psql" -X -q -1 -p "$PORT" -h /tmp -U postgres -d "$BANCO" -v ON_ERROR_STOP=1 -f "$1" > "$WORK/mig.log" 2>&1 || true
  grep -oE '(PRE|POS) FALHOU \[[a-z]+\]' "$WORK/mig.log" | head -1 || echo "ERRO $(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-200)"; }
# Retrato independente da migration: o texto do default ACL de cada par (schema, tipo), sem os itens de sandbox_exec* em
# public. Os de fora de public entram inteiros.
retrato() { P -c "SELECT string_agg(l, ' ' ORDER BY l) FROM (SELECT coalesce(n.nspname, '-') || '/' || d.defaclobjtype::text || '/' || i::text AS l FROM pg_default_acl d LEFT JOIN pg_namespace n ON n.oid = d.defaclnamespace, unnest(d.defaclacl) i WHERE n.nspname IS DISTINCT FROM 'public' OR i::text !~ '^sandbox_exec') x"; }
de_sandbox() { P -c "SELECT string_agg(d.defaclobjtype::text || ':' || i::text, ' ' ORDER BY d.defaclobjtype, i::text COLLATE \"C\") FROM pg_default_acl d, unnest(d.defaclacl) i WHERE d.defaclnamespace = 'public'::regnamespace AND i::text ~ '^sandbox_exec'"; }

antes() { # linha de base: o que nasce hoje
  local p
  echo "═══ ANTES da migration (mensagens em $LOC) ═══"
  novo; objetos novo
  for p in $P1 $P2; do
    eq "A1 $p grava em tabela nova" "$(tenta "$p" "INSERT INTO t_novo VALUES (1)")" OK
    eq "A2 $p grava por view nova" "$(tenta "$p" "INSERT INTO v_novo VALUES (1)")" OK
  done
  eq "A3 $P2 executa funcao nova fechada pelo ritual, e ela grava" "$(tenta "$P2" "SELECT f_fechada_novo()") $(P -c "SELECT count(*) FROM t_novo WHERE id = 9")" "OK 1"
  eq "A4 $P1 ja nao executa a mesma funcao" "$(tenta "$P1" "SELECT f_fechada_novo()")" 42501
  eq "A5 default ACL de sandbox como na prod" "$(de_sandbox)" "S:$P1=rU/postgres S:$P2=rU/postgres f:$P2=X/postgres r:$P1=ar/postgres r:$P2=ar/postgres"
}
depois() { # <migration> <rótulo>
  local p r0
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ $2 ═══"
  novo; r0="$(retrato)"
  eq "B0 aplica" "$(aplica "$1")" OK
  eq "B1 reaplica (idempotente)" "$(aplica "$1")" OK
  objetos novo
  P -c "DROP FUNCTION f_fechada_velho()" -c "CREATE FUNCTION f_fechada_velho() RETURNS int LANGUAGE sql AS 'SELECT 1'" -c "REVOKE EXECUTE ON FUNCTION f_fechada_velho() FROM PUBLIC, anon, authenticated"
  for p in $P1 $P2; do
    eq "C1 $p tabela nova" "$(tenta "$p" "INSERT INTO t_novo VALUES (1)")" 42501
    eq "C2 $p view nova" "$(tenta "$p" "INSERT INTO v_novo VALUES (1)")" 42501
    eq "C3 $p funcao nova" "$(tenta "$p" "SELECT f_fechada_novo()")" 42501
    eq "C4 $p funcao recriada por DROP+CREATE" "$(tenta "$p" "SELECT f_fechada_velho()")" 42501
    eq "L1 $p ainda le tabela e view novas" "$(tenta "$p" "SELECT count(*) FROM t_novo, v_novo")" OK
    eq "L2 $p sequencia nova como antes" "$(tenta "$p" "SELECT nextval('s_novo')")" OK
    # Só o default mudou: o que já existia segue como estava, aberto.
    eq "E1 $p tabela que ja existia nao muda" "$(tenta "$p" "INSERT INTO t_velho VALUES (1)")" OK
    # LIMITE: sem REVOKE FROM PUBLIC na migration da função, ela nasce executável por todos.
    eq "G1 $p funcao nova sem REVOKE FROM PUBLIC segue executavel" "$(tenta "$p" "SELECT f_crua_novo()")" OK
  done
  eq "E2 $P2 funcao que ja existia nao muda" "$(tenta "$P2" "SELECT f_app_velho()")" OK
  for p in anon authenticated service_role; do
    eq "D1 $p grava em tabela nova" "$(tenta "$p" "INSERT INTO t_novo VALUES (1)")" OK
    eq "D2 $p executa funcao nova" "$(tenta "$p" "SELECT f_app_novo()")" OK
  done
  eq "D3 claude_ro le e nao grava" "$(tenta claude_ro "SELECT count(*) FROM t_novo") $(tenta claude_ro "INSERT INTO t_novo VALUES (1)")" "OK 42501"
  eq "D4 os outros defaults sao os mesmos" "$(retrato)" "$r0"
  eq "D5 sobra a sandbox so leitura e sequencia" "$(de_sandbox)" "S:$P1=rU/postgres S:$P2=rU/postgres r:$P1=r/postgres r:$P2=r/postgres"
}
recusa() { # <id> <marca esperada> <sql que suja o banco antes>
  novo; P -c "$3" >/dev/null
  eq "$1" "$(aplica "$MIG")" "$2"; }
recusas() {
  echo "═══ a migration recusa estado ruim ═══"
  recusa "R1 papel novo sandbox_exec_* com INSERT" "POS FALHOU [aberto]" "CREATE ROLE sandbox_exec_novo; ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT INSERT ON TABLES TO sandbox_exec_novo"
  P -c "DROP OWNED BY sandbox_exec_novo" -c "DROP ROLE sandbox_exec_novo"
  recusa "R2 default GLOBAL de tabela" "POS FALHOU [aberto]" "ALTER DEFAULT PRIVILEGES GRANT INSERT ON TABLES TO $P1"
  recusa "R3 default GLOBAL de funcao" "POS FALHOU [aberto]" "ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO $P1"
  recusa "R4 PUBLIC grava em tabela nova" "POS FALHOU [aberto]" "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT INSERT ON TABLES TO PUBLIC"
  recusa "R5 UPDATE alem do medido" "POS FALHOU [aberto]" "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT UPDATE ON TABLES TO $P2"
  recusa "R6 heranca de service_role" "POS FALHOU [aberto]" "GRANT service_role TO $P1"
  P -c "REVOKE service_role FROM $P1"
  recusa "R11 service_role so por SET ROLE" "POS FALHOU [aberto]" "GRANT service_role TO $P1 WITH INHERIT FALSE, SET TRUE"
  P -c "REVOKE service_role FROM $P1"
  recusa "R7 default do app diferente do medido" "PRE FALHOU [deriva]" "ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM service_role"
  recusa "R8 claude_ro sem leitura de tabela nova" "PRE FALHOU [deriva]" "ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM claude_ro"
  novo; P -c "ALTER ROLE $P2 RENAME TO x2"
  eq "R9 falta um dos papeis" "$(aplica "$MIG")" "PRE FALHOU [papel]"
  P -c "ALTER ROLE x2 RENAME TO $P2"
  # Como o executor real (aplicar_sql): o arquivo inteiro num EXECUTE, com o search_path dele.
  novo; P -c "SET search_path = pg_catalog, public, pg_temp" -c "DO \$x\$ BEGIN EXECUTE pg_read_file('$MIG'); END \$x\$" >/dev/null
  objetos novo
  eq "R10 aplica dentro de um EXECUTE" "$(tenta "$P1" "INSERT INTO t_novo VALUES (1)") $(tenta "$P2" "SELECT f_fechada_novo()") $(tenta "$P2" "SELECT count(*) FROM t_novo")" "42501 42501 OK"
}

if [ "$FALSIFICAR" = 0 ]; then
  antes; recusas; PA=$PASS; FA=$FAIL
  depois "$MIG" "DEPOIS da migration"
  echo "RESULTADO ($LOC): $((PA+PASS)) OK / $((FA+FAIL)) FAIL"
  [ $((FA+FAIL)) -eq 0 ]; exit
fi

controle() { depois "$MIG" "CONTROLE $1 (verdadeira)" > "$WORK/controle.log"; [ "$FAIL" -eq 0 ] || { cat "$WORK/controle.log"; echo "CONTROLE $1 vermelho:$FALHAS"; exit 1; }; echo "  CONTROLE $1 verde ($PASS)"; }
# shellcheck disable=SC2016  # $pos$ é o delimitador do SQL, não variável
SEM_POS='s/DO \$pos\$.*\$pos\$;//s;'
SEM_RESTO='s/IF v_depois IS DISTINCT FROM v_antes THEN/IF false THEN/;'
# <nome>:<asserts que TÊM de cair>. As pos_* deixam as PÓS intactas, que sozinhas têm de abortar o apply (2ª camada); as
# demais tiram a PÓS e quebram UMA coisa (1ª camada).
SABOTAGENS="
sem_tabela:C1,C2,D5
tabela_so_um_papel:C1,C2,D5
sem_funcao:C3,C4,D5
outro_schema:C1,C3,D4
revoga_leitura:L1,D5
revoga_sequencia:L2,D5
revoga_o_app:D1,D4
revoga_claude_ro:D3,D4
revoga_funcao_do_app:D2,D4
mexe_em_tabela_existente:E1
mexe_em_funcao_existente:E2
tira_o_public:G1,D4
pos_aberto_tabela:B0
pos_aberto_funcao:B0
pos_resto_leitura:B0
pos_resto_o_app:B0
pos_resto_claude_ro:B0
pos_resto_outro_schema:B0
"
R_TAB='REVOKE INSERT ON TABLES FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;'
script_de() { # <nome> → o script perl -0 da sabotagem
  case "$1" in
    sem_tabela) echo "$SEM_POS s/$R_TAB/REVOKE UPDATE ON TABLES FROM sandbox_exec;/";;
    tabela_so_um_papel) echo "$SEM_POS s/$R_TAB/REVOKE INSERT ON TABLES FROM sandbox_exec;/";;
    sem_funcao) echo "$SEM_POS s/REVOKE EXECUTE ON FUNCTIONS FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;/REVOKE EXECUTE ON FUNCTIONS FROM sandbox_exec;/";;
    outro_schema) printf '%s\n' "$SEM_POS $SEM_RESTO s/(\\n  ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA) public/\$1 extensions/g";;
    revoga_leitura) echo "$SEM_POS $SEM_RESTO s/REVOKE INSERT ON TABLES/REVOKE ALL ON TABLES/";;
    revoga_sequencia) echo "$SEM_POS $SEM_RESTO s/$R_TAB/$R_TAB ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;/";;
    revoga_o_app) echo "$SEM_POS $SEM_RESTO s/REVOKE INSERT ON TABLES FROM/REVOKE INSERT ON TABLES FROM anon, authenticated, service_role,/";;
    revoga_claude_ro) echo "$SEM_POS $SEM_RESTO s/$R_TAB/$R_TAB ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM claude_ro;/";;
    revoga_funcao_do_app) echo "$SEM_POS $SEM_RESTO s/REVOKE EXECUTE ON FUNCTIONS FROM/REVOKE EXECUTE ON FUNCTIONS FROM anon, authenticated, service_role,/";;
    mexe_em_tabela_existente) echo "$SEM_POS s/$R_TAB/$R_TAB REVOKE INSERT ON ALL TABLES IN SCHEMA public FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;/";;
    mexe_em_funcao_existente) echo "$SEM_POS s/$R_TAB/$R_TAB REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM sandbox_exec_fzvklzpomgnyikkfkzai;/";;
    tira_o_public) echo "$SEM_POS $SEM_RESTO s/$R_TAB/$R_TAB ALTER DEFAULT PRIVILEGES FOR ROLE postgres REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;/";;
    pos_aberto_tabela) echo "s/$R_TAB/REVOKE INSERT ON TABLES FROM sandbox_exec;/";;
    pos_aberto_funcao) echo "s/REVOKE EXECUTE ON FUNCTIONS FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;/REVOKE EXECUTE ON FUNCTIONS FROM sandbox_exec;/";;
    pos_resto_leitura) echo "s/REVOKE INSERT ON TABLES/REVOKE ALL ON TABLES/";;
    pos_resto_o_app) echo "s/REVOKE EXECUTE ON FUNCTIONS FROM/REVOKE EXECUTE ON FUNCTIONS FROM service_role,/";;
    pos_resto_claude_ro) echo "s/$R_TAB/$R_TAB ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM claude_ro;/";;
    pos_resto_outro_schema) echo "s/$R_TAB/$R_TAB ALTER DEFAULT PRIVILEGES IN SCHEMA extensions REVOKE INSERT ON TABLES FROM sandbox_exec;/";;
  esac
}
V=0; F=0
sem_dente() { echo "SEM DENTE $1"; F=$((F+1)); }
controle inicial
for sab in $SABOTAGENS; do
  nome="${sab%%:*}"; verm="${sab#*:}"; arq="$WORK/sab-$nome.sql"; log="$WORK/sab-$nome.log"
  perl -0pe "$(script_de "$nome")" "$MIG" > "$arq"
  # A PÓS retirada não conta como mudança: o que tem de mudar é a camada sabotada.
  if [ "$(perl -0pe "$SEM_POS $SEM_RESTO" "$arq")" = "$(perl -0pe "$SEM_POS $SEM_RESTO" "$MIG")" ]; then sem_dente "$nome: a sabotagem não mudou o arquivo"; continue; fi
  depois "$arq" "SABOTAGEM $nome" > "$log"
  case "$nome" in
    # O aborto tem de ser da PÓS que o nome declara, não da outra nem de um SQL quebrado.
    pos_*) marca="${nome#pos_}"; grep -qF "veio [POS FALHOU [${marca%%_*}]]" "$log" || { sem_dente "$nome: não foi a PÓS declarada que abortou"; continue; };;
    *) grep -q '^  ok   B0 ' "$log" || { sem_dente "$nome: não aplicou"; continue; };;
  esac
  faltou=""
  for a in ${verm//,/ }; do grep -q "^  FAIL $a " "$log" || faltou="$faltou $a"; done
  if [ -n "$faltou" ]; then sem_dente "$nome: ficou verde$faltou"; continue; fi
  V=$((V+1)); echo "  VERMELHA $nome — caíram:$(grep -oE '^  FAIL [A-Z][0-9]+' "$log" | sort -u | awk '{printf " "$2}')"
done
controle final
echo "SABOTAGENS: $V vermelhas / $F falhas"
[ "$F" -eq 0 ]
