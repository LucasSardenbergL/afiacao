#!/usr/bin/env bash
# PROVA PG17 — db/2026-12-01-fin-movimentos-chave-legada.sql
#   bash db/test-fin-movimentos-chave-legada.sh > /tmp/t.log 2>&1; echo $?
#   LC_ALL=pt_BR.UTF-8 bash db/test-fin-movimentos-chave-legada.sh
# Cenários (cada um num banco novo, script aplicado em UMA transação, como o db:aplicar):
#   A  4 duplicatas de chave legada COM gêmea idêntica + linhas válidas ⇒ arquiva e remove as 4,
#      gêmeas e válidas intactas, constraint VALIDADA, re-rodar é no-op
#   B  violadora SEM gêmea           ⇒ aborta CHAVE_LEGADA_SOBRA, nada removido
#   C  gêmea com VALOR diferente     ⇒ aborta CHAVE_LEGADA_SOBRA, nada removido
#   D  duplicata CONCILIADA          ⇒ aborta CHAVE_LEGADA_SOBRA, nada removido
#   E  2 legadas da mesma baixa, sem chave certa ⇒ aborta, nada removido
# Falsificação na MESMA invocação: CONTROLE (script real) verde; cada sabotagem (cópia em tmpdir) vermelha.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5471}"
TMP="$(mktemp -d "/tmp/pgtest-chave-legada.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

REAL="$REPO_ROOT/db/2026-12-01-fin-movimentos-chave-legada.sql"
[ -f "$REAL" ] || { echo "script ausente: $REAL"; exit 2; }

DB=""
N=0
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

novo_banco() {
  N=$((N+1)); DB="t$N"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q <<'SQL'
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov bigint, omie_ncodbaixa bigint,
  data_movimento date, categoria_descricao text, natureza text, valor numeric, ausente_omie_desde timestamptz);
CREATE TABLE public.fin_conciliacao (id serial PRIMARY KEY, mov_id uuid REFERENCES public.fin_movimentacoes(id));
CREATE TABLE public.fin_movimentacoes_ausentes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov text, data_movimento date, categoria_descricao text,
  natureza text, valor numeric, ausente_omie_desde timestamptz NOT NULL, arquivado_em timestamptz NOT NULL DEFAULT now(),
  ciclo_iniciado_em timestamptz NOT NULL, linha jsonb NOT NULL);
-- base comum: válidas (movimento sem baixa e baixa de chave certa) + 1 de outra empresa
INSERT INTO public.fin_movimentacoes VALUES
  ('00000000-0000-0000-0000-000000000001','oben',111,NULL,'2026-09-10','CC','BAXR',10,NULL),
  ('00000000-0000-0000-0000-000000000002','colacor',-500,500,'2026-09-10','CC','BAXP',20,NULL);
-- a constraint de PROD, criada NOT VALID depois do legado
SQL
}

com_constraint() {
  P -q <<'SQL'
ALTER TABLE public.fin_movimentacoes ADD CONSTRAINT fin_movimentacoes_chave_baixa CHECK (
  ((omie_ncodbaixa IS NULL) AND (omie_ncodmov >= 0))
  OR ((omie_ncodbaixa IS NOT NULL) AND (omie_ncodbaixa > 0) AND (omie_ncodmov = (- omie_ncodbaixa)))) NOT VALID;
SQL
}

# gêmea de chave certa + duplicata legada (chave hash) da mesma baixa
par() { # $1 sufixo, $2 baixa, $3 valor_gemea, $4 valor_legada, $5 data
  P -q -c "INSERT INTO public.fin_movimentacoes VALUES
    ('00000000-0000-0000-0001-0000000000$1','oben',-$2,$2,'$5','CC','BAXR',$3,NULL),
    ('00000000-0000-0000-0002-0000000000$1','oben',43${2},$2,'$5','CC','BAXR',$4,NULL);"
}

aplicar() { P -q --single-transaction -f "$1" > "$TMP/apl.log" 2>&1; }

FALHAS=0
ok()   { echo "ok   $1"; }
nok()  { echo "FALHOU $1"; FALHAS=$((FALHAS+1)); }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 (esperado [$3], veio [$2])"; fi; }

suite() { # $1 = script sob teste
  local S="$1"
  FALHAS=0

  # ── A: 4 duplicatas com gêmea ⇒ saem, arquivadas; constraint validada; idempotente
  novo_banco; par 11 12184220737 1502.40 1502.40 2026-09-15; par 12 12199255779 1531.20 1531.20 2026-10-20
  par 13 12184895886 398.50 398.50 2026-09-18; par 14 12188202613 398.50 398.50 2026-09-24; com_constraint
  if aplicar "$S"; then ok "A aplica"; else nok "A aplica ($(head -c 300 "$TMP/apl.log"))"; fi
  eq "A legadas removidas" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE id::text LIKE '00000000-0000-0000-0002-%'")" 0
  eq "A gemeas intactas" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE id::text LIKE '00000000-0000-0000-0001-%'")" 4
  eq "A validas intactas" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE id::text LIKE '00000000-0000-0000-0000-%'")" 2
  eq "A arquivo com linha e valor" "$(Pq -c "SELECT count(*)||'/'||sum(valor)||'/'||count(*) FILTER (WHERE linha->>'omie_ncodbaixa' IS NOT NULL) FROM fin_movimentacoes_ausentes")" "4/3830.60/4"
  eq "A constraint validada" "$(Pq -c "SELECT convalidated FROM pg_constraint WHERE conname='fin_movimentacoes_chave_baixa'")" t
  if aplicar "$S"; then ok "A re-rodar"; else nok "A re-rodar"; fi
  eq "A re-rodar sem efeito" "$(Pq -c "SELECT (SELECT count(*) FROM fin_movimentacoes)||'/'||(SELECT count(*) FROM fin_movimentacoes_ausentes)")" "6/4"

  # ── B: violadora sem gêmea ⇒ aborta pela marca, nada sai
  novo_banco; par 21 900 50 50 2026-09-01; P -q -c "DELETE FROM fin_movimentacoes WHERE id='00000000-0000-0000-0001-000000000021'"
  par 22 901 60 60 2026-09-02; com_constraint
  if aplicar "$S"; then nok "B devia abortar"; else ok "B aborta"; fi
  eq "B marca CHAVE_LEGADA_SOBRA" "$(grep -c 'ERROR:  CHAVE_LEGADA_SOBRA' "$TMP/apl.log" || true)" 1
  eq "B nada removido" "$(Pq -c "SELECT (SELECT count(*) FROM fin_movimentacoes)||'/'||(SELECT count(*) FROM fin_movimentacoes_ausentes)")" "5/0"

  # ── C: gêmea com valor diferente ⇒ não é duplicata provada
  novo_banco; par 31 902 70 71 2026-09-03; com_constraint
  if aplicar "$S"; then nok "C devia abortar"; else ok "C aborta"; fi
  eq "C marca CHAVE_LEGADA_SOBRA" "$(grep -c 'ERROR:  CHAVE_LEGADA_SOBRA' "$TMP/apl.log" || true)" 1
  eq "C nada removido" "$(Pq -c "SELECT (SELECT count(*) FROM fin_movimentacoes)||'/'||(SELECT count(*) FROM fin_movimentacoes_ausentes)")" "4/0"

  # ── D: duplicata conciliada ⇒ fica (e por isso aborta)
  novo_banco; par 41 903 80 80 2026-09-04
  P -q -c "INSERT INTO fin_conciliacao (mov_id) VALUES ('00000000-0000-0000-0002-000000000041')"; com_constraint
  if aplicar "$S"; then nok "D devia abortar"; else ok "D aborta"; fi
  eq "D marca CHAVE_LEGADA_SOBRA" "$(grep -c 'ERROR:  CHAVE_LEGADA_SOBRA' "$TMP/apl.log" || true)" 1
  eq "D nada removido" "$(Pq -c "SELECT (SELECT count(*) FROM fin_movimentacoes)||'/'||(SELECT count(*) FROM fin_movimentacoes_ausentes)")" "4/0"

  # ── E: duas legadas da MESMA baixa, nenhuma de chave certa ⇒ uma não é gêmea da outra
  novo_banco; par 51 904 90 90 2026-09-05
  P -q -c "UPDATE fin_movimentacoes SET omie_ncodmov = 77 WHERE id='00000000-0000-0000-0001-000000000051'"; com_constraint
  if aplicar "$S"; then nok "E devia abortar"; else ok "E aborta"; fi
  eq "E marca CHAVE_LEGADA_SOBRA" "$(grep -c 'ERROR:  CHAVE_LEGADA_SOBRA' "$TMP/apl.log" || true)" 1
  eq "E nada removido" "$(Pq -c "SELECT (SELECT count(*) FROM fin_movimentacoes)||'/'||(SELECT count(*) FROM fin_movimentacoes_ausentes)")" "4/0"

  return "$FALHAS"
}

echo "== CONTROLE (script real)"
if suite "$REAL"; then echo "CONTROLE_VERDE"; else echo "CONTROLE VERMELHO — a prova não vale"; exit 1; fi

# sabotagens: cada uma tem de deixar a suíte VERMELHA
sabotar() { # $1 nome, $2 expressão sed
  local C="$TMP/sab-$1.sql"
  sed "$2" "$REAL" > "$C"
  if cmp -s "$C" "$REAL"; then echo "SABOTAGEM $1 NAO ALTEROU O SCRIPT"; exit 1; fi
  if suite "$C" > "$TMP/sab-$1.log" 2>&1; then echo "SABOTAGEM $1 FICOU VERDE — assert sem dente"; exit 1; fi
  grep -q "^FALHOU" "$TMP/sab-$1.log" || { echo "SABOTAGEM $1 vermelha SEM assert (crash?)"; exit 1; }
  echo "  $1 -> $(grep "^FALHOU" "$TMP/sab-$1.log" | head -1 | cut -c1-90)"
  echo "sabotagem $1: vermelha (ok)"
}
sabotar valor        '/AND g.valor = m.valor/d'
sabotar conciliacao  's/AND NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id = m.id);/;/'
sabotar gemea        's/AND g.omie_ncodmov = -g.omie_ncodbaixa/AND true/'
sabotar sobra        '/CHAVE_LEGADA_SOBRA/s/RAISE EXCEPTION/RAISE NOTICE/'
sabotar validate     '/VALIDATE CONSTRAINT/d'
# shellcheck disable=SC2016  # o $fix$ é literal do SQL, não variável do shell
sabotar arquivo      's/INSERT INTO public.fin_movimentacoes_ausentes/INSERT INTO pg_temp.descarte/; s/^DO \$fix\$/CREATE TEMP TABLE descarte (LIKE public.fin_movimentacoes_ausentes INCLUDING ALL);\nDO $fix$/'

echo "PROVA_CHAVE_LEGADA_OK"
