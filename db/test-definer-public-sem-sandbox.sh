#!/usr/bin/env bash
# Prova PG17 de db/2026-12-31-definer-public-sem-sandbox.sql, com LOGIN REAL de sandbox_exec* e a rejeitar_sugestao REAL.
# ANTES: o papel escolhe o uid de um master e grava por uma DEFINER. DEPOIS: 42501, com o app intacto.
#   bash db/test-definer-public-sem-sandbox.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-31-definer-public-sem-sandbox.sql"
FONTE="$RAIZ/supabase/migrations/20260611140000_kb_fundacao_casamento.sql"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
for f in "$MIG" "$FONTE"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
export PGVER=17
PORT="${PGPORT_TEST:-6653}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
WORK="$(mktemp -d /tmp/pgtest-definer-sandbox.XXXXXX)"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$RAIZ/db/lib/pg-harness.sh"
cleanup() { "$PGBIN/pg_ctl" -D "$WORK/data" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
# O superuser é supabase_admin; o postgres nasce NOSUPERUSER e é o dono das funções, como na prod.
"$PGBIN/initdb" -D "$WORK/data" -U supabase_admin -E UTF8 --locale=C --lc-messages="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$WORK/data" -o "-p $PORT -k /tmp -c fsync=off" -l "$WORK/pg.log" -w start >/dev/null

BANCO=prove
como() { local u="$1"; shift; "$PGBIN/psql" -X -qtA -p "$PORT" -h /tmp -U "$u" -d "$BANCO" -v ON_ERROR_STOP=1 "$@"; }
P() { PGOPTIONS="-c client_min_messages=warning" como supabase_admin "$@"; }
PASS=0; FAIL=0; FALHAS=""
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok   $1"; else FAIL=$((FAIL+1)); FALHAS="$FALHAS ${1%% *}"; echo "  FAIL $1 — esperado [$3], veio [$2]"; fi; }

P1=sandbox_exec; P2=sandbox_exec_fzvklzpomgnyikkfkzai
MS=00000000-0000-0000-0000-0000000000a1; FU=00000000-0000-0000-0000-0000000000f1; KB=00000000-0000-0000-0000-0000000000b1

"$PGBIN/createdb" -p "$PORT" -h /tmp -U supabase_admin prove
P -f "$RAIZ/db/stubs-supabase.sql" >/dev/null
# shellcheck disable=SC2016  # $$ é o delimitador do SQL
sed -n '/^CREATE OR REPLACE FUNCTION public\.rejeitar_sugestao(/,/^\$\$;/p' "$FONTE" > "$WORK/funcao.sql"
[ "$(grep -c 'INSERT INTO public.omie_product_spec_links' "$WORK/funcao.sql")" = 1 ] || { echo "INFRA: não extraí a função real"; exit 3; }
# ACL como na prod (psql-ro 2026-12-31): o P2 tem GRANT direto em toda DEFINER, o P1 em nenhuma; PUBLIC em nenhuma.
{ cat <<SQL
GRANT USAGE ON SCHEMA auth, public TO PUBLIC;
ALTER ROLE service_role LOGIN BYPASSRLS; ALTER ROLE authenticated LOGIN; ALTER ROLE anon LOGIN; ALTER ROLE claude_rw LOGIN;
CREATE ROLE postgres LOGIN NOSUPERUSER BYPASSRLS CREATEROLE;
GRANT ALL ON SCHEMA public TO postgres; GRANT USAGE ON SCHEMA public TO claude_rw; GRANT CREATE ON DATABASE prove TO postgres;
DO \$\$ BEGIN CREATE ROLE claude_ro; EXCEPTION WHEN duplicate_object THEN NULL; END \$\$;
CREATE ROLE $P1 LOGIN BYPASSRLS; CREATE ROLE $P2 LOGIN BYPASSRLS;
SET ROLE postgres;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL, UNIQUE (user_id, role));
INSERT INTO public.user_roles VALUES ('$MS', 'master'), ('$FU', 'employee');
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  AS 'SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role)';
CREATE TABLE public.omie_product_spec_links (account text, omie_codigo_produto bigint, kb_product_spec_id uuid, status text, confirmed_by uuid,
  UNIQUE (account, omie_codigo_produto, kb_product_spec_id, status));
CREATE TABLE public.diario (por text);
SQL
  cat "$WORK/funcao.sql"
  cat <<SQL
-- Sem guarda nenhuma, só da service_role; sobrecarga com nome que exige aspas; procedure; INVOKER; view; private.
CREATE FUNCTION public.fila_grava(t text) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public AS 'INSERT INTO diario VALUES (t)';
CREATE FUNCTION public."Fila Grava"(t text, n int) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public AS 'INSERT INTO diario VALUES (t)';
CREATE PROCEDURE public.fila_proc(t text) LANGUAGE sql SECURITY DEFINER SET search_path = public AS 'INSERT INTO diario VALUES (t)';
CREATE FUNCTION public.soma_invoker(a int) RETURNS int LANGUAGE sql AS 'SELECT a + 1';
CREATE VIEW public.v_com_guarda AS SELECT account FROM public.omie_product_spec_links WHERE public.has_role(auth.uid(), 'master');
CREATE SCHEMA private;
CREATE FUNCTION private.carteira_ve() RETURNS boolean LANGUAGE sql SECURITY DEFINER AS 'SELECT true';
REVOKE EXECUTE ON ALL ROUTINES IN SCHEMA public, private FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON ALL ROUTINES IN SCHEMA public TO $P2, service_role;
GRANT EXECUTE ON FUNCTION private.carteira_ve() TO $P1, $P2;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role), public.rejeitar_sugestao(uuid, text, bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) TO anon, claude_ro, supabase_auth_admin;
GRANT EXECUTE ON FUNCTION public.fila_grava(text) TO claude_rw;
GRANT SELECT ON public.omie_product_spec_links, public.v_com_guarda, public.user_roles TO $P1, $P2;
-- O executor como o aplicar_sql da prod: DEFINER do postgres, mesmo search_path, chamado pelo claude_rw.
CREATE FUNCTION public.executor(q text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
  AS 'BEGIN EXECUTE q; END';
REVOKE EXECUTE ON FUNCTION public.executor(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.executor(text) TO claude_rw;
SQL
} > "$WORK/fixture.sql"
P -f "$WORK/fixture.sql" > "$WORK/fixture.log" 2>&1 || { echo "INFRA: fixture: $(head -c 400 "$WORK/fixture.log")"; exit 3; }
BANCO=postgres P -c "ALTER DATABASE prove RENAME TO molde"
novo() { BANCO=postgres P -c "DROP DATABASE IF EXISTS prove" -c "CREATE DATABASE prove TEMPLATE molde"; }

tenta() { # <papel> <uid> <sql> → GRAVOU ou a SQLSTATE, com login real
  local o; o="$(PGOPTIONS="-c request.jwt.claim.sub=$2" como "$1" -v VERBOSITY=sqlstate -c "$3" -c "SELECT 'GRAVOU'" 2>&1 || true)"
  case "$o" in *GRAVOU*) echo GRAVOU;; *) printf '%s' "$o" | grep -oE '[0-9A-Z]{5}$' | head -1 || echo "?$o";; esac; }
links()  { P -c "SELECT count(*) || ' ' || coalesce(max(confirmed_by::text), '-') FROM omie_product_spec_links"; }
diario() { P -c "SELECT count(*) FROM diario"; }
abertas() { P -c "SELECT count(*) FROM pg_proc WHERE prosecdef AND pronamespace = 'public'::regnamespace AND has_function_privilege('$1', oid, 'EXECUTE')"; }
X_RS="SELECT rejeitar_sugestao('$KB', 'oben', 7)"
X_FG="SELECT fila_grava('forjado')"
X_FA="SELECT \"Fila Grava\"('forjado', 1)"
X_PR="CALL fila_proc('forjado')"
aplica() { # <arquivo> → OK | a marca [x] | ERRO
  printf '%s\n' "\\set corpo \`cat $1\`" "SELECT public.executor(:'corpo');" > "$WORK/chama.sql"
  if PGOPTIONS="-c client_min_messages=warning" como claude_rw -1 -f "$WORK/chama.sql" > "$WORK/mig.log" 2>&1; then echo OK
  else grep -oE '(PRE|POS) FALHOU \[[a-z]+\]' "$WORK/mig.log" | head -1 || echo "ERRO $(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-200)"; fi; }

antes() {
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ ANTES da migration ═══"
  novo
  eq "A1 $P2 se diz master e grava" "$(tenta "$P2" "$MS" "$X_RS") $(links)" "GRAVOU 1 $MS"
  eq "A2 $P2 grava pelas tres sem guarda" "$(tenta "$P2" "$FU" "$X_FG") $(tenta "$P2" "$FU" "$X_FA") $(tenta "$P2" "$FU" "$X_PR") $(diario)" "GRAVOU GRAVOU GRAVOU 3"
  eq "A3 $P1 ja nao executa" "$(tenta "$P1" "$MS" "$X_RS") $(abertas "$P1")" "42501 0"
  eq "A4 $P2 le a view que chama has_role" "$(tenta "$P2" "$MS" "SELECT count(*) FROM v_com_guarda")" GRAVOU
  eq "A5 $P1 ja nao le a view" "$(tenta "$P1" "$MS" "SELECT * FROM v_com_guarda")" 42501
}
depois() { # <migration> <rótulo>
  local p
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ $2 ═══"
  novo
  eq "B0 aplica" "$(aplica "$1")" OK
  for p in $P1 $P2; do
    eq "C1 $p com uid de master" "$(tenta "$p" "$MS" "$X_RS") $(links)" "42501 0 -"
    eq "C2 $p na que nao tem guarda" "$(tenta "$p" "$MS" "$X_FG") $(diario)" "42501 0"
    eq "C3 $p na de nome entre aspas" "$(tenta "$p" "$MS" "$X_FA") $(diario)" "42501 0"
    eq "C4 $p na procedure" "$(tenta "$p" "$MS" "$X_PR") $(diario)" "42501 0"
    eq "L1 $p ainda le tabela" "$(tenta "$p" "$MS" "SELECT count(*) FROM omie_product_spec_links")" GRAVOU
    eq "L2 $p perde a view que chama DEFINER (efeito declarado)" "$(tenta "$p" "$MS" "SELECT * FROM v_com_guarda")" 42501
    eq "B2 $p sem DEFINER em public" "$(abertas "$p")" 0
  done
  eq "L3 $P2 ainda executa INVOKER" "$(tenta "$P2" "$MS" "SELECT soma_invoker(1)")" GRAVOU
  eq "D1 master do app grava" "$(tenta authenticated "$MS" "$X_RS") $(links)" "GRAVOU 1 $MS"
  eq "D2 funcionario do app segue barrado pela funcao" "$(tenta authenticated "$FU" "$X_RS")" P0001
  eq "D3 service_role grava pela funcao" "$(tenta service_role "$FU" "$X_FG")" GRAVOU
  eq "D6 service_role grava pela procedure" "$(tenta service_role "$FU" "$X_PR")" GRAVOU
  eq "D4 anon segue com has_role" "$(tenta anon "$FU" "SELECT has_role('$FU', 'master')")" GRAVOU
  eq "D5 claude_ro segue com has_role" "$(P -c "SELECT has_function_privilege('claude_ro', 'has_role(uuid,app_role)', 'EXECUTE')")" t
  eq "D7 claude_rw segue com fila_grava" "$(tenta claude_rw "$FU" "$X_FG")" GRAVOU
  eq "B1 reaplica (idempotente)" "$(aplica "$1")" OK
  echo "RESULTADO $2: $PASS OK / $FAIL FAIL${FALHAS:+ —$FALHAS}"
}
abre_sessao() { # <papel> <sql> : login real que fica aberto pelo descritor 7
  rm -f "$WORK/viva"; mkfifo "$WORK/viva"
  "$PGBIN/psql" -X -qtA -p "$PORT" -h /tmp -U "$1" -d prove < "$WORK/viva" > "$WORK/viva.log" 2>&1 8>&- &
  VIVA=$!; exec 7> "$WORK/viva"
  echo "$2; SELECT 'PRONTA';" >&7
  for _ in $(seq 50); do grep -q PRONTA "$WORK/viva.log" && return 0; sleep 0.1; done
  echo "INFRA: a sessão viva não abriu: $(head -c 200 "$WORK/viva.log")"; exit 3
}
fecha_sessao() { exec 7>&-; wait "$VIVA" || true; }
entra_no_meio() { # <migration com barreira> → grava em $WORK/meio o veredito
  local i m tr
  mkfifo "$WORK/trava"
  PGAPPNAME=segura como supabase_admin < "$WORK/trava" > "$WORK/trava.log" 2>&1 & tr=$!
  exec 8> "$WORK/trava"; echo "SELECT pg_advisory_lock(4242); SELECT 'PRONTA';" >&8
  for i in $(seq 50); do grep -q PRONTA "$WORK/trava.log" && break; sleep 0.1; done
  aplica "$1" > "$WORK/meio" 8>&- & m=$!
  for i in $(seq 50); do [ "$(P -c "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")" = 1 ] && break; sleep 0.1; done
  [ "$i" -lt 50 ] || { echo "INFRA: a migration não parou na barreira: $(cat "$WORK/meio")"; exit 3; }
  abre_sessao "$P2" "SELECT 1"
  exec 8>&-; wait "$tr" || true; wait "$m" || true
  fecha_sessao; rm -f "$WORK/trava"
}
cenarios() { # estado diferente do medido: a migration recusa, com a marca certa
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ PRE e PÓS por cenário ═══"
  novo; P -c "ALTER ROLE $P1 RENAME TO sandbox_outro"
  eq "R1 papel ausente" "$(aplica "$MIG")" "PRE FALHOU [papel]"
  P -c "ALTER ROLE sandbox_outro RENAME TO $P1"
  novo; P -c "ALTER FUNCTION rejeitar_sugestao(uuid, text, bigint) SECURITY INVOKER"
  eq "R2 conhecida saiu da descoberta" "$(aplica "$MIG")" "PRE FALHOU [descoberta]"
  novo; P -c "DROP FUNCTION rejeitar_sugestao(uuid, text, bigint)"
  eq "R3 conhecida nao existe" "$(aplica "$MIG")" "PRE FALHOU [descoberta]"
  novo; P -c "GRANT EXECUTE ON FUNCTION fila_grava(text) TO PUBLIC"
  eq "R4 aberta por PUBLIC e recusada, nao ignorada" "$(aplica "$MIG")" "POS FALHOU [executa]"
  novo; P -c "GRANT USAGE ON SCHEMA private TO $P1"
  eq "R5 alcanca private" "$(aplica "$MIG")" "POS FALHOU [executa]"
  # GRANT dado por outro papel: o REVOKE do dono não o alcança.
  local OUTRO="GRANT EXECUTE ON FUNCTION fila_grava(text) TO authenticated WITH GRANT OPTION; SET ROLE authenticated; GRANT EXECUTE ON FUNCTION fila_grava(text) TO $P2; RESET ROLE"
  novo; P -c "$OUTRO"
  eq "R6 grant de outro concedente" "$(aplica "$MIG")" "POS FALHOU [executa]"
  novo; P -c "$OUTRO" -c "REVOKE USAGE ON SCHEMA public FROM PUBLIC, $P2"
  eq "R7 o mesmo, sem USAGE no schema" "$(aplica "$MIG")" "POS FALHOU [executa]"
  novo; P -c "CREATE ROLE ponte_prova NOLOGIN" -c "GRANT ponte_prova TO $P2 WITH INHERIT FALSE, SET TRUE"
  eq "R8 papel assumivel por SET ROLE" "$(aplica "$MIG")" "POS FALHOU [membro]"
  P -c "DROP ROLE ponte_prova"
  novo; P -c "$OUTRO" -c "REVOKE EXECUTE ON FUNCTION fila_grava(text) FROM authenticated CASCADE" -c "GRANT EXECUTE ON FUNCTION fila_grava(text) TO PUBLIC" -c "REVOKE USAGE ON SCHEMA public FROM PUBLIC, $P1, $P2"
  eq "R12 aberta por PUBLIC e sem USAGE em public" "$(aplica "$MIG")" "POS FALHOU [executa]"
  # claude_ro só executa por HERDAR do papel alvo: nenhum ACL de terceiro muda, e mesmo assim ele perderia o acesso.
  novo; P -c "GRANT $P2 TO claude_ro WITH INHERIT TRUE"
  eq "R13 leitor que herdava do papel" "$(aplica "$MIG")" "POS FALHOU [demais]"
  P -c "REVOKE $P2 FROM claude_ro"
  novo; abre_sessao "$P2" "SELECT 1"
  eq "R9 sessao viva e recusada na entrada" "$(aplica "$MIG")" "PRE FALHOU [sessao]"
  fecha_sessao
  # A sessão entra DEPOIS da PRE: a migration para numa trava consultiva, a sessão abre e só então a trava cai.
  perl -0pe 's/(  EXECUTE c_acl INTO v_antes)/  PERFORM pg_advisory_xact_lock(4242);\n$1/' "$MIG" > "$WORK/com-barreira.sql"
  novo; entra_no_meio "$WORK/com-barreira.sql"
  eq "R10 sessao que entrou depois da PRE" "$(cat "$WORK/meio")" "POS FALHOU [vivo]"
  # Controle: sem limpar a foto do pg_stat_activity, a PÓS relê a de antes e aprova.
  perl -0pe 's/PERFORM pg_stat_clear_snapshot\(\);/NULL;/' "$WORK/com-barreira.sql" > "$WORK/sem-limpeza.sql"
  novo; entra_no_meio "$WORK/sem-limpeza.sql"
  eq "R14 sem limpar a foto a PÓS nao veria" "$(cat "$WORK/meio")" OK
  novo; P -c "SET ROLE postgres" -c "CREATE FUNCTION gatilho() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS 'BEGIN RETURN NEW; END'" -c "REVOKE EXECUTE ON FUNCTION gatilho() FROM PUBLIC"
  abre_sessao postgres "CREATE TEMP TABLE f (a int); CREATE TRIGGER t AFTER INSERT ON f FOR EACH ROW EXECUTE FUNCTION public.gatilho()"
  eq "R11 trigger temporario de outra sessao" "$(aplica "$MIG")" "PRE FALHOU [sessao]"
  fecha_sessao
  # Reversão: os GRANT gerados do ACL de antes devolvem exatamente o ACL de antes.
  local ACL="SELECT string_agg(x, E'\n' ORDER BY x) FROM (SELECT format('%s|%s', p.oid::regprocedure, a::text) x FROM pg_proc p, unnest(p.proacl) a WHERE p.pronamespace = 'public'::regnamespace) s"
  novo; P -c "$ACL" > "$WORK/acl-antes"
  P -c "SELECT format('GRANT EXECUTE ON ROUTINE %s TO $P2;', p.oid::regprocedure) FROM pg_proc p WHERE p.prosecdef AND p.pronamespace = 'public'::regnamespace AND EXISTS (SELECT 1 FROM aclexplode(p.proacl) a WHERE a.grantee = '$P2'::regrole)" > "$WORK/volta.sql"
  eq "V1 aplica" "$(aplica "$MIG")" OK
  P -c "$ACL" > "$WORK/acl-meio"
  eq "V2 a migration mudou o ACL" "$(cmp -s "$WORK/acl-antes" "$WORK/acl-meio" && echo igual || echo mudou)" mudou
  P -f "$WORK/volta.sql"; P -c "$ACL" > "$WORK/acl-volta"
  eq "V3 a reversao devolve o ACL inteiro" "$(cmp -s "$WORK/acl-antes" "$WORK/acl-volta" && echo igual || echo mudou)" igual
}

if [ "$FALSIFICAR" = 0 ]; then
  TP=0; TF=0; soma_t() { TP=$((TP+PASS)); TF=$((TF+FAIL)); }
  antes; soma_t; depois "$MIG" "DEPOIS da migration"; soma_t; cenarios; soma_t
  echo "TOTAL: $TP OK / $TF FAIL"
  [ "$TF" -eq 0 ]; exit
fi

# nome:asserts que TÊM de cair. sem_*/revoga_*: a PÓS vira aviso, para a camada de baixo aparecer; pos_*: a PÓS é quem acusa.
SABOTAGENS="
sem_revoke:C1,C2,C3,C4,B2,L2
so_as_com_guarda:C2,C3,C4,B2,L2
sem_procedure:C4,B2
revoga_o_app:D1,D2
revoga_service:D3,D6
revoga_anon:D4
revoga_claude_ro:D5
revoga_claude_rw:D7
revoga_invoker:L3
pos_pega_executa:B0
pos_pega_demais:B0
"
SEM_POS="s/RAISE EXCEPTION 'POS FALHOU/RAISE NOTICE 'POS FALHOU/g;"
R_REV="EXECUTE format\\('REVOKE EXECUTE ON ROUTINE[^;]*;"
ALVO="WHERE p.oid = ANY \\(v_todas\\)"
script_de() { # <nome> → o script perl -0 da sabotagem
  case "$1" in
    sem_revoke) echo "$SEM_POS s/$R_REV/NULL;/";;
    so_as_com_guarda) echo "$SEM_POS s/$ALVO/WHERE p.oid = ANY (v_todas) AND p.prosrc ~ 'auth.uid'/";;
    sem_procedure) echo "$SEM_POS s/$ALVO/WHERE p.oid = ANY (v_todas) AND p.prokind = 'f'/";;
    revoga_o_app) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, authenticated'/";;
    revoga_service) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, service_role'/";;
    revoga_anon) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, anon'/";;
    revoga_claude_ro) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, claude_ro'/";;
    revoga_claude_rw) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, claude_rw'/";;
    revoga_invoker) echo "$SEM_POS s/$ALVO/WHERE p.pronamespace = 'public'::regnamespace/";;
    pos_pega_executa) echo "s/$R_REV/NULL;/";;
    # supabase_auth_admin não está entre os papéis do privilégio efetivo: só a comparação de ACL o vê.
    pos_pega_demais) echo "s/FROM %I, %I'/FROM %I, %I, supabase_auth_admin'/";;
  esac
}
controle() {
  depois "$MIG" "CONTROLE $1" > "$WORK/ctl.log"
  grep -q ' / 0 FAIL' "$WORK/ctl.log" || { echo "INFRA: controle $1 vermelho"; cat "$WORK/ctl.log"; exit 3; }
  echo "  VERDE controle $1"
}
V=0; F=0
sem_dente() { echo "SEM DENTE $1"; F=$((F+1)); }
controle inicial
for sab in $SABOTAGENS; do
  nome="${sab%%:*}"; verm="${sab#*:}"; arq="$WORK/sab-$nome.sql"; log="$WORK/sab-$nome.log"
  perl -0pe "$(script_de "$nome")" "$MIG" > "$arq"
  if cmp -s "$arq" "$MIG"; then sem_dente "$nome: a sabotagem não mudou o arquivo"; continue; fi
  depois "$arq" "SABOTAGEM $nome" > "$log"
  case "$nome" in
    pos_*) grep -qF "FAIL B0 aplica — esperado [OK], veio [POS FALHOU [${nome#pos_pega_}]]" "$log" || { sem_dente "$nome: não foi a PÓS certa"; continue; };;
    *) grep -q '^  ok   B0 ' "$log" || { sem_dente "$nome: não aplicou"; continue; };;
  esac
  faltou=""
  # Nos ataques (C*), cair é ter GRAVADO linha; no app, é a negação de permissão: outro erro não conta.
  for a in ${verm//,/ }; do
    case "$a" in
      C*) grep -qE "^  FAIL $a .*veio \[GRAVOU [1-9]" "$log" || faltou="$faltou $a";;
      L2) grep -qE "^  FAIL $a .*veio \[GRAVOU\]" "$log" || faltou="$faltou $a";;
      B2) grep -qE "^  FAIL $a .*veio \[[1-9][0-9]*\]" "$log" || faltou="$faltou $a";;
      D5) grep -q "^  FAIL $a .*veio \[f\]" "$log" || faltou="$faltou $a";;
      B0) ;; # conferido acima, com a marca exata
      *) grep -q "^  FAIL $a .*veio \[42501" "$log" || faltou="$faltou $a";;
    esac
  done
  if [ -n "$faltou" ]; then sem_dente "$nome: ficou verde$faltou"; continue; fi
  # Exatamente o declarado: queda fora da lista é efeito que a sabotagem não previu.
  if [ "${nome#pos_}" = "$nome" ]; then
    extra=""; while read -r _ a; do case ",$verm," in *",$a,"*) ;; *) extra="$extra $a";; esac; done < <(grep -oE '^  FAIL [A-Z][0-9]+' "$log" | sort -u)
    if [ -n "$extra" ]; then sem_dente "$nome: caiu também$extra"; continue; fi
  fi
  V=$((V+1)); echo "  VERMELHA $nome — caíram:$(grep -oE '^  FAIL [A-Z][0-9]+' "$log" | sort -u | awk '{printf " "$2}')"
done
controle final
echo "SABOTAGENS: $V vermelhas / $F falhas"
[ "$F" -eq 0 ]
