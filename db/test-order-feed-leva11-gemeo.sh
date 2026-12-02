#!/usr/bin/env bash
# test-order-feed-leva11-gemeo.sh — prova PG17 da migration 20261202153000_order_feed_sem_gemeo_do_app.sql
# ================================================================================================
# /sales leva 11 (B1): o PV com linha do app + linha importada (gêmeos) aparece UMA vez no feed e soma
# UMA vez em order_feed_total ("Todos" e "Meus").
#
# Banco: o MESMO bootstrap de db/test-order-feed-leva5.sh + 20261128212140 REAL (corpo vivo na prod, md5
# 777c… conferido por psql-ro em 2026-12-02) + a migration desta leva (cópia — a sabotagem age nela).
# ACL de sales_orders por coluna = a da prod (gemeo_importado_id FECHADO antes desta migration).
#
#   MIG   aplica com a PÓS verde · MIG2 re-aplicar é seguro · I1 security_invoker segue true
#   G1    linha do app com gêmea VIVA sai da view · G2 a importada fica
#   G3    linha do app com gêmea APAGADA fica (o PV não some) · G4 linha do app sem gêmeo fica
#   T1    order_feed_total "Todos" (staff) conta o PV uma vez · T2 "Meus" (vendedor da importada) idem
#   R1    staff lê a view (sem 42501 da coluna nova) · R2 customer só vê os próprios
#
# Uso:  bash db/test-order-feed-leva11-gemeo.sh > /tmp/t.log 2>&1; echo "exit=$?"
#       HARNESS_LC_ALL=pt_BR.UTF-8 bash db/test-order-feed-leva11-gemeo.sh
#       bash db/test-order-feed-leva11-gemeo.sh --falsificar
#       IMPRIMIR_MD5=1 bash db/test-order-feed-leva11-gemeo.sh   (md5 do corpo novo, para a PRE/PÓS)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5911}"
SLUG="order-feed-leva11-gemeo"
export LC_ALL="${HARNESS_LC_ALL:-C}" LANG="${HARNESS_LC_ALL:-C}"
MIG_ORIG="$REPO_ROOT/supabase/migrations/20261202153000_order_feed_sem_gemeo_do_app.sql"
MIG_LEVA5="$REPO_ROOT/supabase/migrations/20261128212140_order_feed_quantidade_e_busca_sem_fabricar.sql"
MIG_LEVA3="$REPO_ROOT/supabase/migrations/20261127214433_order_feed_origem_fim_busca_exclusao.sql"
MIG_VENDEDOR="$REPO_ROOT/supabase/migrations/20261113120000_vendedor_pedido_omie.sql"
MIG_VIEW="$REPO_ROOT/supabase/migrations/20261102160821_order_feed_sem_cte.sql"
MIG_TOTAL="$REPO_ROOT/supabase/migrations/20261123120000_order_feed_vendedor_total.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=11

if [ "${1:-}" = "--falsificar" ]; then
  # nome:VERMELHOS:VERDES-de-controle   (ID!MARCA = vermelho de execução com a marca)
  SABOTAGENS="sem_filtro:MIG!POS_FALHOU
              sem_filtro_sem_pos:G1,T1,T2:G2,G3,G4
              filtro_sem_vivo:MIG!POS_FALHOU
              filtro_sem_vivo_sem_pos:G3:G1,G2,G4
              sem_grant:MIG!POS_FALHOU
              sem_grant_sem_pos:R1:G1,G2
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
# 20261128212140 REAL (a PRE dela confere 7f74… local = prod de então).
P -q -f "$MIG_LEVA5" >/dev/null 2>"$TMPD/leva5.err" || { echo "INFRA: 20261128212140 não aplicou"; tail -5 "$TMPD/leva5.err"; exit 1; }
MD5_VIVO="$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true))")"
[ "$MD5_VIVO" = "777cd218e819867f7aadd1af432e5101" ] || { echo "INFRA: corpo vivo local ($MD5_VIVO) ≠ o da prod — o md5 daqui não vale lá"; exit 1; }
GEMEO_ACL="$(Pq -c "SELECT has_column_privilege('authenticated', 'public.sales_orders', 'gemeo_importado_id', 'SELECT')")"
[ "$GEMEO_ACL" = "f" ] || { echo "INFRA: gemeo_importado_id já legível antes da migration — a prod (2026-12-02) é f"; exit 1; }
echo "═══ setup pronto (PG17 :$PORT, LC_ALL=$LC_ALL${SABOTAGEM:+, SABOTAGEM=$SABOTAGEM}) ═══"

# ── seed ────────────────────────────────────────────────────────────────────────────────────────
# e1 staff · v1 vendedor (staff) · c1/c2 clientes
# 101: app + importada VIVA (o par que contava 2×) · 102: app + importada APAGADA · 103: só app
P -q <<'SQL' >/dev/null
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-0000000000e1'), ('00000000-0000-0000-0000-0000000000a1'),
  ('00000000-0000-0000-0000-0000000000c1'), ('00000000-0000-0000-0000-0000000000c2')
ON CONFLICT DO NOTHING;
DELETE FROM public.user_roles WHERE user_id::text LIKE '00000000-0000-0000-0000-0000000000%';
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000a1', 'employee'),
  ('00000000-0000-0000-0000-0000000000c1', 'customer'), ('00000000-0000-0000-0000-0000000000c2', 'customer');
INSERT INTO public.profiles (id, user_id, name, document, is_approved) VALUES
  (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c1', 'CLIENTE UM', '11.111.111/0001-11', true),
  (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c2', 'CLIENTE DOIS', '22.222.222/0001-22', true);
INSERT INTO public.sales_orders (id, customer_user_id, status, total, subtotal, items, account, omie_pedido_id,
                                 omie_numero_pedido, hash_payload, omie_payload, order_date_kpi, created_at,
                                 vendedor_user_id, vendedor_omie_codigo, vendedor_lido_em) VALUES
  ('a0000000-0000-0000-0000-000000000101', '00000000-0000-0000-0000-0000000000c1', 'faturado', 600, 600, '[]', 'oben', 101,
   '101', 'omie_oben_101', NULL, '2026-04-06', '2026-04-06 12:00Z', '00000000-0000-0000-0000-0000000000a1', 77, now()),
  ('a0000000-0000-0000-0000-000000000102', '00000000-0000-0000-0000-0000000000c1', 'faturado', 40, 40, '[]', 'oben', 102,
   '102', 'omie_oben_102', NULL, '2026-04-07', '2026-04-07 12:00Z', '00000000-0000-0000-0000-0000000000a1', 77, now());
INSERT INTO public.sales_orders (id, customer_user_id, status, total, subtotal, items, account, omie_pedido_id,
                                 omie_numero_pedido, hash_payload, omie_payload, order_date_kpi, created_at) VALUES
  ('b0000000-0000-0000-0000-000000000101', '00000000-0000-0000-0000-0000000000c1', 'enviado', 527.20, 527.20, '[]', 'oben', 101,
   '101', NULL, '{}', '2026-04-06', '2026-04-06 13:49Z'),
  ('b0000000-0000-0000-0000-000000000102', '00000000-0000-0000-0000-0000000000c1', 'enviado', 30, 30, '[]', 'oben', 102,
   '102', NULL, '{}', '2026-04-07', '2026-04-07 13:49Z'),
  ('b0000000-0000-0000-0000-000000000103', '00000000-0000-0000-0000-0000000000c2', 'enviado', 5, 5, '[]', 'oben', NULL,
   NULL, NULL, NULL, NULL, '2026-04-08 13:49Z');
UPDATE public.sales_orders SET vendedor_user_id = '00000000-0000-0000-0000-0000000000a1', vendedor_omie_codigo = 77, vendedor_lido_em = now()
 WHERE id = 'b0000000-0000-0000-0000-000000000101';
-- a importada do 102 é excluída depois (soft delete): o ponteiro da linha do app fica
UPDATE public.sales_orders SET deleted_at = now() WHERE id = 'a0000000-0000-0000-0000-000000000102';
SQL
PONT="$(Pq -c "SELECT string_agg(coalesce(gemeo_importado_id::text, '-'), ',' ORDER BY id) FROM public.sales_orders WHERE id::text LIKE 'b0000000%'")"
[ "$PONT" = "a0000000-0000-0000-0000-000000000101,a0000000-0000-0000-0000-000000000102,-" ] || { echo "INFRA: trigger do gêmeo não derivou o ponteiro ($PONT)"; exit 1; }

MIG="$TMPD/mig.sql"
cp "$MIG_ORIG" "$MIG"
sabotar() { # $1 = expressão perl; exige que MUDE o arquivo (sabotagem que não casa = teatro)
  local antes depois
  antes="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  perl -0pi -e "$1" "$MIG"
  depois="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  [ "$antes" != "$depois" ] || { echo "INFRA: sabotagem '$SABOTAGEM' não casou nada"; exit 2; }
}
# A PÓS por md5 pegaria qualquer sabotagem de corpo — desligada nas de COMPORTAMENTO. As "_sem_pos" tiram
# a PÓS inteira: quem tem de pegar é o assert de execução (G*/T*/R*), não a migration.
sem_md5() { sabotar "s/IS DISTINCT FROM '[0-9a-f]{32}' THEN/IS DISTINCT FROM NULL AND false THEN/g"; }
sem_pos() { sabotar 's/DO \$pos\$.*?\$pos\$;//s'; }
if [ "${IMPRIMIR_MD5:-}" = "1" ]; then
  perl -0pi -e "s/IS DISTINCT FROM '\@\@MD5_[A-Z_]+\@\@' THEN/IS DISTINCT FROM NULL AND false THEN/g; s/'\@\@MD5_[A-Z_]+\@\@'/'x'/g" "$MIG"
  P -q -f "$MIG" >/dev/null
  echo "MD5_VIEW_NOVO=$(Pq -c "SELECT md5(pg_get_viewdef('public.order_feed'::regclass, true))")"
  FIM=1; exit 0
fi
FILTRO_RE='AND NOT EXISTS \(SELECT 1 FROM public\.sales_orders g\n\s+WHERE g\.id = so\.gemeo_importado_id AND g\.deleted_at IS NULL\)'
# shellcheck disable=SC2016  # $ nas expressões é do PERL, não do shell
case "${SABOTAGEM:-}" in
  "") ;;
  sem_filtro)              sem_md5; sabotar "s/$FILTRO_RE//" ;;
  sem_filtro_sem_pos)      sem_pos; sabotar "s/$FILTRO_RE//" ;;
  filtro_sem_vivo)         sem_md5; sabotar 's/WHERE g\.id = so\.gemeo_importado_id AND g\.deleted_at IS NULL\)/WHERE g.id = so.gemeo_importado_id)/' ;;
  filtro_sem_vivo_sem_pos) sem_pos; sabotar 's/WHERE g\.id = so\.gemeo_importado_id AND g\.deleted_at IS NULL\)/WHERE g.id = so.gemeo_importado_id)/' ;;
  sem_grant)               sabotar 's/^GRANT SELECT \(gemeo_importado_id\)[^\n]*\n//m' ;;
  sem_grant_sem_pos)       sem_pos; sabotar 's/^GRANT SELECT \(gemeo_importado_id\)[^\n]*\n//m' ;;
  invoker_off)             sem_md5; sabotar 's/WITH \(security_invoker = true\)\nAS/WITH (security_invoker = false)\nAS/' ;;
  corpo_alheio)            # outra sessão recriou a view (corpo da leva 5 com um filtro a mais) antes desta migration
                           perl -0ne 'print $1 if /(CREATE OR REPLACE VIEW public\.order_feed.*?LEFT JOIN public\.profiles p ON p\.user_id = f\.customer_user_id;)/s' "$MIG_LEVA5" \
                             | sed 's/WHERE so.deleted_at IS NULL/WHERE so.deleted_at IS NULL AND so.total IS NOT NULL/' | P -q >/dev/null ;;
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

na_view() { Pq -c "SELECT count(*) FROM public.order_feed WHERE origin = 'sales' AND id = '$1'"; }
eq G1 "linha do app com gêmea VIVA sai da view" "$(na_view b0000000-0000-0000-0000-000000000101)" "0"
eq G2 "a importada viva fica" "$(na_view a0000000-0000-0000-0000-000000000101)" "1"
eq G3 "linha do app com gêmea APAGADA fica (o PV não some)" "$(na_view b0000000-0000-0000-0000-000000000102)" "1"
eq G4 "linha do app sem gêmeo fica" "$(na_view b0000000-0000-0000-0000-000000000103)" "1"

R() { P -tA -c "SET test.uid = '$1'" -c "SET ROLE authenticated" -c "$2" 2>&1 | tail -1; }
# 101 (600, pela importada) + 102 (30, pela linha do app) + 103 (5) — o 527,20 da linha do app do 101 não entra.
eq T1 "order_feed_total Todos (staff) conta o PV uma vez" "$(R 00000000-0000-0000-0000-0000000000e1 "SELECT pedidos || '|' || soma FROM public.order_feed_total()")" "3|635.00"
eq T2 "order_feed_total Meus (vendedor da importada) conta o PV uma vez" "$(R 00000000-0000-0000-0000-0000000000a1 "SELECT pedidos || '|' || soma FROM public.order_feed_total(p_vendedor => '00000000-0000-0000-0000-0000000000a1')")" "1|600.00"
eq R1 "staff lê a view (sem 42501 da coluna nova)" "$(R 00000000-0000-0000-0000-0000000000e1 "SELECT count(*) FROM public.order_feed WHERE origin = 'sales'")" "3"
eq R2 "customer só vê os próprios" "$(R 00000000-0000-0000-0000-0000000000c2 "SELECT count(*) FROM public.order_feed WHERE origin = 'sales'")" "1"

echo "═══ $PASS ✅ · $FAIL ❌ ═══"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$((PASS + FAIL))" = "$TOTAL_ESPERADO" ] || { echo "❌ rodou $((PASS + FAIL)) asserts, esperado $TOTAL_ESPERADO"; FIM=1; exit 1; }
FIM=1
[ "$FAIL" = 0 ] && echo "FIM-OK $SLUG" && exit 0
exit 1
