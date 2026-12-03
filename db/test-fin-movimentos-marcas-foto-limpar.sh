#!/usr/bin/env bash
# PROVA PG17 — db/2026-12-03-fin-movimentos-marcas-foto-limpar.sql
#   bash db/test-fin-movimentos-marcas-foto-limpar.sh > /tmp/t.log 2>&1; echo $?
#   LC_ALL=pt_BR.UTF-8 bash db/test-fin-movimentos-marcas-foto-limpar.sh
# Banco com as 140 chaves da revisão de 03/12 marcadas (fotos sem nCodBaixa), mais as linhas que NÃO podem mudar:
#   bancaria  CONTA_CORRENTE_PAG sem nCodBaixa, marcada ⇒ FICA marcada (a marca dela tira caixa da DRE)
#   baixa     chave -id com nCodBaixa, marcada ⇒ FICA marcada (só a confirmação da v2 decide)
#   viva      foto sem marca ⇒ intocada (nem updated_at)
#   contagem  as 140 linhas continuam no espelho, nenhuma marcada; a re-aplicação passa e não muda nada
#   fora      foto marcada FORA da lista ⇒ o PRE aborta (nada é limpo)
#   estranha  chave da lista que virou baixa com nCodBaixa ⇒ o PRE aborta
# CONTROLE na mesma invocação: o script real fica verde ANTES; as sabotagens (sem UPDATE, PRE sem o
# "fora", PRE sem o "estranha", PRE + lista, PRE + filtro de classe juntos, SET que zera o valor) ficam vermelhas. Lista e classe sozinhas
# ficam verdes por desenho: são a 2ª camada de um PRE.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5481}"
TMP="$(mktemp -d "/tmp/pgtest-marcas-foto.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

REAL="$REPO_ROOT/db/2026-12-03-fin-movimentos-marcas-foto-limpar.sql"
[ -f "$REAL" ] || { echo "script ausente: $REAL"; exit 2; }

DB=""
N=0
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }
FALHAS=0
ok()  { echo "ok   $1"; }
nok() { echo "FALHOU $1"; FALHAS=$((FALHAS+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 (esperado '$3', veio '$2')"; fi; }

# As 140 chaves saem do PRÓPRIO script (a lista do VALUES): o banco de teste espelha a revisão.
LISTA="$TMP/lista.sql"
sed -n "/^INSERT INTO _marcas_foto_140/,/;\$/p" "$REAL" | grep -E "^    \('" | sed -E "s/^    \('([a-z_]+)', ([0-9]+), '([bc])'\),?;?\$/\1 \2 \3/" > "$TMP/lista.txt"
[ "$(wc -l < "$TMP/lista.txt" | tr -d ' ')" = "140" ] || { echo "não extraí 140 chaves do script"; exit 2; }

novo_banco() {
  N=$((N+1)); DB="t$N"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q <<'SQL'
CREATE TABLE public.fin_movimentacoes (
  id bigserial PRIMARY KEY,
  company text NOT NULL,
  omie_ncodmov bigint NOT NULL,
  omie_ncodbaixa bigint,
  categoria_descricao text,
  valor numeric,
  data_movimento date,
  updated_at timestamptz NOT NULL DEFAULT '2026-12-01 10:00Z',
  ausente_omie_desde timestamptz,
  UNIQUE (company, omie_ncodmov)
);
SQL
  # Classe c com valor POSITIVO (em prod as 13 somam R$ 2.359,36): um SET que mexesse no valor tem de aparecer.
  awk '{ g = ($3 == "b") ? "CONTA_A_PAGAR" : "PREVISAO_PEDIDO_VENDA"; v = ($3 == "b") ? "0" : "181.49";
         printf "INSERT INTO fin_movimentacoes (company, omie_ncodmov, categoria_descricao, valor, data_movimento, ausente_omie_desde) VALUES (%c%s%c, %s, %c%s%c, %s, %c2026-09-01%c, %c2026-11-30 13:30Z%c);\n", 39,$1,39,$2,39,g,39,v,39,39,39,39 }' \
    "$TMP/lista.txt" > "$LISTA"
  P -q -f "$LISTA"
  P -q <<'SQL'
INSERT INTO fin_movimentacoes (company, omie_ncodmov, omie_ncodbaixa, categoria_descricao, valor, data_movimento, ausente_omie_desde) VALUES
  ('oben', 11, NULL, 'CONTA_CORRENTE_PAG', 500, '2026-09-02', '2026-11-30 13:30Z'),
  ('oben', -51, 51, 'CONTA_CORRENTE_REC', 300, '2026-09-02', '2026-12-03 10:00Z'),
  ('oben', 22, NULL, 'CONTA_A_RECEBER', 0, '2026-09-02', NULL);
SQL
}

aplica() { P -q --single-transaction -f "$1" > "$TMP/apl.log" 2>&1; }

suite() { # $1 script
  local S="$1"
  FALHAS=0
  novo_banco
  if aplica "$S"; then ok "aplica"; else nok "aplica ($(head -c 300 "$TMP/apl.log"))"; fi
  eq "lista sem marca" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE ausente_omie_desde IS NOT NULL AND omie_ncodmov NOT IN (11, -51)")" "0"
  eq "lista continua no espelho" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE omie_ncodmov NOT IN (11, -51, 22)")" "140"
  eq "bancaria segue marcada" "$(Pq -c "SELECT (ausente_omie_desde IS NOT NULL)::text FROM fin_movimentacoes WHERE omie_ncodmov = 11")" "true"
  eq "baixa segue marcada" "$(Pq -c "SELECT (ausente_omie_desde IS NOT NULL)::text FROM fin_movimentacoes WHERE omie_ncodmov = -51")" "true"
  eq "valores intocados (13 × 181,49 + bancária 500 + baixa 300)" "$(Pq -c "SELECT sum(valor) FROM fin_movimentacoes")" "3159.37"
  eq "updated_at intocado" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE updated_at <> '2026-12-01 10:00Z'")" "0"
  if grep -q "POSCONDICAO_OK" "$TMP/apl.log"; then ok "post imprimiu o marcador"; else nok "post sem POSCONDICAO_OK"; fi
  if aplica "$S"; then ok "re-aplica"; else nok "re-aplica ($(head -c 300 "$TMP/apl.log"))"; fi

  # foto marcada FORA da lista ⇒ PRE aborta e nada é limpo
  novo_banco
  P -q -c "INSERT INTO fin_movimentacoes (company, omie_ncodmov, categoria_descricao, valor, ausente_omie_desde) VALUES ('oben', 33, 'CONTA_A_RECEBER', 0, now())"
  if aplica "$S"; then nok "fora: deveria abortar"; else
    if grep -q "PRE: 1 marca(s) de foto fora" "$TMP/apl.log"; then ok "fora: PRE aborta"; else nok "fora: abortou sem a marca ($(head -c 200 "$TMP/apl.log"))"; fi
  fi
  eq "fora: nada limpo" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE ausente_omie_desde IS NOT NULL")" "143"

  # chave da lista que virou baixa com nCodBaixa ⇒ PRE aborta
  novo_banco
  local k; k="$(head -1 "$TMP/lista.txt" | cut -d' ' -f2)"
  P -q -c "UPDATE fin_movimentacoes SET omie_ncodbaixa = 77, categoria_descricao = 'CONTA_CORRENTE_PAG' WHERE omie_ncodmov = $k"
  if aplica "$S"; then nok "estranha: deveria abortar"; else
    if grep -q "PRE: 1 chave(s) da lista não são foto" "$TMP/apl.log"; then ok "estranha: PRE aborta"; else nok "estranha: abortou sem a marca ($(head -c 200 "$TMP/apl.log"))"; fi
  fi
  return "$FALHAS"
}

echo "== SCRIPT REAL"
if suite "$REAL"; then echo "REAL_VERDE"; else echo "REAL VERMELHO"; exit 1; fi

sabotar() { # $1 nome, $2 programa perl
  local C="$TMP/sab-$1.sql"
  perl -0pe "$2" "$REAL" > "$C"
  if cmp -s "$C" "$REAL"; then echo "SABOTAGEM $1 NAO ALTEROU O SCRIPT"; exit 1; fi
  if suite "$C" > "$TMP/sab-$1.log" 2>&1; then echo "SABOTAGEM $1 FICOU VERDE — assert sem dente"; exit 1; fi
  grep -q "^FALHOU" "$TMP/sab-$1.log" || { echo "SABOTAGEM $1 vermelha SEM assert (crash?)"; exit 1; }
  echo "sabotagem $1: vermelha -> $(grep "^FALHOU" "$TMP/sab-$1.log" | head -1 | cut -c1-90)"
}
sabotar sem_update   's/UPDATE public\.fin_movimentacoes m\n   SET ausente_omie_desde = NULL/UPDATE public.fin_movimentacoes m\n   SET ausente_omie_desde = m.ausente_omie_desde/'
# O filtro de classe do UPDATE é a 2ª camada do PRE "estranha" (sozinho fica verde: o PRE aborta antes). Sem as duas,
# a chave que virou baixa bancária perde a marca e o caso "estranha" tem de ficar vermelho.
sabotar sem_classe_e_pre 's/   AND m\.omie_ncodbaixa IS NULL AND m\.omie_ncodmov >= 0\n   AND m\.categoria_descricao IN \([^)]*\);/;/; s/IF v_estranhas IS DISTINCT FROM 0 THEN/IF false THEN/'
# A lista no UPDATE é a 2ª camada do PRE "fora" (sozinha fica verde). Sem as duas, a foto fora da revisão é limpa.
sabotar sem_lista_e_pre 's/ WHERE l\.company = m\.company AND l\.chave = m\.omie_ncodmov\n   AND m\.ausente_omie_desde IS NOT NULL\n/ WHERE m.ausente_omie_desde IS NOT NULL\n/; s/IF v_fora IS DISTINCT FROM 0 THEN/IF false THEN/'
sabotar pre_sem_fora 's/IF v_fora IS DISTINCT FROM 0 THEN/IF false THEN/'
sabotar pre_sem_estranha 's/IF v_estranhas IS DISTINCT FROM 0 THEN/IF false THEN/'
sabotar zera_valor 's/   SET ausente_omie_desde = NULL\n/   SET ausente_omie_desde = NULL, valor = 0\n/'

echo "PROVA_MARCAS_FOTO_OK"
