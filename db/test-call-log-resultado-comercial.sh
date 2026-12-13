#!/usr/bin/env bash
# Prova PG17 da migration 20261213155447_call_log_resultado_comercial (telefonia Fase 5, E6, PR 5.3).
#
# CONTROLE (precisa ficar verde ANTES de qualquer sabotagem, na MESMA invocação):
#   A1 apply sobre o stub do call_log (policies de PROD) passa
#   A2 re-apply passa (idempotente)
#   A3 vendedora grava resultado + instante na PRÓPRIA linha → 1 linha
#   A4 valor fora do vocabulário → 23514 (check_violation); qualquer outra SQLSTATE propaga
#   A5 resultado sem instante → 23514
#   A6 vendedora tenta gravar na linha de OUTRA → 0 linhas (RLS own update)
#   A7 limpar os dois juntos (desfazer) → 1 linha
# FALSIFICAÇÃO (uma camada por vez, banco novo cada, cópia sabotada da migration):
#   F1 CHECK do vocabulário vira true     → só A4 vermelho
#   F2 CHECK do par vira true             → só A5 vermelho
#   F3 guarda de existência do CHECK erra → só A2 vermelho (re-apply recria → 42710)
#   F4 CHECK nasce com outro nome          → A1 vermelho pela PÓS (POS_RESULTADO_COMERCIAL_FALHOU)
#
#   LC_ALL=C bash db/test-call-log-resultado-comercial.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261213155447_call_log_resultado_comercial.sql"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-resultado-comercial.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;" >/dev/null

VEND_A='aaaaaaaa-0000-0000-0000-000000000001'
VEND_B='bbbbbbbb-0000-0000-0000-000000000002'
LINHA_A='11111111-0000-0000-0000-000000000001'
LINHA_B='22222222-0000-0000-0000-000000000002'

# Stub mínimo: auth.uid() pelo GUC do PostgREST e as policies do call_log como estão em PROD
# (psql-ro 2026-12-13: own select/update por farmer_id = auth.uid()).
stub() {
  sql "$1" <<SQL >/dev/null
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE
  AS \$\$ SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid \$\$;
GRANT USAGE ON SCHEMA auth TO authenticated;
CREATE TABLE public.call_log (
  id uuid PRIMARY KEY,
  farmer_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'ended'
);
ALTER TABLE public.call_log ENABLE ROW LEVEL SECURITY;
CREATE POLICY "call_log own select" ON public.call_log FOR SELECT USING (farmer_id = auth.uid());
CREATE POLICY "call_log own update" ON public.call_log FOR UPDATE USING (farmer_id = auth.uid());
GRANT SELECT, UPDATE ON public.call_log TO authenticated;
INSERT INTO public.call_log (id, farmer_id) VALUES ('$LINHA_A', '$VEND_A'), ('$LINHA_B', '$VEND_B');
SQL
}

# Como a vendedora A (papel authenticated + GUC), devolve a saída do SQL dado.
como_a() {
  sql "$1" -c "SET ROLE authenticated; SET request.jwt.claim.sub = '$VEND_A';" -c "$2"
}

# Roda A1..A7 num banco novo com a migration $1; imprime um veredito por linha (A1:ok / A1:falhou).
avaliar() {
  local mig="$1" db="p_$RANDOM$RANDOM"
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  stub "$db"

  if sql "$db" -f "$mig" >"$DIR/apply.log" 2>&1; then echo "A1:ok"; else echo "A1:falhou $(grep -o 'POS_[A-Z_]*' "$DIR/apply.log" | head -1)"; return; fi
  if sql "$db" -f "$mig" >/dev/null 2>&1; then echo "A2:ok"; else echo "A2:falhou"; fi

  local n
  n=$(como_a "$db" "WITH u AS (UPDATE public.call_log SET resultado_comercial = 'venda_realizada', resultado_registrado_em = now() WHERE id = '$LINHA_A' RETURNING 1) SELECT count(*) FROM u;" 2>/dev/null || echo erro)
  [ "$n" = "1" ] && echo "A3:ok" || echo "A3:falhou ($n)"

  # Negativos: capturam SÓ a check_violation (23514); outra SQLSTATE propaga e o marcador não sai.
  if como_a "$db" "DO \$\$ BEGIN
      UPDATE public.call_log SET resultado_comercial = 'vendeu', resultado_registrado_em = now() WHERE id = '$LINHA_A';
      RAISE EXCEPTION 'VOCAB_ACEITOU';
    EXCEPTION WHEN check_violation THEN NULL; END \$\$; SELECT 'A4-MARCADOR';" 2>/dev/null | grep -qx 'A4-MARCADOR'; then
    echo "A4:ok"; else echo "A4:falhou"; fi

  if como_a "$db" "DO \$\$ BEGIN
      UPDATE public.call_log SET resultado_comercial = 'sem_interesse', resultado_registrado_em = NULL WHERE id = '$LINHA_A';
      RAISE EXCEPTION 'PAR_ACEITOU';
    EXCEPTION WHEN check_violation THEN NULL; END \$\$; SELECT 'A5-MARCADOR';" 2>/dev/null | grep -qx 'A5-MARCADOR'; then
    echo "A5:ok"; else echo "A5:falhou"; fi

  n=$(como_a "$db" "WITH u AS (UPDATE public.call_log SET resultado_comercial = 'nao_atendeu', resultado_registrado_em = now() WHERE id = '$LINHA_B' RETURNING 1) SELECT count(*) FROM u;" 2>/dev/null || echo erro)
  local b
  b=$(sql "$db" -c "SELECT coalesce(resultado_comercial, 'NULL') FROM public.call_log WHERE id = '$LINHA_B';")
  [ "$n" = "0" ] && [ "$b" = "NULL" ] && echo "A6:ok" || echo "A6:falhou ($n/$b)"

  n=$(como_a "$db" "WITH u AS (UPDATE public.call_log SET resultado_comercial = NULL, resultado_registrado_em = NULL WHERE id = '$LINHA_A' RETURNING 1) SELECT count(*) FROM u;" 2>/dev/null || echo erro)
  [ "$n" = "1" ] && echo "A7:ok" || echo "A7:falhou ($n)"
}

# Cópia da migration com UMA troca literal (que precisa existir exatamente uma vez).
sabotar() {
  local saida="$DIR/sab_$1.sql"
  python3 - "$MIG" "$saida" "$2" "$3" <<'PY'
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src).read()
assert s.count(old) == 1, f"padrao achado {s.count(old)}x: {old!r}"
open(dst, "w").write(s.replace(old, new))
PY
  echo "$saida"
}

# Confere: todos os A* do controle ok; numa sabotagem, só o esperado falhou.
conferir() {
  local rotulo="$1" esperado="$2" saida="$3" falhas
  falhas=$(echo "$saida" | { grep ':falhou' || true; } | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')
  if [ "$falhas" = "$esperado" ]; then ok "$rotulo (vermelho: ${esperado:-nenhum})"; else nok "$rotulo esperava '${esperado:-nenhum}', veio '${falhas:-nenhum}'"; echo "    ${saida//$'\n'/$'\n    '}"; fi
}

echo "== CONTROLE"
SAIDA=$(avaliar "$MIG"); echo "  ${SAIDA//$'\n'/$'\n  '}"
conferir "controle" "" "$SAIDA"

echo "== F1 vocabulário vira true"
S=$(sabotar f1 "CHECK (resultado_comercial IS NULL OR resultado_comercial IN (" "CHECK (true OR resultado_comercial IN (")
conferir "F1" "A4" "$(avaliar "$S")"

echo "== F2 par resultado/instante vira true"
S=$(sabotar f2 "CHECK ((resultado_comercial IS NULL) = (resultado_registrado_em IS NULL))" "CHECK (true)")
conferir "F2" "A5" "$(avaliar "$S")"

echo "== F3 guarda de existência procura o nome errado"
S=$(sabotar f3 "AND conname = 'call_log_resultado_comercial_valido'
  ) THEN" "AND conname = 'nome_que_nao_existe'
  ) THEN")
conferir "F3" "A2" "$(avaliar "$S")"

echo "== F4 CHECK nasce com outro nome (a PÓS tem que abortar o apply)"
S=$(sabotar f4 "ADD CONSTRAINT call_log_resultado_com_instante" "ADD CONSTRAINT call_log_par_outro_nome")
SAIDA=$(avaliar "$S")
if echo "$SAIDA" | grep -q '^A1:falhou POS_RESULTADO_COMERCIAL_FALHOU'; then ok "F4 (A1 abortado pela PÓS)"; else nok "F4: $SAIDA"; fi

echo "== CONTROLE FINAL"
conferir "controle final" "" "$(avaliar "$MIG")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "PROVA-RESULTADO-COMERCIAL-OK"
[ "$FAIL" -eq 0 ]
