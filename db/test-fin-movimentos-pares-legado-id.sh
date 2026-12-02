#!/usr/bin/env bash
# PROVA PG17 — db/2026-12-02-fin-movimentos-pares-legado-id.sql
#   bash db/test-fin-movimentos-pares-legado-id.sh > /tmp/t.log 2>&1; echo $?
#   LC_ALL=pt_BR.UTF-8 bash db/test-fin-movimentos-pares-legado-id.sh
# Cenários (cada um num banco novo, script aplicado em UMA transação, como o db:aplicar):
#   A  os 9 pares da lista + linhas alheias ⇒ arquiva e remove os 9 legados, gêmeas e alheias intactas
#      (incluindo um legado PARECIDO fora da lista), re-rodar é no-op
#   B  uma gêmea com VALOR diferente      ⇒ aborta PARES_LEGADO_GUARDA, nada removido
#   C  um legado CONCILIADO               ⇒ aborta PARES_LEGADO_GUARDA, nada removido
#   D  um legado ausente e NÃO arquivado  ⇒ aborta PARES_LEGADO_SUMIU, nada removido
#   E  uma gêmea de OUTRA conta           ⇒ aborta PARES_LEGADO_GUARDA, nada removido
#   F  legado E gêmea com o MESMO valor alterado (≠ medido) ⇒ aborta PARES_LEGADO_GUARDA
#   G  arquivo ANTIGO com o mesmo UUID do legado ⇒ aborta PARES_LEGADO_ARQUIVO_PREEXISTENTE
#   H  gêmea movida para OUTRA empresa (contagem global seguiria 9) ⇒ aborta, nada removido
#   I  re-rodada com legado ausente e arquivo SEM a marca desta correção ⇒ aborta PARES_LEGADO_SUMIU
# Falsificação na MESMA invocação: CONTROLE (script real) verde; cada sabotagem (cópia em tmpdir) vermelha.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5472}"
TMP="$(mktemp -d "/tmp/pgtest-pares-legado.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

REAL="$REPO_ROOT/db/2026-12-02-fin-movimentos-pares-legado-id.sql"
[ -f "$REAL" ] || { echo "script ausente: $REAL"; exit 2; }

DB=""
N=0
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

# Os 9 pares MEDIDOS em prod (company|legado|baixa|titulo|natureza|data|valor|conta).
PARES="colacor|7454513419140241416|5156027691|5156027673|MANP|2026-03-11|0.00|394054131
colacor|4080250039216062438|5171185006|5169700113|BAXP|2026-06-08|200.61|394054131
colacor_sc|6499338934549467987|4062733386|4062733345|BAXP|2026-05-15|283.00|3556818698
colacor_sc|4894323215764072407|4075327911|4072341688|BAXP|2026-06-15|308.00|3556818698
oben|6932200058063934839|12060658355|12060658303|BAXR|2026-03-05|422.45|8713019941
oben|7672895180629362719|12101791399|12098537601|BAXR|2026-06-11|114.00|8686372969
oben|7716470428577343696|12098847490|12098749839|BAXR|2026-05-27|2000.00|8693825504
oben|3447439734644762493|12101579827|12099438568|BAXP|2026-06-10|750.00|8693825504
oben|3028033418171079833|12106043316|12106010392|BAXR|2026-06-19|956.40|8713019941"

novo_banco() {
  N=$((N+1)); DB="t$N"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q <<'SQL'
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, omie_ncodmov bigint NOT NULL,
  omie_ncodbaixa bigint, omie_codigo_lancamento bigint, omie_ncodcc bigint, data_movimento date NOT NULL,
  categoria_descricao text, natureza text, valor numeric(15,2) NOT NULL, ausente_omie_desde timestamptz,
  UNIQUE (company, omie_ncodmov));
CREATE TABLE public.fin_conciliacao (id serial PRIMARY KEY, mov_id uuid REFERENCES public.fin_movimentacoes(id));
CREATE TABLE public.fin_movimentacoes_ausentes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov text, data_movimento date, categoria_descricao text,
  natureza text, valor numeric, ausente_omie_desde timestamptz NOT NULL, arquivado_em timestamptz NOT NULL DEFAULT now(),
  ciclo_iniciado_em timestamptz NOT NULL, linha jsonb NOT NULL);
-- alheias: baixa de chave certa, movimento sem baixa, e um legado PARECIDO fora da lista (com gêmea)
INSERT INTO public.fin_movimentacoes (company, omie_ncodmov, omie_ncodbaixa, omie_codigo_lancamento, omie_ncodcc, data_movimento, categoria_descricao, natureza, valor) VALUES
  ('oben', -777, 777, 1, 8713019941, '2026-06-01', 'CONTA_CORRENTE_REC', 'BAXR', 50),
  ('oben', 111, NULL, 1, 8713019941, '2026-06-01', 'CONTA_A_RECEBER', 'VENR', 50),
  ('oben', 5555555555555555555, NULL, 2, 8713019941, '2026-06-02', 'CONTA_CORRENTE_REC', 'BAXR', 60),
  ('oben', -888, 888, 2, 8713019941, '2026-06-02', 'CONTA_CORRENTE_REC', 'BAXR', 60);
SQL
  local c l b t n d v cc
  while IFS='|' read -r c l b t n d v cc; do
    P -q -c "INSERT INTO public.fin_movimentacoes (company, omie_ncodmov, omie_ncodbaixa, omie_codigo_lancamento, omie_ncodcc, data_movimento, categoria_descricao, natureza, valor) VALUES
      ('$c', $l, NULL, $t, $cc, '$d', 'CONTA_CORRENTE', '$n', $v),
      ('$c', -$b, $b, $t, $cc, '$d', 'CONTA_CORRENTE', '$n', $v);"
  done <<< "$PARES"
}

aplicar() { P -q --single-transaction -f "$1" > "$TMP/apl.log" 2>&1; }

FALHAS=0
ok()   { echo "ok   $1"; }
nok()  { echo "FALHOU $1"; FALHAS=$((FALHAS+1)); }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 (esperado [$3], veio [$2])"; fi; }
aborta() { # $1 rótulo, $2 marca esperada (ASCII, caixa fixa)
  if aplicar "$S"; then nok "$1 deveria abortar"; else
    if grep -q "$2" "$TMP/apl.log"; then ok "$1 aborta com $2"; else nok "$1 abortou sem $2 ($(head -c 300 "$TMP/apl.log"))"; fi
  fi
  eq "$1 nada removido" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes")" "22"
  eq "$1 nada arquivado" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes_ausentes")" "0"
}

suite() { # $1 = script sob teste
  S="$1"
  FALHAS=0

  # ── A: os 9 saem, arquivados; gêmeas e alheias intactas; idempotente
  novo_banco
  if aplicar "$S"; then ok "A aplica"; else nok "A aplica ($(head -c 300 "$TMP/apl.log"))"; fi
  eq "A legados removidos" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE omie_ncodbaixa IS NULL AND categoria_descricao = 'CONTA_CORRENTE'")" "0"
  eq "A arquivados" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes_ausentes WHERE linha ->> '_motivo_arquivo' = 'par_legado_id_2026-12-02'")" "9"
  eq "A valor arquivado" "$(Pq -c "SELECT sum(valor) FROM fin_movimentacoes_ausentes")" "5034.46"
  eq "A gemeas intactas" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE omie_ncodbaixa IS NOT NULL AND categoria_descricao = 'CONTA_CORRENTE'")" "9"
  eq "A alheias intactas" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE omie_ncodmov IN (-777, 111, 5555555555555555555, -888)")" "4"
  if aplicar "$S"; then ok "A re-rodar aplica"; else nok "A re-rodar ($(head -c 300 "$TMP/apl.log"))"; fi
  eq "A re-rodar nao arquiva de novo" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes_ausentes")" "9"

  # ── B: gêmea com valor diferente
  novo_banco
  P -q -c "UPDATE fin_movimentacoes SET valor = 2000.01 WHERE omie_ncodbaixa = 12098847490"
  aborta "B" "PARES_LEGADO_GUARDA"

  # ── C: legado conciliado
  novo_banco
  P -q -c "INSERT INTO fin_conciliacao (mov_id) SELECT id FROM fin_movimentacoes WHERE omie_ncodmov = 3028033418171079833"
  aborta "C" "PARES_LEGADO_GUARDA"

  # ── D: legado ausente e não arquivado
  novo_banco
  P -q -c "DELETE FROM fin_movimentacoes WHERE omie_ncodmov = 6932200058063934839"
  P -q -c "INSERT INTO fin_movimentacoes (company, omie_ncodmov, omie_ncodbaixa, omie_codigo_lancamento, omie_ncodcc, data_movimento, categoria_descricao, natureza, valor) VALUES ('oben', 999, NULL, 9, 1, '2026-01-01', 'X', 'X', 0)"
  aborta "D" "PARES_LEGADO_SUMIU"

  # ── E: gêmea de outra conta
  novo_banco
  P -q -c "UPDATE fin_movimentacoes SET omie_ncodcc = 1 WHERE omie_ncodbaixa = 4062733386"
  aborta "E" "PARES_LEGADO_GUARDA"

  # ── F: alteração igual nos dois lados (valor ≠ medido)
  novo_banco
  P -q -c "UPDATE fin_movimentacoes SET valor = 115.00 WHERE omie_codigo_lancamento = 12098537601"
  aborta "F" "PARES_LEGADO_GUARDA"

  # ── G: arquivo antigo com o mesmo UUID
  novo_banco
  P -q -c "INSERT INTO fin_movimentacoes_ausentes (id, company, omie_ncodmov, valor, ausente_omie_desde, ciclo_iniciado_em, linha)
           SELECT id, company, omie_ncodmov::text, 1, now(), now(), '{}'::jsonb FROM fin_movimentacoes WHERE omie_ncodmov = 7716470428577343696"
  if aplicar "$S"; then nok "G deveria abortar"; else
    if grep -q "PARES_LEGADO_ARQUIVO_PREEXISTENTE" "$TMP/apl.log"; then ok "G aborta com PARES_LEGADO_ARQUIVO_PREEXISTENTE"; else nok "G abortou sem a marca ($(head -c 300 "$TMP/apl.log"))"; fi
  fi
  eq "G nada removido" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes")" "22"

  # ── H: gêmea em outra empresa (a de colacor_sc vira oben)
  novo_banco
  P -q -c "UPDATE fin_movimentacoes SET company = 'oben' WHERE omie_ncodbaixa = 4075327911"
  aborta "H" "PARES_LEGADO_GUARDA"

  # ── I: legado ausente com arquivo de OUTRA operação (sem a marca)
  novo_banco
  P -q -c "INSERT INTO fin_movimentacoes_ausentes (id, company, omie_ncodmov, valor, ausente_omie_desde, ciclo_iniciado_em, linha)
           SELECT gen_random_uuid(), company, omie_ncodmov::text, valor, now(), now(), to_jsonb(m) FROM fin_movimentacoes m WHERE omie_ncodmov = 6932200058063934839"
  P -q -c "DELETE FROM fin_movimentacoes WHERE omie_ncodmov = 6932200058063934839"
  P -q -c "INSERT INTO fin_movimentacoes (company, omie_ncodmov, omie_ncodbaixa, omie_codigo_lancamento, omie_ncodcc, data_movimento, categoria_descricao, natureza, valor) VALUES ('oben', 999, NULL, 9, 1, '2026-01-01', 'X', 'X', 0)"
  if aplicar "$S"; then nok "I deveria abortar"; else
    if grep -q "PARES_LEGADO_SUMIU" "$TMP/apl.log"; then ok "I aborta com PARES_LEGADO_SUMIU"; else nok "I abortou sem a marca ($(head -c 300 "$TMP/apl.log"))"; fi
  fi
  eq "I nada removido" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes")" "22"

  return "$FALHAS"
}

echo "== CONTROLE (script real) =="
if suite "$REAL"; then echo "CONTROLE VERDE"; else echo "CONTROLE VERMELHO — abortando antes de sabotar"; exit 1; fi

sabota() { # $1 rótulo, $2 expressão sed
  local copia="$TMP/sabotado.sql"
  cp "$REAL" "$copia"
  sed -i.bak "$2" "$copia"
  if cmp -s "$REAL" "$copia"; then echo "SABOTAGEM $1 NAO APLICOU"; exit 1; fi
  if suite "$copia" > "$TMP/sab.log" 2>&1; then echo "SABOTAGEM $1 PASSOU — teste cego"; exit 1; else echo "sabotagem $1 vermelha (ok)"; fi
}

sabota "sem guarda de valor"        's/     AND l.valor = pr.valor AND g.valor = pr.valor/     AND true/'
sabota "sem guarda de conta"        's/     AND l.omie_ncodcc = pr.conta AND g.omie_ncodcc = pr.conta/     AND true/'
sabota "sem guarda de conciliacao"  's/     AND NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id IN (l.id, g.id));/;/'
sabota "sem checagem de sumico"     's/  IF v_presentes + v_ja_arquivados IS DISTINCT FROM v_alvos THEN/  IF false THEN/'
sabota "sem checagem de arquivo antigo" 's/  IF v_arquivadas IS DISTINCT FROM v_validos THEN/  IF false THEN/'
sabota "rerodada sem exigir a marca" "s/                    AND a.linha ->> '_motivo_arquivo' = 'par_legado_id_2026-12-02');/);/"
sabota "arquivo sem marca"          "s/ || jsonb_build_object('_motivo_arquivo', 'par_legado_id_2026-12-02')//"

echo "PROVA_PARES_LEGADO_OK"
