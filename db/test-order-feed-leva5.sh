#!/usr/bin/env bash
# test-order-feed-leva5.sh — prova PG17 da migration 20261128212140_order_feed_quantidade_e_busca_sem_fabricar.sql
# ================================================================================================
# /sales leva 5: item_quantity NULL quando algum item não tem quantidade legível (M2) e busca_base sem o
# "0,00" do total nulo (M1).
#
# Banco: o MESMO bootstrap de db/test-order-feed-leva3-b.sh (stubs + schema-snapshot + 20261113120000 +
# 20261102160821 + ACL de prod por coluna + 20261123120000) + 20261127214433 REAL (corpo vivo na prod,
# md5 7f74… conferido por psql-ro em 2026-11-28) + a migration desta leva (cópia — a sabotagem age nela).
# O seed entra ANTES desta migration: a view antiga é fotografada e comparada com a nova.
#
#   MIG   aplica com a PÓS verde · MIG2 re-aplicar é seguro · I1 security_invoker segue true
#   Q1    afiação com item sem `quantity` → NULL (era 1 por item) · Q2 afiação legível → a soma (3,5)
#   Q3    venda com item sem `quantidade` → NULL (era a soma parcial) · Q4 items não-lista → NULL
#   Q5    lista vazia → 0 · Q6 quantidade "abc" → NULL, sem 22P02 (o cast só roda no legível)
#   PB    paridade: as outras 14 colunas iguais antes × depois (EXCEPT ALL nos dois sentidos)
#   PQ    item_quantity igual antes × depois em todo pedido com itens legíveis
#   B1    busca_base_pedido com total NULL não escreve "0" · B2 total 0 real segue "0.00"/"0,00"
#   B3    sales_orders.busca_base (STORED, não recalculada) = a função nova em TODA linha
#   R1    staff lê a view (sem 42501) · R2 customer só vê os próprios (SECURITY INVOKER)
#
# Uso:  bash db/test-order-feed-leva5.sh > /tmp/t.log 2>&1; echo "exit=$?"
#       HARNESS_LC_ALL=pt_BR.UTF-8 bash db/test-order-feed-leva5.sh
#       bash db/test-order-feed-leva5.sh --falsificar
#       IMPRIMIR_MD5=1 bash db/test-order-feed-leva5.sh   (md5 dos corpos novos, para a PRE/PÓS)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5891}"
SLUG="order-feed-leva5"
export LC_ALL="${HARNESS_LC_ALL:-C}" LANG="${HARNESS_LC_ALL:-C}"
MIG_ORIG="$REPO_ROOT/supabase/migrations/20261128212140_order_feed_quantidade_e_busca_sem_fabricar.sql"
MIG_LEVA3="$REPO_ROOT/supabase/migrations/20261127214433_order_feed_origem_fim_busca_exclusao.sql"
MIG_VENDEDOR="$REPO_ROOT/supabase/migrations/20261113120000_vendedor_pedido_omie.sql"
MIG_VIEW="$REPO_ROOT/supabase/migrations/20261102160821_order_feed_sem_cte.sql"
MIG_TOTAL="$REPO_ROOT/supabase/migrations/20261123120000_order_feed_vendedor_total.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=16

if [ "${1:-}" = "--falsificar" ]; then
  # nome:VERMELHOS:VERDES-de-controle   (ID!MARCA = vermelho de execução com a marca)
  SABOTAGENS="parcial_volta:Q1,Q3,Q6:Q2,Q5
              sem_coalesce_legivel:Q1,Q3:Q2,Q6
              cast_sem_guarda:Q6:Q2
              vazia_nula:Q5:Q1,Q2
              total_zero:MIG!POS_FALHOU
              total_nao_nulo_muda:MIG!POS_FALHOU
              invoker_off:MIG!POS_FALHOU
              corpo_alheio:MIG!PRE_FALHOU"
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
P -q -f "$MIG_VENDEDOR" >/dev/null 2>"$TMPD/pre.err" || { echo "INFRA: 20261113120000 não aplicou"; tail -5 "$TMPD/pre.err"; exit 1; }
perl -0pe 's/DO \$pre\$.*?\$pre\$;//s' "$MIG_VIEW" > "$TMPD/view.sql"
P -q -f "$TMPD/view.sql" >/dev/null 2>"$TMPD/view.err" || { echo "INFRA: 20261102160821 não aplicou"; tail -5 "$TMPD/view.err"; exit 1; }
# pg_cron não existe no PG17 local: schedule/unschedule de mentira sobre a cron.job dos stubs.
P -q <<'SQL' >/dev/null
CREATE OR REPLACE FUNCTION cron.schedule(p_nome text, p_agenda text, p_cmd text) RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO cron.job (jobid, schedule, command, jobname, active)
  VALUES ((SELECT coalesce(max(jobid), 0) + 1 FROM cron.job), p_agenda, p_cmd, p_nome, true) RETURNING jobid $f$;
CREATE OR REPLACE FUNCTION cron.unschedule(p_nome text) RETURNS boolean LANGUAGE sql AS $f$
  DELETE FROM cron.job WHERE jobname = p_nome RETURNING true $f$;
SQL
# ACL de prod (psql-ro, 2026-11-27): sales_orders por COLUNA (S = SELECT, U = UPDATE).
P -q <<'SQL' >/dev/null
GRANT USAGE ON SCHEMA auth TO authenticated, anon;
GRANT USAGE ON SCHEMA private TO authenticated;
REVOKE SELECT, UPDATE, DELETE ON public.sales_orders FROM authenticated;
GRANT SELECT (id, customer_user_id, created_by, items, subtotal, discount, total, status, notes, omie_pedido_id,
              omie_numero_pedido, created_at, updated_at, account, hash_payload, deleted_at) ON public.sales_orders TO authenticated;
GRANT UPDATE (items, subtotal, total, status, notes, deleted_at) ON public.sales_orders TO authenticated;
GRANT SELECT ON public.orders, public.profiles, public.order_feed TO authenticated;
SQL
P -q -f "$MIG_TOTAL" >/dev/null 2>"$TMPD/tot.err" || { echo "INFRA: 20261123120000 não aplicou"; tail -5 "$TMPD/tot.err"; exit 1; }
# 20261127214433 REAL (a PRE dela confere o corpo antigo local = o de 20261102160821).
P -q -f "$MIG_LEVA3" >/dev/null 2>"$TMPD/leva3.err" || { echo "INFRA: 20261127214433 não aplicou"; tail -5 "$TMPD/leva3.err"; exit 1; }
MD5_ANTES="$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true))")"
[ "$MD5_ANTES" = "7f74d95f5205b25fa9e35c64f20bb44e" ] || { echo "INFRA: corpo vivo local ($MD5_ANTES) ≠ o da prod — o md5 daqui não vale lá"; exit 1; }
FN_ANTES="$(Pq -c "SELECT md5(pg_get_functiondef('private.busca_base_pedido(text,jsonb,text,numeric)'::regprocedure))")"
[ "$FN_ANTES" = "96644bddea4c35d52f4af675a55e3a43" ] || { echo "INFRA: busca_base_pedido local ($FN_ANTES) ≠ a da prod"; exit 1; }
echo "═══ setup pronto (PG17 :$PORT, LC_ALL=$LC_ALL${SABOTAGEM:+, SABOTAGEM=$SABOTAGEM}) ═══"

# ── seed (ANTES da migration: a view antiga é fotografada) ───────────────────────────────────────
P -q <<'SQL' >/dev/null
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-0000000000e1'), ('00000000-0000-0000-0000-0000000000c1'), ('00000000-0000-0000-0000-0000000000c2')
ON CONFLICT DO NOTHING;
DELETE FROM public.user_roles WHERE user_id::text LIKE '00000000-0000-0000-0000-0000000000%';
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000c1', 'customer'),
  ('00000000-0000-0000-0000-0000000000c2', 'customer');
INSERT INTO public.profiles (id, user_id, name, document, is_approved) VALUES
  (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c1', 'ÁLVARO & CIA', '11.111.111/0001-11', true),
  (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c2', 'JOÃO &amp; FILHOS', '22.222.222/0001-22', true);
-- s1 legível · s2 um item sem quantidade · s3 items não-lista · s4 lista vazia · s5 quantidade "abc"
INSERT INTO public.sales_orders (id, customer_user_id, items, subtotal, total, status, account, created_at, omie_numero_pedido) VALUES
  ('20000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1',
   '[{"descricao":"Verniz PU Açaí","quantidade":2},{"descricao":"Lixa","quantidade":1.5}]', 100.005, 100.005, 'enviado', 'oben', '2026-11-01 12:00:00+00', '4821'),
  ('20000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000c1',
   '[{"descricao":"Seladora","quantidade":3},{"descricao":"Thinner"}]', 70, 70, 'enviado', 'oben', '2026-11-02 12:00:00+00', NULL),
  ('20000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-0000000000c2', '{"nao":"lista"}', 50, 50, 'rascunho', 'colacor', '2026-11-03 12:00:00+00', NULL),
  ('20000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-0000000000c2', '[]', 0, 0, 'rascunho', 'colacor', '2026-11-04 12:00:00+00', NULL),
  ('20000000-0000-0000-0000-000000000005', '00000000-0000-0000-0000-0000000000c2', '[{"descricao":"Primer","quantidade":"abc"}]', 9, 9, 'rascunho', 'colacor', '2026-11-05 12:00:00+00', NULL);
-- a1 afiação com item sem `quantity` (contava 1 cada) · a2 afiação legível (2 + 1,5)
INSERT INTO public.orders (id, user_id, items, subtotal, total, status, created_at, service_type, delivery_option) VALUES
  ('50000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1',
   '[{"category":"Faca","quantity":2},{"name":"Serra"},{}]', 10, 10, 'pedido_recebido', '2026-11-04 12:00:00+00', 'afiacao', 'retirada'),
  ('50000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000c2',
   '[{"category":"Faca","quantity":2},{"name":"Serra","quantity":"1.5"}]', 0, 0, 'pedido_recebido', '2026-11-05 12:00:00+00', 'afiacao', 'retirada');
CREATE TABLE public.feed_antes AS SELECT * FROM public.order_feed;
SQL

MIG="$TMPD/mig.sql"
cp "$MIG_ORIG" "$MIG"
sabotar() { # $1 = expressão perl; exige que MUDE o arquivo (sabotagem que não casa = teatro)
  local antes depois
  antes="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  perl -0pi -e "$1" "$MIG"
  depois="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  [ "$antes" != "$depois" ] || { echo "INFRA: sabotagem '$SABOTAGEM' não casou nada"; exit 2; }
}
# Sabotagem de COMPORTAMENTO: a PÓS por md5 pegaria qualquer uma — desligada aqui, quem tem de pegar é o
# assert de execução (Q*/B*). A de CATÁLOGO/execução da PÓS fica ligada e tem de abortar a migration.
sem_md5() { sabotar "s/IS DISTINCT FROM '[0-9a-f]{32}' THEN/IS DISTINCT FROM NULL AND false THEN/g"; }
if [ "${IMPRIMIR_MD5:-}" = "1" ]; then
  perl -0pi -e "s/IS DISTINCT FROM '\@\@MD5_[A-Z_]+\@\@' THEN/IS DISTINCT FROM NULL AND false THEN/g; s/'\@\@MD5_[A-Z_]+\@\@'/'x'/g" "$MIG"
  P -q -f "$MIG" >/dev/null
  echo "MD5_VIEW_NOVO=$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true))")"
  echo "MD5_FN_NOVO=$(Pq -c "SELECT md5(pg_get_functiondef('private.busca_base_pedido(text,jsonb,text,numeric)'::regprocedure))")"
  FIM=1; exit 0
fi
# shellcheck disable=SC2016  # $ nas expressões é do PERL, não do shell
case "${SABOTAGEM:-}" in
  "") ;;
  parcial_volta)         sem_md5; sabotar 's/bool_and\(q\.legivel\) IS DISTINCT FROM false/true/' ;;
  sem_coalesce_legivel)  sem_md5; sabotar 's/COALESCE\(\(elem->>k\.chave\) ~ (\x27[^\x27]+\x27), false\)/((elem->>k.chave) ~ $1)/' ;;
  cast_sem_guarda)       sem_md5; sabotar 's/sum\(CASE WHEN q\.legivel THEN q\.texto::numeric END\)/sum(q.texto::numeric)/' ;;
  vazia_nula)            sem_md5; sabotar 's/THEN COALESCE\(sum\(CASE WHEN q\.legivel THEN q\.texto::numeric END\), 0\) END/THEN sum(CASE WHEN q.legivel THEN q.texto::numeric END) END/' ;;
  total_zero)            sem_md5; sabotar 's/COALESCE\(round\(p_total, 2\)::text, \x27\x27\)/round(COALESCE(p_total, 0), 2)::text/' ;;
  total_nao_nulo_muda)   sem_md5; sabotar 's/COALESCE\(replace\(round\(p_total, 2\)::text/COALESCE(replace(round(p_total, 1)::text/' ;;
  invoker_off)           sem_md5; sabotar 's/WITH \(security_invoker = true\)\nAS/WITH (security_invoker = false)\nAS/' ;;
  corpo_alheio)          P -q -c "CREATE OR REPLACE FUNCTION private.busca_base_pedido(p_origin text, p_items jsonb, p_numero text, p_total numeric) RETURNS text LANGUAGE sql IMMUTABLE AS \$f\$ SELECT 'outra sessao'::text \$f\$" >/dev/null ;;
  *) echo "INFRA: sabotagem desconhecida $SABOTAGEM"; exit 2 ;;
esac

# ── a migration ─────────────────────────────────────────────────────────────────────────────────
if out="$(P -q -c "\\set VERBOSITY verbose" -f "$MIG" 2>&1)"; then
  ok "MIG aplica com a PÓS verde"
else
  bad "MIG não aplicou — $(printf '%s' "$out" | grep -m1 'ERROR' | cut -c1-220)"
  echo "PASS=$PASS  FAIL=$FAIL (abortado na MIG)"; FIM=1; exit 1
fi
if out="$(P -q -f "$MIG" 2>&1)"; then
  ok "MIG2 re-aplicar é seguro (idempotente)"
else
  bad "MIG2 re-aplicar falhou — $(printf '%s' "$out" | grep -m1 ERROR)"
fi
eq I1 "security_invoker segue ligado" "$(Pq -c "SELECT array_to_string(reloptions, ',') FROM pg_class WHERE oid = 'public.order_feed'::regclass")" "security_invoker=true"

q() { Pq -c "SELECT coalesce(item_quantity::text, 'NULL') FROM public.order_feed WHERE id = '$1'" 2>&1 | tr '\n' ' ' | sed 's/ $//'; }
eq Q1 "afiação com item sem quantity → NULL (era 1 por item)" "$(q 50000000-0000-0000-0000-000000000001)" "NULL"
eq Q2 "afiação legível → a soma" "$(q 50000000-0000-0000-0000-000000000002)" "3.5"
eq Q3 "venda com item sem quantidade → NULL (era a soma parcial)" "$(q 20000000-0000-0000-0000-000000000002)" "NULL"
eq Q4 "items não-lista → NULL" "$(q 20000000-0000-0000-0000-000000000003)" "NULL"
eq Q5 "lista vazia → 0" "$(q 20000000-0000-0000-0000-000000000004)" "0"
eq Q6 "quantidade \"abc\" → NULL, sem 22P02" "$(q 20000000-0000-0000-0000-000000000005)" "NULL"

COLS="origin, id, created_at, account, order_number, omie_pedido_id, customer_user_id, customer_name, item_names, status, subtotal, total, busca, origem_omie"
eq PB "as outras 14 colunas iguais antes × depois" "$(Pq -c "SELECT (SELECT count(*) FROM (SELECT $COLS FROM public.feed_antes EXCEPT ALL SELECT $COLS FROM public.order_feed) a) + (SELECT count(*) FROM (SELECT $COLS FROM public.order_feed EXCEPT ALL SELECT $COLS FROM public.feed_antes) b)")" "0"
eq PQ "item_quantity igual nos pedidos de itens legíveis" "$(Pq -c "SELECT count(*) FROM public.order_feed n JOIN public.feed_antes a USING (origin, id) WHERE n.id IN ('20000000-0000-0000-0000-000000000001','50000000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000004') AND n.item_quantity IS NOT DISTINCT FROM a.item_quantity")" "3"

eq B1 "total NULL não escreve \"0\" na busca" "$(Pq -c "SELECT position('0' IN private.busca_base_pedido('afiacao', '[]', NULL, NULL)) = 0 AND private.busca_base_pedido('afiacao', '[]', NULL, NULL) = E'\n\n\n\n'")" "t"
eq B2 "total 0 REAL segue \"0.00\"/\"0,00\"" "$(Pq -c "SELECT private.busca_base_pedido('afiacao', '[]', NULL, 0) LIKE E'%\n0.00\n0,00'")" "t"
eq B3 "busca_base STORED = a função nova em toda linha" "$(Pq -c "SELECT count(*) FROM public.sales_orders WHERE busca_base IS DISTINCT FROM private.busca_base_pedido('sales', items, omie_numero_pedido, total)")" "0"

R() { P -tA -c "SET test.uid = '$1'" -c "SET ROLE authenticated" -c "$2" 2>&1 | tail -1; }
eq R1 "staff lê a view (sem 42501)" "$(R 00000000-0000-0000-0000-0000000000e1 "SELECT count(*) FROM public.order_feed")" "7"
eq R2 "customer só vê os próprios" "$(R 00000000-0000-0000-0000-0000000000c1 "SELECT count(*) FROM public.order_feed")" "3"

echo "═══ $PASS ✅ · $FAIL ❌ ═══"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$((PASS + FAIL))" = "$TOTAL_ESPERADO" ] || { echo "❌ rodou $((PASS + FAIL)) asserts, esperado $TOTAL_ESPERADO"; FIM=1; exit 1; }
FIM=1
[ "$FAIL" = 0 ] && echo "FIM-OK $SLUG" && exit 0
exit 1
