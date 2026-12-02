#!/usr/bin/env bash
# test-condicao-pagamento-omie.sh — prova PG17 da migration 20261201223200_sales_orders_condicao_pagamento_omie.sql
# ================================================================================================
# /sales leva 10: a condição de pagamento dos pedidos importados do Omie (o cupom saía sem prazo).
#
# Banco: stubs + schema-snapshot da prod + a migration REAL (cópia — a sabotagem age na cópia).
#
#   MIG   a migration aplica com a POS verde; MIG2 re-aplicar é seguro (idempotente)
#   K1    lote: código+quantidade gravados (A28/1, 000/0) · null → lido sem código · fora do banco contado
#   K2    re-ler o MESMO lote → 0 atualizados e updated_at intocado (idempotente)
#   K3    codigo_parcela null sobre código conhecido → NÃO apaga o par (ausente ≠ apagar)
#   K4    código mudou no Omie → segue o Omie (código E quantidade) · K4b só a quantidade mudou → segue
#   K5    isolamento: mesmo pedido em OUTRA conta e a linha do APP não são tocadas
#   E1-7  payload inválido / conta inválida / duplicado → 22023 com a marca (não grava)
#   A1    authenticated não executa o escritor (42501)
#   R1    leitura do cupom (employee): payload + condição do importado
#   R2    linha do APP com gêmeo importado lido → a condição do GÊMEO (a viva), não a do payload
#   R3    cliente (sem papel staff) não lê (42501) · R4 gêmeo não lido → a própria linha · R5 id inexistente não volta
#   C1    CHECK: código sem condicao_lida_em é recusado (23514)
#
# Uso:  bash db/test-condicao-pagamento-omie.sh > /tmp/t.log 2>&1; echo "exit=$?"
#       HARNESS_LC_ALL=pt_BR.UTF-8 bash db/test-condicao-pagamento-omie.sh   (2º locale)
#       bash db/test-condicao-pagamento-omie.sh --falsificar
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5811}"
SLUG="condicao-pagamento-omie"
export LC_ALL="${HARNESS_LC_ALL:-C}" LANG="${HARNESS_LC_ALL:-C}"
MIG_ORIG="$REPO_ROOT/supabase/migrations/20261201223200_sales_orders_condicao_pagamento_omie.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=26

if [ "${1:-}" = "--falsificar" ]; then
  # nome:VERMELHOS:VERDES-de-controle   (ID!MARCA = vermelho de execução com a marca)
  SABOTAGENS="apaga_codigo:K3:K1,K2
              reescreve_sempre:K2:K1,K3
              ignora_qtde:K4b:K1,K4
              sem_isolamento:K5:K2,K3
              sem_validacao:E1,E2:E6,K1
              sem_dup:E6:E1,K1
              qtde_null_apaga:K6:K1,K4
              sem_gemeo:R2:R1,R4
              gemeo_sem_qtde:R2:R1,R4
              gemeo_sem_lida:R2b:R1,R2
              gemeo_nao_lido:R4:R1,R2
              gemeo_ignora_edicao:R6:R1,R2
              sem_gate_impressao:R3:R1
              sem_check:C1:K1
              pos_grant_select:MIG!P3_FALHOU"
  falhas=0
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
    antes=$falhas
    for a in ${reds//,/ }; do
      case "$a" in
        *!*) id="${a%%!*}"; marca="${a#*!}"   # vermelho de EXECUÇÃO: o erro tem de trazer a marca
             grep -q "^  ❌ $id .*ERROR:  $marca:" "$log" || { echo "❌ $nome: $id devia falhar com a marca $marca"; falhas=$((falhas+1)); } ;;
        *)   grep -q "^  ❌ $a " "$log" || { echo "❌ $nome: $a devia estar VERMELHO"; falhas=$((falhas+1)); } ;;
      esac
    done
    for a in ${greens//,/ }; do
      [ -n "$a" ] || continue
      grep -q "^  ✅ $a " "$log" || { echo "❌ $nome: $a (controle) devia seguir VERDE"; falhas=$((falhas+1)); }
    done
    [ "$falhas" = "$antes" ] || continue
    echo "  ✅ $nome → vermelho em [$reds]${greens:+, verde em [$greens]}"
  done
  [ "$falhas" = 0 ] || { echo "❌ FALSIFICAÇÃO FALHOU ($falhas)"; exit 1; }
  echo "✅ FALSIFICAÇÃO OK — todas as sabotagens ficaram vermelhas onde deviam"
  exit 0
fi

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$3" = "$4" ]; then ok "$1 $2 (=$3)"; else bad "$1 $2 — esperado [$4], veio [$3]"; fi; }
# Erro esperado: casa a SQLSTATE e a MARCA (ASCII, caixa fixa) — "lançou algo" não conta.
erro() { # $1 id, $2 descrição, $3 sqlstate, $4 marca, $5 sql
  local out; out="$(P -tA -c "\\set VERBOSITY verbose" -c "$5" 2>&1 || true)"
  if printf '%s' "$out" | grep -q "ERROR:  $3:" && printf '%s' "$out" | grep -q "$4"; then
    ok "$1 $2 ($3 $4)"
  else
    bad "$1 $2 — esperado $3/$4, veio: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
  fi
}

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
# ACL de prod de sales_orders (20260709163500): SELECT/UPDATE por coluna, nunca table-level.
P -q <<'SQL' >/dev/null
GRANT USAGE ON SCHEMA auth TO authenticated, anon;
REVOKE SELECT, UPDATE ON public.sales_orders FROM authenticated;
GRANT SELECT (id, customer_user_id, created_by, status, account, hash_payload) ON public.sales_orders TO authenticated;
GRANT UPDATE (status, notes) ON public.sales_orders TO authenticated;
SQL
echo "═══ setup pronto (PG17 :$PORT, LC_ALL=$LC_ALL${SABOTAGEM:+, SABOTAGEM=$SABOTAGEM}) ═══"

MIG="$TMPD/mig.sql"
cp "$MIG_ORIG" "$MIG"
sabotar() { # $1 = expressão perl; exige que MUDE o arquivo (sabotagem que não casa = teatro)
  local antes depois
  antes="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  perl -0pi -e "$1" "$MIG"
  depois="$(md5 -q "$MIG" 2>/dev/null || md5sum "$MIG" | cut -d' ' -f1)"
  [ "$antes" != "$depois" ] || { echo "INFRA: sabotagem '$SABOTAGEM' não casou nada"; exit 2; }
}
desliga_pos() { sabotar "s/RAISE EXCEPTION 'P(\\d)_FALHOU/RAISE NOTICE 'P\${1}_FALHOU/g"; }
case "${SABOTAGEM:-}" in
  "") ;;
  apaga_codigo)       sabotar 's/CASE WHEN l\.codigo IS NOT NULL THEN l\.codigo ELSE so\.condicao_parcela_codigo END/l.codigo/; s/CASE WHEN l\.codigo IS NULL THEN so\.condicao_qtde_parcelas\n/CASE WHEN false THEN so.condicao_qtde_parcelas\n/' ;;
  qtde_null_apaga)    sabotar 's/WHEN l\.qtde IS NULL AND l\.codigo = so\.condicao_parcela_codigo THEN/WHEN false THEN/' ;;
  reescreve_sempre)   sabotar 's/AND \(so\.condicao_lida_em IS NULL\n/AND (true OR so.condicao_lida_em IS NULL\n/' ;;
  ignora_qtde)        sabotar 's/\n            OR so\.condicao_qtde_parcelas  IS DISTINCT FROM a\.qtde_final\)/)/' ;;
  sem_isolamento)     sabotar 's/ON so\.hash_payload = .omie_. \|\| p_account \|\| ._. \|\| l\.codigo_pedido::text\n       AND so\.account = p_account/ON so.omie_pedido_id = l.codigo_pedido/' ;;
  sem_validacao)      sabotar 's/  \) THEN\n    RAISE EXCEPTION .CONDICAO_PAYLOAD_INVALIDO: codigo_pedido/  ) AND false THEN\n    RAISE EXCEPTION \x27CONDICAO_PAYLOAD_INVALIDO: codigo_pedido/' ;;
  sem_dup)            sabotar 's/IF v_recebidos IS DISTINCT FROM v_distintos THEN/IF false THEN/' ;;
  sem_gemeo)          sabotar 's/CASE WHEN g\.id IS NOT NULL THEN g\.condicao_parcela_codigo/CASE WHEN false THEN g.condicao_parcela_codigo/' ;;
  gemeo_sem_qtde)     sabotar 's/CASE WHEN g\.id IS NOT NULL THEN g\.condicao_qtde_parcelas/CASE WHEN false THEN g.condicao_qtde_parcelas/' ;;
  gemeo_sem_lida)     sabotar 's/CASE WHEN g\.id IS NOT NULL THEN g\.condicao_lida_em /CASE WHEN false THEN g.condicao_lida_em /' ;;
  gemeo_nao_lido)     sabotar 's/\n     AND g\.condicao_lida_em IS NOT NULL\n/\n/' ;;
  gemeo_ignora_edicao) sabotar 's/\n     AND \(so\.omie_reconciliado_em IS NULL OR g\.condicao_lida_em >= so\.omie_reconciliado_em\)//' ;;
  sem_gate_impressao) sabotar 's/  IF NOT \(\n    coalesce\(auth\.role\(\), ..\) = .service_role./  IF false AND NOT (\n    coalesce(auth.role(), \x27\x27) = \x27service_role\x27/' ;;
  sem_check)          sabotar 's/IF NOT EXISTS \(SELECT 1 FROM pg_constraint\n\s+WHERE conrelid = .public\.sales_orders.::regclass\n\s+AND conname = .sales_orders_condicao_coerente.\) THEN/IF false THEN/'; desliga_pos ;;
  pos_grant_select)   sabotar 's/-- ── postcondição /GRANT SELECT (condicao_parcela_codigo) ON public.sales_orders TO authenticated;\n-- ── postcondição /' ;;
  *) echo "INFRA: sabotagem desconhecida '$SABOTAGEM'"; exit 2 ;;
esac

# ── MIG ──────────────────────────────────────────────────────────────────────────────────────
if out="$(P -q -f "$MIG" 2>&1)"; then ok "MIG migration aplica (POS verde)"; else bad "MIG migration falhou: $(printf '%s' "$out" | grep -m1 ERROR)"; fi
if out="$(P -q -f "$MIG" 2>&1)"; then ok "MIG2 re-aplicar é seguro"; else bad "MIG2 re-aplicar falhou: $(printf '%s' "$out" | grep -m1 ERROR)"; fi

# ── semente ──────────────────────────────────────────────────────────────────────────────────
P -q <<'SQL' >/dev/null
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-0000000000e1'),  -- employee
  ('00000000-0000-0000-0000-0000000000c1');  -- cliente
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-0000-0000-0000000000e1', 'employee');
INSERT INTO public.sales_orders (customer_user_id, created_by, items, subtotal, total, status, account,
                                 omie_pedido_id, hash_payload, order_date_kpi, created_at, updated_at)
SELECT '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000e1', '[]', t, t, 'importado', a, p, 'omie_'||a||'_'||p,
       d, d + time '12:00', timestamptz '2026-01-01 00:00Z'
  FROM (VALUES ('oben', 1001, 100, date '2026-11-01'), ('oben', 1002, 200, date '2026-11-02'),
               ('oben', 1003, 300, date '2026-11-03'), ('oben', 1004, 400, date '2026-11-04'),
               ('oben', 1005, 500, date '2026-11-05'), ('colacor', 1001, 600, date '2026-11-06')) v(a, p, t, d);
SQL

reg() { Pq -c "SELECT public.sales_orders_registrar_condicao_omie('$1', '$2'::jsonb)::text" 2>&1; }
col() { Pq -c "SELECT coalesce(condicao_parcela_codigo,'-')||'|'||coalesce(condicao_qtde_parcelas::text,'-')||'|'||(condicao_lida_em IS NOT NULL)::text FROM public.sales_orders WHERE account='$1' AND hash_payload='omie_$1_$2'"; }

LOTE='[{"codigo_pedido":1001,"codigo_parcela":"A28","qtde_parcelas":1},{"codigo_pedido":1002,"codigo_parcela":"000","qtde_parcelas":0},{"codigo_pedido":1003,"codigo_parcela":null,"qtde_parcelas":null},{"codigo_pedido":9999,"codigo_parcela":"A28","qtde_parcelas":1}]'
r="$(reg oben "$LOTE")"
eq K1 "lote: A28/1 · 000/0 · null lido sem código · fora do banco contado" \
  "$(col oben 1001) $(col oben 1002) $(col oben 1003) $(col oben 1004) $(Pq -c "SELECT (j->>'recebidos')||'/'||(j->>'casados')||'/'||(j->>'atualizados')||'/'||(j->>'fora_do_banco') FROM (SELECT '$r'::jsonb j) s")" \
  "A28|1|true 000|0|true -|-|true -|-|false 4/3/3/1"

UPD_ANTES="$(Pq -c "SELECT string_agg(updated_at::text, ',' ORDER BY omie_pedido_id) FROM public.sales_orders WHERE account='oben' AND omie_pedido_id IN (1001,1002,1003)")"
r2="$(reg oben "$LOTE")"
UPD_DEPOIS="$(Pq -c "SELECT string_agg(updated_at::text, ',' ORDER BY omie_pedido_id) FROM public.sales_orders WHERE account='oben' AND omie_pedido_id IN (1001,1002,1003)")"
eq K2 "re-ler o mesmo lote: 0 atualizados, updated_at intocado" "$(Pq -c "SELECT ('$r2'::jsonb)->>'atualizados'")|$([ "$UPD_ANTES" = "$UPD_DEPOIS" ] && echo same || echo mudou)" "0|same"

reg oben '[{"codigo_pedido":1001,"codigo_parcela":null,"qtde_parcelas":null}]' >/dev/null
eq K3 "codigo_parcela null NÃO apaga o par conhecido" "$(col oben 1001)" "A28|1|true"

reg oben '[{"codigo_pedido":1001,"codigo_parcela":"S41","qtde_parcelas":3}]' >/dev/null
eq K4 "código mudou no Omie: segue o Omie (código e quantidade)" "$(col oben 1001)" "S41|3|true"
reg oben '[{"codigo_pedido":1001,"codigo_parcela":"S41","qtde_parcelas":4}]' >/dev/null
eq K4b "só a quantidade mudou: segue o Omie" "$(col oben 1001)" "S41|4|true"
reg oben '[{"codigo_pedido":1001,"codigo_parcela":"S41","qtde_parcelas":null}]' >/dev/null
eq K6 "mesmo código com quantidade ilegível (null): NÃO apaga a conhecida" "$(col oben 1001)" "S41|4|true"

# K5: linha do APP (hash NULL) do pedido 1004 + a da outra conta seguem intocadas.
P -q -c "INSERT INTO public.sales_orders (customer_user_id, created_by, items, status, account, omie_pedido_id, omie_payload)
         VALUES ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000e1', '[]', 'enviado', 'oben', 1004,
                 '{\"cabecalho\":{\"codigo_parcela\":\"030\"}}')" >/dev/null
reg oben '[{"codigo_pedido":1004,"codigo_parcela":"A07","qtde_parcelas":1}]' >/dev/null
eq K5 "isolamento: outra conta e linha do app intocadas" "$(col colacor 1001)|$(Pq -c "SELECT count(*) FROM public.sales_orders WHERE hash_payload IS NULL AND condicao_lida_em IS NOT NULL")|$(col oben 1004)" "-|-|false|0|A07|1|true"

erro E1 "codigo_parcela número (perde os zeros)" 22023 CONDICAO_PAYLOAD_INVALIDO "SELECT public.sales_orders_registrar_condicao_omie('oben', '[{\"codigo_pedido\":1005,\"codigo_parcela\":28,\"qtde_parcelas\":1}]')"
erro E2 "codigo_parcela com espaço nas pontas" 22023 CONDICAO_PAYLOAD_INVALIDO "SELECT public.sales_orders_registrar_condicao_omie('oben', '[{\"codigo_pedido\":1005,\"codigo_parcela\":\" A28\",\"qtde_parcelas\":1}]')"
erro E3 "qtde sem código" 22023 CONDICAO_PAYLOAD_INVALIDO "SELECT public.sales_orders_registrar_condicao_omie('oben', '[{\"codigo_pedido\":1005,\"codigo_parcela\":null,\"qtde_parcelas\":2}]')"
erro E4 "qtde 100" 22023 CONDICAO_PAYLOAD_INVALIDO "SELECT public.sales_orders_registrar_condicao_omie('oben', '[{\"codigo_pedido\":1005,\"codigo_parcela\":\"A28\",\"qtde_parcelas\":100}]')"
erro E5 "conta colacor_sc" 22023 CONDICAO_CONTA_INVALIDA "SELECT public.sales_orders_registrar_condicao_omie('colacor_sc', '[]')"
erro E6 "pedido duplicado no lote" 22023 CONDICAO_PAYLOAD_DUPLICADO "SELECT public.sales_orders_registrar_condicao_omie('oben', '[{\"codigo_pedido\":1005,\"codigo_parcela\":\"A28\"},{\"codigo_pedido\":1005,\"codigo_parcela\":\"000\"}]')"
erro E7 "codigo_parcela vazio" 22023 CONDICAO_PAYLOAD_INVALIDO "SELECT public.sales_orders_registrar_condicao_omie('oben', '[{\"codigo_pedido\":1005,\"codigo_parcela\":\"\"}]')"
eq E8 "payload inválido não gravou" "$(col oben 1005)" "-|-|false"

erro A1 "authenticated não executa o escritor" 42501 "permission denied" "SET ROLE authenticated; SELECT public.sales_orders_registrar_condicao_omie('oben', '[]')"

# ── leitura do cupom ─────────────────────────────────────────────────────────────────────────
imp() { Pq -c "SET ROLE authenticated; SET test.uid = '$1'; $2" 2>&1 | tail -1; }
ID1001="$(Pq -c "SELECT id FROM public.sales_orders WHERE hash_payload='omie_oben_1001'")"
APP1004="$(Pq -c "SELECT id FROM public.sales_orders WHERE hash_payload IS NULL AND omie_pedido_id=1004")"
eq R1 "employee lê payload + condição do importado" \
  "$(imp 00000000-0000-0000-0000-0000000000e1 "SELECT coalesce(omie_payload::text,'NULL')||'|'||condicao_parcela_codigo||'|'||condicao_qtde_parcelas||'|'||(condicao_lida_em IS NOT NULL) FROM public.staff_get_sales_order_impressao(ARRAY['$ID1001']::uuid[])")" \
  "NULL|S41|4|true"
eq R2 "linha do APP com gêmeo lido: a condição do GÊMEO (a viva), payload o do app" \
  "$(imp 00000000-0000-0000-0000-0000000000e1 "SELECT (omie_payload->'cabecalho'->>'codigo_parcela')||'|'||condicao_parcela_codigo||'|'||condicao_qtde_parcelas FROM public.staff_get_sales_order_impressao(ARRAY['$APP1004']::uuid[])")" \
  "030|A07|1"
eq R2b "...e a leitura (lida_em) é a do gêmeo, não NULL da linha do app" \
  "$(imp 00000000-0000-0000-0000-0000000000e1 "SELECT (condicao_lida_em IS NOT NULL)::text FROM public.staff_get_sales_order_impressao(ARRAY['$APP1004']::uuid[])")" "true"
erro R3 "cliente (sem papel staff) não lê" 42501 "requer perfil de staff" "SET ROLE authenticated; SET test.uid = '00000000-0000-0000-0000-0000000000c1'; SELECT * FROM public.staff_get_sales_order_impressao(ARRAY['$ID1001']::uuid[])"
# R4: gêmeo NÃO lido (1005) → a própria linha (sem condição; o cupom cai no payload do app).
P -q -c "INSERT INTO public.sales_orders (customer_user_id, created_by, items, status, account, omie_pedido_id, omie_payload)
         VALUES ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000e1', '[]', 'enviado', 'oben', 1005,
                 '{\"cabecalho\":{\"codigo_parcela\":\"045\"}}')" >/dev/null
APP1005="$(Pq -c "SELECT id FROM public.sales_orders WHERE hash_payload IS NULL AND omie_pedido_id=1005")"
eq R4 "gêmeo não lido: a própria linha (condição NULL, payload do app)" \
  "$(imp 00000000-0000-0000-0000-0000000000e1 "SELECT (omie_payload->'cabecalho'->>'codigo_parcela')||'|'||coalesce(condicao_parcela_codigo,'-')||'|'||(condicao_lida_em IS NULL) FROM public.staff_get_sales_order_impressao(ARRAY['$APP1005']::uuid[])")|$(Pq -c "SELECT (gemeo_importado_id IS NOT NULL)::text FROM public.sales_orders WHERE id='$APP1005'")" \
  "045|-|true|true"
eq R5 "id inexistente não volta (o cupom marca leitura incompleta)" \
  "$(imp 00000000-0000-0000-0000-0000000000e1 "SELECT count(*) FROM public.staff_get_sales_order_impressao(ARRAY['$ID1001', '99999999-9999-9999-9999-999999999999']::uuid[])")" "1"

# R6: o app EDITOU o prazo (write-back com omie_reconciliado_em) DEPOIS da leitura do gêmeo → vale o payload do app.
P -q -c "UPDATE public.sales_orders SET omie_reconciliado_em = now() + interval '1 hour', omie_payload = '{\"cabecalho\":{\"codigo_parcela\":\"A56\"}}' WHERE id = '$APP1004'" >/dev/null
eq R6 "edição do app mais nova que a leitura do gêmeo: o payload do app (condição da linha = NULL)" \
  "$(imp 00000000-0000-0000-0000-0000000000e1 "SELECT (omie_payload->'cabecalho'->>'codigo_parcela')||'|'||coalesce(condicao_parcela_codigo,'-')||'|'||(condicao_lida_em IS NULL)::text FROM public.staff_get_sales_order_impressao(ARRAY['$APP1004']::uuid[])")" \
  "A56|-|true"

erro C1 "CHECK: código sem condicao_lida_em" 23514 sales_orders_condicao_coerente "UPDATE public.sales_orders SET condicao_parcela_codigo = 'A28', condicao_lida_em = NULL WHERE hash_payload = 'omie_oben_1005'"

echo "═══ $PASS ✅ · $FAIL ❌ (esperado $TOTAL_ESPERADO ✅) ═══"
[ "$FAIL" = 0 ] && [ "$PASS" = "$TOTAL_ESPERADO" ] || exit 1
echo "PROVA_CONDICAO_PAGAMENTO_OMIE_OK"
