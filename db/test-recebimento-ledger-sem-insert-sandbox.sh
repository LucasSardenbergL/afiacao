#!/usr/bin/env bash
# Prova PG17 de db/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql, com LOGIN REAL de sandbox_exec*.
# ANTES da migration: a forja passa e tem efeito. DEPOIS: 42501, com a leitura e a edge preservadas.
#   bash db/test-recebimento-ledger-sem-insert-sandbox.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
# A fixture é a do C2b-i (mesma tabela, guardas e default ACL da prod): reusada até o marcador `suite() {`.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql"
BASE="$RAIZ/db/test-recebimento-1-5-c2b-i-coordenacao.sh"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
for f in "$MIG" "$BASE"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
grep -q '^suite() {' "$BASE" || { echo "INFRA: marcador da fixture sumiu de $BASE"; exit 3; }
export PGPORT_TEST="${PGPORT_TEST:-5514}"
PRELUDIO="$(mktemp /tmp/ledger-sandbox-preludio.XXXXXX)"
sed -e '/^suite() {/,$d' -e "s|^REPO_ROOT=.*|REPO_ROOT=\"$RAIZ\"|" -e "s|^SLUG=.*|SLUG=\"ledger-sandbox-$PGPORT_TEST\"|" "$BASE" > "$PRELUDIO"
set --
# shellcheck disable=SC1090  # prelúdio extraído do teste do C2b-i, acima
. "$PRELUDIO"
rm -f "$PRELUDIO"
# shellcheck disable=SC2153  # A1, A3, OB… vêm do prelúdio
: "${A1:?INFRA: prelúdio sem A1}" "${A3:?INFRA: prelúdio sem A3}" "${SQL_REAL:?INFRA: prelúdio sem SQL_REAL}"

P1=sandbox_exec; P2=sandbox_exec_fzvklzpomgnyikkfkzai
base_db
PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$SQL_REAL" >/dev/null
# Atributos da prod (psql-ro 2026-12-22): LOGIN + BYPASSRLS, sem superuser nem membership.
P -q -c "ALTER ROLE $P1 LOGIN BYPASSRLS" -c "ALTER ROLE $P2 LOGIN BYPASSRLS"
# A1: a execução e1 pediu Alterar e Concluir e ficou com a consulta PENDENTE.
E1="$(ex 1)"; E2="$(ex 2)"
res "$A1" >/dev/null; pend "$A1" "$E1"
S "SELECT $(INT 1 "$E1" alterar_recebimento "$(DET 1 "$AR")")" >/dev/null
S "SELECT $(INT 1 "$E1" concluir_recebimento "$(DET 1 "$CR")")" >/dev/null
P -q -c "$SEM_TRG" -c "UPDATE nfe_efetivacao_tentativas SET created_at = created_at - interval '2 hours'" -c "$COM_TRG"
solta "$A1"
CENARIO="$(Pq -c "SELECT count(*) FILTER (WHERE fase='intencao') || ':' || count(*) FILTER (WHERE operacao='consulta_pendente') FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$A1")"
[ "$CENARIO" = "2:1" ] || { echo "INFRA: cenário esperado 2:1, veio $CENARIO"; exit 3; }
DBN=postgres P -q -c "ALTER DATABASE prove RENAME TO molde"

novo() { DBN=postgres P -q -c "SET client_min_messages=warning" -c "DROP DATABASE IF EXISTS prove" -c "CREATE DATABASE prove TEMPLATE molde"; }
como() { "$PGBIN/psql" -X -qtA -v VERBOSITY=verbose -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U "$1" -d prove -c "$2" 2>&1 || true; }
passa() { local o; o="$(como "$2" "$3 RETURNING 'GRAVOU'")"; case "$o" in *GRAVOU*) ok "$1";; *) bad "$1" "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-160)";; esac; }
# Só a SQLSTATE: "ERROR" é traduzido no pt_BR.
nega() { local o; o="$(como "$2" "$4")"; case "$o" in *":  $3:"*) ok "$1 (SQLSTATE $3)";; *) bad "$1" "esperava $3, veio: $(printf '%s' "$o" | tr '\n' ' ' | cut -c1-160)";; esac; }
L() { echo "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($A1, '$1', true, 'resultado', ${2:-NULL}, ${3:-NULL}, ${4:-NULL})"; }
JE="jsonb_build_object('execucao','$E1','epoca',1)"
CONC="(SELECT id FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$A1 AND operacao='concluir_recebimento' AND fase='intencao')"
F_REC="$(L reconciliado)"; F_VIS="$(L omie_recebida_vista)"; F_ALT="$(L alterar_recebimento)"
F_RES="$(L consulta_resolvida "$JE" "'$E1'" 1)"
F_CON="$(L concluir_recebimento "$JE || jsonb_build_object('intencao_id',$CONC)" "'$E1'" 1)"
pendencia_vista() { # outra execução toma o lock e lê o estado, como a edge
  res "$A1" >/dev/null; pend "$A1" "$E2"
  S "SELECT count(*) FROM jsonb_array_elements(ler_estado_efetivacao_nfe($A1, $(LK "$A1"), '$E2'::uuid)->'historico') h WHERE h->>'operacao'='consulta_pendente' AND h->'detalhe'->>'execucao'='$E1'"; }

antes() { # linha de base: sem a migration, a forja passa e tem efeito
  local p
  echo "═══ ANTES da migration ═══"
  novo; eq "A0 a pendência alheia é vista pela leitura da edge" "$(pendencia_vista)" "1"
  for p in $P1 $P2; do
    novo
    passa "A1 $p forja reconciliado" "$p" "$F_REC"
    passa "A2 $p forja omie_recebida_vista" "$p" "$F_VIS"
    passa "A3 $p forja resultado de alterar_recebimento" "$p" "$F_ALT"
    passa "A4 $p forja Concluir com sucesso" "$p" "$F_CON"
    passa "A5 $p forja consulta_resolvida" "$p" "$F_RES"
    eq "A6 $p: a pendência SOME da leitura da edge" "$(pendencia_vista)" "0"
  done
}
depois() { # <migration> <rótulo>
  local p o
  PASS=0; FAIL=0; FALHAS=""
  echo "═══ $2 ═══"
  novo
  for o in "B0 aplica" "B1 reaplica (idempotente)"; do
    if PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$1" > "$WORK/mig.log" 2>&1; then ok "$o"; else bad "$o" "$(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-200)"; fi
  done
  for p in $P1 $P2; do
    nega "C1 $p reconciliado" "$p" 42501 "$F_REC"
    nega "C2 $p omie_recebida_vista" "$p" 42501 "$F_VIS"
    nega "C3 $p alterar_recebimento" "$p" 42501 "$F_ALT"
    nega "C4 $p Concluir com sucesso" "$p" 42501 "$F_CON"
    nega "C5 $p consulta_resolvida" "$p" 42501 "$F_RES"
    eq "C6 $p ainda lê o ledger" "$(como "$p" "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$A1")" "3"
  done
  eq "D1 a pendência alheia segue vista pela edge" "$(pendencia_vista)" "1"
  S "$F_RES" >/dev/null
  eq "D2 a edge (service_role) ainda fecha a pendência" "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='consulta_resolvida' AND execucao_id='$E1'")" "1"
  eq "D3 claude_ro ainda lê" "$(Pq -c "SELECT has_table_privilege('claude_ro','nfe_efetivacao_tentativas','SELECT')")" "t"
}

if [ "$FALSIFICAR" = 0 ]; then
  antes; PA=$PASS; FA=$FAIL
  depois "$MIG" "DEPOIS da migration"
  echo "RESULTADO ($LC_ALL): $((PA+PASS)) OK / $((FA+FAIL)) FAIL"
  [ $((FA+FAIL)) -eq 0 ]; exit
fi

V=0; F=0
sabota() { # <nome> <asserts que TÊM de cair (regex)> <script perl -0>
  local arq="$WORK/sab-$1.sql" a
  perl -0pe "$3" "$MIG" > "$arq"
  cmp -s "$arq" "$MIG" && { echo "SABOTAGEM $1 não mudou o arquivo"; F=$((F+1)); return 0; }
  depois "$arq" "SABOTAGEM $1" > "$WORK/sab-$1.log"
  for a in $2; do grep -q "^  FAIL $a" "$WORK/sab-$1.log" || { echo "SEM DENTE $1: $a ficou verde"; F=$((F+1)); return 0; }; done
  V=$((V+1)); echo "  VERMELHA $1 — caíram:$(grep -o '^  FAIL [A-D][0-9]' "$WORK/sab-$1.log" | sort -u | awk '{printf " "$2}')"
}
# shellcheck disable=SC2016  # $pos$ é o delimitador do SQL, não variável
SEM_POS='s/DO \$pos\$.*\$pos\$;//s;'
depois "$MIG" "CONTROLE (verdadeira)"
[ "$FAIL" -eq 0 ] || { echo "CONTROLE vermelho:$FALHAS"; exit 1; }
sabota sem_revoke "C1 C2 C3 C4 C5 D1" "$SEM_POS s/REVOKE INSERT ON/REVOKE UPDATE ON/"
sabota so_um_papel "C1 C5" "$SEM_POS s/, 'sandbox_exec_fzvklzpomgnyikkfkzai'\]/]/"
sabota revoga_leitura "C6" "$SEM_POS s/REVOKE INSERT ON/REVOKE ALL ON/"
sabota revoga_a_edge "D2" "$SEM_POS s/ARRAY\['sandbox_exec',/ARRAY['service_role', 'sandbox_exec',/"
# A PÓS sozinha tem de abortar o apply (sem ela removida).
sabota pos_pega_sem_revoke "B0" "s/REVOKE INSERT ON/REVOKE UPDATE ON/"
sabota pos_pega_so_um_papel "B0" "s/, 'sandbox_exec_fzvklzpomgnyikkfkzai'\]/]/"
sabota pos_pega_leitura "B0" "s/REVOKE INSERT ON/REVOKE ALL ON/"
sabota pos_pega_edge "B0" "s/ARRAY\['sandbox_exec',/ARRAY['service_role', 'sandbox_exec',/"
echo "SABOTAGENS: $V vermelhas / $F falhas"
[ "$F" -eq 0 ]
