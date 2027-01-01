#!/usr/bin/env bash
# Prova PG17 de db/2026-12-31-public-sem-insert-sandbox.sql, com LOGIN REAL de sandbox_exec*.
# ANTES: o papel insere direto, por view, e faz um gatilho DEFINER gravar onde ele não pode. DEPOIS: 42501, com o app intacto.
#   bash db/test-public-sem-insert-sandbox.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-31-public-sem-insert-sandbox.sql"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
[ -f "$MIG" ] || { echo "INFRA: ausente $MIG"; exit 3; }
export PGVER=17
PORT="${PGPORT_TEST:-6657}"
LOC="${LC_ALL:-C}"               # idioma das mensagens do servidor; o postmaster sobe sempre em C
WORK="$(mktemp -d /tmp/pgtest-insert-sandbox.XXXXXX)"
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

"$PGBIN/createdb" -p "$PORT" -h /tmp -U supabase_admin prove
P -f "$RAIZ/db/stubs-supabase.sql" >/dev/null
# ACL como na prod (psql-ro 2026-12-31): INSERT+SELECT diretos do postgres aos dois; user_roles já fechada; uma relação só do P1.
cat > "$WORK/fixture.sql" <<SQL
GRANT USAGE ON SCHEMA auth, public TO PUBLIC;
ALTER ROLE service_role LOGIN BYPASSRLS; ALTER ROLE authenticated LOGIN; ALTER ROLE anon LOGIN; ALTER ROLE claude_rw LOGIN;
CREATE ROLE postgres LOGIN NOSUPERUSER BYPASSRLS CREATEROLE;
GRANT ALL ON SCHEMA public TO postgres; GRANT CREATE ON DATABASE prove TO postgres;
DO \$\$ BEGIN CREATE ROLE claude_ro; EXCEPTION WHEN duplicate_object THEN NULL; END \$\$;
ALTER ROLE claude_ro LOGIN;
CREATE ROLE $P1 LOGIN BYPASSRLS; CREATE ROLE $P2 LOGIN BYPASSRLS; GRANT $P1, $P2 TO postgres;
SET ROLE postgres;
CREATE TABLE public.sales_orders (id serial, cliente text, valor numeric);
CREATE TABLE public.user_roles (user_id text, role text);
CREATE TABLE public."Fila Nova" (t text);
CREATE TABLE public.so_do_p1 (t text);
CREATE TABLE public.por_coluna (a text, b text);
CREATE VIEW public.v_pedidos AS SELECT cliente, valor FROM public.sales_orders;
CREATE MATERIALIZED VIEW public.mv_total AS SELECT count(*) AS n FROM public.sales_orders;
-- O gatilho DEFINER grava onde o papel não pode, sem conferir EXECUTE de quem inseriu.
CREATE TABLE public.convites (quem text);
CREATE FUNCTION public.promove() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
  AS 'BEGIN INSERT INTO user_roles VALUES (NEW.quem, ''master''); RETURN NEW; END';
REVOKE EXECUTE ON FUNCTION public.promove() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER t_promove AFTER INSERT ON public.convites FOR EACH ROW EXECUTE FUNCTION public.promove();
-- RLS ligada, com política só para os papéis do app: não contém os sandbox_exec*, que são BYPASSRLS.
ALTER TABLE public.sales_orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY app ON public.sales_orders TO authenticated, anon, claude_rw USING (true) WITH CHECK (true);
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated, service_role, claude_ro, claude_rw;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role, authenticated;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO PUBLIC;
GRANT INSERT, SELECT ON public.sales_orders TO anon, claude_rw;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO claude_ro;
GRANT INSERT ON public.sales_orders TO supabase_auth_admin;
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA public TO $P1, $P2;
REVOKE INSERT ON public.user_roles FROM $P1, $P2;
REVOKE INSERT ON public.so_do_p1 FROM $P2;
REVOKE INSERT ON public.por_coluna FROM $P1, $P2;
GRANT INSERT (a) ON public.por_coluna TO $P2;
-- O executor como o aplicar_sql da prod: DEFINER do postgres, mesmo search_path, chamado pelo claude_rw.
CREATE FUNCTION public.executor(q text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
  AS 'BEGIN EXECUTE q; END';
REVOKE EXECUTE ON FUNCTION public.executor(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.executor(text) TO claude_rw;
SQL
P -f "$WORK/fixture.sql" > "$WORK/fixture.log" 2>&1 || { echo "INFRA: fixture: $(head -c 400 "$WORK/fixture.log")"; exit 3; }
BANCO=postgres P -c "ALTER DATABASE prove RENAME TO molde"
novo() { BANCO=postgres P -c "DROP DATABASE IF EXISTS prove" -c "CREATE DATABASE prove TEMPLATE molde"; }

tenta() { # <papel> <sql> → GRAVOU ou a SQLSTATE, com login real
  local o; o="$(como "$1" -v VERBOSITY=sqlstate -c "$2" -c "SELECT 'GRAVOU'" 2>&1 || true)"
  case "$o" in *GRAVOU*) echo GRAVOU;; *) printf '%s' "$o" | grep -oE '[0-9A-Z]{5}$' | head -1 || echo "?$o";; esac; }
n() { P -c "SELECT count(*) FROM $1"; }
abertas() { P -c "SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p','v','m','f') AND has_any_column_privilege('$1', oid, 'INSERT')"; }
X_TB="INSERT INTO sales_orders (cliente, valor) VALUES ('forjado', 1)"
X_VW="INSERT INTO v_pedidos VALUES ('forjado', 1)"
X_AS="INSERT INTO \"Fila Nova\" VALUES ('forjado')"
X_GT="INSERT INTO convites VALUES ('invasor')"
X_CO="INSERT INTO por_coluna (a) VALUES ('forjado')"
X_P1="INSERT INTO so_do_p1 VALUES ('forjado')"
aplica() { # <arquivo> → OK | a marca [x] | ERRO
  printf '%s\n' "\\set corpo \`cat $1\`" "SELECT public.executor(:'corpo');" > "$WORK/chama.sql"
  if PGOPTIONS="-c client_min_messages=warning" como claude_rw -1 -f "$WORK/chama.sql" > "$WORK/mig.log" 2>&1; then echo OK
  else grep -oE '(PRE|POS) FALHOU \[[a-z]+\]' "$WORK/mig.log" | head -1 || echo "ERRO $(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-200)"; fi; }

antes() {
  local p
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ ANTES da migration ═══"
  for p in $P1 $P2; do
    novo
    eq "A1 $p forja pedido na tabela e pela view" "$(tenta "$p" "$X_TB") $(tenta "$p" "$X_VW") $(n sales_orders)" "GRAVOU GRAVOU 2"
    eq "A2 $p nao grava em user_roles direto" "$(tenta "$p" "INSERT INTO user_roles VALUES ('x', 'master')") $(n user_roles)" "42501 0"
    eq "A3 $p vira master pelo gatilho DEFINER" "$(tenta "$p" "$X_GT") $(P -c "SELECT user_id || ' ' || role FROM user_roles")" "GRAVOU invasor master"
    eq "A4 $p na de nome entre aspas" "$(tenta "$p" "$X_AS")" GRAVOU
  done
  eq "A5 so o P1 na que e so dele" "$(tenta "$P1" "$X_P1") $(tenta "$P2" "$X_P1")" "GRAVOU 42501"
  eq "A6 so o P2 pela coluna" "$(tenta "$P2" "$X_CO") $(tenta "$P1" "$X_CO")" "GRAVOU 42501"
}
depois() { # <migration> <rótulo>
  local p
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ $2 ═══"
  novo
  eq "B0 aplica" "$(aplica "$1")" OK
  for p in $P1 $P2; do
    eq "C1 $p na tabela" "$(tenta "$p" "$X_TB")" 42501
    eq "C2 $p pela view" "$(tenta "$p" "$X_VW")" 42501
    eq "C3 $p na de nome entre aspas" "$(tenta "$p" "$X_AS")" 42501
    eq "C4 $p pelo gatilho DEFINER" "$(tenta "$p" "$X_GT")" 42501
    eq "L1 $p ainda le tabela" "$(tenta "$p" "SELECT count(*) FROM sales_orders")" GRAVOU
    eq "L2 $p ainda le view e materializada" "$(tenta "$p" "SELECT count(*) FROM v_pedidos") $(tenta "$p" "SELECT * FROM mv_total")" "GRAVOU GRAVOU"
    eq "B2 $p sem INSERT em public" "$(abertas "$p")" 0
  done
  eq "C5 $P1 na que era so dele" "$(tenta "$P1" "$X_P1")" 42501
  eq "C6 $P2 pela coluna" "$(tenta "$P2" "$X_CO")" 42501
  eq "C7 nenhuma linha forjada" "$(n sales_orders) $(n '"Fila Nova"') $(n user_roles) $(n so_do_p1) $(n por_coluna) $(n convites)" "0 0 0 0 0 0"
  eq "D1 authenticated grava" "$(tenta authenticated "$X_TB")" GRAVOU
  eq "D2 service_role grava" "$(tenta service_role "$X_TB")" GRAVOU
  eq "D3 anon grava" "$(tenta anon "$X_TB")" GRAVOU
  eq "D4 claude_rw grava" "$(tenta claude_rw "$X_TB")" GRAVOU
  eq "D5 claude_ro le" "$(tenta claude_ro "SELECT count(*) FROM sales_orders")" GRAVOU
  eq "D6 o gatilho segue valendo para o app" "$(tenta service_role "INSERT INTO convites VALUES ('novo')") $(P -c "SELECT count(*) FROM user_roles WHERE user_id = 'novo'")" "GRAVOU 1"
  eq "B1 reaplica (idempotente)" "$(aplica "$1")" OK
  echo "RESULTADO $2: $PASS OK / $FAIL FAIL${FALHAS:+ —$FALHAS}"
}
cenarios() { # estado diferente do medido: a migration recusa, com a marca certa
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ PRE e PÓS por cenário ═══"
  novo; P -c "ALTER ROLE $P1 RENAME TO sandbox_outro"
  eq "R1 papel ausente" "$(aplica "$MIG")" "PRE FALHOU [papel]"
  P -c "ALTER ROLE sandbox_outro RENAME TO $P1"
  novo; P -c "ALTER TABLE user_roles RENAME TO outra"
  eq "R2 conhecida nao existe" "$(aplica "$MIG")" "PRE FALHOU [descoberta]"
  novo; P -c "GRANT INSERT ON convites TO PUBLIC"
  eq "R3 aberta por PUBLIC e recusada, nao ignorada" "$(aplica "$MIG")" "POS FALHOU [escreve]"
  # GRANT dado por outro papel: o REVOKE do dono não o alcança.
  novo; P -c "GRANT INSERT ON convites TO authenticated WITH GRANT OPTION; SET ROLE authenticated; GRANT INSERT ON convites TO $P2; RESET ROLE"
  eq "R4 grant de outro concedente" "$(aplica "$MIG")" "POS FALHOU [escreve]"
  novo; P -c "GRANT UPDATE (valor) ON sales_orders TO $P1"
  eq "R5 UPDATE de coluna, que ninguem mediu" "$(aplica "$MIG")" "POS FALHOU [escreve]"
  novo; P -c "GRANT DELETE ON sales_orders TO $P1"
  eq "R6 DELETE, que ninguem mediu" "$(aplica "$MIG")" "POS FALHOU [escreve]"
  novo; P -c "CREATE ROLE ponte_prova NOLOGIN" -c "GRANT ponte_prova TO $P2 WITH INHERIT FALSE, SET TRUE"
  eq "R7 papel assumivel por SET ROLE" "$(aplica "$MIG")" "POS FALHOU [membro]"
  P -c "DROP ROLE ponte_prova"
  # claude_ro só insere por HERDAR do papel alvo: nenhum ACL de terceiro muda, e mesmo assim ele perderia o acesso.
  novo; P -c "GRANT $P2 TO claude_ro WITH INHERIT TRUE"
  eq "R8 leitor que herdava do papel" "$(aplica "$MIG")" "PRE FALHOU [dependente]"
  P -c "REVOKE $P2 FROM claude_ro"
  # O mesmo com papel que ninguém listou, membro só pelo postgres, que é isento.
  novo; P -c "CREATE ROLE etl_prova NOLOGIN" -c "GRANT postgres TO etl_prova"
  eq "R11 dependente desconhecido e indireto" "$(aplica "$MIG")" "PRE FALHOU [dependente]"
  P -c "DROP ROLE etl_prova"
  novo; P -c "REVOKE INSERT ON convites FROM postgres"
  eq "R14 postgres que so inseria por heranca" "$(aplica "$MIG")" "POS FALHOU [demais]"
  novo; P -c "GRANT MAINTAIN ON mv_total TO $P1"
  eq "R12 MAINTAIN na materializada" "$(aplica "$MIG")" "POS FALHOU [escreve]"
  novo; P -c "GRANT CREATE ON SCHEMA public TO $P1"
  eq "R13 cria objeto em public" "$(aplica "$MIG")" "POS FALHOU [cria]"
  # COPY em curso: autorizado no início, seguiria gravando depois do REVOKE. Com a sessão viva a migration recusa.
  novo; mkfifo "$WORK/viva"
  "$PGBIN/psql" -X -qtA -p "$PORT" -h /tmp -U "$P2" -d prove < "$WORK/viva" > "$WORK/viva.log" 2>&1 & local viva=$!
  exec 7> "$WORK/viva"; echo "COPY \"Fila Nova\" FROM STDIN;" >&7
  for _ in $(seq 100); do [ "$(P -c "SELECT count(*) FROM pg_stat_activity WHERE usename = '$P2' AND query LIKE 'COPY%' AND state = 'active'")" = 1 ] && break; sleep 0.1; done
  eq "R9 COPY em curso e recusado" "$(aplica "$MIG" 7>&-)" "POS FALHOU [vivo]"
  # Controle: sem essa checagem a migration aplica e o COPY ainda grava depois.
  perl -0pe "s/RAISE EXCEPTION 'POS FALHOU \\[vivo\\]/RAISE NOTICE 'POS FALHOU [vivo]/" "$MIG" > "$WORK/sem-vivo.sql"
  local sem; sem="$(aplica "$WORK/sem-vivo.sql" 7>&-)"
  printf 'tardia\n\\.\n' >&7; exec 7>&-; wait "$viva" || true
  eq "R10 sem a checagem o COPY gravaria depois" "$sem $(n '"Fila Nova"')" "OK 1"
  # Reversão: os GRANT gerados do ACL de antes devolvem exatamente o ACL de antes, de tabela e de coluna.
  local ACL="SELECT string_agg(x, E'\n' ORDER BY x) FROM (SELECT format('%s|%s', c.oid::regclass, a::text) x FROM pg_class c, unnest(c.relacl) a WHERE c.relnamespace = 'public'::regnamespace UNION ALL SELECT format('%s.%s|%s', c.oid::regclass, t.attname, a::text) FROM pg_attribute t JOIN pg_class c ON c.oid = t.attrelid, unnest(t.attacl) a WHERE c.relnamespace = 'public'::regnamespace) s"
  novo; P -c "$ACL" > "$WORK/acl-antes"
  P -c "SELECT format('GRANT INSERT ON TABLE %s TO %I;', c.oid::regclass, r.rolname) FROM pg_class c, aclexplode(c.relacl) a JOIN pg_roles r ON r.oid = a.grantee WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r','p','v','m','f') AND a.privilege_type = 'INSERT' AND r.rolname IN ('$P1', '$P2')" > "$WORK/volta.sql"
  P -c "SELECT format('GRANT INSERT (%I) ON TABLE %s TO %I;', t.attname, c.oid::regclass, r.rolname) FROM pg_attribute t JOIN pg_class c ON c.oid = t.attrelid, aclexplode(t.attacl) a JOIN pg_roles r ON r.oid = a.grantee WHERE c.relnamespace = 'public'::regnamespace AND a.privilege_type = 'INSERT' AND r.rolname IN ('$P1', '$P2')" >> "$WORK/volta.sql"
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

# nome:asserts que TÊM de cair. A PÓS vira aviso, para a camada de baixo aparecer; em pos_* a PÓS é quem acusa.
SABOTAGENS="
sem_revoke:C1,C2,C3,C4,C5,C6,C7,B2
so_tabelas:C2,C7,B2
so_onde_os_dois:C5,C6,C7,B2
sem_coluna:C6,C7,B2
revoga_o_app:D1
revoga_service:D2,D6
revoga_anon:D3
revoga_claude_rw:D4
tira_a_leitura:L1,L2
pos_pega_escreve:B0
pos_pega_demais:B0
pos_pega_leitura:B0
"
SEM_POS="s/RAISE EXCEPTION 'POS FALHOU/RAISE NOTICE 'POS FALHOU/g;"
R_REV="EXECUTE format\\('REVOKE INSERT ON TABLE[^;]*;"
ALVO="WHERE c.oid = ANY \\(v_todas\\)"
script_de() { # <nome> → o script perl -0 da sabotagem
  case "$1" in
    sem_revoke) echo "$SEM_POS s/$R_REV/NULL;/";;
    so_tabelas) echo "$SEM_POS s/$ALVO/WHERE c.oid = ANY (v_todas) AND c.relkind = 'r'/";;
    so_onde_os_dois) echo "$SEM_POS s/$ALVO/WHERE c.oid = ANY (v_todas) AND has_table_privilege(c_papeis[1], c.oid, 'INSERT') AND has_table_privilege(c_papeis[2], c.oid, 'INSERT')/";;
    sem_coluna) echo "$SEM_POS s/OR EXISTS \\(SELECT 1 FROM pg_catalog.pg_attribute t/OR EXISTS (SELECT 1 FROM (SELECT * FROM pg_catalog.pg_attribute LIMIT 0) t/";;
    revoga_o_app) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, authenticated'/";;
    revoga_service) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, service_role'/";;
    revoga_anon) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, anon'/";;
    revoga_claude_rw) echo "$SEM_POS s/FROM %I, %I'/FROM %I, %I, claude_rw'/";;
    tira_a_leitura) echo "$SEM_POS s/REVOKE INSERT ON TABLE/REVOKE ALL ON TABLE/";;
    pos_pega_escreve) echo "s/$R_REV/NULL;/";;
    # supabase_auth_admin não está entre os papéis do privilégio efetivo: só a comparação de ACL o vê.
    pos_pega_demais) echo "s/FROM %I, %I'/FROM %I, %I, supabase_auth_admin'/";;
    pos_pega_leitura) echo "s/REVOKE INSERT ON TABLE/REVOKE ALL ON TABLE/";;
  esac
}
marca_de() { case "$1" in pos_pega_escreve) echo escreve;; *) echo demais;; esac; }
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
    pos_*) grep -qF "FAIL B0 aplica — esperado [OK], veio [POS FALHOU [$(marca_de "$nome")]]" "$log" || { sem_dente "$nome: não foi a PÓS certa"; continue; };;
    *) grep -q '^  ok   B0 ' "$log" || { sem_dente "$nome: não aplicou"; continue; };;
  esac
  faltou=""
  # Nos ataques (C*), cair é ter GRAVADO; no app e na leitura, é a negação de permissão: outro erro não conta.
  for a in ${verm//,/ }; do
    # C1–C4, B2, L1 e L2 rodam para os dois papéis: os DOIS têm de cair. A coluna é só do P2.
    q=1; case "$a" in C[1-4]|B2|L[12]) q=2;; esac; [ "$nome:$a" = sem_coluna:B2 ] && q=1
    case "$a" in
      B0) continue;; # conferido acima, com a marca exata
      C7) re='[0-9 ]*[1-9][0-9 ]*';; C*) re=GRAVOU;; B2) re='[1-9][0-9]*';;
      L2) re='42501 42501';; D6) re='42501 0';; *) re=42501;;
    esac
    [ "$(grep -cE "^  FAIL $a .*veio \[$re\]$" "$log")" = "$q" ] || faltou="$faltou $a"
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
