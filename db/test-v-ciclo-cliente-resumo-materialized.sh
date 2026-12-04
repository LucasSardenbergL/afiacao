#!/usr/bin/env bash
# PROVA PG17 — migration 20261204154722_v_ciclo_cliente_resumo_nomes_materialized.sql
# =============================================================================================
# Incidente: alertas 789–791 (04/12/2026), cobranca_fila em statement_timeout (8s) porque a CTE
# `nomes` da v_ciclo_cliente_resumo era recalculada por linha (loops=458 na prod).
#
# O que esta prova garante (o resto — equivalência de DADOS e ganho de tempo — foi medido na prod
# via psql-ro, ver o cabeçalho da migration):
#   C0  o predecessor (= o CREATE da migration com a troca REVERTIDA) deparseia com o md5 EXATO da
#       prod (a91f1b08…) sobre stubs com os tipos da prod — o stub reproduz o catálogo de prod;
#   C1  a migration aplica sobre o predecessor (PRE aceita, PÓS aprova) e deixa a CTE materializada
#       e security_invoker=on;
#   C2  re-aplicar é idempotente (PRE aceita "já é este");
#   C3  com dados, a view nova devolve o MESMO conjunto que o predecessor (EXCEPT nos dois sentidos).
# Falsificação (cada sabotagem numa CÓPIA da migration, no mesmo laço da execução verde acima):
#   S1  CREATE sem MATERIALIZED            → PÓS recusa (marca ASCII "sem `nomes AS MATERIALIZED`")
#   S2  CREATE sem security_invoker        → PÓS recusa (marca "perdeu security_invoker=on")
#   S3  prod com corpo derivado (outra sessão mudou a view) → PRE recusa (marca "PRE FALHOU")
#
# Uso:  bash db/test-v-ciclo-cliente-resumo-materialized.sh > /tmp/t.log 2>&1; echo "exit=$?"
#       LOCALE_ALVO=pt_BR.UTF-8 bash db/test-v-ciclo-cliente-resumo-materialized.sh
# Exit: 0 = tudo verde e toda sabotagem vermelha pelo motivo certo · 1 = falha · 2 = setup
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=db/lib/pg-harness.sh disable=SC1091  # caminho dinamico; o gate roda sem -x
. "$REPO_ROOT/db/lib/pg-harness.sh"
LOC="${LOCALE_ALVO:-C}"
export LC_ALL="$LOC" LANG="$LOC"

MIG="$REPO_ROOT/supabase/migrations/20261204154722_v_ciclo_cliente_resumo_nomes_materialized.sql"
MD5_PROD="a91f1b08c7423850c01a3c059d6592b2"
PORT="${PGPORT_TEST:-5491}"
SLUG="v-ciclo-resumo-mat"
TMP="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")" || exit 2
DATA="$TMP/data"
[ -f "$MIG" ] || { echo "SETUP: migration ausente: $MIG"; exit 2; }

# shellcheck disable=SC2329  # invocada pelo trap EXIT
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null || exit 2
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $TMP" -l "$TMP/pg.log" -w start >/dev/null || exit 2
"$PGBIN/createdb" -p "$PORT" -h "$TMP" -U postgres base || exit 2
P()  { "$PGBIN/psql" -X -q -p "$PORT" -h "$TMP" -U postgres -v ON_ERROR_STOP=1 "$@"; }

falhas=0
ok()   { echo "OK   $1"; }
ruim() { echo "FAIL $1"; falhas=$((falhas + 1)); }

# ── Stubs com os tipos EXATOS da prod (medidos via psql-ro em 2026-12-04) ──────────────────────
P -d base <<'SQL' || exit 2
CREATE TABLE public.fin_contas_receber (
  company text, omie_codigo_cliente bigint, valor_documento numeric(15,2),
  data_emissao date, data_vencimento date, status_titulo text);
CREATE TABLE public.v_ciclo_cr_titulos (
  company text, omie_codigo_cliente bigint, nome_cliente text, omie_codigo_lancamento bigint,
  numero_documento text, data_emissao date, data_vencimento date, data_baixa date,
  valor_documento numeric(15,2), saldo numeric(15,2), situacao text, prazo_concedido_dias integer,
  prazo_real_dias numeric, atraso_dias numeric, dias_vencido integer);
CREATE TABLE public.omie_customer_account_map (account text, omie_codigo_cliente bigint, user_id uuid);
CREATE TABLE public.profiles (user_id uuid, name text);
CREATE TABLE public.omie_clientes_nao_vinculados (empresa text, omie_codigo_cliente bigint, nome_fantasia text, razao_social text);

-- dados: 3 clientes × 2 empresas, todas as situações, nome por cada uma das 3 fontes
INSERT INTO public.v_ciclo_cr_titulos
  (company, omie_codigo_cliente, nome_cliente, omie_codigo_lancamento, numero_documento, data_emissao,
   data_vencimento, data_baixa, valor_documento, saldo, situacao, prazo_concedido_dias, prazo_real_dias, atraso_dias, dias_vencido)
SELECT e, c, CASE WHEN c = 1 THEN 'Cliente Um' END, (c * 100 + i), 'D' || c || '-' || i, DATE '2026-06-01',
       DATE '2026-07-01', CASE WHEN s = 'paga' THEN DATE '2026-07-10' END, 100 + i, 50,
       s, 30, CASE WHEN s = 'paga' THEN 39 END, CASE WHEN s = 'paga' THEN i END, CASE WHEN s = 'vencida_aberta' THEN 100 + i END
  FROM unnest(ARRAY['oben', 'colacor']) e, generate_series(1, 3) c, generate_series(1, 4) i,
       LATERAL (SELECT (ARRAY['paga', 'paga_sem_baixa', 'vencida_aberta', 'status_ambiguo'])[i] AS s) x;
INSERT INTO public.fin_contas_receber
  SELECT e, c, 200, (now() AT TIME ZONE 'America/Sao_Paulo')::date - 30, (now() AT TIME ZONE 'America/Sao_Paulo')::date, 'RECEBIDO'
    FROM unnest(ARRAY['oben', 'colacor']) e, generate_series(1, 3) c;
INSERT INTO public.profiles VALUES ('00000000-0000-0000-0000-000000000002', 'Perfil Dois');
INSERT INTO public.omie_customer_account_map VALUES ('oben', 2, '00000000-0000-0000-0000-000000000002');
INSERT INTO public.omie_clientes_nao_vinculados VALUES ('colacor', 3, NULL, 'Razao Tres');
SQL

# ── Predecessor = o CREATE da migration com a troca REVERTIDA ──────────────────────────────────
CREATE_NOVO="$TMP/create-novo.sql"
awk '/^CREATE OR REPLACE VIEW public.v_ciclo_cliente_resumo/{f=1} f{print} f&&/;$/{exit}' "$MIG" > "$CREATE_NOVO"
[ "$(grep -c 'nomes AS MATERIALIZED (' "$CREATE_NOVO")" = 1 ] || { echo "SETUP: CREATE da migration sem a troca unica"; exit 2; }
PRED="$TMP/pred.sql"
sed 's/), nomes AS MATERIALIZED (/), nomes AS (/' "$CREATE_NOVO" > "$PRED"

criar_predecessor() {  # $1 = db
  P -d "$1" -f "$PRED" >/dev/null || return 1
  P -d "$1" -c "CREATE TABLE public._ref AS SELECT * FROM public.v_ciclo_cliente_resumo" >/dev/null
}
clonar() { P -d base -c "CREATE DATABASE $1 TEMPLATE base" >/dev/null; }

clonar verde || exit 2
criar_predecessor verde || { echo "SETUP: predecessor nao cria"; exit 2; }

# C0 — deparse do predecessor no stub = md5 da prod
md5_stub="$(P -d verde -tAc "SELECT md5(pg_get_viewdef('public.v_ciclo_cliente_resumo'::regclass, true))")"
if [ "$md5_stub" = "$MD5_PROD" ]; then ok "C0 predecessor no stub tem o md5 da prod ($MD5_PROD)"
else ruim "C0 md5 do predecessor no stub = $md5_stub, prod = $MD5_PROD (stub nao reproduz a prod: prova invalida)"; fi

# C1 — aplica (transação única, como o db:aplicar)
if out="$(P -d verde -1 -f "$MIG" 2>&1)"; then ok "C1 migration aplica sobre o predecessor (PRE+POS verdes)"
else ruim "C1 migration falhou sobre o predecessor: $out"; fi
estado="$(P -d verde -tAc "SELECT position('), nomes AS MATERIALIZED (' IN pg_get_viewdef('public.v_ciclo_cliente_resumo'::regclass, true)) > 0, 'security_invoker=on' = ANY (reloptions) FROM pg_class WHERE oid = 'public.v_ciclo_cliente_resumo'::regclass")"
if [ "$estado" = "t|t" ]; then ok "C1 estado final: MATERIALIZED + security_invoker=on"
else ruim "C1 estado final inesperado: $estado"; fi

# C2 — idempotente
if out="$(P -d verde -1 -f "$MIG" 2>&1)"; then ok "C2 re-aplicar e idempotente"
else ruim "C2 re-aplicar falhou: $out"; fi

# C3 — mesmo conjunto de linhas que o predecessor
dif="$(P -d verde -tAc "SELECT (SELECT count(*) FROM (SELECT * FROM public.v_ciclo_cliente_resumo EXCEPT SELECT * FROM public._ref) a) || '|' || (SELECT count(*) FROM (SELECT * FROM public._ref EXCEPT SELECT * FROM public.v_ciclo_cliente_resumo) b) || '|' || (SELECT count(*) FROM public._ref) || '|' || (SELECT count(*) FROM public._ref WHERE nome_cliente IS NOT NULL)")"
case "$dif" in
  0\|0\|6\|*) ok "C3 view nova = predecessor (EXCEPT 0/0 sobre 6 linhas; com nome: ${dif##*|})" ;;
  *) ruim "C3 diferenca entre nova e predecessor (novo-velho|velho-novo|total|com_nome): $dif" ;;
esac

# ── Falsificação: cada sabotagem numa cópia, banco limpo com o predecessor ─────────────────────
# espera_falha <rótulo> <db> <arquivo> <marca ASCII esperada>
espera_falha() {
  local rot="$1" db="$2" arq="$3" marca="$4" out
  if out="$(P -d "$db" -1 -f "$arq" 2>&1)"; then ruim "$rot: sabotagem APLICOU (deveria recusar)"; return; fi
  if command grep -qF "$marca" <<<"$out"; then ok "$rot: recusou pelo motivo certo"
  else ruim "$rot: recusou pelo motivo ERRADO: $out"; fi
}

# Só a linha do CORPO (sem aspas); as strings da PRE/PÓS ficam intactas — sabotar o guarda junto
# com o alvo deixava a PÓS procurando o texto errado e a sabotagem passava (medido na 1ª execução).
S1="$TMP/s1.sql"; sed '/^        ), nomes AS MATERIALIZED ($/s/MATERIALIZED (/(/' "$MIG" > "$S1"
[ "$(diff "$MIG" "$S1" | grep -c '^>')" = 1 ] || { echo "SETUP: S1 nao trocou exatamente 1 linha"; exit 2; }
clonar s1 && criar_predecessor s1 || exit 2
# shellcheck disable=SC2016  # crases LITERAIS: a marca e o texto da mensagem da POS
espera_falha "S1 CREATE sem MATERIALIZED" s1 "$S1" 'sem `nomes AS MATERIALIZED`'

S2="$TMP/s2.sql"; sed 's/^WITH (security_invoker = on) AS$/AS/' "$MIG" > "$S2"
cmp -s "$MIG" "$S2" && { echo "SETUP: S2 nao sabotou"; exit 2; }
clonar s2 && criar_predecessor s2 || exit 2
espera_falha "S2 CREATE sem security_invoker" s2 "$S2" 'perdeu security_invoker=on'

clonar s3 && criar_predecessor s3 || exit 2
P -d s3 -c "CREATE OR REPLACE VIEW public.v_ciclo_cliente_resumo WITH (security_invoker = on) AS $(sed -e '1,2d' -e 's/;$//' "$PRED" | sed 's/AS n_status_ambiguo/AS n_status_ambiguo/;s/count(\*)::integer AS n_status_ambiguo/(count(*) + 0)::integer AS n_status_ambiguo/');" >/dev/null || { echo "SETUP: S3 nao derivou"; exit 2; }
espera_falha "S3 prod derivada (outra sessao mudou a view)" s3 "$MIG" 'PRE FALHOU'

echo "locale=$LOC falhas=$falhas"
if [ "$falhas" -eq 0 ]; then echo "PROVA_V_CICLO_RESUMO_MATERIALIZED: VERDE"; exit 0; fi
exit 1
