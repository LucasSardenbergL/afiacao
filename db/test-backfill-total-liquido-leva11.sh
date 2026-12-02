#!/usr/bin/env bash
# test-backfill-total-liquido-leva11.sh — prova PG17 da migration 20261202160000_sales_orders_total_liquido_backfill_leva11.sql
# ================================================================================================
# /sales leva 11 (B2): total/subtotal do importado = Σ round(qtd × preço − desconto_valor, 2) das linhas,
# só com TODAS as linhas apuradas. Banco: stubs + schema-snapshot (o trigger de coerência items×linhas
# vivo, DEFERRED) + a migration (cópia — a sabotagem age nela).
#
#   MIG   aplica com a PÓS verde · MIG2 re-aplicar não muda nada (idempotente)
#   B1    bruto → líquido (2 × 50 − 10 = 90) · B2 centavo por linha (colacor 21680: 78,04 → 78,03)
#   B3    linha com desconto_valor NULL → intocado (ausente ≠ zero) · B4 linha do APP → intocada
#   B5    importado APAGADO → intocado · B6 importado já certo → intocado e fora do backup
#   K1    backup guarda o antes dos 2 alvos · K2 o backup não cresce no MIG2
#   R1    authenticated não lê o backup (42501)
#   D1    alvo com linha de desconto NÃO apurado → DERIVA, nada muda · D2 alvo cujo total já mudou → DERIVA
#   D3    alvo com desconto > bruto da linha → DERIVA · C1 o ensaio (BEGIN…ROLLBACK) já exerce a coerência
#
# Uso:  bash db/test-backfill-total-liquido-leva11.sh > /tmp/t.log 2>&1; echo "exit=$?"
#       HARNESS_LC_ALL=pt_BR.UTF-8 bash db/test-backfill-total-liquido-leva11.sh
#       bash db/test-backfill-total-liquido-leva11.sh --falsificar
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5931}"
SLUG="backfill-total-liquido-leva11"
export LC_ALL="${HARNESS_LC_ALL:-C}" LANG="${HARNESS_LC_ALL:-C}"
MIG_ORIG="$REPO_ROOT/supabase/migrations/20261202160000_sales_orders_total_liquido_backfill_leva11.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=15

if [ "${1:-}" = "--falsificar" ]; then
  # nome:VERMELHOS:VERDES-de-controle   (ID!MARCA = vermelho de execução com a marca)
  SABOTAGENS="sem_apurado:D1:D2,D3
              sem_antes:D2:D1,D3
              sem_linha_ok:D3:D1,D2
              fim_em_vez_de_linha:MIG!DERIVA_FALHOU
              sem_backup:MIG!POS_FALHOU
              sem_immediate:C1:B1,B2
              rls_off:MIG!POS_FALHOU"
  falhas=0; vermelhas=0
  echo "═══ CONTROLE (sem sabotagem) ═══"
  if ! PGPORT_TEST="$PORT" bash "$0" > "/tmp/falsif-${SLUG}-controle.log" 2>&1; then
    echo "❌ CONTROLE VERMELHO — sem linha de base, a falsificação não prova nada"; tail -20 "/tmp/falsif-${SLUG}-controle.log"; exit 1
  fi
  n=$(grep -c '  ✅ ' "/tmp/falsif-${SLUG}-controle.log" || true)
  [ "$n" = "$TOTAL_ESPERADO" ] || { echo "❌ CONTROLE rodou $n asserts, esperado $TOTAL_ESPERADO"; exit 1; }
  echo "  ✅ controle verde ($n asserts)"
  i=0
  for linha in $SABOTAGENS; do
    i=$((i+1))
    nome="${linha%%:*}"; resto="${linha#*:}"; reds="${resto%%:*}"
    case "$resto" in *:*) greens="${resto#*:}" ;; *) greens="" ;; esac
    log="/tmp/falsif-${SLUG}-${nome}.log"
    if SABOTAGEM="$nome" PGPORT_TEST="$((PORT+i))" bash "$0" > "$log" 2>&1; then
      echo "❌ $nome: harness VERDE com a sabotagem — assert sem dente"; falhas=$((falhas+1)); continue
    fi
    grep -q '^INFRA' "$log" && { echo "❌ $nome: INFRA — $(grep -m1 '^INFRA' "$log")"; falhas=$((falhas+1)); continue; }
    antes=$falhas
    for a in ${reds//,/ }; do
      case "$a" in
        *!*) id="${a%%!*}"; marca="${a#*!}"
             grep -qE "^  ❌ $id .*ERROR:  [0-9A-Z]{5}: $marca:" "$log" || { echo "❌ $nome: $id devia falhar com a marca $marca"; falhas=$((falhas+1)); } ;;
        *)   grep -q "^  ❌ $a " "$log" || { echo "❌ $nome: $a devia estar VERMELHO"; falhas=$((falhas+1)); } ;;
      esac
    done
    for a in ${greens//,/ }; do
      [ -n "$a" ] || continue
      grep -q "^  ✅ $a " "$log" || { echo "❌ $nome: $a (controle) devia seguir VERDE"; falhas=$((falhas+1)); }
    done
    [ "$falhas" = "$antes" ] || continue
    vermelhas=$((vermelhas+1))
    echo "  ✅ $nome → vermelho em [$reds]${greens:+, verde em [$greens]}"
  done
  # Recibo do núcleo de CI (db/roda-nucleo-ci.sh): exatamente um, só neste modo.
  echo "SABOTAGENS: $vermelhas vermelhas / $falhas falhas"
  [ "$falhas" = 0 ] || { echo "❌ FALSIFICAÇÃO FALHOU ($falhas)"; exit 1; }
  echo "✅ FALSIFICAÇÃO OK — todas as sabotagens ficaram vermelhas onde deviam"
  exit 0
fi
# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMPD/data"
# shellcheck disable=SC2329  # invocada pelo trap EXIT (aspas simples), que o shellcheck não segue
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
# Marcador de FIM: um aborto por `set -u` no meio (visto em pt_BR.UTF-8, onde o bash lê "$X·" como
# nome de variável) saía 0 com metade dos asserts sem rodar — o bash 3.2 do macOS com `set -e` entrega
# `$?` = 0 dentro do trap. Sem chegar ao fim, sai 1; com erro conhecido, mantém o código dele.
FIM=0
# shellcheck disable=SC2154  # rc é atribuído dentro do próprio trap (aspas simples: expande no disparo)
trap 'rc=$?; cleanup; if [ "$rc" != 0 ]; then exit "$rc"; fi; [ "$FIM" = 1 ] || { echo "ABORTOU antes do fim (exit forçado a 1)"; exit 1; }' EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$3" = "$4" ]; then ok "$1 $2 (=$3)"; else bad "$1 $2 — esperado [$4], veio [$3]"; fi; }

rr="$TMPD/snap.sql"
sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" | grep -vE '^\\(un)?restrict ' > "$rr"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL' >/dev/null
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
DO $$ BEGIN CREATE ROLE claude_ro; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE ROLE sandbox_exec; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE ROLE sandbox_exec_fzvklzpomgnyikkfkzai; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
SQL
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
P --single-transaction -q -f "$rr" >/dev/null 2>"$TMPD/snap.err" || { echo "INFRA: snapshot não carregou"; tail -5 "$TMPD/snap.err"; exit 1; }
echo "═══ setup pronto (PG17 :$PORT, LC_ALL=$LC_ALL${SABOTAGEM:+, SABOTAGEM=$SABOTAGEM}) ═══"

# ── seed (cabeçalho e linhas COERENTES na mesma transação: o trigger DEFERRED confere no COMMIT) ────
P -q <<'SQL' >/dev/null
BEGIN;
INSERT INTO auth.users (id) VALUES ('00000000-0000-0000-0000-0000000000c1') ON CONFLICT DO NOTHING;
-- o1 bruto · o2 centavo · o3 linha sem desconto_valor · o4 linha do APP · o5 apagado · o6 já certo
INSERT INTO public.sales_orders (id, customer_user_id, created_by, status, total, subtotal, account, omie_pedido_id, hash_payload, order_date_kpi, items, created_at) VALUES
  ('d0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'faturado', 100,   100,   'oben',    1, 'omie_oben_1',    '2025-09-19',
   '[{"omie_codigo_produto":11,"quantidade":2,"valor_unitario":50,"desconto":0}]', '2025-09-19 12:00Z'),
  ('d0000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'faturado', 78.04, 78.04, 'colacor', 2, 'omie_colacor_2', '2026-07-01',
   '[{"omie_codigo_produto":21,"quantidade":0.135,"valor_unitario":349.5,"desconto":0},{"omie_codigo_produto":22,"quantidade":0.135,"valor_unitario":228.55,"desconto":0}]', '2026-07-01 12:00Z'),
  ('d0000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'faturado', 4650,  4650,  'oben',    3, 'omie_oben_3',    '2026-03-06',
   '[{"omie_codigo_produto":31,"quantidade":1,"valor_unitario":4000,"desconto":0},{"omie_codigo_produto":32,"quantidade":1,"valor_unitario":650,"desconto":0}]', '2026-03-06 12:00Z'),
  ('d0000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'enviado',  100,   100,   'oben',    NULL, NULL,         NULL,
   '[{"omie_codigo_produto":41,"quantidade":2,"valor_unitario":50,"desconto":0}]', '2026-04-06 12:00Z'),
  ('d0000000-0000-0000-0000-000000000005', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'cancelado', 100,  100,   'oben',    5, 'omie_oben_5',    '2025-09-20',
   '[{"omie_codigo_produto":51,"quantidade":2,"valor_unitario":50,"desconto":0}]', '2025-09-20 12:00Z'),
  ('d0000000-0000-0000-0000-000000000006', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'faturado', 90,    90,    'oben',    6, 'omie_oben_6',    '2025-09-21',
   '[{"omie_codigo_produto":61,"quantidade":2,"valor_unitario":50,"desconto":0}]', '2025-09-21 12:00Z');
INSERT INTO public.order_items (sales_order_id, customer_user_id, omie_codigo_produto, quantity, unit_price, discount, desconto_valor) VALUES
  ('d0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1', 11, 2,     50,     0, 10),
  ('d0000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000c1', 21, 0.135, 349.5,  0, 0),
  ('d0000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000c1', 22, 0.135, 228.55, 0, 0),
  ('d0000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-0000000000c1', 31, 1,     4000,   0, 60),
  ('d0000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-0000000000c1', 32, 1,     650,    0, NULL),
  ('d0000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-0000000000c1', 41, 2,     50,     0, 10),
  ('d0000000-0000-0000-0000-000000000005', '00000000-0000-0000-0000-0000000000c1', 51, 2,     50,     0, 10),
  ('d0000000-0000-0000-0000-000000000006', '00000000-0000-0000-0000-0000000000c1', 61, 2,     50,     0, 10);
UPDATE public.sales_orders SET deleted_at = now() WHERE id = 'd0000000-0000-0000-0000-000000000005';
-- o7: desconto maior que o bruto da linha (lixo de apuração) — total 100, Σ das linhas = −20
INSERT INTO public.sales_orders (id, customer_user_id, created_by, status, total, subtotal, account, omie_pedido_id, hash_payload, order_date_kpi, items, created_at) VALUES
  ('d0000000-0000-0000-0000-000000000007', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'faturado', 100, 100, 'oben', 7, 'omie_oben_7', '2025-09-22',
   '[{"omie_codigo_produto":71,"quantidade":1,"valor_unitario":100,"desconto":0}]', '2025-09-22 12:00Z');
INSERT INTO public.order_items (sales_order_id, customer_user_id, omie_codigo_produto, quantity, unit_price, discount, desconto_valor) VALUES
  ('d0000000-0000-0000-0000-000000000007', '00000000-0000-0000-0000-0000000000c1', 71, 1, 100, 0, 120);
COMMIT;
-- o8: pedido INCOERENTE (items ≠ linhas), semeado com o trigger de coerência desligado — só o C1 o usa
ALTER TABLE public.sales_orders DISABLE TRIGGER trg_pedido_venda_coerencia_cab;
ALTER TABLE public.order_items DISABLE TRIGGER trg_pedido_venda_coerencia_lin;
INSERT INTO public.sales_orders (id, customer_user_id, created_by, status, total, subtotal, account, omie_pedido_id, hash_payload, order_date_kpi, items, created_at) VALUES
  ('d0000000-0000-0000-0000-000000000008', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000c1', 'faturado', 100, 100, 'oben', 8, 'omie_oben_8', '2025-09-23',
   '[{"omie_codigo_produto":81,"quantidade":9,"valor_unitario":100,"desconto":0}]', '2025-09-23 12:00Z');
INSERT INTO public.order_items (sales_order_id, customer_user_id, omie_codigo_produto, quantity, unit_price, discount, desconto_valor) VALUES
  ('d0000000-0000-0000-0000-000000000008', '00000000-0000-0000-0000-0000000000c1', 81, 2, 50, 0, 10);
ALTER TABLE public.sales_orders ENABLE ALWAYS TRIGGER trg_pedido_venda_coerencia_cab;
ALTER TABLE public.order_items ENABLE ALWAYS TRIGGER trg_pedido_venda_coerencia_lin;
SQL

MIG="$TMPD/mig.sql"
# O ALVO da prod (37 UUIDs) é trocado pelo do teste; a LÓGICA em volta é a do arquivo commitado.
com_alvo() { # $1 = linhas VALUES; $2 = destino
  ALVO="$1" perl -0pe 's/(-- ALVO:INICIO\nINSERT INTO leva11_esperado \(id, antes, depois\) VALUES\n).*?(;\n-- ALVO:FIM)/$1$ENV{ALVO}$2/s' "$MIG" > "$2"
  cmp -s "$MIG" "$2" && { echo "INFRA: troca do ALVO não casou"; exit 2; }; true
}
cp "$MIG_ORIG" "$MIG"
sabotar() { # $1 = expressão perl; exige que MUDE o arquivo (sabotagem que não casa = teatro)
  local antes depois
  antes="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  perl -0pi -e "$1" "$MIG"
  depois="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  [ "$antes" != "$depois" ] || { echo "INFRA: sabotagem '$SABOTAGEM' não casou nada"; exit 2; }
}
# As sabotagens do PREDICADO agem só no bloco do backfill (a 1ª ocorrência); a PÓS segue com o predicado
# certo — e ela só olha o alvo CERTO, então quem tem de pegar o estrago fora dele é o assert B*.
# shellcheck disable=SC2016  # $ nas expressões é do PERL, não do shell
case "${SABOTAGEM:-}" in
  "") ;;
  sem_apurado)         sabotar 's/ AND a\.apurado AND / AND /' ;;
  sem_antes)           sabotar 's/              AND a\.total = a\.antes AND /              AND /' ;;
  sem_linha_ok)        sabotar 's/ AND a\.linha_ok AND / AND /' ;;
  fim_em_vez_de_linha) sabotar 's/sum\(round\((oi\.quantity \* oi\.unit_price - oi\.desconto_valor), 2\)\)/round(sum($1), 2)/' ;;
  sem_backup)          sabotar 's/  INSERT INTO private\.leva11_backfill_total .*?DO NOTHING;\n//s' ;;
  sem_immediate)       sabotar 's/SET CONSTRAINTS ALL IMMEDIATE;\n//' ;;
  rls_off)             sabotar 's/ALTER TABLE private\.leva11_backfill_total ENABLE ROW LEVEL SECURITY;\n//' ;;
  *) echo "INFRA: sabotagem desconhecida $SABOTAGEM"; exit 2 ;;
esac

deriva() { # $1 id-assert · $2 texto · $3 linha VALUES do alvo
  local v="$TMPD/v-$1.sql" out antes
  com_alvo "$3" "$v"
  antes="$(Pq -c "SELECT string_agg(id || ':' || total, ',' ORDER BY id) FROM public.sales_orders")"
  out="$(P -q --single-transaction -f "$v" 2>&1 || true)"
  if printf '%s' "$out" | grep -q 'DERIVA_FALHOU' && [ "$(Pq -c "SELECT string_agg(id || ':' || total, ',' ORDER BY id) FROM public.sales_orders")" = "$antes" ]; then
    ok "$1 $2"
  else bad "$1 $2 — $(printf '%s' "$out" | grep -m1 ERROR | cut -c1-160)"; fi
}
deriva D1 "linha com desconto NÃO apurado → DERIVA, nada muda" "  ('d0000000-0000-0000-0000-000000000001'::uuid, 100, 90.00), ('d0000000-0000-0000-0000-000000000003'::uuid, 4650, 3940.00)"
deriva D2 "total já mudou desde o pré-voo → DERIVA" "  ('d0000000-0000-0000-0000-000000000001'::uuid, 100, 90.00), ('d0000000-0000-0000-0000-000000000006'::uuid, 100, 90.00)"
deriva D3 "desconto > bruto da linha → DERIVA" "  ('d0000000-0000-0000-0000-000000000001'::uuid, 100, 90.00), ('d0000000-0000-0000-0000-000000000007'::uuid, 100, -20.00)"
# C1: o ENSAIO (BEGIN … ROLLBACK, como o db:aplicar --ensaio) tem de falhar sobre o alvo incoerente
com_alvo "  ('d0000000-0000-0000-0000-000000000008'::uuid, 100, 90.00)" "$TMPD/c1.sql"
if out="$(printf 'BEGIN;\n\\i %s\nROLLBACK;\n' "$TMPD/c1.sql" | P -q 2>&1)"; then c1=verde; else c1=erro; fi
printf '%s' "$out" | grep -q 'incoerente' && c1="$c1+coerencia"
eq C1 "o ensaio com ROLLBACK já exerce a coerência (falha no alvo incoerente)" "$c1" "erro+coerencia"

# ── a migration (transação do executor = --single-transaction, como o db:aplicar) ───────────────────
com_alvo "  ('d0000000-0000-0000-0000-000000000001'::uuid, 100, 90.00),
  ('d0000000-0000-0000-0000-000000000002'::uuid, 78.04, 78.03)" "$TMPD/mig-alvo.sql"
MIG="$TMPD/mig-alvo.sql"
if out="$(P -q --single-transaction -c "\\set VERBOSITY verbose" -f "$MIG" 2>&1)"; then
  ok "MIG aplica com a PÓS verde"
else
  bad "MIG não aplicou — $(printf '%s' "$out" | grep -m1 'ERROR' | cut -c1-220)"
  echo "PASS=$PASS  FAIL=$FAIL (abortado na MIG)"; FIM=1; exit 1
fi
FOTO1="$(Pq -c "SELECT string_agg(id || ':' || total || ':' || subtotal, ',' ORDER BY id) FROM public.sales_orders")"
if out="$(P -q --single-transaction -f "$MIG" 2>&1)" && [ "$(Pq -c "SELECT string_agg(id || ':' || total || ':' || subtotal, ',' ORDER BY id) FROM public.sales_orders")" = "$FOTO1" ]; then
  ok "MIG2 re-aplicar não muda nada (idempotente)"
else
  bad "MIG2 re-aplicar falhou ou mudou totais — $(printf '%s' "$out" | grep -m1 ERROR)"
fi

tot() { Pq -c "SELECT total || '|' || subtotal FROM public.sales_orders WHERE id = 'd0000000-0000-0000-0000-00000000000$1'"; }
eq B1 "bruto → líquido (2 × 50 − 10)" "$(tot 1)" "90.00|90.00"
eq B2 "centavo por linha (78,04 → 78,03)" "$(tot 2)" "78.03|78.03"
eq B3 "linha com desconto_valor NULL → intocado (ausente ≠ zero)" "$(tot 3)" "4650|4650"
eq B4 "linha do APP → intocada" "$(tot 4)" "100|100"
eq B5 "importado APAGADO → intocado" "$(tot 5)" "100|100"
eq B6 "importado já certo → intocado e fora do backup" "$(tot 6)|$(Pq -c "SELECT count(*) FROM private.leva11_backfill_total WHERE sales_order_id = 'd0000000-0000-0000-0000-000000000006'")" "90|90|0"
eq K1 "backup guarda o antes dos 2 alvos" "$(Pq -c "SELECT string_agg(right(sales_order_id::text, 1) || ':' || total_antes || '>' || total_depois, ',' ORDER BY sales_order_id) FROM private.leva11_backfill_total")" "1:100>90.00,2:78.04>78.03"
eq K2 "backup não cresce no MIG2" "$(Pq -c "SELECT count(*) FROM private.leva11_backfill_total")" "2"
eq R1 "authenticated não lê o backup" "$(P -tA -c "SET ROLE authenticated" -c "SELECT count(*) FROM private.leva11_backfill_total" 2>&1 | grep -oE 'permission denied|42501|^[0-9]+$' | head -1)" "permission denied"

echo "═══ $PASS ✅ · $FAIL ❌ ═══"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$((PASS + FAIL))" = "$TOTAL_ESPERADO" ] || { echo "❌ rodou $((PASS + FAIL)) asserts, esperado $TOTAL_ESPERADO"; FIM=1; exit 1; }
FIM=1
[ "$FAIL" = 0 ] && echo "FIM-OK $SLUG" && exit 0
exit 1
