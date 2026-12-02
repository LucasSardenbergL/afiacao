#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# Prova PG17 da migration 20261201113627_pedido_edicao_omie_liberacao_le_cabecalho.sql
# (leva 9 da revisão /sales, N1: a liberação grava a observação RELIDA como nota; a RPC de 9 args recusa).
#
#   bash db/test-pedido-edicao-cabecalho.sh                       → suíte (locale C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-pedido-edicao-cabecalho.sh
#   bash db/test-pedido-edicao-cabecalho.sh --falsificar          → controle verde + cada sabotagem (uma camada por
#                                                                    vez), nos DOIS locales (C e pt_BR.UTF-8)
#
# Base = a do db/test-pedido-edicao-recibo.sh (fixture da PROD: aplicar_edicao_pedido_omie de 8 args VIVA). Aplica a
# posse (20261127120100) e o recibo da releitura (20261129120000) REAIS e, sobre elas, a cópia (talvez sabotada) desta.
# ══════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG_POSSE="$REPO_ROOT/supabase/migrations/20261127120100_pedido_edicao_omie_posse_duravel.sql"
MIG_RECIBO="$REPO_ROOT/supabase/migrations/20261129120000_pedido_edicao_omie_recibo_da_releitura.sql"
MIG_REAL="$REPO_ROOT/supabase/migrations/20261201113627_pedido_edicao_omie_liberacao_le_cabecalho.sql"
FIX_8ARGS="$REPO_ROOT/db/fixtures/aplicar-edicao-pedido-omie-8args-prod.sql"

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<assert que TEM de acusá-la>
  SABOTAGENS="nota_ignora_relida:N1b nota_ignora_flag:N3b sem_guarda_flag:N4 sem_master:N5 nove_args_viva:A0
    nove_args_viva_sem_post:N6 grant_auth_sem_post:N7 invoker_sem_post:N2
    fx_troca_notas:L1 fx_obs_crua:L2 fx_chave_renomeada:L0"
  LOGDIR="$(mktemp -d "/tmp/falsifica-pedido-edicao-cabecalho.XXXXXX")"
  falhas=0; vermelhas=0
  for loc in C pt_BR.UTF-8; do
    echo "== CONTROLE ($loc) =="
    if ! LOCALE_TESTE="$loc" SABOTAGEM="" bash "$0" > "$LOGDIR/controle-$loc.log" 2>&1; then
      echo "CONTROLE VERMELHO em $loc — falsificacao abortada (log: $LOGDIR/controle-$loc.log)"
      tail -25 "$LOGDIR/controle-$loc.log"; exit 1
    fi
    grep -q '^TESTE_PEDIDO_EDICAO_CABECALHO_OK$' "$LOGDIR/controle-$loc.log" || { echo "CONTROLE ($loc) sem marcador de fim"; exit 1; }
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
  echo "FALSIFICACAO_PEDIDO_EDICAO_CABECALHO_OK"
  exit 0
fi

export PGVER=17
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5549}"
SLUG="pedido-edicao-cabecalho-$$"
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
# Fixtures da ligação edge ↔ RPC (a saída de `argsDaLiberacao`): a sabotagem `fx_*` simula a EDGE errada numa cópia.
FIXD="$REPO_ROOT/supabase/functions/omie-vendas-sync/fixtures"
case "${SABOTAGEM:-}" in fx_*) cp -R "$FIXD" "$TMPD/fx"; FIXD="$TMPD/fx" ;; esac
sab_fx() { sed -i.bak "$2" "$FIXD/args-liberacao-$1.json"; rm -f "$FIXD/args-liberacao-$1.json.bak"; }
case "${SABOTAGEM:-}" in
  "") ;;
  fx_troca_notas)     sab_fx nota 's/"p_notes_relida": true,/"p_notes_relida": "entregar sexta",/; s/"p_notes": "entregar sexta"/"p_notes": true/' ;;
  fx_obs_crua)        sab_fx padrao-antigo 's/"p_notes": null/"p_notes": "Pedido de venda via App ColaCor (recibo)"/' ;;
  fx_chave_renomeada) for c in nota padrao-antigo nao-lida; do sab_fx "$c" 's/"p_notes":/"p_nota":/'; done ;;
  nota_ignora_relida) sab 's/^    CASE WHEN p_notes_relida THEN p_notes ELSE v_notes END,$/    v_notes,/' ;;
  nota_ignora_flag)   sab 's/^    CASE WHEN p_notes_relida THEN p_notes ELSE v_notes END,$/    p_notes,/' ;;
  sem_guarda_flag)    sab 's/^  IF p_notes_relida IS NULL THEN$/  IF false THEN/' ;;
  sem_master)         sab "s/^  IF p_ator IS NULL OR NOT public.has_role(p_ator, 'master'::public.app_role) THEN$/  IF false THEN/" ;;
  nove_args_viva)     sab "s/^    USING ERRCODE = '0A000';$/    USING ERRCODE = 'P0001';/" ;;
  nove_args_viva_sem_post) sab "s/^    USING ERRCODE = '0A000';$/    USING ERRCODE = 'P0001';/"
                      sab "s/RAISE EXCEPTION 'B5 FALHOU: a de 9 args ainda libera com a nota e o prazo velhos';/v_ok := 'x';/"
                      sab 's/^  EXCEPTION WHEN feature_not_supported THEN$/  EXCEPTION WHEN OTHERS THEN/' ;;
  grant_auth_sem_post) antes_do_post 'GRANT EXECUTE ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text) TO authenticated;'; sem_post B4 ;;
  # Range pela assinatura da de 11 args (o `0,/re/` é GNU: o sed do macOS não muda nada, e o sem_post sozinho
  # passaria no cmp — sabotagem que não sabota).
  invoker_sem_post)   sab '/^  p_notes          text$/,/^AS \$\$$/ s/^SECURITY DEFINER$/SECURITY INVOKER/'; sem_post B2 ;;
  *) echo "SABOTAGEM desconhecida: $SABOTAGEM"; exit 2 ;;
esac
if [ -n "${SABOTAGEM:-}" ]; then
  case "$SABOTAGEM" in
    fx_*) if diff -rq "$FIXD" "$REPO_ROOT/supabase/functions/omie-vendas-sync/fixtures" >/dev/null; then echo "sabotagem $SABOTAGEM nao alterou a copia"; exit 2; fi ;;
    *) if cmp -s "$MIG" "$MIG_REAL"; then echo "sabotagem $SABOTAGEM nao alterou a copia"; exit 2; fi ;;
  esac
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

# ── ZONA 2: a posse e o recibo REAIS, depois esta migration (cópia, talvez sabotada) ──
P -f "$MIG_POSSE" >/dev/null
P -f "$MIG_RECIBO" >/dev/null
if P -f "$MIG" > "$TMPD/apply.log" 2>&1; then ok "A0 migration aplica e a postcondicao passa"
else bad "A0 migration aplica — $(grep -m1 'ERROR' "$TMPD/apply.log" || echo sem-erro)"; fi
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
  echo "SELECT public.pedido_edicao_omie_resolver_com_recibo('$1', '$2', '$3', '$ITEMS'::jsonb, '$ITENS'::jsonb, 25.5,
          '{\"cabecalho\":{\"codigo_cliente\":77,\"codigo_parcela\":\"000\"},\"det\":[]}'::jsonb, '{\"releitura\":true}'::jsonb, now(), $4, $5) ->> 'resultado'"
}
DIVERGENTE="now() - interval '30 minutes', now() - interval '20 minutes', NULL, NULL"

nota() { Pq -c "SELECT coalesce(notes, '<NULL>') FROM public.sales_orders WHERE id = '$1'"; }

# ── N: a nota da liberação ──
PA=10000000-0000-0000-0000-000000000001; TA=20000000-0000-0000-0000-000000000001
pedido "$PA" 1001 "$TA" "$DIVERGENTE"
eq "N1 observacao relida vira a nota" "$(SR "$(com_recibo "$PA" "$TA" "$MASTER" true "'prazo novo combinado'")")" "resolvida"
eq "N1b ...nota = a relida, payload = o relido (parcela), total = o relido" \
  "$(Pq -c "SELECT notes || '|' || (omie_payload->'cabecalho'->>'codigo_parcela') || '|' || total FROM public.sales_orders WHERE id = '$PA'")" \
  "prazo novo combinado|000|25.5"

PB=10000000-0000-0000-0000-000000000002; TB=20000000-0000-0000-0000-000000000002
pedido "$PB" 1002 "$TB" "$DIVERGENTE"
eq "N2 observacao relida = so o padrao (NULL) limpa a nota" "$(SR "$(com_recibo "$PB" "$TB" "$MASTER" true NULL)")" "resolvida"
eq "N2b ...nota NULL" "$(nota "$PB")" "<NULL>"

PC=10000000-0000-0000-0000-000000000003; TC=20000000-0000-0000-0000-000000000003
pedido "$PC" 1003 "$TC" "$DIVERGENTE"
eq "N3 observacao NAO lida mantem a nota do app" "$(SR "$(com_recibo "$PC" "$TC" "$MASTER" false "'ignorar'")")" "resolvida"
eq "N3b ...nota do app" "$(nota "$PC")" "nota do app"

PD=10000000-0000-0000-0000-000000000004; TD=20000000-0000-0000-0000-000000000004
pedido "$PD" 1004 "$TD" "$DIVERGENTE"
eq "N4 p_notes_relida NULL recusa (22023)" "$(estado_sql service_role "" "$(com_recibo "$PD" "$TD" "$MASTER" NULL "'x'")")" "22023"
eq "N4b ...e a divergencia segue intacta" "$(Pq -c "SELECT coalesce(desfecho,'null') || '|' || notes FROM public.pedido_edicao_omie_tentativa t JOIN public.sales_orders s ON s.id = t.sales_order_id WHERE token = '$TD'")" "null|nota do app"
eq "N5 ator nao-master recusa (42501)" "$(estado_sql service_role "" "$(com_recibo "$PD" "$TD" "$FUNC" true "'x'")")" "42501"
eq "N6 a de 9 args recusa (0A000)" "$(estado_sql service_role "" "SELECT public.pedido_edicao_omie_resolver_com_recibo('$PD', '$TD', '$MASTER', '$ITEMS'::jsonb, '$ITENS'::jsonb, 25.5, '{}'::jsonb, '{}'::jsonb, now())")" "0A000"
eq "N6b ...e nada foi liberado" "$(Pq -c "SELECT coalesce(desfecho,'null') FROM public.pedido_edicao_omie_tentativa WHERE token = '$TD'")" "null"
eq "N7 authenticated master nao executa a de 11 args (42501)" "$(estado_sql authenticated "$MASTER" "$(com_recibo "$PD" "$TD" "$MASTER" true "'x'")")" "42501"
eq "N7b sandbox_exec/anon/authenticated sem EXECUTE na de 11 args" "$(Pq -c "SELECT bool_or(has_function_privilege(r, 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)', 'EXECUTE')) FROM unnest(ARRAY['sandbox_exec','anon','authenticated']) r")" "f"
eq "N8 liberar de novo = nada_a_resolver" "$(SR "$(com_recibo "$PA" "$TA" "$MASTER" true "'outra'")")" "nada_a_resolver"
eq "N8b ...nota nao mudou" "$(nota "$PA")" "prazo novo combinado"

# ── L: a LIGAÇÃO edge ↔ RPC, executada (leva 10). As fixtures são a saída de `argsDaLiberacao` (o Deno as compara,
# recibo-da-releitura_test.ts): cada chave vira o argumento NOMEADO de mesmo nome, como o PostgREST faz. Trocar
# p_notes/p_notes_relida na edge = cast boolean falha ou nota errada; chave renomeada = L0 vermelho.
liga() { # $1 cenário → resultado da RPC executada com a fixture
  local fx; fx="$(cat "$FIXD/args-liberacao-$1.json")"
  SR "SELECT public.pedido_edicao_omie_resolver_com_recibo(
        p_sales_order_id => (j->>'p_sales_order_id')::uuid, p_token => (j->>'p_token')::uuid, p_ator => (j->>'p_ator')::uuid,
        p_items => j->'p_items', p_itens => j->'p_itens', p_total => (j->>'p_total')::numeric,
        p_omie_payload => j->'p_omie_payload', p_omie_response => j->'p_omie_response',
        p_lido_em => (j->>'p_lido_em')::timestamptz,
        p_notes_relida => (j->>'p_notes_relida')::boolean, p_notes => j->>'p_notes') ->> 'resultado'
      FROM (SELECT \$fx\$$fx\$fx\$::jsonb AS j) s" 2>&1 | tail -1
}
FX_CHAVES="$(cat "$FIXD"/args-liberacao-*.json | grep -o '^  "p_[a-z_]*"' | tr -d ' "' | sort -u | paste -sd, -)"
eq "L0 chaves das fixtures = argumentos da RPC de 11 args" "$FX_CHAVES" \
  "$(Pq -c "SELECT string_agg(a, ',' ORDER BY a) FROM unnest((SELECT proargnames FROM pg_proc WHERE oid = 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)'::regprocedure)) a")"
LE1=10000000-0000-0000-0000-0000000000e1; LE2=10000000-0000-0000-0000-0000000000e2; LE3=10000000-0000-0000-0000-0000000000e3
pedido "$LE1" 1011 20000000-0000-0000-0000-0000000000e1 "$DIVERGENTE"
pedido "$LE2" 1012 20000000-0000-0000-0000-0000000000e2 "$DIVERGENTE"
pedido "$LE3" 1013 20000000-0000-0000-0000-0000000000e3 "$DIVERGENTE"
eq "L1 padrao vigente + nota (args da edge) → nota = so a do vendedor" "$(liga nota)|$(nota "$LE1")" "resolvida|entregar sexta"
eq "L2 padrao ANTIGO da Oben (args da edge) → sem nota (recibo nao sai 2x)" "$(liga padrao-antigo)|$(nota "$LE2")" "resolvida|<NULL>"
eq "L3 observacao nao lida (args da edge) → nota do app fica" "$(liga nao-lida)|$(nota "$LE3")" "resolvida|nota do app"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "TESTE_PEDIDO_EDICAO_CABECALHO_OK"
