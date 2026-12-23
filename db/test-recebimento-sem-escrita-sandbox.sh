#!/usr/bin/env bash
# Prova PG17 de db/2026-12-22-recebimento-sem-escrita-sandbox.sql, com LOGIN REAL de sandbox_exec*.
# ANTES: o papel forja NF, contagem, anulação, regra de conversão, vínculo, finalização e lock. DEPOIS: 42501,
# com a leitura dele e os caminhos do app (staff e service_role) preservados.
#   bash db/test-recebimento-sem-escrita-sandbox.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
# A fixture é a do 1.2 (1.3 + 1.7 + 1.2 reais): reusada até o marcador `suite() {`. O claim e a tabela de conversão
# são recortados das migrations reais.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-22-recebimento-sem-escrita-sandbox.sql"
BASE="$RAIZ/db/test-recebimento-1-2-contagem-evento.sh"
CONV="$RAIZ/db/2026-12-14-recebimento-conversao-versionada.sql"
C2BI="$RAIZ/db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
for f in "$MIG" "$BASE" "$CONV" "$C2BI"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
grep -q '^suite() {' "$BASE" || { echo "INFRA: marcador da fixture sumiu de $BASE"; exit 3; }
export PGPORT_TEST="${PGPORT_TEST:-5523}"
PRELUDIO="$(mktemp /tmp/receb-sandbox-preludio.XXXXXX)"
sed -e '/^suite() {/,$d' -e "s|^REPO_ROOT=.*|REPO_ROOT=\"$RAIZ\"|" -e "s|^SLUG=.*|SLUG=\"receb-sandbox-$PGPORT_TEST\"|" "$BASE" > "$PRELUDIO"
set --
# shellcheck disable=SC1090  # prelúdio extraído do teste do 1.2, acima
. "$PRELUDIO"
rm -f "$PRELUDIO"
# shellcheck disable=SC2153  # MS, WOB… vêm do prelúdio
: "${MS:?INFRA: prelúdio sem MS}" "${E1:?}" "${WOB:?}" "${SQL_REAL:?}" "${PORT:?}" "${WORK:?}"

P1=sandbox_exec; P2=sandbox_exec_fzvklzpomgnyikkfkzai
N1="$(u 1)"; I1="$(u 11)"; N2="$(u 2)"; I2="$(u 12)"; NX="$(u 9)"
# As mensagens do servidor no locale da rodada: a prova só pode depender da SQLSTATE.
DBN=postgres P -q -c "ALTER SYSTEM SET lc_messages = '$LC_ALL'" -c "SELECT pg_reload_conf()" >/dev/null

prepara_db
# Default ACL da prod (psql-ro 2026-12-22): tabela nasce com SELECT+INSERT para os dois; função, só para o P2.
P -q -c "CREATE ROLE $P1 LOGIN BYPASSRLS" -c "CREATE ROLE $P2 LOGIN BYPASSRLS" -c "GRANT USAGE ON SCHEMA public TO $P1, $P2"
P -q -c "GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA public TO $P1, $P2" -c "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO $P2" \
     -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO $P1, $P2" \
     -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO $P2"
aplica_pre() { PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$1" > "$WORK/pre.log" 2>&1 || { echo "INFRA: $1 não aplicou: $(head -c 300 "$WORK/pre.log")"; exit 3; }; }
aplica_pre "$SQL_REAL"
# shellcheck disable=SC2016  # $function$ é o delimitador do SQL, não variável
{ sed -n '/^CREATE TABLE IF NOT EXISTS public.produto_conversao_fornecedor (/,/^);/p' "$CONV"
  echo "ALTER TABLE public.nfe_recebimentos ADD COLUMN efetivacao_epoca bigint NOT NULL DEFAULT 0;"
  sed -n '/^CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock/,/^\$function\$;/p' "$C2BI"
  sed -n '/^CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe/,/^\$function\$;/p' "$C2BI"
  echo "REVOKE EXECUTE ON FUNCTION public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz) FROM PUBLIC, anon, authenticated;"
  echo "REVOKE EXECUTE ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text) FROM PUBLIC, anon, authenticated;"
  # Tabelas de decisão: só a ACL importa aqui, e na prod os dois papéis não têm nada nelas (no ledger, só leitura).
  for t in nfe_divergencia_aceita nfe_concluir_decisao nfe_confirmacao nfe_confirmacao_job; do
    echo "CREATE TABLE public.$t (id uuid); REVOKE ALL ON public.$t FROM $P1, $P2;"
  done
  echo "REVOKE INSERT ON public.nfe_efetivacao_tentativas FROM $P1, $P2;"
} > "$WORK/recorte.sql"
aplica_pre "$WORK/recorte.sql"
P -q -c "REVOKE EXECUTE ON FUNCTION public.has_role(uuid, app_role) FROM $P1" >/dev/null
P -q -c "INSERT INTO recebimento_staff_armazens (user_id, warehouse_id) VALUES ('$E1', '$WOB') ON CONFLICT DO NOTHING" >/dev/null
nf "$N1" pendente; item "$I1" "$N1" 1 2
nf "$N2" pendente; item "$I2" "$N2" 1 2
CENARIO="$(Pq -c "SELECT (to_regprocedure('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)') IS NOT NULL)::text || has_function_privilege('$P2', 'public.finalizar_conferencia(uuid,text)', 'EXECUTE') || has_function_privilege('$P1', 'public.finalizar_conferencia(uuid,text)', 'EXECUTE') || has_table_privilege('$P1', 'public.nfe_conferencia_eventos', 'INSERT') || has_table_privilege('$P2', 'public.nfe_conferencia_eventos_anulados', 'INSERT')")"
[ "$CENARIO" = "truetruefalsetruetrue" ] || { echo "INFRA: ACL da fixture difere da prod: $CENARIO"; exit 3; }
DBN=postgres P -q -c "ALTER DATABASE prove RENAME TO molde"

novo() { DBN=postgres P -q -c "SET client_min_messages=warning" -c "DROP DATABASE IF EXISTS prove" -c "CREATE DATABASE prove TEMPLATE molde"; }
# Login real; a sessão pode se dizer o master (o papel escolhe o próprio GUC do JWT, como faria na prod).
login() { PGOPTIONS="-c request.jwt.claim.sub=$MS" "$PGBIN/psql" -X -qtA -v VERBOSITY=sqlstate -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U "$1" -d prove -c "$2" 2>&1 || true; }
tenta() { # <papel> <sql> → GRAVOU ou a SQLSTATE
  local o; o="$(login "$1" "$2; SELECT 'GRAVOU'")"
  case "$o" in *GRAVOU*) echo GRAVOU;; *) printf '%s' "$o" | grep -oE '[0-9A-Z]{5}$' | head -1 || echo "?$o";; esac; }

F_NF="INSERT INTO nfe_recebimentos (id, warehouse_id, status, conferente_id, conferido_at) VALUES ('$NX', '$WOB', 'conferido', '$MS', now())"
F_IT="INSERT INTO nfe_recebimento_itens (nfe_recebimento_id, sequencia, quantidade_esperada) VALUES ('$N1', 7, 99)"
F_EV="INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, metodo_leitura, conferente_id) VALUES (gen_random_uuid(), '$N1', '$I1', 2, 'manual', '$MS')"
F_AN="INSERT INTO nfe_conferencia_eventos_anulados (event_id, nfe_recebimento_id, nfe_recebimento_item_id, anulado_por) VALUES (gen_random_uuid(), '$N1', '$I1', '$MS')"
F_LO="INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$I1', 'FORJA')"
F_CO="INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 1, '11111111111111', 'CX', 'UN', 0.5, '2026-01-01', 'manual')"
F_VI="INSERT INTO recebimento_staff_armazens (user_id, warehouse_id) VALUES ('$E3', '$WOB')"
X_CO="SELECT registrar_contagem(gen_random_uuid(), '$N2', '$I2', 2)"
X_FI="SELECT finalizar_conferencia('$N2')"
X_AN="SELECT anular_evento_pendente(gen_random_uuid(), '$N2', '$I2')"
X_CL="SELECT claim_nfe_efetivacao_lock('$N2', clock_timestamp(), clock_timestamp() - interval '10 minutes')"
X_IN="SELECT registrar_intencao_efetivacao_nfe('$N2', now(), 1, 'x', '{}', gen_random_uuid(), '$MS', 'v')"
st() { Pq -c "SELECT status FROM nfe_recebimentos WHERE id = '$1'"; }

antes() { # linha de base: a forja passa e tem efeito
  local p
  echo "═══ ANTES da migration (mensagens em $LC_ALL) ═══"
  for p in $P1 $P2; do
    novo
    eq "A1 $p cria NF ja conferida" "$(tenta "$p" "$F_NF") $(st "$NX")" "GRAVOU conferido"
    eq "A2 $p cria item em NF alheia" "$(tenta "$p" "$F_IT")" "GRAVOU"
    eq "A3 $p forja contagem e ela materializa" "$(tenta "$p" "$F_EV") $(qc "$I1")" "GRAVOU 2|conferido"
    eq "A4 $p forja anulacao" "$(tenta "$p" "$F_AN")" "GRAVOU"
    # O gatilho do 1.2 só recusa lote direto do app: para estes papéis a permissão é a única barreira.
    eq "A5 $p forja lote" "$(tenta "$p" "$F_LO")" "GRAVOU"
    eq "A6 $p publica regra de conversao" "$(tenta "$p" "$F_CO")" "GRAVOU"
    eq "A7 $p da vinculo de armazem" "$(tenta "$p" "$F_VI")" "GRAVOU"
  done
  novo
  eq "A8 $P2 conta e finaliza NF real como o master" "$(tenta "$P2" "$X_CO") $(tenta "$P2" "$X_FI") $(st "$N2")" "GRAVOU GRAVOU conferido"
  eq "A9 $P2 toma o lock da efetivacao" "$(tenta "$P2" "$X_CL") $(Pq -c "SELECT efetivacao_epoca FROM nfe_recebimentos WHERE id='$N2'")" "GRAVOU 1"
  novo
  eq "A10 $P2 anula pela RPC" "$(tenta "$P2" "$X_AN")" "GRAVOU"
  eq "A11 $P2 chega ao corpo do stub de intencao" "$(tenta "$P2" "$X_IN")" "RCB24"
  eq "A12 $P1 ja nao executa a finalizacao" "$(tenta "$P1" "$X_FI")" "42501"
  eq "A13 guarda de trigger nao e chamavel" "$(tenta "$P2" "SELECT nfe_conferencia_guarda_evento()")" "0A000"
}
aplica() { # <arquivo> → OK | a marca [x] | ERRO
  if PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$1" > "$WORK/mig.log" 2>&1; then echo OK
  else grep -oE '(PRE|POS) FALHOU \[[a-z]+\]' "$WORK/mig.log" | head -1 || echo "ERRO $(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-200)"; fi; }
depois() { # <migration> <rótulo>
  local p t
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ $2 ═══"
  novo
  eq "B0 aplica" "$(aplica "$1")" "OK"
  eq "B1 reaplica (idempotente)" "$(aplica "$1")" "OK"
  for p in $P1 $P2; do
    eq "C1 $p NF" "$(tenta "$p" "$F_NF")" 42501
    eq "C2 $p item" "$(tenta "$p" "$F_IT")" 42501
    eq "C3 $p evento" "$(tenta "$p" "$F_EV") $(qc "$I1")" "42501 0|pendente"
    eq "C4 $p anulacao" "$(tenta "$p" "$F_AN")" 42501
    eq "C5 $p lote" "$(tenta "$p" "$F_LO")" 42501
    eq "C6 $p conversao" "$(tenta "$p" "$F_CO")" 42501
    eq "C7 $p vinculo" "$(tenta "$p" "$F_VI")" 42501
    eq "E1 $p registrar_contagem" "$(tenta "$p" "$X_CO")" 42501
    eq "E2 $p finalizar_conferencia" "$(tenta "$p" "$X_FI")" 42501
    eq "E3 $p anular_evento_pendente" "$(tenta "$p" "$X_AN")" 42501
    eq "E4 $p claim do lock" "$(tenta "$p" "$X_CL")" 42501
    eq "E5 $p stub de intencao" "$(tenta "$p" "$X_IN")" 42501
    t="$(login "$p" "SELECT (SELECT count(*) FROM nfe_recebimentos) || ':' || (SELECT count(*) FROM nfe_recebimento_itens) || ':' || (SELECT count(*) FROM recebimento_staff_armazens) || ':' || (SELECT count(*) FROM nfe_lotes_escaneados) + (SELECT count(*) FROM nfe_conferencia_eventos) + (SELECT count(*) FROM nfe_conferencia_eventos_anulados) + (SELECT count(*) FROM produto_conversao_fornecedor)")"
    eq "L1 $p ainda le as 7 tabelas" "$t" "2:2:2:0"
  done
  # O app: o staff conta e finaliza; a edge toma o lock e importa. (42501 nas RPCs seria também o gate de staff:
  # por isso A8/A10 provam que o MESMO comando passava antes.)
  eq "D1 staff conta" "$(como authenticated "$E1" "$(rsql "$(u 21)" "$N2" "$I2" 2)")" "registrado|2|conferido"
  eq "D2 staff finaliza" "$(como authenticated "$E1" "$X_FI")" "conferido"
  eq "D3 edge toma o lock" "$(como service_role - "$X_CL")" "$N2"
  eq "D4 edge importa NF e item" "$(afeta service_role - "INSERT INTO nfe_recebimentos (id, warehouse_id) VALUES ('$NX', '$WOB')")$(afeta service_role - "INSERT INTO nfe_recebimento_itens (nfe_recebimento_id, sequencia, quantidade_esperada) VALUES ('$NX', 1, 1)")" "11"
  eq "D5 staff anula" "$(como authenticated "$E1" "SELECT anular_evento_pendente('$(u 22)', '$N1', '$I1')->>'resultado'")" "anulado"
}
recusa() { # <id> <marca esperada> <sql que suja o banco antes>
  novo; P -q -c "$3" >/dev/null
  eq "$1" "$(aplica "$MIG")" "$2"; }
recusas() {
  echo "═══ a migration recusa estado ruim ═══"
  recusa "R1 PUBLIC escreve" "POS FALHOU [escreve]" "GRANT INSERT ON nfe_recebimentos TO PUBLIC"
  recusa "R2 grant por coluna a papel novo" "POS FALHOU [escreve]" "DROP ROLE IF EXISTS sandbox_exec_novo; CREATE ROLE sandbox_exec_novo; GRANT SELECT ON ALL TABLES IN SCHEMA public TO sandbox_exec_novo; GRANT UPDATE (status) ON nfe_recebimentos TO sandbox_exec_novo"
  P -q -c "DROP OWNED BY sandbox_exec_novo"; DBN=postgres P -q -c "DROP DATABASE prove" -c "DROP ROLE sandbox_exec_novo"
  recusa "R3 PUBLIC executa a finalizacao" "POS FALHOU [executa]" "GRANT EXECUTE ON FUNCTION finalizar_conferencia(uuid,text) TO PUBLIC"
  recusa "R4 SECDEF nova que grava, fora da lista" "POS FALHOU [executa]" "CREATE FUNCTION atalho() RETURNS void LANGUAGE sql SECURITY DEFINER AS 'UPDATE public.nfe_recebimentos SET status = NULL WHERE false'"
  recusa "R5 sem a tabela" "PRE FALHOU [tabela]" "DROP TABLE produto_conversao_fornecedor"
  recusa "R6 sem a funcao" "PRE FALHOU [funcao]" "DROP FUNCTION claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)"
  recusa "R7 papel ja sem leitura" "POS FALHOU [leitura]" "REVOKE SELECT ON nfe_lotes_escaneados FROM $P1"
  recusa "R8 ledger reaberto" "POS FALHOU [decisao]" "GRANT INSERT ON nfe_efetivacao_tentativas TO $P1"
  recusa "R9 decisao do aceite reaberta" "POS FALHOU [decisao]" "GRANT INSERT ON nfe_divergencia_aceita TO $P2"
  # Papel ausente: renomeia um (o papel é do cluster) e desfaz.
  novo; P -q -c "ALTER ROLE $P2 RENAME TO x2"
  eq "R10 falta um dos papeis" "$(aplica "$MIG")" "PRE FALHOU [papel]"
  P -q -c "ALTER ROLE x2 RENAME TO $P2"
  # Como o executor real (aplicar_sql): o arquivo inteiro num EXECUTE, com o search_path dele.
  novo; P -q -c "SET search_path = pg_catalog, public, pg_temp" -c "DO \$x\$ BEGIN EXECUTE pg_read_file('$MIG'); END \$x\$" >/dev/null 2>&1 || true
  eq "R11 aplica dentro de um EXECUTE" "$(tenta "$P1" "$F_NF") $(tenta "$P2" "$X_FI") $(tenta "$P2" "SELECT count(*) FROM nfe_recebimentos")" "42501 42501 GRAVOU"
}

if [ "$FALSIFICAR" = 0 ]; then
  antes; recusas; PA=$PASS; FA=$FAIL
  depois "$MIG" "DEPOIS da migration"
  echo "RESULTADO ($LC_ALL): $((PA+PASS)) OK / $((FA+FAIL)) FAIL"
  [ $((FA+FAIL)) -eq 0 ]; exit
fi

controle() { depois "$MIG" "CONTROLE $1 (verdadeira)" > "$WORK/controle.log"; [ "$FAIL" -eq 0 ] || { cat "$WORK/controle.log"; echo "CONTROLE $1 vermelho:$FALHAS"; exit 1; }; echo "  CONTROLE $1 verde ($PASS)"; }
# shellcheck disable=SC2016  # $pos$ é o delimitador do SQL, não variável
SEM_POS='s/DO \$pos\$.*\$pos\$;//s;'
SEM_APP="s/IF v_depois IS DISTINCT FROM v_antes THEN/IF false THEN/;"
# <nome>:<asserts que TÊM de cair>. sem_* tira UM objeto do REVOKE, sem a PÓS (1ª camada); pos_* deixa a PÓS intacta,
# que sozinha tem de abortar o apply (2ª camada).
SABOTAGENS="
sem_nfe_recebimentos:C1
sem_nfe_recebimento_itens:C2
sem_nfe_conferencia_eventos:C3
sem_nfe_conferencia_eventos_anulados:C4
sem_nfe_lotes_escaneados:C5
sem_produto_conversao_fornecedor:C6
sem_recebimento_staff_armazens:C7
sem_registrar_contagem:E1
sem_finalizar_conferencia:E2
sem_anular_evento_pendente:E3
sem_claim_nfe_efetivacao_lock:E4
sem_registrar_intencao_efetivacao_nfe:E5
so_um_papel:C1,C7,E2
revoga_leitura:L1
revoga_o_app:D1,D2,D3,D4,D5
pos_pega_tabela:B0
pos_pega_funcao:B0
pos_pega_so_um_papel:B0
pos_pega_leitura:B0
pos_pega_o_app:B0
"
script_de() { # <nome> → o script perl -0 da sabotagem
  local o="${1#sem_}"
  case "$1" in
    so_um_papel) echo "$SEM_POS s/, 'sandbox_exec_fzvklzpomgnyikkfkzai'\\]/]/";;
    revoga_leitura) echo "$SEM_POS s/REVOKE INSERT ON TABLE/REVOKE ALL ON TABLE/";;
    revoga_o_app) echo "$SEM_POS $SEM_APP s/ARRAY\\['sandbox_exec',/ARRAY['authenticated', 'service_role', 'sandbox_exec',/";;
    pos_pega_tabela) echo "s/REVOKE INSERT ON TABLE/REVOKE UPDATE ON TABLE/";;
    pos_pega_funcao) echo "s/(EXECUTE format\\('REVOKE EXECUTE[^;]*;)/NULL;/";;
    pos_pega_so_um_papel) echo "s/, 'sandbox_exec_fzvklzpomgnyikkfkzai'\\]/]/";;
    pos_pega_leitura) echo "s/REVOKE INSERT ON TABLE/REVOKE ALL ON TABLE/";;
    pos_pega_o_app) echo "s/(format\\('REVOKE INSERT ON TABLE %s FROM %I)'/\$1, service_role'/";;
    sem_nfe_*|sem_produto_*|sem_recebimento_*) printf '%s\n' "$SEM_POS s/FOREACH v_obj IN ARRAY c_tabelas LOOP\\n      EXECUTE/FOREACH v_obj IN ARRAY array_remove(c_tabelas, 'public.$o') LOOP\\n      EXECUTE/";;
    sem_*) printf '%s\n' "$SEM_POS s/(EXECUTE format\\('REVOKE EXECUTE[^;]*;)/IF v_obj NOT LIKE '%$o%' THEN \$1 END IF;/";;
  esac
}
V=0; F=0
sem_dente() { echo "SEM DENTE $1"; F=$((F+1)); }
controle inicial
for sab in $SABOTAGENS; do
  nome="${sab%%:*}"; verm="${sab#*:}"; arq="$WORK/sab-$nome.sql"; log="$WORK/sab-$nome.log"
  perl -0pe "$(script_de "$nome")" "$MIG" > "$arq"
  if cmp -s "$arq" "$MIG"; then sem_dente "$nome: a sabotagem não mudou o arquivo"; continue; fi
  depois "$arq" "SABOTAGEM $nome" > "$log"
  # Sem a PÓS o arquivo tem de APLICAR: senão o vermelho viria de um SQL quebrado, e não da camada sabotada.
  case "$nome" in pos_*) ;; *) grep -q '^  ok   B0 ' "$log" || { sem_dente "$nome: não aplicou"; continue; };; esac
  faltou=""
  for a in ${verm//,/ }; do grep -q "^  FAIL $a " "$log" || faltou="$faltou $a"; done
  if [ -n "$faltou" ]; then sem_dente "$nome: ficou verde$faltou"; continue; fi
  V=$((V+1)); echo "  VERMELHA $nome — caíram:$(grep -oE '^  FAIL [A-Z][0-9]+' "$log" | sort -u | awk '{printf " "$2}')"
done
controle final
echo "SABOTAGENS: $V vermelhas / $F falhas"
[ "$F" -eq 0 ]
