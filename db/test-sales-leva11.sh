#!/usr/bin/env bash
# test-sales-leva11.sh — prova PG17 das migrations 20261202150000 (feed + RPC) e 20261202150100 (trigger de origem Omie)
# ================================================================================================
# /sales leva 11 (revisão final Codex): M1 order_feed sem o recibo cujo gêmeo importado está vivo (o importado
# vence); M2 trigger: authenticated/anon não alteram nem criam pedido de origem Omie; M3 aplicar_edicao_pedido_omie
# (8 args) grava o total por linha e aceita as duas fórmulas da transição de edge.
#
# Banco: o bootstrap de db/test-order-feed-leva5.sh (stubs + schema-snapshot + migrations da view até a leva 3) +
# 20261128212140 REAL (leva 5, corpo vivo na prod: md5 777c… conferido por psql-ro em 02/12) + a RPC de 8 args da
# PROD (db/fixtures/aplicar-edicao-pedido-omie-8args-prod.sql, md5 69e4… em 02/12) + a migration desta leva (cópia —
# a sabotagem age nela).
#
#   MIG/MIG2 aplica com a PÓS verde e re-aplica · I1 security_invoker segue true
#   F1 recibo com gêmeo vivo sai do feed (o importado fica) · F2 recibo com gêmeo APAGADO fica · F3 recibo sem gêmeo fica
#   F4 order_feed_total conta o PV uma vez · F5 paridade: as demais linhas iguais antes × depois
#   F6 staff (authenticated) lê o feed sem 42501 e vê 1 linha do PV · F7 quem não vê o importado continua vendo o recibo
#   T1 staff muda total de importado → 42501 · T2 staff muda deleted_at de importado → 42501 · T3 staff INSERT de importado
#      VÁLIDO → 42501 · T7 service_role insere o mesmo (passa) · T4 staff edita rascunho do app (passa) · T5 service_role muda importado (passa) · T6 postgres
#      (caminho DEFINER) muda importado (passa)
#   R1 p_total por linha (3,03) grava 3,03 · R2 p_total cru da v1.61 (3,015) grava 3,03 · R3 p_total fora das duas → 22023
#
# Uso:  bash db/test-sales-leva11.sh > /tmp/t.log 2>&1; echo "exit=$?"
#       HARNESS_LC_ALL=pt_BR.UTF-8 bash db/test-sales-leva11.sh
#       bash db/test-sales-leva11.sh --falsificar        (controle verde + sabotagens, num locale; rode nos dois)
#       IMPRIMIR_MD5=1 bash db/test-sales-leva11.sh   (md5 dos corpos novos, para a PRE/PÓS)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5911}"
SLUG="sales-leva11"
export LC_ALL="${HARNESS_LC_ALL:-C}" LANG="${HARNESS_LC_ALL:-C}"
MIG_ORIG="$REPO_ROOT/supabase/migrations/20261202150000_sales_leva11_feed_gemeo_origem_omie_centavos.sql"
MIG_TRG="$REPO_ROOT/supabase/migrations/20261202150100_sales_orders_origem_omie_imutavel.sql"
MIG_LEVA5="$REPO_ROOT/supabase/migrations/20261128212140_order_feed_quantidade_e_busca_sem_fabricar.sql"
MIG_LEVA3="$REPO_ROOT/supabase/migrations/20261127214433_order_feed_origem_fim_busca_exclusao.sql"
MIG_VENDEDOR="$REPO_ROOT/supabase/migrations/20261113120000_vendedor_pedido_omie.sql"
MIG_VIEW="$REPO_ROOT/supabase/migrations/20261102160821_order_feed_sem_cte.sql"
MIG_TOTAL="$REPO_ROOT/supabase/migrations/20261123120000_order_feed_vendedor_total.sql"
FIX_8ARGS="$REPO_ROOT/db/fixtures/aplicar-edicao-pedido-omie-8args-prod.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=20

if [ "${1:-}" = "--falsificar" ]; then
  # nome:VERMELHOS:VERDES-de-controle   (ID!MARCA = vermelho de execução com a marca)
  SABOTAGENS="sem_filtro_gemeo:F1,F4,F6:F2,F3
              gemeo_apagado_conta:F2:F1,F3
              trigger_ignora_update:T1,T2:T3,T4
              trigger_ignora_insert:T3:T1,T4
              trigger_barra_todos:T5,T6,T7:T1
              rpc_cru:R2:R1,R3
              rpc_sem_tolerancia_crua:R2:R1,R3
              rpc_sem_recusa:R3:R1
              invoker_off:MIG!POS_FALHOU
              trigger_definer:MIG!POS_FALHOU
              trigger_com_delete:MIG!POS_FALHOU
              trigger_so_notes:MIG!POS_FALHOU
              rpc_service_role:MIG!POS_FALHOU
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
# 20261128212140 REAL (leva 5) — o corpo da view que está na prod em 02/12.
P -q -f "$MIG_LEVA5" >/dev/null 2>"$TMPD/leva5.err" || { echo "INFRA: 20261128212140 não aplicou"; tail -5 "$TMPD/leva5.err"; exit 1; }
[ "$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true))")" = "777cd218e819867f7aadd1af432e5101" ] || { echo "INFRA: view local ≠ a da prod (777c…)"; exit 1; }
# RPC de 8 args COMO NA PROD; EXECUTE só do dono (a prod revoga de todos — os wrappers DEFINER chamam).
P -q -f "$FIX_8ARGS" >/dev/null 2>"$TMPD/fix.err" || { echo "INFRA: fixture 8 args não aplicou"; tail -5 "$TMPD/fix.err"; exit 1; }
P -q -c "REVOKE ALL ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) FROM PUBLIC, anon, authenticated, service_role" >/dev/null
[ "$(Pq -c "SELECT md5(pg_get_functiondef('public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz)'::regprocedure))")" = "69e492beef84d7a8493f076a1adda77a" ] || { echo "INFRA: RPC local ≠ a da prod (69e4…)"; exit 1; }
# Policy de UPDATE de staff como na prod (20260724120000): cap_pedido_escrever sem filtro de origem.
P -q <<'SQL' >/dev/null
GRANT UPDATE (items, subtotal, total, notes, customer_document, customer_address, customer_phone, ready_by_date, omie_payload, deleted_at, status) ON public.sales_orders TO authenticated;
GRANT INSERT ON public.sales_orders TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.sales_orders TO service_role;
ALTER ROLE service_role BYPASSRLS;
SQL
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
  (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c1', 'CLIENTE UM', '11.111.111/0001-11', true),
  (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c2', 'ALIAS FISCAL', '22.222.222/0001-22', true);
-- PV 900: importado vivo (sob o alias c2) + recibo do app (c1) → o recibo sai.
-- PV 901: importado APAGADO + recibo → o recibo fica.   PV 902: só o recibo → fica.   r4: rascunho sem PV.
INSERT INTO public.sales_orders (id, customer_user_id, items, subtotal, total, status, account, created_at, omie_pedido_id, hash_payload, deleted_at, order_date_kpi) VALUES
  ('30000000-0000-0000-0000-000000000900', '00000000-0000-0000-0000-0000000000c2', '[{"descricao":"Verniz","quantidade":1}]', 120, 120, 'faturado', 'oben', '2026-11-10 12:00:00+00', 900, 'omie_oben_900', NULL, '2026-11-10'),
  ('30000000-0000-0000-0000-000000000901', '00000000-0000-0000-0000-0000000000c1', '[{"descricao":"Seladora","quantidade":1}]', 50, 50, 'cancelado', 'oben', '2026-11-11 12:00:00+00', 901, 'omie_oben_901', '2026-11-12 00:00:00+00', '2026-11-11');
INSERT INTO public.sales_orders (id, customer_user_id, items, subtotal, total, status, account, created_at, omie_pedido_id, hash_payload) VALUES
  ('20000000-0000-0000-0000-000000000900', '00000000-0000-0000-0000-0000000000c1', '[{"descricao":"Verniz","quantidade":1}]', 100, 100, 'enviado', 'oben', '2026-11-10 12:00:00+00', 900, NULL),
  ('20000000-0000-0000-0000-000000000901', '00000000-0000-0000-0000-0000000000c1', '[{"descricao":"Seladora","quantidade":1}]', 50, 50, 'enviado', 'oben', '2026-11-11 12:00:00+00', 901, NULL),
  ('20000000-0000-0000-0000-000000000902', '00000000-0000-0000-0000-0000000000c1', '[{"descricao":"Lixa","quantidade":2}]', 30, 30, 'enviado', 'colacor', '2026-11-12 12:00:00+00', 902, NULL),
  ('20000000-0000-0000-0000-000000000904', '00000000-0000-0000-0000-0000000000c1', '[{"descricao":"Thinner","quantidade":1}]', 9, 9, 'rascunho', 'oben', '2026-11-13 12:00:00+00', NULL, NULL);
-- Recibo do app para a RPC (M3): app, PV 905, sem gêmeo, lido no passado.
INSERT INTO public.sales_orders (id, customer_user_id, items, subtotal, total, status, account, created_at, omie_pedido_id, hash_payload, omie_reconciliado_em) VALUES
  ('20000000-0000-0000-0000-000000000905', '00000000-0000-0000-0000-0000000000c1', '[{"omie_codigo_produto":11,"quantidade":1,"valor_unitario":1,"desconto":0}]', 1, 1, 'enviado', 'colacor', '2026-11-14 12:00:00+00', 905, NULL, '2026-11-14 12:00:00+00');
CREATE TABLE public.feed_antes AS SELECT * FROM public.order_feed;
SQL

MIG="$TMPD/mig.sql"
# As duas irmãs da leva 11 num arquivo só (aplicado em UMA transação): a sabotagem age na cópia.
cat "$MIG_ORIG" "$MIG_TRG" > "$MIG"
sabotar() { # $1 = expressão perl; exige que MUDE o arquivo (sabotagem que não casa = teatro)
  local antes depois
  antes="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  perl -0pi -e "$1" "$MIG"
  depois="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  [ "$antes" != "$depois" ] || { echo "INFRA: sabotagem '$SABOTAGEM' não casou nada"; exit 2; }
}
# Sabotagem de COMPORTAMENTO desliga a PÓS por md5 — quem tem de pegar é o assert de execução.
sem_md5() { sabotar "s/IS DISTINCT FROM '[0-9a-f]{32}' THEN/IS DISTINCT FROM NULL AND false THEN/g"; }
if [ "${IMPRIMIR_MD5:-}" = "1" ]; then
  perl -0pi -e "s/IS DISTINCT FROM '\@\@MD5_[A-Z_]+\@\@' THEN/IS DISTINCT FROM NULL AND false THEN/g; s/'\@\@MD5_[A-Z_]+\@\@'/'x'/g" "$MIG"
  P -q -f "$MIG" >/dev/null
  echo "MD5_VIEW_NOVO=$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true))")"
  echo "MD5_RPC_NOVO=$(Pq -c "SELECT md5(pg_get_functiondef('public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz)'::regprocedure))")"
  FIM=1; exit 0
fi
# shellcheck disable=SC2016  # $ nas expressões é do PERL, não do shell
case "${SABOTAGEM:-}" in
  "") ;;
  sem_filtro_gemeo)        sem_md5; sabotar 's/      AND NOT \(\n        so\.hash_payload IS NULL/      AND NOT (false AND\n        so.hash_payload IS NULL/' ;;
  gemeo_apagado_conta)     sem_md5; sabotar 's/             AND g\.deleted_at IS NULL\n//' ;;
  trigger_ignora_update)   sabotar "s/IF TG_OP = 'UPDATE' AND/IF false AND TG_OP = 'UPDATE' AND/" ;;
  trigger_ignora_insert)   sabotar "s/IF TG_OP = 'INSERT' AND/IF false AND TG_OP = 'INSERT' AND/" ;;
  trigger_barra_todos)     sabotar "s/IF current_user NOT IN \('authenticated', 'anon'\) THEN\n    RETURN NEW;\n  END IF;//" ;;
  rpc_cru)                 sem_md5; sabotar 's/         subtotal             = v_soma_itens,\n         total                = v_soma_itens,/         subtotal             = p_total,\n         total                = p_total,/' ;;
  rpc_sem_tolerancia_crua) sem_md5; sabotar 's/ AND abs\(p_total - v_soma_crua\) > 0\.005 THEN/ THEN/' ;;
  rpc_sem_recusa)          sem_md5; sabotar 's/IF abs\(p_total - v_soma_itens\) > 0\.005 AND/IF false AND abs(p_total - v_soma_itens) > 0.005 AND/' ;;
  invoker_off)             sem_md5; sabotar 's/WITH \(security_invoker = true\)\nAS/WITH (security_invoker = false)\nAS/' ;;
  trigger_definer)         sabotar 's/LANGUAGE plpgsql\nSECURITY INVOKER\nSET search_path TO \x27\x27/LANGUAGE plpgsql\nSECURITY DEFINER\nSET search_path TO \x27\x27/' ;;
  trigger_com_delete)      sabotar 's/BEFORE INSERT OR UPDATE ON public\.sales_orders/BEFORE INSERT OR UPDATE OR DELETE ON public.sales_orders/' ;;
  trigger_so_notes)        sabotar 's/BEFORE INSERT OR UPDATE ON public\.sales_orders/BEFORE INSERT OR UPDATE OF notes ON public.sales_orders/' ;;
  rpc_service_role)        sabotar 's/(\$function\$;\n)/$1GRANT EXECUTE ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) TO service_role;\n/' ;;
  corpo_alheio)            P -q -c "CREATE OR REPLACE VIEW public.order_feed WITH (security_invoker = true) AS SELECT * FROM public.feed_antes" >/dev/null 2>&1 || P -q -c "ALTER VIEW public.order_feed SET (security_barrier = true)" >/dev/null ;;
  *) echo "INFRA: sabotagem desconhecida $SABOTAGEM"; exit 2 ;;
esac

# ── a migration ─────────────────────────────────────────────────────────────────────────────────
if out="$(P -q --single-transaction -c "\\set VERBOSITY verbose" -f "$MIG" 2>&1)"; then
  ok "MIG aplica com a PÓS verde"
else
  bad "MIG não aplicou — $(printf '%s' "$out" | grep -m1 'ERROR' | cut -c1-220)"
  # Transacional: a falha não deixa nada aplicado (outra conexão vê o estado de antes).
  ROLLBACK_OK="$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true)) = '777cd218e819867f7aadd1af432e5101' AND md5(pg_get_functiondef('public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz)'::regprocedure)) = '69e492beef84d7a8493f076a1adda77a' AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_sales_orders_origem_omie_imutavel')")"
  echo "ROLLBACK_OK=$ROLLBACK_OK"
  echo "PASS=$PASS  FAIL=$FAIL (abortado na MIG)"; FIM=1; exit 1
fi
if out="$(P -q --single-transaction -f "$MIG" 2>&1)"; then ok "MIG2 re-aplicar é seguro (idempotente)"; else bad "MIG2 re-aplicar falhou — $(printf '%s' "$out" | grep -m1 ERROR)"; fi
eq I1 "security_invoker segue ligado" "$(Pq -c "SELECT array_to_string(reloptions, ',') FROM pg_class WHERE oid = 'public.order_feed'::regclass")" "security_invoker=true"

ids() { Pq -c "SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '-') FROM public.order_feed WHERE omie_pedido_id = $1" ; }
eq F1 "PV 900: só o importado no feed" "$(ids 900)" "30000000-0000-0000-0000-000000000900"
eq F2 "PV 901 (importado apagado): o recibo fica" "$(ids 901)" "20000000-0000-0000-0000-000000000901"
eq F3 "PV 902 (sem gêmeo): o recibo fica" "$(ids 902)" "20000000-0000-0000-0000-000000000902"
eq F4 "order_feed_total conta o PV 900 uma vez (pedidos·soma)" "$(Pq -c "SELECT pedidos || '·' || soma FROM public.order_feed_total(p_account => 'oben', p_status => ARRAY['faturado','enviado'])")" "2·170.00"
COLS="origin, id, created_at, account, order_number, omie_pedido_id, customer_user_id, customer_name, item_names, item_quantity, status, subtotal, total, busca, origem_omie"
eq F5 "paridade: fora o recibo 900, nada muda" "$(Pq -c "SELECT (SELECT count(*) FROM (SELECT $COLS FROM public.feed_antes WHERE id <> '20000000-0000-0000-0000-000000000900' EXCEPT ALL SELECT $COLS FROM public.order_feed) a) + (SELECT count(*) FROM (SELECT $COLS FROM public.order_feed EXCEPT ALL SELECT $COLS FROM public.feed_antes) b)")" "0"

R() { P -tA -c "SET test.uid = '$1'" -c "SET ROLE authenticated" -c "$2" 2>&1 | tail -1; }
eq F6 "staff lê o feed sem 42501 e vê 1 linha do PV 900" "$(R 00000000-0000-0000-0000-0000000000e1 "SELECT count(*) FROM public.order_feed WHERE omie_pedido_id = 900")" "1"
eq F7 "cliente que não vê o importado (alias) segue vendo o recibo" "$(R 00000000-0000-0000-0000-0000000000c1 "SELECT string_agg(id::text, ',') FROM public.order_feed WHERE omie_pedido_id = 900")" "20000000-0000-0000-0000-000000000900"

# Negativo por SQLSTATE + MARCA; o positivo conta linhas.
Rst() { P -tA -c "SET test.uid = '00000000-0000-0000-0000-0000000000e1'" -c "SET ROLE authenticated" -c "\\set VERBOSITY verbose" -c "$1" 2>&1 | grep -oE 'ERROR:  [0-9A-Z]{5}: [A-Z_]+' | head -1 || true; }
eq T1 "staff muda total de importado → 42501 ORIGEM_OMIE_IMUTAVEL" "$(Rst "UPDATE public.sales_orders SET total = 1 WHERE id = '30000000-0000-0000-0000-000000000900'")" "ERROR:  42501: ORIGEM_OMIE_IMUTAVEL"
eq T2 "staff muda deleted_at de importado → 42501" "$(Rst "UPDATE public.sales_orders SET deleted_at = now() WHERE id = '30000000-0000-0000-0000-000000000900'")" "ERROR:  42501: ORIGEM_OMIE_IMUTAVEL"
INS_VALIDO="INSERT INTO public.sales_orders (id, customer_user_id, items, subtotal, total, status, account, omie_pedido_id, hash_payload, order_date_kpi, created_at) VALUES ('30000000-0000-0000-0000-000000077777', '00000000-0000-0000-0000-0000000000c1', '[{\"descricao\":\"Verniz\",\"quantidade\":1}]', 10, 10, 'importado', 'oben', 77777, 'omie_oben_77777', '2026-11-20', '2026-11-20 12:00:00+00')"
eq T3 "staff INSERT de importado VÁLIDO (PID, hash, data) → 42501" "$(Rst "$INS_VALIDO")" "ERROR:  42501: ORIGEM_OMIE_IMUTAVEL"
eq T4 "staff edita rascunho do app (passa)" "$(R 00000000-0000-0000-0000-0000000000e1 "WITH u AS (UPDATE public.sales_orders SET notes = 'ok' WHERE id = '20000000-0000-0000-0000-000000000904' RETURNING 1) SELECT count(*) FROM u")" "1"
eq T5 "service_role muda importado (passa)" "$(P -tA -c "SET ROLE service_role" -c "WITH u AS (UPDATE public.sales_orders SET total = 121 WHERE id = '30000000-0000-0000-0000-000000000900' RETURNING 1) SELECT count(*) FROM u" 2>&1 | tail -1)" "1"
eq T7 "service_role insere o MESMO importado válido (passa)" "$(P -tA -c "SET ROLE service_role" -c "WITH i AS ($INS_VALIDO RETURNING 1) SELECT count(*) FROM i" 2>&1 | tail -1)" "1"
eq T6 "postgres (caminho DEFINER) muda importado (passa)" "$(Pq -c "WITH u AS (UPDATE public.sales_orders SET total = 120 WHERE id = '30000000-0000-0000-0000-000000000900' RETURNING 1) SELECT count(*) FROM u" 2>&1 | tail -1)" "1"

# M3: 3 linhas de 0,5 × 2,01 — por linha 3,03; cru 3,015.
ITEMS='[{"omie_codigo_produto":11,"quantidade":0.5,"valor_unitario":2.01,"desconto":0},{"omie_codigo_produto":12,"quantidade":0.5,"valor_unitario":2.01,"desconto":0},{"omie_codigo_produto":13,"quantidade":0.5,"valor_unitario":2.01,"desconto":0}]'
ITENS='[{"omie_codigo_produto":11,"quantity":0.5,"unit_price":2.01,"discount":0},{"omie_codigo_produto":12,"quantity":0.5,"unit_price":2.01,"discount":0},{"omie_codigo_produto":13,"quantity":0.5,"unit_price":2.01,"discount":0}]'
rpc() { P -tA -c "\\set VERBOSITY verbose" -c "SELECT public.aplicar_edicao_pedido_omie('20000000-0000-0000-0000-000000000905', '$ITEMS', '$ITENS', $1, 'n', '{}', '{}', now())" 2>&1 | grep -oE 'ERROR:  [0-9A-Z]{5}' | head -1 || true; }
tot() { Pq -c "SELECT total || '·' || subtotal FROM public.sales_orders WHERE id = '20000000-0000-0000-0000-000000000905'"; }
r="$(rpc 3.03)"; eq R1 "p_total por linha (3,03) grava 3,03" "${r:-ok}·$(tot)" "ok·3.03·3.03"
P -q -c "UPDATE public.sales_orders SET total = 1, subtotal = 1 WHERE id = '20000000-0000-0000-0000-000000000905'" >/dev/null
r="$(rpc 3.015)"; eq R2 "p_total cru da v1.61 (3,015) grava o canônico 3,03" "${r:-ok}·$(tot)" "ok·3.03·3.03"
eq R3 "p_total fora das duas fórmulas (3,05) → 22023" "$(rpc 3.05)" "ERROR:  22023"

echo "═══ $PASS ✅ · $FAIL ❌ ═══"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$((PASS + FAIL))" = "$TOTAL_ESPERADO" ] || { echo "❌ rodou $((PASS + FAIL)) asserts, esperado $TOTAL_ESPERADO"; FIM=1; exit 1; }
FIM=1
[ "$FAIL" = 0 ] && echo "FIM-OK $SLUG" && exit 0
exit 1
