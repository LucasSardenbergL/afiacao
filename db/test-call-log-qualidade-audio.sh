#!/usr/bin/env bash
# Prova PG17 da migration 20261213180719_call_log_qualidade_audio (telefonia Fase 6, G2, PR 6.2).
#
# CONTROLE (precisa ficar verde ANTES de qualquer sabotagem, na MESMA invocação):
#   A1 apply sobre o stub do call_log (policies de PROD) passa
#   A2 re-apply passa (idempotente)
#   A3 vendedora grava resumo (objeto com "v") + instante na PRÓPRIA linha → 1 linha
#   A4 resumo que não é objeto (array) → 23514 (check_violation); outra SQLSTATE propaga
#   A5 objeto sem a chave "v" → 23514
#   A6 resumo sem instante → 23514
#   A7 resumo acima do teto de tamanho → 23514
#   A8 vendedora tenta gravar na linha de OUTRA → 0 linhas (RLS own update)
# FALSIFICAÇÃO (uma camada por vez, banco novo cada, cópia sabotada da migration):
#   F1 forma vira "só objeto" (sem exigir v) → só A5 vermelho
#   F2 forma vira true                       → A4 e A5 vermelhos
#   F3 par resumo/instante vira true         → só A6 vermelho
#   F4 teto de tamanho vira true             → só A7 vermelho
#   F5 guarda de existência erra o nome      → só A2 vermelho (re-apply recria → 42710)
#   F6 CHECK nasce com outro nome            → A1 vermelho pela PÓS (POS_QUALIDADE_AUDIO_FALHOU)
#
#   LC_ALL=C bash db/test-call-log-qualidade-audio.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261213180719_call_log_qualidade_audio.sql"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-qualidade-audio.XXXXXX")"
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

# Roda A1..A8 num banco novo com a migration $1; imprime um veredito por linha (A1:ok / A1:falhou).
avaliar() {
  local mig="$1" db="p_$RANDOM$RANDOM"
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  stub "$db"

  if sql "$db" -f "$mig" >"$DIR/apply.log" 2>&1; then echo "A1:ok"; else echo "A1:falhou $(grep -o 'POS_[A-Z_]*' "$DIR/apply.log" | head -1)"; return; fi
  if sql "$db" -f "$mig" >/dev/null 2>&1; then echo "A2:ok"; else echo "A2:falhou"; fi

  local n
  n=$(como_a "$db" "WITH u AS (UPDATE public.call_log SET qualidade_audio = jsonb_build_object('v', 1, 'envio', jsonb_build_object('bytes', 1000, 'pacotes', 50), 'recebimento', jsonb_build_object('bytes', 900, 'pacotes', 45, 'perdidos', 1, 'jitterMs', 12), 'rttMs', 80), qualidade_registrada_em = now() WHERE id = '$LINHA_A' RETURNING 1) SELECT count(*) FROM u;" 2>/dev/null || echo erro)
  [ "$n" = "1" ] && echo "A3:ok" || echo "A3:falhou ($n)"

  # Negativos: capturam SÓ a check_violation (23514); outra SQLSTATE propaga e o marcador não sai.
  negativo() { # rotulo set-clause
    if como_a "$db" "DO \$\$ BEGIN
        UPDATE public.call_log SET $2 WHERE id = '$LINHA_A';
        RAISE EXCEPTION 'ACEITOU';
      EXCEPTION WHEN check_violation THEN NULL; END \$\$; SELECT '$1-MARCADOR';" 2>/dev/null | grep -qx "$1-MARCADOR"; then
      echo "$1:ok"; else echo "$1:falhou"; fi
  }
  negativo A4 "qualidade_audio = '[1,2]'::jsonb, qualidade_registrada_em = now()"
  negativo A5 "qualidade_audio = '{\"envio\":{}}'::jsonb, qualidade_registrada_em = now()"
  negativo A6 "qualidade_audio = '{\"v\":1}'::jsonb, qualidade_registrada_em = NULL"
  negativo A7 "qualidade_audio = jsonb_build_object('v', 1, 'lixo', repeat(md5(random()::text), 200)), qualidade_registrada_em = now()"

  n=$(como_a "$db" "WITH u AS (UPDATE public.call_log SET qualidade_audio = '{\"v\":1}'::jsonb, qualidade_registrada_em = now() WHERE id = '$LINHA_B' RETURNING 1) SELECT count(*) FROM u;" 2>/dev/null || echo erro)
  local b
  b=$(sql "$db" -c "SELECT coalesce(qualidade_audio::text, 'NULL') FROM public.call_log WHERE id = '$LINHA_B';")
  [ "$n" = "0" ] && [ "$b" = "NULL" ] && echo "A8:ok" || echo "A8:falhou ($n/$b)"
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

echo "== F1 forma não exige a chave v"
S=$(sabotar f1 "(jsonb_typeof(qualidade_audio) = 'object' AND qualidade_audio ? 'v')" "(jsonb_typeof(qualidade_audio) = 'object')")
conferir "F1" "A5" "$(avaliar "$S")"

echo "== F2 forma vira true"
S=$(sabotar f2 "CHECK (qualidade_audio IS NULL
             OR (jsonb_typeof(qualidade_audio) = 'object' AND qualidade_audio ? 'v'))" "CHECK (true)")
conferir "F2" "A4 A5" "$(avaliar "$S")"

echo "== F3 par resumo/instante vira true"
S=$(sabotar f3 "CHECK ((qualidade_audio IS NULL) = (qualidade_registrada_em IS NULL))" "CHECK (true)")
conferir "F3" "A6" "$(avaliar "$S")"

echo "== F4 teto de tamanho vira true"
S=$(sabotar f4 "CHECK (qualidade_audio IS NULL OR pg_column_size(qualidade_audio) <= 2048)" "CHECK (true)")
conferir "F4" "A7" "$(avaliar "$S")"

echo "== F5 guarda de existência procura o nome errado"
S=$(sabotar f5 "AND conname = 'call_log_qualidade_audio_forma'
  ) THEN" "AND conname = 'nome_que_nao_existe'
  ) THEN")
conferir "F5" "A2" "$(avaliar "$S")"

echo "== F6 CHECK nasce com outro nome (a PÓS tem que abortar o apply)"
S=$(sabotar f6 "ADD CONSTRAINT call_log_qualidade_com_instante" "ADD CONSTRAINT call_log_par_outro_nome")
SAIDA=$(avaliar "$S")
if echo "$SAIDA" | grep -q '^A1:falhou POS_QUALIDADE_AUDIO_FALHOU'; then ok "F6 (A1 abortado pela PÓS)"; else nok "F6: $SAIDA"; fi

echo "== CONTROLE FINAL"
conferir "controle final" "" "$(avaliar "$MIG")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "PROVA-QUALIDADE-AUDIO-OK"
[ "$FAIL" -eq 0 ]
