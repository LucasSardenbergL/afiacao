#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# Prova PG17 da migration 20261204141257_drop_resolver_com_recibo_9args.sql
# (remove a LÁPIDE pedido_edicao_omie_resolver_com_recibo de 9 args; a de 11, o núcleo de 8 e a posse de 9 ficam).
#
#   bash db/test-drop-resolver-recibo-9args.sh                       → suíte (locale C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-drop-resolver-recibo-9args.sh
#   bash db/test-drop-resolver-recibo-9args.sh --falsificar          → controle verde + cada sabotagem (uma camada por
#                                                                       vez), nos DOIS locales (C e pt_BR.UTF-8)
#
# Base = a do db/test-pedido-edicao-cabecalho.sh (fixture da PROD: aplicar_edicao_pedido_omie de 8 args VIVA). Aplica a
# posse (20261127120100), o recibo (20261129120000) e a liberação com cabeçalho (20261201113627) REAIS e, sobre elas,
# a cópia (talvez sabotada) desta.
# ══════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG_POSSE="$REPO_ROOT/supabase/migrations/20261127120100_pedido_edicao_omie_posse_duravel.sql"
MIG_RECIBO="$REPO_ROOT/supabase/migrations/20261129120000_pedido_edicao_omie_recibo_da_releitura.sql"
MIG_CABECALHO="$REPO_ROOT/supabase/migrations/20261201113627_pedido_edicao_omie_liberacao_le_cabecalho.sql"
MIG_REAL="$REPO_ROOT/supabase/migrations/20261204141257_drop_resolver_com_recibo_9args.sql"
FIX_8ARGS="$REPO_ROOT/db/fixtures/aplicar-edicao-pedido-omie-8args-prod.sql"
NOVE='public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)'
ONZE='public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)'
APL8='public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)'
APL9='public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid)'

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<assert que TEM de acusá-la>
  SABOTAGENS="sem_drop:A0 sem_drop_sem_post:D1 drop_errado_sem_post:D2 pre_cego:P1 grant_nucleo_sem_post:D4
    grant_sandbox_post:A0"
  LOGDIR="$(mktemp -d "/tmp/falsifica-drop-resolver-9args.XXXXXX")"
  falhas=0; vermelhas=0
  for loc in C pt_BR.UTF-8; do
    echo "== CONTROLE ($loc) =="
    if ! LOCALE_TESTE="$loc" SABOTAGEM="" bash "$0" > "$LOGDIR/controle-$loc.log" 2>&1; then
      echo "CONTROLE VERMELHO em $loc — falsificacao abortada (log: $LOGDIR/controle-$loc.log)"
      tail -25 "$LOGDIR/controle-$loc.log"; exit 1
    fi
    grep -q '^TESTE_DROP_RESOLVER_9ARGS_OK$' "$LOGDIR/controle-$loc.log" || { echo "CONTROLE ($loc) sem marcador de fim"; exit 1; }
    grep -q "^LOCALE_ATIVO=$loc\$" "$LOGDIR/controle-$loc.log" || { echo "CONTROLE ($loc) nao rodou no locale pedido"; exit 1; }
    echo "controle verde em $loc ($(grep -c '^  OK ' "$LOGDIR/controle-$loc.log") OK)"
    for par in $SABOTAGENS; do
      s="${par%%:*}"; a="${par#*:}"
      log="$LOGDIR/$s-$loc.log"
      if LOCALE_TESTE="$loc" SABOTAGEM="$s" bash "$0" > "$log" 2>&1; then
        echo "XX $s ($loc): suite ficou VERDE"; falhas=$((falhas+1)); continue
      fi
      if ! grep -q "^SABOTAGEM ATIVA: $s\$" "$log"; then
        echo "XX $s ($loc): sabotagem NAO aplicou (log: $log)"; falhas=$((falhas+1)); continue
      fi
      if ! grep -q "^  FAIL $a " "$log"; then
        echo "XX $s ($loc): vermelho, mas NAO no assert $a (log: $log)"; falhas=$((falhas+1)); continue
      fi
      vermelhas=$((vermelhas+1))
      echo "ok $s ($loc) -> vermelho em $a"
    done
  done
  echo "SABOTAGENS: $vermelhas vermelhas / $falhas falhas"
  [ "$falhas" -eq 0 ] || exit 1
  echo "FALSIFICACAO_DROP_RESOLVER_9ARGS_OK"
  exit 0
fi

export PGVER=17
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5551}"
SLUG="drop-resolver-9args-$$"
TMPD="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMPD/data"
LOCALE_TESTE="${LOCALE_TESTE:-C}"
export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT

# ── Cópia da migration (a sabotagem só mexe na cópia) ──
MIG="$TMPD/mig.sql"
cp "$MIG_REAL" "$MIG"
sab() { sed -i.bak "$1" "$MIG"; rm -f "$MIG.bak"; }
antes_do_post() { awk -v ins="$1" '/^DO \$post\$/ && !feito { print ins; feito=1 } { print }' "$MIG" > "$MIG.n" && mv "$MIG.n" "$MIG"; }
sem_post() { for a in "$@"; do sab "s/RAISE EXCEPTION '$a FALHOU/RAISE NOTICE '$a FALHOU/"; done; }
# Tira o bloco PÓS INTEIRO: com o DROP na assinatura errada, a PÓS também ERRA (has_function_privilege de função
# ausente) e desfaz tudo — neutralizar só os RAISE deixaria a sabotagem vermelha no A0, não na prova executada.
# shellcheck disable=SC2016  # o \$ e literal do sed (o dollar-quote do bloco PÓS), nao expansao
sem_bloco_post() { sab '/^DO \$post\$$/,/^\$post\$;$/d'; }
case "${SABOTAGEM:-}" in
  "") ;;
  sem_drop)              sab 's/^DROP FUNCTION IF EXISTS .*RESTRICT;$/SELECT 1;/' ;;
  sem_drop_sem_post)     sab 's/^DROP FUNCTION IF EXISTS .*RESTRICT;$/SELECT 1;/'; sem_bloco_post ;;
  drop_errado_sem_post)  sab 's/^\(DROP FUNCTION IF EXISTS .*timestamptz\)) RESTRICT;$/\1, boolean, text) RESTRICT;/'; sem_bloco_post ;;
  pre_cego)              sab "s/RAISE EXCEPTION 'PRE FALHOU/RAISE NOTICE 'PRE FALHOU/" ;;
  grant_nucleo_sem_post) antes_do_post "GRANT EXECUTE ON FUNCTION $APL8 TO service_role;"; sem_post D4 ;;
  # Um beneficiário FORA das 3 roles conhecidas (sandbox_exec, BYPASSRLS na PROD): só a allowlist por aclexplode pega.
  grant_sandbox_post)    antes_do_post "GRANT EXECUTE ON FUNCTION $ONZE TO sandbox_exec;" ;;
  *) echo "SABOTAGEM desconhecida: $SABOTAGEM"; exit 2 ;;
esac
if [ -n "${SABOTAGEM:-}" ]; then
  if cmp -s "$MIG" "$MIG_REAL"; then echo "sabotagem $SABOTAGEM nao alterou a copia"; exit 2; fi
  echo "SABOTAGEM ATIVA: $SABOTAGEM"
fi

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMPD/pg.log" -w start >/dev/null

# lc_messages=C: em pt_BR o prefixo vira "ERRO:" — a sentinela de SQLSTATE é ASCII fixa nos 2 locales.
export PGOPTIONS="-c lc_messages=C"
P()  { "$PGBIN/psql" -X -h /tmp -p "$PORT" -U postgres -d postgres -q -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -At "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
SR() { Pq -c "SET ROLE service_role" -c "$1"; }
# SQLSTATE do erro (ou SEM_ERRO). $1 = papel, $2 = SQL.
estado_sql() {
  local saida
  if saida="$(P -v VERBOSITY=verbose -c "SET ROLE $1" -c "$2" 2>&1)"; then
    echo "SEM_ERRO"
  else
    printf '%s\n' "$saida" | grep -o 'ERROR:  [0-9A-Z]\{5\}' | head -1 | sed 's/ERROR:  //'
  fi
}

echo "LOCALE_ATIVO=$(Pq -c "SELECT datcollate FROM pg_database WHERE datname = current_database()")"
# ── ZONA 1: base Supabase + fixture da PROD ──
P -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid', true), '')::uuid $f$;
ALTER ROLE service_role BYPASSRLS;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  AS $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;

CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY,
  account text,
  omie_pedido_id bigint,
  status text,
  hash_payload text,
  customer_user_id uuid,
  items jsonb,
  subtotal numeric,
  total numeric,
  notes text,
  omie_payload jsonb,
  omie_response jsonb,
  omie_reconciliado_em timestamptz,
  envio_omie_reivindicado_em timestamptz,
  deleted_at timestamptz,
  updated_at timestamptz DEFAULT now()
);
CREATE TABLE public.order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sales_order_id uuid, customer_user_id uuid, product_id uuid, omie_codigo_produto bigint,
  quantity numeric NOT NULL, unit_price numeric, discount numeric, desconto_valor numeric,
  hash_payload text, omie_codigo_item bigint, created_at timestamptz
);
CREATE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql
  AS $f$ BEGIN NEW.updated_at = now(); RETURN NEW; END $f$;
CREATE TRIGGER update_sales_orders_updated_at BEFORE UPDATE ON public.sales_orders
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
GRANT SELECT, INSERT, UPDATE, DELETE ON public.sales_orders, public.order_items TO service_role;
GRANT SELECT, UPDATE ON public.sales_orders TO authenticated;
-- PROD: o default ACL de public concede tudo a sandbox_exec* (BYPASSRLS) — o fecho por allowlist tem de tirar.
CREATE ROLE sandbox_exec BYPASSRLS;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO sandbox_exec;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO sandbox_exec;
-- Dependência (não sob teste): a RPC de revisão de crédito VIVA tem esta assinatura (pré-flight 2026-11-27);
-- o stub grava cada chamada para provar se a revisão foi ou não registrada.
CREATE TABLE public.revisoes_registradas (sales_order_id uuid, em timestamptz DEFAULT clock_timestamp());
CREATE FUNCTION public.credito_registrar_revisao(p_sales_order_id uuid, p_company text, p_contexto text,
  p_omie_codigo_cliente bigint, p_codigo_parcela text, p_parcela_origem text, p_itens jsonb, p_user_id uuid)
  RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
  AS $f$ BEGIN INSERT INTO public.revisoes_registradas (sales_order_id) VALUES (p_sales_order_id);
            RETURN jsonb_build_object('revisao', gen_random_uuid(), 'seq', 1); END $f$;
REVOKE ALL ON FUNCTION public.credito_registrar_revisao(uuid, text, text, bigint, text, text, jsonb, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.credito_registrar_revisao(uuid, text, text, bigint, text, text, jsonb, uuid) TO service_role;
SQL
P -f "$FIX_8ARGS" >/dev/null
P -c "REVOKE ALL ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) FROM PUBLIC, anon, authenticated; GRANT EXECUTE ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) TO service_role;"
# A exclusão antiga (a edge no ar a chama): presença conferida pela PÓS.
P -c "CREATE FUNCTION public.sales_order_excluir_sem_envio(p_sales_order_id uuid, p_somente_orcamento boolean DEFAULT false) RETURNS text LANGUAGE sql AS \$f\$ SELECT 'stub'::text \$f\$;"

# ── ZONA 2: a cadeia REAL até a lápide ──
P -f "$MIG_POSSE" >/dev/null
P -f "$MIG_RECIBO" >/dev/null
P -f "$MIG_CABECALHO" >/dev/null
eq "B0 a lapide de 9 args existe antes (a cadeia chegou)" "$(Pq -c "SELECT to_regprocedure('$NOVE') IS NOT NULL")" "t"

# ── P: a PRE recusa dropar uma de 9 args que NÃO é a lápide ──
P -c "CREATE OR REPLACE FUNCTION public.pedido_edicao_omie_resolver_com_recibo(p_sales_order_id uuid, p_token uuid, p_ator uuid, p_items jsonb, p_itens jsonb, p_total numeric, p_omie_payload jsonb, p_omie_response jsonb, p_lido_em timestamptz) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS \$f\$ BEGIN RETURN '{\"resultado\":\"revivida\"}'::jsonb; END \$f\$;"
if P -f "$MIG" > "$TMPD/pre.log" 2>&1; then bad "P1 a PRE aborta quando a de 9 args foi revivida — aplicou"
else
  if grep -q 'PRE FALHOU' "$TMPD/pre.log"; then ok "P1 a PRE aborta quando a de 9 args foi revivida"
  else bad "P1 abortou, mas nao pela PRE — $(grep -m1 'ERROR' "$TMPD/pre.log" || echo sem-erro)"; fi
fi
eq "P1b ...e a revivida segue intacta (transacao inteira desfeita)" "$(SR "SELECT public.pedido_edicao_omie_resolver_com_recibo('00000000-0000-0000-0000-000000000000', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL) ->> 'resultado'" 2>&1 | tail -1)" "revivida"
# Volta a lápide REAL (a 20261201113627 é idempotente: recria o corpo da lápide).
P -f "$MIG_CABECALHO" >/dev/null

# ── A: esta migration ──
if P -f "$MIG" > "$TMPD/apply.log" 2>&1; then ok "A0 migration aplica e a postcondicao passa"
else bad "A0 migration aplica — $(grep -m1 'ERROR' "$TMPD/apply.log" || echo sem-erro)"; fi
if P -f "$MIG" > "$TMPD/apply2.log" 2>&1; then ok "A0b re-aplicar e idempotente"
else bad "A0b re-aplicar — $(grep -m1 'ERROR' "$TMPD/apply2.log" || echo sem-erro)"; fi

MASTER=00000000-0000-0000-0000-0000000000a1
CLI=00000000-0000-0000-0000-0000000000c1
PA=10000000-0000-0000-0000-000000000001; TA=20000000-0000-0000-0000-000000000001
P -c "INSERT INTO public.user_roles VALUES ('$MASTER', 'master');"
P -c "INSERT INTO public.sales_orders (id, account, omie_pedido_id, status, hash_payload, customer_user_id, items, subtotal, total, notes, omie_payload)
      VALUES ('$PA', 'oben', 1001, 'pendente', 'app_$PA', '$CLI',
              '[{\"omie_codigo_produto\":11,\"quantidade\":1,\"valor_unitario\":10,\"desconto\":0,\"valor_total\":10}]', 10, 10,
              'nota do app', '{\"cabecalho\":{\"codigo_cliente\":77}}');
      INSERT INTO public.order_items (sales_order_id, customer_user_id, omie_codigo_produto, quantity, unit_price, discount, created_at)
      VALUES ('$PA', '$CLI', 11, 1, 10, 0, now() - interval '3 days');
      INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, reivindicada_em, despachada_em, desfecho, desfecho_em)
      VALUES ('$TA', 'oben', 1001, '$PA', now() - interval '30 minutes', now() - interval '20 minutes', NULL, NULL);"
ITEMS='[{"omie_codigo_produto":11,"quantidade":2,"valor_unitario":10,"desconto":0,"valor_total":20},{"omie_codigo_produto":12,"quantidade":1,"valor_unitario":5.5,"desconto":0,"valor_total":5.5}]'
ITENS='[{"omie_codigo_produto":11,"quantity":2,"unit_price":10,"discount":0},{"omie_codigo_produto":12,"quantity":1,"unit_price":5.5,"discount":0}]'
PAYLOAD='{"cabecalho":{"codigo_cliente":77,"codigo_parcela":"000"},"det":[]}'

# ── D: a lápide sumiu; a edge antiga (9 args NOMEADOS, como o PostgREST) falha FECHADA ──
eq "D1 a de 9 args nao existe mais" "$(Pq -c "SELECT to_regprocedure('$NOVE') IS NULL")" "t"
eq "D1b chamada de 9 args nomeados (edge < v1.60) = 42883, nao resolve para a de 11" "$(estado_sql service_role "SELECT public.pedido_edicao_omie_resolver_com_recibo(p_sales_order_id => '$PA', p_token => '$TA', p_ator => '$MASTER', p_items => '$ITEMS'::jsonb, p_itens => '$ITENS'::jsonb, p_total => 25.5, p_omie_payload => '$PAYLOAD'::jsonb, p_omie_response => '{}'::jsonb, p_lido_em => now())")" "42883"
eq "D1c ...e nada foi liberado" "$(Pq -c "SELECT coalesce(desfecho,'null') FROM public.pedido_edicao_omie_tentativa WHERE token = '$TA'")" "null"
eq "D1d sobra exatamente uma resolver_com_recibo" "$(Pq -c "SELECT count(*) FROM pg_proc WHERE proname = 'pedido_edicao_omie_resolver_com_recibo'")" "1"

# A de 11 args (a vigente) segue funcionando de ponta a ponta, chamando o núcleo de 8.
eq "D2 a de 11 args (chaves NOMEADAS, como o PostgREST) libera com recibo (resolvida)" "$(SR "SELECT public.pedido_edicao_omie_resolver_com_recibo(p_sales_order_id => '$PA', p_token => '$TA', p_ator => '$MASTER', p_items => '$ITEMS'::jsonb, p_itens => '$ITENS'::jsonb, p_total => 25.5, p_omie_payload => '$PAYLOAD'::jsonb, p_omie_response => '{\"releitura\":true}'::jsonb, p_lido_em => now(), p_notes_relida => true, p_notes => 'nota relida') ->> 'resultado'" 2>&1 | tail -1)" "resolvida"
eq "D2b ...gravou pelo nucleo (2 linhas, total 25.5, nota relida)" "$(Pq -c "SELECT (SELECT count(*) FROM public.order_items WHERE sales_order_id = '$PA') || '|' || total || '|' || notes FROM public.sales_orders WHERE id = '$PA'")" "2|25.5|nota relida"

# ACL: a de 11 e a posse de 9 = DEFINER, só service_role; o núcleo de 8 = INVOKER, nenhuma role da aplicação.
acl() { Pq -c "SELECT (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure('$1'))::text || '|' || has_function_privilege('service_role', '$1', 'EXECUTE') || '|' || has_function_privilege('authenticated', '$1', 'EXECUTE') || '|' || has_function_privilege('anon', '$1', 'EXECUTE')"; }
eq "D3 resolver de 11: definer|service_role|nao-auth|nao-anon" "$(acl "$ONZE")" "true|true|false|false"
eq "D3b posse aplicar de 9: definer|service_role|nao-auth|nao-anon" "$(acl "$APL9")" "true|true|false|false"
eq "D4 nucleo aplicar de 8: invoker|ninguem da aplicacao executa" "$(acl "$APL8")" "false|false|false|false"
eq "D3c ninguem alem de postgres/service_role tem EXECUTE nas tres (inclusive sandbox_exec)" "$(Pq -c "SELECT count(*) FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid IN (to_regprocedure('$ONZE'), to_regprocedure('$APL9'), to_regprocedure('$APL8')) AND a.grantee::regrole::text NOT IN ('postgres', 'service_role')")" "0"
eq "D4b service_role chamando o nucleo direto = 42501" "$(estado_sql service_role "SELECT public.aplicar_edicao_pedido_omie('$PA', '$ITEMS'::jsonb, '$ITENS'::jsonb, 25.5, NULL, '{}'::jsonb, '{}'::jsonb, now())")" "42501"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "TESTE_DROP_RESOLVER_9ARGS_OK"
