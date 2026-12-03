#!/usr/bin/env bash
# Prova PG17 da PARIDADE TS↔SQL do dono único do total da linha — migration 20261202220000_valor_da_linha_dono_unico
# (Onda 3 da rodada 3 do Novo Pedido, F1). A grade db/fixtures/centavos-grade.tsv é o contrato: a coluna 4 (centavos)
# foi calculada pelo TS canônico (supabase/functions/_shared/centavos-exato.ts) e o vitest
# src/lib/pedido/__tests__/centavos.test.ts confere que front e edge a reproduzem; aqui o SQL tem de reproduzi-la
# EXECUTANDO, com os operandos lidos do TEXTO — exatamente como o Postgres lê o JSON (`(it->>'q')::numeric`).
#
#  A1  denominador: a grade carregou inteira (≥ 6.800 linhas, ≥ 40 negativas, ≥ 1.500 com desconto)
#  A2  zero divergência: valor_da_linha(q,v,d) × 100 = centavos do TS em TODA a grade
#  A3  âncoras dos P0 do Codex (1,10 · 3,02 · 30,23 · −0,01) e soma por linha ≠ round da soma crua
#  A4  STRICT: operando NULL → NULL (ausente ≠ zero); IMMUTABLE
#  A5  ACL: anon e PUBLIC fechadas; authenticated aberta
#  A6  re-apply idempotente (a postcondição roda de novo e passa)
#
#   bash db/test-centavos-paridade.sh > /tmp/t.log 2>&1; echo "exit=$?"
#   bash db/test-centavos-paridade.sh --falsificar
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261202220000_valor_da_linha_dono_unico.sql"
GRADE="$REPO_ROOT/db/fixtures/centavos-grade.tsv"

if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="grade_adulterada:A2 sql_trunc:POST!POS_FALHOU_ANCORAS sql_sem_desconto:POST!POS_FALHOU_ANCORAS sql_nao_strict:POST!POS_FALHOU_ATRIBUTOS sql_acl_aberta:POST!POS_FALHOU_ACL_ANON sql_trunc_sem_post:A2,A3 sql_cru_sem_post:A2"
  LOGDIR="$(mktemp -d "${TMPDIR:-/tmp}/falsifica-centavos-paridade.XXXXXX")"
  echo "══ CONTROLE ══"
  if ! SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1; then
    echo "❌ controle VERMELHO — falsificação abortada (log: $LOGDIR/controle.log)"; tail -15 "$LOGDIR/controle.log"; exit 1
  fi
  grep -q "^FIM-OK centavos-paridade" "$LOGDIR/controle.log" || { echo "❌ controle sem marcador de fim"; exit 1; }
  grep -E "^PASS=[0-9]+ FAIL=0$" "$LOGDIR/controle.log" || { echo "❌ controle sem recibo PASS/FAIL"; exit 1; }
  echo "✅ controle verde"
  falhas=0; n_sab=0
  for par in $SABOTAGENS; do
    s="${par%%:*}"; a="${par#*:}"; n_sab=$((n_sab+1))
    if SABOTAGEM="$s" bash "$0" > "$LOGDIR/$s.log" 2>&1; then
      echo "❌ $s: ficou VERDE (log: $LOGDIR/$s.log)"; falhas=$((falhas+1)); continue
    fi
    if ! grep -q "SABOTAGEM ATIVA: $s" "$LOGDIR/$s.log"; then
      echo "❌ $s: sabotagem NÃO aplicou"; falhas=$((falhas+1)); continue
    fi
    ok=1
    case "$a" in
      *!*) marca="${a#*!}"; marca="${marca//_/ }"
           grep -qF -- "$marca" "$LOGDIR/$s.log" || { ok=0; echo "❌ $s: vermelha, mas NÃO em [$marca] (log: $LOGDIR/$s.log)"; } ;;
      *)   for x in ${a//,/ }; do
             grep -qF -- "FAIL $x " "$LOGDIR/$s.log" || { ok=0; echo "❌ $s: vermelha, mas NÃO em [FAIL $x] (log: $LOGDIR/$s.log)"; }
           done ;;
    esac
    if [ "$ok" -eq 1 ]; then echo "✅ $s: vermelha em [$a]"; else falhas=$((falhas+1)); fi
  done
  echo "SABOTAGENS: $((n_sab - falhas)) vermelhas / $falhas falhas"
  [ "$falhas" -eq 0 ] && exit 0 || exit 1
fi

export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5683}"
LOC="${LOCALE_TESTE:-C}"
export LC_ALL="$LOC" LANG="$LOC"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-centavos-paridade.XXXXXX")"
DATA="$WORK/data"
MIG_USADA="$WORK/mig.sql"
GRADE_USADA="$WORK/grade.tsv"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
cp "$MIG" "$MIG_USADA"
cp "$GRADE" "$GRADE_USADA"

sabotar() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import sys
p, de, para = sys.argv[1:]
s = open(p, encoding="utf-8").read()
if de not in s:
    sys.exit("padrao ausente: " + de)
open(p, "w", encoding="utf-8").write(s.replace(de, para, 1))
PY
}
case "${SABOTAGEM:-}" in
  '') ;;
  grade_adulterada)   sabotar "$GRADE_USADA" $'1.5\t2.01\t0\t302' $'1.5\t2.01\t0\t301' ;;
  sql_trunc)          sabotar "$MIG_USADA" "SELECT round(p_quantidade * p_unitario - p_desconto, 2)" "SELECT trunc(p_quantidade * p_unitario - p_desconto, 2)" ;;
  sql_sem_desconto)   sabotar "$MIG_USADA" "SELECT round(p_quantidade * p_unitario - p_desconto, 2)" "SELECT round(p_quantidade * p_unitario, 2)" ;;
  sql_nao_strict)     sabotar "$MIG_USADA" $'IMMUTABLE\nSTRICT\n' $'IMMUTABLE\n' ;;
  sql_acl_aberta)     sabotar "$MIG_USADA" "REVOKE ALL ON FUNCTION public.valor_da_linha(numeric, numeric, numeric) FROM PUBLIC, anon;" "" ;;
  sql_cru_sem_post)   sabotar "$MIG_USADA" "SELECT round(p_quantidade * p_unitario - p_desconto, 2)" "SELECT CASE WHEN scale(p_desconto) > 2 THEN p_quantidade * p_unitario - p_desconto ELSE round(p_quantidade * p_unitario - p_desconto, 2) END"
                      sabotar "$MIG_USADA" "    RAISE EXCEPTION 'POS FALHOU ANCORAS:" "    RAISE NOTICE 'POS DESLIGADO:" ;;
  sql_trunc_sem_post) sabotar "$MIG_USADA" "SELECT round(p_quantidade * p_unitario - p_desconto, 2)" "SELECT trunc(p_quantidade * p_unitario - p_desconto, 2)"
                      sabotar "$MIG_USADA" "    RAISE EXCEPTION 'POS FALHOU ANCORAS:" "    RAISE NOTICE 'POS DESLIGADO:" ;;
  *) echo "sabotagem desconhecida: $SABOTAGEM"; exit 2 ;;
esac
[ -z "${SABOTAGEM:-}" ] || echo "SABOTAGEM ATIVA: $SABOTAGEM"

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$WORK/pg.log" -w start >/dev/null
P()  { "$PGBIN/psql" -X -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U postgres -d postgres "$@"; }
Pq() { P -qAt "$@"; }

PASS=0; FAIL=0
confere() { # id descricao obtido esperado
  if [ "$3" = "$4" ]; then PASS=$((PASS+1)); echo "PASS $1 $2"; else FAIL=$((FAIL+1)); echo "FAIL $1 $2 — obtido [$3] esperado [$4]"; fi
}

P -q -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN BYPASSRLS;"
P -q -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;"
P -q -f "$MIG_USADA"

P -q -c "CREATE TABLE grade (q text, v text, d text, c bigint);"
P -q -c "\\copy grade FROM '$GRADE_USADA' WITH (FORMAT text)"

# A1 — denominador
confere A1 "grade carregada (linhas ≥ 6800)" "$(Pq -c "SELECT count(*) >= 6800 FROM grade")" "t"
confere A1 "grade tem linhas negativas (≥ 40)" "$(Pq -c "SELECT count(*) FILTER (WHERE c < 0) >= 40 FROM grade")" "t"
confere A1 "grade tem desconto (≥ 1500)" "$(Pq -c "SELECT count(*) FILTER (WHERE d::numeric <> 0) >= 1500 FROM grade")" "t"

# A2 — zero divergência, com as primeiras divergentes no log
DIV="$(Pq -c "SELECT count(*) FROM grade WHERE public.valor_da_linha(q::numeric, v::numeric, d::numeric) * 100 IS DISTINCT FROM c::numeric")"
[ "$DIV" = "0" ] || Pq -c "SELECT q, v, d, c, public.valor_da_linha(q::numeric, v::numeric, d::numeric) FROM grade WHERE public.valor_da_linha(q::numeric, v::numeric, d::numeric) * 100 IS DISTINCT FROM c::numeric LIMIT 5"
confere A2 "divergências SQL × TS na grade inteira" "$DIV" "0"

# A3 — âncoras e a diferença entre somar linhas arredondadas e arredondar a soma crua (caso r3 do Codex)
confere A3 "1,0229 × 1,080262" "$(Pq -c "SELECT public.valor_da_linha(1.0229, 1.080262)")" "1.10"
confere A3 "1,5 × 2,01" "$(Pq -c "SELECT public.valor_da_linha(1.5, 2.01)")" "3.02"
confere A3 "3 × 10,075" "$(Pq -c "SELECT public.valor_da_linha(3, 10.075)")" "30.23"
confere A3 "1 × 0,005 − 0,01 (longe do zero)" "$(Pq -c "SELECT public.valor_da_linha(1, 0.005, 0.01)")" "-0.01"
confere A3 "soma por linha 2×10,0026 + 1×9,9974" "$(Pq -c "SELECT public.valor_da_linha(2, 10.0026) + public.valor_da_linha(1, 9.9974)")" "30.01"
confere A3 "round da soma crua do mesmo pedido difere" "$(Pq -c "SELECT round(2 * 10.0026 + 1 * 9.9974, 2)")" "30.00"

# A4 — STRICT / IMMUTABLE
confere A4 "desconto NULL → NULL" "$(Pq -c "SELECT public.valor_da_linha(1, 1, NULL) IS NULL")" "t"
confere A4 "quantidade NULL → NULL" "$(Pq -c "SELECT public.valor_da_linha(NULL, 1) IS NULL")" "t"
confere A4 "volatilidade" "$(Pq -c "SELECT provolatile FROM pg_proc WHERE oid = 'public.valor_da_linha(numeric,numeric,numeric)'::regprocedure")" "i"

# A5 — ACL
confere A5 "anon não executa" "$(Pq -c "SELECT has_function_privilege('anon', 'public.valor_da_linha(numeric,numeric,numeric)', 'EXECUTE')")" "f"
confere A5 "PUBLIC não executa" "$(Pq -c "SELECT has_function_privilege('public', 'public.valor_da_linha(numeric,numeric,numeric)', 'EXECUTE')")" "f"
confere A5 "authenticated executa" "$(Pq -c "SELECT has_function_privilege('authenticated', 'public.valor_da_linha(numeric,numeric,numeric)', 'EXECUTE')")" "t"

confere A5 "service_role executa" "$(Pq -c "SELECT has_function_privilege('service_role', 'public.valor_da_linha(numeric,numeric,numeric)', 'EXECUTE')")" "t"
# A4b — chave de desconto AUSENTE no JSON chega como NULL e a linha é NULL (quem lê a chave decide o default antes)
confere A4 "chave discount ausente → linha NULL" "$(Pq -c "SELECT public.valor_da_linha(1, 10, ('{}'::jsonb->>'discount')::numeric) IS NULL")" "t"

# A6 — re-apply idempotente
if P -q -f "$MIG_USADA" > "$WORK/reapply.log" 2>&1; then confere A6 "re-apply" "ok" "ok"; else cat "$WORK/reapply.log"; confere A6 "re-apply" "erro" "ok"; fi

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "FIM-OK centavos-paridade"
