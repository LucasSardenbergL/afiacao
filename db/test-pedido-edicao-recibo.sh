#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# Prova PG17 da migration 20261129120000_pedido_edicao_omie_recibo_da_releitura.sql
# (leva 7 da revisão /sales: liberar a divergência grava o recibo relido; desfecho `recusada`; 8 args fechado).
#
#   bash db/test-pedido-edicao-recibo.sh                       → suíte (locale C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-pedido-edicao-recibo.sh
#   bash db/test-pedido-edicao-recibo.sh --falsificar          → controle verde + cada sabotagem (uma camada por vez),
#                                                                nos DOIS locales (C e pt_BR.UTF-8)
#
# Base = a do db/test-pedido-edicao-posse.sh (fixture da PROD: aplicar_edicao_pedido_omie de 8 args VIVA). Aplica a
# migration da posse (20261127120100) REAL e, sobre ela, a cópia (talvez sabotada) desta.
# ══════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG_POSSE="$REPO_ROOT/supabase/migrations/20261127120100_pedido_edicao_omie_posse_duravel.sql"
MIG_REAL="$REPO_ROOT/supabase/migrations/20261129120000_pedido_edicao_omie_recibo_da_releitura.sql"
FIX_8ARGS="$REPO_ROOT/db/fixtures/aplicar-edicao-pedido-omie-8args-prod.sql"

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<assert que TEM de acusá-la>
  SABOTAGENS="recibo_sem_master:R2 recibo_sem_situacao:R6 recibo_outro_pedido:R5 recibo_nao_encerra:R4c
    recibo_sem_excluido:R8 resolver_antigo_vivo:A0 resolver_antigo_vivo_sem_post:R1
    recusada_sobre_divergente:C2 situacao_sem_recusada:A0 situacao_sem_recusada_sem_post:C1b
    oito_args_vivo:A0 oito_args_vivo_sem_post:G1 nove_args_invoker:A0 nove_args_invoker_sem_post:G2
    recibo_invoker_sem_post:R4 grant_auth_recibo_sem_post:R3 check_sem_recusada_sem_post:C1
    excluir_antiga_viva:A0"
  LOGDIR="$(mktemp -d "/tmp/falsifica-pedido-edicao-recibo.XXXXXX")"
  falhas=0; vermelhas=0
  for loc in C pt_BR.UTF-8; do
    echo "== CONTROLE ($loc) =="
    if ! LOCALE_TESTE="$loc" SABOTAGEM="" bash "$0" > "$LOGDIR/controle-$loc.log" 2>&1; then
      echo "CONTROLE VERMELHO em $loc — falsificacao abortada (log: $LOGDIR/controle-$loc.log)"
      tail -25 "$LOGDIR/controle-$loc.log"; exit 1
    fi
    grep -q '^TESTE_PEDIDO_EDICAO_RECIBO_OK$' "$LOGDIR/controle-$loc.log" || { echo "CONTROLE ($loc) sem marcador de fim"; exit 1; }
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
  echo "FALSIFICACAO_PEDIDO_EDICAO_RECIBO_OK"
  exit 0
fi

export PGVER=17
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5548}"
SLUG="pedido-edicao-recibo-$$"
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
sem_post() { sab "s/RAISE EXCEPTION '$1 FALHOU/RAISE NOTICE '$1 FALHOU/"; }
case "${SABOTAGEM:-}" in
  "") ;;
  recibo_sem_master)    sab "s/^  IF p_ator IS NULL OR NOT public.has_role(p_ator, 'master'::public.app_role) THEN$/  IF false THEN/" ;;
  recibo_sem_situacao)  sab "s/^     OR public.pedido_edicao_omie_situacao(r.reivindicada_em, r.despachada_em, r.desfecho) <> 'divergente' THEN$/     OR false THEN/" ;;
  recibo_outro_pedido)  sab 's/^     AND t.sales_order_id = p_sales_order_id$/     AND true/; s/^     AND t.account = v_conta$/     AND true/; s/^     AND t.omie_pedido_id = v_pv$/     AND true/' ;;
  recibo_nao_encerra)   sab "s/^     SET desfecho = 'resolvida', desfecho_em = now(), resolvida_por = p_ator$/     SET motivo = motivo/" ;;
  recibo_sem_excluido)  sab 's/^  IF v_excluido IS NOT NULL THEN$/  IF false THEN/' ;;
  resolver_antigo_vivo) sab "s/^    USING ERRCODE = '0A000';$/    USING ERRCODE = 'P0001';/" ;;
  resolver_antigo_vivo_sem_post) sab "s/^    USING ERRCODE = '0A000';$/    USING ERRCODE = 'P0001';/"
                        sab "s/RAISE EXCEPTION 'A9 FALHOU: pedido_edicao_omie_resolver ainda libera sem recibo';/v_ok := 'x';/"
                        sab 's/^  EXCEPTION WHEN feature_not_supported THEN$/  EXCEPTION WHEN OTHERS THEN/' ;;
  recusada_sobre_divergente) sab "/pedido_edicao_omie_recusada_pelo_omie(p_token uuid, p_motivo text)\$/,/^\\\$\\\$;/ s/^   WHERE token = p_token AND despachada_em IS NOT NULL AND desfecho IS NULL;\$/   WHERE token = p_token AND despachada_em IS NOT NULL;/" ;;
  situacao_sem_recusada) sab "s/'abandonada', 'recusada') THEN 'encerrada'/'abandonada') THEN 'encerrada'/" ;;
  situacao_sem_recusada_sem_post) sab "s/'abandonada', 'recusada') THEN 'encerrada'/'abandonada') THEN 'encerrada'/"; sem_post A7 ;;
  oito_args_vivo)       sab 's/^REVOKE ALL ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) FROM PUBLIC, anon, authenticated, service_role;$/SELECT 1;/'
                        sab "s/timestamptz)', ARRAY\[\]::text\[\])/timestamptz)', ARRAY['service_role'])/" ;;
  oito_args_vivo_sem_post) sab 's/^REVOKE ALL ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) FROM PUBLIC, anon, authenticated, service_role;$/SELECT 1;/'
                        sab "s/timestamptz)', ARRAY\[\]::text\[\])/timestamptz)', ARRAY['service_role'])/"; sem_post A3 ;;
  nove_args_invoker)    sab 's/^ALTER FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid) SECURITY DEFINER;$/SELECT 1;/' ;;
  nove_args_invoker_sem_post) sab 's/^ALTER FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid) SECURITY DEFINER;$/SELECT 1;/'; sem_post A4 ;;
  recibo_invoker_sem_post) sab '/pedido_edicao_omie_resolver_com_recibo($/,/^AS \$\$$/ s/^SECURITY DEFINER$/SECURITY INVOKER/'; sem_post A4 ;;
  grant_auth_recibo_sem_post) antes_do_post 'GRANT EXECUTE ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz) TO authenticated;'; sem_post A6 ;;
  check_sem_recusada_sem_post) sab "s/'expirada', 'abandonada', 'recusada'));/'expirada', 'abandonada'));/"; sem_post A8 ;;
  excluir_antiga_viva)  sab 's/^DROP FUNCTION IF EXISTS public.sales_order_excluir_sem_envio(uuid, boolean);$/SELECT 1;/' ;;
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

# Como service_role (a edge).
SR() { Pq -c "SET ROLE service_role" -c "$1"; }
# Como authenticated com auth.uid() = $1.
AU() { Pq -c "SET test.uid = '$1'" -c "SET ROLE authenticated" -c "$2"; }
# SQLSTATE do erro (ou SEM_ERRO). $1 = papel (service_role|authenticated|anon), $2 = uid, $3 = SQL.
estado_sql() {
  local saida
  if saida="$(P -v VERBOSITY=verbose -c "SET test.uid = '$2'" -c "SET ROLE $1" -c "$3" 2>&1)"; then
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

# ── ZONA 2: a posse REAL, depois esta migration (cópia, talvez sabotada) ──
P -f "$MIG_POSSE" >/dev/null
if P -f "$MIG" > "$TMPD/apply.log" 2>&1; then ok "A0 migration aplica e a postcondicao passa"
else bad "A0 migration aplica — $(grep -m1 'ERROR' "$TMPD/apply.log" || echo sem-erro)"; fi
# Idempotência: re-colar não quebra (mesma cópia).
if P -f "$MIG" > "$TMPD/apply2.log" 2>&1; then ok "A0b re-aplicar e idempotente"
else bad "A0b re-aplicar — $(grep -m1 'ERROR' "$TMPD/apply2.log" || echo sem-erro)"; fi

MASTER=00000000-0000-0000-0000-0000000000a1
FUNC=00000000-0000-0000-0000-0000000000a2
CLI=00000000-0000-0000-0000-0000000000c1
P -c "INSERT INTO public.user_roles VALUES ('$MASTER', 'master'), ('$FUNC', 'employee');"

# Pedido com PV + 1 linha canônica; tentativa no estado pedido. $1 id, $2 pv, $3 token, $4 SQL do estado da tentativa.
pedido() {
  P -c "INSERT INTO public.sales_orders (id, account, omie_pedido_id, status, hash_payload, customer_user_id, items, subtotal, total, notes, omie_payload)
        VALUES ('$1', 'oben', $2, 'pendente', 'app_$1', '$CLI',
                '[{\"omie_codigo_produto\":11,\"quantidade\":1,\"valor_unitario\":10,\"desconto\":0,\"valor_total\":10}]', 10, 10,
                'nota do app', '{\"cabecalho\":{\"codigo_cliente\":77}}');
        INSERT INTO public.order_items (sales_order_id, customer_user_id, omie_codigo_produto, quantity, unit_price, discount, created_at)
        VALUES ('$1', '$CLI', 11, 1, 10, 0, now() - interval '3 days');"
  [ -z "${3:-}" ] || P -c "INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, reivindicada_em, despachada_em, desfecho, desfecho_em)
        VALUES ('$3', 'oben', $2, '$1', $4);"
}
ITEMS='[{"omie_codigo_produto":11,"quantidade":2,"valor_unitario":10,"desconto":0,"valor_total":20},{"omie_codigo_produto":12,"quantidade":1,"valor_unitario":5.5,"desconto":0,"valor_total":5.5}]'
ITENS='[{"omie_codigo_produto":11,"quantity":2,"unit_price":10,"discount":0},{"omie_codigo_produto":12,"quantity":1,"unit_price":5.5,"discount":0}]'
# $1 pedido, $2 token, $3 ator, $4 total
com_recibo() {
  echo "SELECT public.pedido_edicao_omie_resolver_com_recibo('$1', '$2', '$3', '$ITEMS'::jsonb, '$ITENS'::jsonb, $4,
          '{\"cabecalho\":{\"codigo_cliente\":77},\"det\":[]}'::jsonb, '{\"releitura\":true}'::jsonb, now()) ->> 'resultado'"
}
DIVERGENTE="now() - interval '30 minutes', now() - interval '20 minutes', NULL, NULL"

# ── R: liberar com recibo ──
PA=10000000-0000-0000-0000-000000000001; TA=20000000-0000-0000-0000-000000000001
pedido "$PA" 1001 "$TA" "$DIVERGENTE"
V0="$(Pq -c "SELECT updated_at FROM public.sales_orders WHERE id = '$PA'")"
eq "R1 a RPC antiga da tela recusa (0A000)" "$(estado_sql authenticated "$MASTER" "SELECT public.pedido_edicao_omie_resolver('$PA', '$TA')")" "0A000"
eq "R2 ator nao-master recusa (42501)" "$(estado_sql service_role "" "$(com_recibo "$PA" "$TA" "$FUNC" 25.5)")" "42501"
eq "R3 authenticated master nao executa a RPC (42501)" "$(estado_sql authenticated "$MASTER" "$(com_recibo "$PA" "$TA" "$MASTER" 25.5)")" "42501"
eq "R7 total que nao bate com os itens LANCA (22023)" "$(estado_sql service_role "" "$(com_recibo "$PA" "$TA" "$MASTER" 99)")" "22023"
eq "R7b ...e a divergencia segue intacta (atomico)" "$(Pq -c "SELECT coalesce(desfecho,'null') || '/' || (SELECT count(*) FROM public.order_items WHERE sales_order_id = '$PA') FROM public.pedido_edicao_omie_tentativa WHERE token = '$TA'")" "null/1"
eq "R4 master libera gravando o recibo" "$(SR "$(com_recibo "$PA" "$TA" "$MASTER" 25.5)")" "resolvida"
eq "R4b recibo = o relido (total, itens jsonb, order_items, nota do app)" \
  "$(Pq -c "SELECT total || '|' || jsonb_array_length(items) || '|' || (SELECT count(*) || ':' || sum(quantity*unit_price) FROM public.order_items WHERE sales_order_id = '$PA') || '|' || notes || '|' || (omie_payload->'cabecalho'->>'codigo_cliente') FROM public.sales_orders WHERE id = '$PA'")" \
  "25.5|2|2:25.5|nota do app|77"
eq "R4c tentativa encerrada como resolvida pelo master" "$(Pq -c "SELECT desfecho || '/' || resolvida_por FROM public.pedido_edicao_omie_tentativa WHERE token = '$TA'")" "resolvida/$MASTER"
eq "R4d versao do pedido moveu" "$(Pq -c "SELECT updated_at > '$V0'::timestamptz FROM public.sales_orders WHERE id = '$PA'")" "t"
eq "R4e liberar de novo = nada_a_resolver" "$(SR "$(com_recibo "$PA" "$TA" "$MASTER" 25.5)")" "nada_a_resolver"

PB=10000000-0000-0000-0000-000000000002; TB=20000000-0000-0000-0000-000000000002
pedido "$PB" 1002 "$TB" "$DIVERGENTE"
PC=10000000-0000-0000-0000-000000000003
pedido "$PC" 1003
eq "R5 token de OUTRO pedido = nada_a_resolver" "$(SR "$(com_recibo "$PC" "$TB" "$MASTER" 25.5)")" "nada_a_resolver"
eq "R5b ...e nada foi gravado no pedido nem na tentativa" "$(Pq -c "SELECT (SELECT total FROM public.sales_orders WHERE id = '$PC') || '/' || coalesce((SELECT desfecho FROM public.pedido_edicao_omie_tentativa WHERE token = '$TB'),'null')")" "10/null"

PD=10000000-0000-0000-0000-000000000004; TD=20000000-0000-0000-0000-000000000004
pedido "$PD" 1004 "$TD" "now(), now(), NULL, NULL"
eq "R6 tentativa EM VOO nao se libera (nada_a_resolver)" "$(SR "$(com_recibo "$PD" "$TD" "$MASTER" 25.5)")" "nada_a_resolver"
eq "R6b ...pedido intacto" "$(Pq -c "SELECT total FROM public.sales_orders WHERE id = '$PD'")" "10"

PE=10000000-0000-0000-0000-000000000005; TE=20000000-0000-0000-0000-000000000005
pedido "$PE" 1005 "$TE" "$DIVERGENTE"
P -c "ALTER TABLE public.sales_orders DISABLE TRIGGER trg_sales_orders_exclusao_respeita_edicao; UPDATE public.sales_orders SET deleted_at = now() WHERE id = '$PE'; ALTER TABLE public.sales_orders ENABLE TRIGGER trg_sales_orders_exclusao_respeita_edicao;"
eq "R8 pedido excluido recusa (55000)" "$(estado_sql service_role "" "$(com_recibo "$PE" "$TE" "$MASTER" 25.5)")" "55000"

# ── C: desfecho recusada ──
PF=10000000-0000-0000-0000-000000000006; TF=20000000-0000-0000-0000-000000000006
pedido "$PF" 1006 "$TF" "now(), now(), NULL, NULL"
eq "C1 recusada sobre despachada em voo" "$(SR "SELECT public.pedido_edicao_omie_recusada_pelo_omie('$TF', 'fault X')")" "t"
eq "C1b situacao da recusada = encerrada" "$(Pq -c "SELECT public.pedido_edicao_omie_situacao(reivindicada_em, despachada_em, desfecho) || '/' || desfecho FROM public.pedido_edicao_omie_tentativa WHERE token = '$TF'")" "encerrada/recusada"
eq "C1c PV livre: nova tentativa do mesmo PV entra (indice)" "$(estado_sql postgres "" "INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id) VALUES (gen_random_uuid(), 'oben', 1006, '$PF')")" "SEM_ERRO"
eq "C1d estado da tela = a reserva nova (a recusada nao segura o PV)" "$(AU "$FUNC" "SELECT public.pedido_edicao_omie_estado('$PF') ->> 'situacao'")" "reservada"
TG=20000000-0000-0000-0000-000000000007
P -c "INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, despachada_em, desfecho, desfecho_em) VALUES ('$TG', 'oben', 1007, '$PF', now(), 'divergente', now());"
eq "C2 divergente NAO vira recusada" "$(SR "SELECT public.pedido_edicao_omie_recusada_pelo_omie('$TG', 'x')")" "f"
TH=20000000-0000-0000-0000-000000000008
P -c "INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id) VALUES ('$TH', 'oben', 1008, '$PF');"
eq "C2b reservada (nao despachada) NAO vira recusada" "$(SR "SELECT public.pedido_edicao_omie_recusada_pelo_omie('$TH', 'x')")" "f"
eq "C3 recusada sem despacho viola o CHECK (23514)" "$(estado_sql postgres "" "INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, desfecho, desfecho_em) VALUES (gen_random_uuid(), 'oben', 1009, '$PF', 'recusada', now())")" "23514"
eq "C4 encerrar_envio devolve recusada ao token" "$(AU "$FUNC" "SELECT public.pedido_edicao_omie_encerrar_envio('$PF', '$TF')")" "recusada"

# ── G: overload de 8 args fechado, 9 args funcionando, exclusão antiga fora ──
eq "G1 service_role NAO executa a de 8 args (42501)" "$(estado_sql service_role "" "SELECT public.aplicar_edicao_pedido_omie('$PC', '$ITEMS'::jsonb, '$ITENS'::jsonb, 25.5, 'n', '{}'::jsonb, '{}'::jsonb, now())")" "42501"
eq "G1b sandbox_exec NAO executa a de 8 args" "$(Pq -c "SELECT has_function_privilege('sandbox_exec', 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)', 'EXECUTE')")" "f"
PJ=10000000-0000-0000-0000-000000000010; TJ=20000000-0000-0000-0000-000000000010
pedido "$PJ" 1010 "$TJ" "now(), now(), NULL, NULL"
eq "G2 a de 9 args (write-back com posse) segue gravando como service_role" \
  "$(SR "SELECT public.aplicar_edicao_pedido_omie('$PJ', '$ITEMS'::jsonb, '$ITENS'::jsonb, 25.5, 'n', '{}'::jsonb, '{}'::jsonb, now(), '$TJ') ->> 'posse'")" "concluida"
eq "G3 sales_order_excluir_sem_envio foi dropada" "$(Pq -c "SELECT to_regprocedure('public.sales_order_excluir_sem_envio(uuid, boolean)') IS NULL")" "t"
eq "G4 RPCs novas fora do alcance de sandbox_exec/anon" "$(Pq -c "SELECT bool_or(has_function_privilege(r, f, 'EXECUTE')) FROM unnest(ARRAY['sandbox_exec','anon','authenticated']) r, unnest(ARRAY['public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)','public.pedido_edicao_omie_recusada_pelo_omie(uuid, text)']) f")" "f"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "TESTE_PEDIDO_EDICAO_RECIBO_OK"
