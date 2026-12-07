#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261207230000_recibo_b4b_liga_flag.sql (PR-B4b do 2.2: a VIRADA da flag do servidor)
# ║  + o rollback db/2026-12-07-recibo-b4b-rollback-flag.sql
# ║  (cópia da prova do B4a: B1a→B1d→B4a REAIS na base; a flag é ligada pela migration REAL do B4b — não por atalho —
# ║   e os asserts G/L/F/C/E/X do B4a rodam como regressão do caminho LIGADO)
# ║      bash db/test-recibo-b4b.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-recibo-b4b.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-recibo-b4b.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   M  B4b: liga (true + marca + âncora exclusao_os_modo), idempotente, ACL só do owner (deriva revogada),
# ║      pré-voo recusa corpo divergente e base sem o B4a; a postcondição tem dente (FLAG, ACL, ÂNCORA).
# ║   D  rollback: desliga (false + marca), religar passa, rollback recusa corpo desconhecido.
# ║   G/L/F/C/E/X  regressão do B4a com a flag ligada pela migration real.
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-6070}"
SLUG="recibo-b4b"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261207230000_recibo_b4b_liga_flag.sql"
ROLLBACK_REAL="$REPO_ROOT/db/2026-12-07-recibo-b4b-rollback-flag.sql"
MIG_B4A="$REPO_ROOT/supabase/migrations/20261207200000_recibo_b4a_ocupante_terminal_checkout_legado.sql"
MIG_OSX="$REPO_ROOT/supabase/migrations/20261204223000_os_recibo_exclusao_provada.sql"
MIG_B1D="$REPO_ROOT/supabase/migrations/20261207100000_recibo_b1d_recomposicao_nao_faturado_edicao_cancelada.sql"
MIG_B1C="$REPO_ROOT/supabase/migrations/20261206230000_recibo_b1c_saidas_terminais_recomposicao.sql"
MIG_B1B="$REPO_ROOT/supabase/migrations/20261206200000_recibo_b1b_reserva_coberta_total_erp.sql"
MIG_B1A="$REPO_ROOT/supabase/migrations/20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql"
MIG_ATP31="$REPO_ROOT/supabase/migrations/20261009120000_atp_fase3_1_elo_pid.sql"
MIG_A="$REPO_ROOT/supabase/migrations/20261203230000_pedido_recibo_por_conta.sql"
MIG_F1="$REPO_ROOT/supabase/migrations/20261203000000_valor_da_linha_dono_unico.sql"
MIG_OS="$REPO_ROOT/supabase/migrations/20261121120002_afiacao_os_envio_reserva.sql"
FIX_ATP="$REPO_ROOT/db/fixtures/atp-confirmar-pv-prod-20261203.sql"
for f in "$MIG_REAL" "$ROLLBACK_REAL" "$MIG_B4A" "$MIG_OSX" "$MIG_B1D" "$MIG_B1C" "$MIG_B1B" "$MIG_B1A" "$MIG_ATP31" "$MIG_A" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# ══════════════════════════════════════════════════════════════════
# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="liga_false:M1,M2 acl_sem_revoke:M1 acl_sem_laco:M1 prevoo_sem_md5:M5 prevoo_sem_b4a:M6 pos_sem_flag:M7 pos_sem_acl:M8 pos_sem_ancora:M9 rollback_true:D1,D2 rollback_sem_prevoo:D5"
  LOGDIR="$(mktemp -d "/tmp/falsifica-${SLUG}.XXXXXX")"
  porta=$PORT
  executados() { sed -n 's/^PASS=\([0-9][0-9]*\)  FAIL=\([0-9][0-9]*\)$/\1 \2/p' "$1" | awk '{ print $1 + $2 }'; }

  echo "══ CONTROLE (migration real, sem sabotagem) — tem de ficar VERDE ══"
  if PGPORT_TEST=$porta SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1; then
    asserts_controle="$(executados "$LOGDIR/controle.log")"
    echo "  ✅ controle VERDE (${asserts_controle:-?} asserts) — a suíte sabe passar"
  else
    echo "  ❌ CONTROLE VERMELHO — abortando ANTES de sabotar."
    tail -25 "$LOGDIR/controle.log"; exit 1
  fi
  case "$asserts_controle" in
    ''|0|*[!0-9]*) echo "  ❌ controle verde SEM recibo PASS/FAIL legível [$asserts_controle] — abortando."; exit 1 ;;
  esac

  falhas=0
  for item in $SABOTAGENS; do
    sab="${item%%:*}"; exigidos="${item#*:}"
    porta=$((porta+1)); log="$LOGDIR/$sab.log"
    if PGPORT_TEST=$porta SABOTAGEM="$sab" bash "$0" > "$log" 2>&1; then
      echo "  ❌ $sab — suíte ficou VERDE com a sabotagem ativa: o assert NÃO tem dente"
      falhas=$((falhas+1)); continue
    fi
    vermelhos="$(grep -Eo '^  ❌ [A-Z][0-9]+[a-z]? ' "$log" | grep -Eo '[A-Z][0-9]+[a-z]?' | tr '\n' ' ' || true)"
    faltam=""
    for exigido in ${exigidos//,/ }; do
      if ! grep -Eq "^  ✅ ($exigido) " "$LOGDIR/controle.log" || ! grep -Eq "^  ❌ ($exigido) " "$log"; then
        faltam="$faltam $exigido"
      fi
    done
    if ! grep -q 'SABOTAGEM ATIVA em ' "$log"; then
      echo "  ❌ $sab — vermelha SEM a sabotagem aplicada (padrão derivou?)"
      { grep -m3 -E 'SABOTAGEM|padrão ocorre|ERROR' "$log" || true; } | sed 's/^/       /'
      falhas=$((falhas+1))
    elif [ "$(executados "$log")" != "$asserts_controle" ]; then
      echo "  ❌ $sab — a suíte NÃO rodou inteira ($(executados "$log") de $asserts_controle asserts): vermelho de aborto"
      tail -3 "$log" | sed 's/^/       /'
      falhas=$((falhas+1))
    elif [ -n "$faltam" ]; then
      echo "  ❌ $sab — vermelha, mas o assert declarado não virou:$faltam · vermelhos: ${vermelhos:-nenhum}"
      falhas=$((falhas+1))
    else
      echo "  ✅ $sab — vermelha no assert certo ($exigidos) · vermelhos: $vermelhos"
    fi
  done

  total="$(wc -w <<<"$SABOTAGENS" | tr -d ' ')"
  echo "SABOTAGENS: $((total - falhas)) vermelhas / $falhas falhas"
  if [ "$falhas" -eq 0 ]; then
    echo "═══ falsificação OK: controle verde + $total sabotagens vermelhas no assert declarado ═══"
    rm -rf "$LOGDIR"; exit 0
  fi
  echo "═══ falsificação REPROVOU: $falhas sabotagem(ns) sem o vermelho certo (logs em $LOGDIR) ═══"
  exit 1
fi

# ══════════════════════════════════════════════════════════════════
# SETUP
# ══════════════════════════════════════════════════════════════════
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-${SLUG}.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h "$SOCK" -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d postgres -q -c "ALTER DATABASE prove SET TimeZone='UTC';" >/dev/null
P()  { "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA -q -v VERBOSITY=verbose "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
# val: roda SQL e devolve a saída, ou "ERRO:<SQLSTATE>:<MARCA>" — SQLSTATE E a marca do ramo (1ª palavra da
# mensagem) são o veredito do negativo, nunca "deu algum erro". Idioma do servidor: C ou pt_BR (ERROR|ERRO).
val() {
  local out rc=0 linha
  out="$("$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -v VERBOSITY=verbose -c "$1" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then printf '%s' "$out"; return; fi
  linha="$(printf '%s\n' "$out" | grep -Eo '^(ERROR|ERRO):  [0-9A-Z]{5}: [A-Z0-9_]*' | head -1 || true)"
  printf 'ERRO:%s:%s' "$(printf '%s' "$linha" | sed -E 's/^[A-Z]+:  ([0-9A-Z]{5}): .*/\1/')" \
                      "$(printf '%s' "$linha" | sed -E 's/^[A-Z]+:  [0-9A-Z]{5}: ([A-Z0-9_]*).*/\1/')"
}
trocar() {  # $1 arquivo, $2 de, $3 para — o padrão tem de ocorrer exatamente 1×
  python3 -I - "$1" "$2" "$3" <<'PYSAB'
import sys
p, de, para = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
n = s.count(de)
if n != 1:
    print(f"   padrão ocorre {n}x, esperado 1: {de[:70]!r}", file=sys.stderr)
    sys.exit(1)
open(p, 'w', encoding='utf-8').write(s.replace(de, para))
PYSAB
}
esperar_bloqueada() {
  local n
  for _ in $(seq 1 200); do
    n="$(Pq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$1' AND wait_event_type = 'Lock'")"
    [ "$n" = "1" ] && return 0
    sleep 0.05
  done
  return 1
}
esperar_dormindo() {
  local n
  for _ in $(seq 1 200); do
    n="$(Pq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$1' AND wait_event = 'PgSleep'")"
    [ "$n" = "1" ] && return 0
    sleep 0.05
  done
  return 1
}


# ── Sabotagem (no modo normal, SABOTAGEM vazia = a migration real) ──
MIG="$TMP/migration.sql"
RBK="$TMP/rollback.sql"
cp "$MIG_REAL" "$MIG"
cp "$ROLLBACK_REAL" "$RBK"
SAB="${SABOTAGEM:-}"
case "$SAB" in
  "") ;;
  liga_false)          # a "virada" que não vira: o corpo continua false (a postcondição tem de recusar)
    trocar "$MIG" "AS \$\$ /* B4B_LIGADA */ SELECT true \$\$;" "AS \$\$ /* B4B_LIGADA */ SELECT false \$\$;" ;;
  acl_sem_revoke)      # sem o REVOKE nominal: o GRANT de deriva a authenticated sobrevive
    trocar "$MIG" "  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', f);" "  NULL;" ;;
  acl_sem_laco)        # sem o laço por grantee: o EXECUTE de sandbox_exec (default ACL da prod) sobrevive
    trocar "$MIG" "    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);" "    NULL;" ;;
  prevoo_sem_md5)      # pré-voo cego ao corpo divergente da prod
    trocar "$MIG" "  IF md5(v_flag) <> '3ae94a39ba9f187cd82a90200bb15269' AND position('B4B_LIGADA' in v_flag) = 0" "  IF false" ;;
  prevoo_sem_b4a)      # pré-voo cego à ausência do B4a
    trocar "$MIG" "    IF v_src IS NULL OR position(v.marca in v_src) = 0 THEN" "    IF v_src IS NULL THEN" ;;
  pos_sem_flag)        # postcondição não confere o valor da flag
    trocar "$MIG" "  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN" "  IF false THEN" ;;
  pos_sem_acl)         # postcondição não confere quem executa
    trocar "$MIG" "  IF EXISTS (SELECT 1 FROM pg_proc p2, aclexplode(p2.proacl) a WHERE p2.oid = f AND a.grantee <> p2.proowner) THEN" "  IF false THEN" ;;
  pos_sem_ancora)      # postcondição não executa a âncora das edges
    trocar "$MIG" "  IF v_modo IS DISTINCT FROM 'true' THEN" "  IF false THEN" ;;
  rollback_true)       # o rollback que não desliga
    trocar "$RBK" "AS \$\$ /* B4B_DESLIGADA */ SELECT false \$\$;" "AS \$\$ /* B4B_DESLIGADA */ SELECT true \$\$;" ;;
  rollback_sem_prevoo) # rollback aplica sobre qualquer corpo
    trocar "$RBK" "  IF position('B4B_LIGADA' in v_flag) = 0 AND position('B4B_DESLIGADA' in v_flag) = 0 THEN" "  IF false THEN" ;;
  *) echo "INFRA: sabotagem desconhecida: $SAB"; exit 1 ;;
esac

[ -n "$SAB" ] && echo "  SABOTAGEM ATIVA em migration/rollback: $SAB"

# ══════════════════════════════════════════════════════════════════
# ZONA 1 — pré-requisitos (stubs do que a migration lê e não cria) + PR-A REAL + posse da edição
# ══════════════════════════════════════════════════════════════════
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL' >/dev/null
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS
  $$ SELECT coalesce(nullif(current_setting('test.role', true), ''), nullif(current_setting('request.jwt.claim.role', true), '')) $$;
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid(), auth.role() TO PUBLIC;
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
GRANT SELECT ON public.user_roles TO authenticated;
CREATE FUNCTION public.has_role(_uid uuid, _r public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = public AS $$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _uid AND role = _r) $$;
CREATE SCHEMA private;
GRANT USAGE ON SCHEMA private TO authenticated, service_role;
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY, account text NOT NULL, checkout_id uuid, deleted_at timestamptz,
  items jsonb NOT NULL DEFAULT '[]', total numeric NOT NULL DEFAULT 0, status text NOT NULL DEFAULT 'rascunho',
  omie_pedido_id bigint, omie_numero_pedido text, omie_payload jsonb, omie_response jsonb,
  notes text, updated_at timestamptz NOT NULL DEFAULT clock_timestamp());
-- Como em prod (update_sales_orders_updated_at): TODO UPDATE move a versão.
CREATE FUNCTION public.so_versao() RETURNS trigger LANGUAGE plpgsql AS
  $$ BEGIN NEW.updated_at := clock_timestamp(); RETURN NEW; END $$;
CREATE TRIGGER update_sales_orders_updated_at BEFORE UPDATE ON public.sales_orders
  FOR EACH ROW EXECUTE FUNCTION public.so_versao();
GRANT SELECT, UPDATE, DELETE ON public.sales_orders TO service_role;
CREATE TABLE public.estoque_reservas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), pool text NOT NULL, omie_codigo_produto bigint NOT NULL,
  quantidade numeric NOT NULL, checkout_id uuid NOT NULL, sales_order_id uuid, status text NOT NULL DEFAULT 'ativa',
  expira_em timestamptz NOT NULL, motivo text, created_by uuid, created_at timestamptz NOT NULL DEFAULT now(),
  atualizado_em timestamptz NOT NULL DEFAULT now(), faturamento_observado_em timestamptz, omie_pedido_id bigint,
  omie_account text);
CREATE TABLE public.atp_decisoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sales_order_id uuid, checkout_id uuid NOT NULL, pool text NOT NULL,
  account text NOT NULL, decisao text NOT NULL, contexto text NOT NULL DEFAULT 'criacao', enforcement boolean NOT NULL,
  recusas jsonb, atp_snapshot jsonb, itens_fingerprint text, motivo_backorder text, actor_user_id uuid,
  created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.omie_customer_account_map (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, account text NOT NULL,
  omie_codigo_cliente bigint NOT NULL, UNIQUE (user_id, account), UNIQUE (omie_codigo_cliente, account));
CREATE TABLE public.omie_ordens_servico (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid);
-- A OS legada nasce em orders com id = checkoutId (submitOrder: orderId = checkoutId); o B4a só lê o id.
CREATE TABLE public.orders (id uuid PRIMARY KEY DEFAULT gen_random_uuid());
-- Gêmeo (trg_sales_orders_gemeo_app da prod, recortado ao lock): o write-back pede o advisory do gêmeo do PV.
CREATE FUNCTION public.gemeo_stub() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.omie_pedido_id IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('sales_orders.gemeo:' || NEW.account || ':' || NEW.omie_pedido_id, 0));
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_sales_orders_gemeo_app BEFORE INSERT OR UPDATE OF omie_pedido_id, account ON public.sales_orders
  FOR EACH ROW EXECUTE FUNCTION public.gemeo_stub();
-- Papel com BYPASSRLS e o default ACL da prod (DML em tabela nova), como o sandbox_exec*.
CREATE ROLE sandbox_exec BYPASSRLS;
GRANT USAGE ON SCHEMA public TO sandbox_exec;

-- Posse da edição (20261127120100), recortada ao que o B1a lê: a tabela, a classificação e a reivindicação da prod.
CREATE TABLE public.pedido_edicao_omie_tentativa (
  token           uuid        PRIMARY KEY,
  account         text        NOT NULL CHECK (account IN ('oben', 'colacor')),
  omie_pedido_id  bigint      NOT NULL CHECK (omie_pedido_id > 0),
  sales_order_id  uuid        NOT NULL,
  ator            uuid,
  reivindicada_em timestamptz NOT NULL DEFAULT now(),
  despachada_em   timestamptz,
  desfecho        text        CHECK (desfecho IN ('concluida', 'liberada', 'divergente', 'resolvida', 'expirada', 'abandonada')),
  desfecho_em     timestamptz,
  motivo          text,
  resolvida_por   uuid,
  CONSTRAINT pedido_edicao_omie_tentativa_desfecho_datado CHECK ((desfecho IS NULL) = (desfecho_em IS NULL)));
CREATE UNIQUE INDEX uq_pedido_edicao_omie_tentativa_viva_por_pv
  ON public.pedido_edicao_omie_tentativa (account, omie_pedido_id) WHERE desfecho IS NULL;
GRANT SELECT, INSERT, UPDATE ON public.pedido_edicao_omie_tentativa TO service_role;
CREATE FUNCTION public.pedido_edicao_omie_situacao(p_reivindicada_em timestamptz, p_despachada_em timestamptz, p_desfecho text)
RETURNS text LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT CASE
    WHEN p_desfecho IN ('concluida', 'liberada', 'resolvida', 'expirada', 'abandonada') THEN 'encerrada'
    WHEN p_desfecho IS NOT NULL THEN 'divergente'
    WHEN p_despachada_em IS NOT NULL THEN
      CASE WHEN p_despachada_em >= now() - interval '10 minutes' THEN 'em_voo' ELSE 'divergente' END
    WHEN p_reivindicada_em >= now() - interval '10 minutes' THEN 'reservada'
    ELSE 'vencida'
  END;
$$;
CREATE FUNCTION public.pedido_edicao_omie_reivindicar(p_sales_order_id uuid, p_versao timestamp with time zone, p_token uuid, p_ator uuid DEFAULT NULL::uuid)
 RETURNS text LANGUAGE plpgsql SET search_path TO 'public' AS $function$
DECLARE
  v_conta text; v_pv bigint; v_excluido timestamptz; v_versao timestamptz; v_n integer; v_situacao text;
BEGIN
  SELECT account, omie_pedido_id, deleted_at, updated_at INTO v_conta, v_pv, v_excluido, v_versao
    FROM public.sales_orders WHERE id = p_sales_order_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 'ausente'; END IF;
  IF v_excluido IS NOT NULL THEN RETURN 'excluido'; END IF;
  IF v_pv IS NULL OR v_conta IS NULL OR v_conta NOT IN ('oben', 'colacor') THEN RETURN 'sem_pv'; END IF;
  IF v_versao IS DISTINCT FROM p_versao THEN RETURN 'pedido_alterado'; END IF;
  INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, ator, reivindicada_em)
  VALUES (p_token, v_conta, v_pv, p_sales_order_id, p_ator, now()) ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 1 THEN RETURN 'reivindicado'; END IF;
  RETURN 'em_edicao';
END;
$function$;
SQL
P -q -f "$MIG_F1" >/dev/null 2>&1
P -q -f "$MIG_OS" >/dev/null 2>&1
P -q -1 -f "$FIX_ATP" >/dev/null
P -q -c "REVOKE ALL ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) FROM PUBLIC, anon, authenticated;
         GRANT EXECUTE ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) TO service_role;" >/dev/null
P -q -1 -f "$MIG_A" >"$TMP/miga.log" 2>&1 || { echo "INFRA: PR-A não aplicou"; head -20 "$TMP/miga.log"; exit 1; }
# O default ACL da prod vale para as tabelas que o B1a cria.
P -q -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO sandbox_exec, service_role;" >/dev/null

# ══════════════════════════════════════════════════════════════════

# ══════════════════════════════════════════════════════════════════
# ZONA 1b — B1a REAL (base) + o que o B1b lê do ATP com a forma da PROD: CHECKs de atp_decisoes/estoque_reservas,
# trigger write-once do PV, atp_disponivel real (20261009120000), inventory_position e sku_parametros.
# ══════════════════════════════════════════════════════════════════
P -q -1 -f "$MIG_B1A" >"$TMP/migb1a.log" 2>&1 || { echo "INFRA: B1a não aplicou"; head -20 "$TMP/migb1a.log"; exit 1; }
P -q <<'SQL' >/dev/null
ALTER TABLE public.atp_decisoes
  ADD CONSTRAINT atp_decisoes_contexto_check CHECK (contexto = ANY (ARRAY['criacao','edicao','reconciliacao','resolucao_manual'])),
  ADD CONSTRAINT atp_decisoes_decisao_check CHECK (decisao = ANY (ARRAY['reservado','bloqueado','backorder_autorizado',
    'verificacao_indisponivel','liberado_por_cancelamento','faturamento_observado','consumo_confirmado_manual',
    'cancelamento_confirmado_manual','liberacao_forcada','liberado_por_exclusao_omie'])),
  ADD CONSTRAINT atp_decisoes_pool_check CHECK (pool = 'oben');
ALTER TABLE public.estoque_reservas
  ADD CONSTRAINT estoque_reservas_pool_check CHECK (pool = 'oben'),
  ADD CONSTRAINT estoque_reservas_qtd_check CHECK (quantidade > 0 AND quantidade <= 1000000),
  ADD CONSTRAINT estoque_reservas_status_check CHECK (status = ANY (ARRAY['ativa','liberada','consumida','expirada'])),
  ADD CONSTRAINT estoque_reservas_pv_par_check CHECK ((omie_pedido_id IS NULL AND omie_account IS NULL)
    OR (omie_pedido_id IS NOT NULL AND omie_pedido_id > 0 AND omie_account IS NOT NULL AND btrim(omie_account) <> ''));
CREATE UNIQUE INDEX estoque_reservas_ativa_uq ON public.estoque_reservas (checkout_id, pool, omie_codigo_produto) WHERE status = 'ativa';
CREATE TABLE public.inventory_position (omie_codigo_produto bigint NOT NULL, account text NOT NULL, saldo numeric,
  synced_at timestamptz, PRIMARY KEY (omie_codigo_produto, account));
CREATE TABLE public.sku_parametros (empresa text, sku_codigo_omie bigint, estoque_seguranca numeric);
SQL
sed -n '/^CREATE OR REPLACE FUNCTION private.estoque_reservas_pv_write_once()/,/^  FOR EACH ROW EXECUTE FUNCTION private.estoque_reservas_pv_write_once();/p' "$MIG_ATP31" > "$TMP/wo.sql"
sed -n '/^CREATE OR REPLACE FUNCTION private.atp_disponivel(/,/^GRANT EXECUTE ON FUNCTION private.atp_disponivel/p' "$MIG_ATP31" > "$TMP/disp.sql"
grep -q 'CREATE TRIGGER trg_estoque_reservas_pv_write_once' "$TMP/wo.sql" || { echo "INFRA: write-once não extraído"; exit 1; }
grep -q 'GRANT EXECUTE ON FUNCTION private.atp_disponivel' "$TMP/disp.sql" || { echo "INFRA: atp_disponivel não extraída"; exit 1; }
P -q -1 -f "$TMP/wo.sql" >/dev/null
P -q -1 -f "$TMP/disp.sql" >/dev/null

P -q -1 -f "$MIG_B1B" >"$TMP/migb1b.log" 2>&1 || { echo "INFRA: B1b não aplicou"; head -20 "$TMP/migb1b.log"; exit 1; }

# ══════════════════════════════════════════════════════════════════
# ZONA 2 — a MIGRATION do B1c (transação do executor, como o db:aplicar)
# ══════════════════════════════════════════════════════════════════
echo "── M: migration ──"
if ! P -q -1 -f "$MIG_B1C" >"$TMP/b1c.log" 2>&1; then echo "INFRA: B1c real não aplicou"; head -20 "$TMP/b1c.log"; exit 1; fi
if ! P -q -1 -f "$MIG_B1D" >"$TMP/b1d.log" 2>&1; then echo "INFRA: B1d real não aplicou"; head -20 "$TMP/b1d.log"; exit 1; fi
# Default ACL da prod para FUNÇÃO nova (dá EXECUTE a sandbox_exec*): a recibo_exigido nasce com ele e o B4a revoga.
P -q -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO sandbox_exec;" >/dev/null
if ! P -q -1 -f "$MIG_B4A" >"$TMP/b4a.log" 2>&1; then echo "INFRA: B4a real não aplicou"; head -20 "$TMP/b4a.log"; exit 1; fi
# exclusao_os_modo() com o corpo REAL da prod (20261204223000): é a âncora da postcondição do B4b.
sed -n '/^CREATE OR REPLACE FUNCTION public.exclusao_os_modo()/,/^\$\$;/p' "$MIG_OSX" > "$TMP/modo.sql"
grep -q "private.recibo_por_conta_habilitado() IS TRUE" "$TMP/modo.sql" || { echo "INFRA: exclusao_os_modo não extraída"; exit 1; }
P -q -1 -f "$TMP/modo.sql" >/dev/null
eq "M0 base = prod de 2026-12-07: flag com o corpo lido (md5) e as 3 marcas do B4a" \
  "$(val "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.recibo_por_conta_habilitado()'::regprocedure")/$(val "SELECT count(*) FROM pg_proc WHERE prosrc ~ 'B4A_(OCUPANTE|LEGADO|EXIGIDO)'")" \
  "3ae94a39ba9f187cd82a90200bb15269/3"
# Deriva de ACL que a migration tem de limpar: GRANT a PUBLIC (só o REVOKE nominal alcança: o laço pula grantee 0),
# GRANT solto a authenticated e o EXECUTE do default ACL (sandbox_exec, só o laço alcança).
P -q -c "GRANT EXECUTE ON FUNCTION private.recibo_por_conta_habilitado() TO PUBLIC, authenticated, sandbox_exec;" >/dev/null
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "M1 migration aplica sobre o B4a real (pré-voo + postcondição verdes)"
else bad "M1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -8
  # continua com a flag ligada à mão para a suíte rodar INTEIRA (a falsificação exige a contagem completa)
  P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE SET search_path = public, pg_temp AS \$\$ /* B4B_LIGADA */ SELECT true \$\$; REVOKE ALL ON FUNCTION private.recibo_por_conta_habilitado() FROM PUBLIC, anon, authenticated, service_role, sandbox_exec;" >/dev/null
fi
# (a continuidade acima mascara M3/M4 de propósito: sob sabotagem da migration o vermelho declarado é o M1)
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "M2 re-aplicar é idempotente (o pré-voo aceita a marca B4B_LIGADA)"
else bad "M2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -8; fi
MODO="SET test.role = 'service_role'; SELECT public.exclusao_os_modo() ->> 'habilitado'"
eq "M3 ligada: a flag responde true, o corpo tem a marca e exclusao_os_modo() (o que a edge lê) diz habilitado" \
  "$(val "SELECT private.recibo_por_conta_habilitado()")/$(val "SELECT position('B4B_LIGADA' in prosrc) > 0 FROM pg_proc WHERE oid = 'private.recibo_por_conta_habilitado()'::regprocedure")/$(val "$MODO")" \
  "t/t/true"
eq "M4 ACL: só o owner executa (deriva a PUBLIC, authenticated e sandbox_exec revogada; anon/service_role fechados)" \
  "$(val "SELECT coalesce(string_agg(a.grantee::regrole::text, ',' ORDER BY 1), '-') FROM pg_proc p, aclexplode(p.proacl) a WHERE p.oid = 'private.recibo_por_conta_habilitado()'::regprocedure AND a.grantee <> p.proowner")/$(val "SELECT bool_or(has_function_privilege(r, 'private.recibo_por_conta_habilitado()', 'EXECUTE')) FROM unnest(ARRAY['anon','authenticated','service_role','sandbox_exec']) r")" \
  "-/f"
# Negativos em transação descartável: cada um prepara um estado e roda a migration INTEIRA, que tem de recusar.
negativo() {  # $1 rótulo, $2 SQL de preparo, $3 marca esperada no erro, $4 arquivo (default $MIG)
  local arq="${4:-$MIG}" log="$TMP/neg-$1.log"
  { echo "BEGIN;"; printf '%s\n' "$2"; cat "$arq"; echo "ROLLBACK;"; } > "$TMP/neg-$1.sql"
  if P -q -f "$TMP/neg-$1.sql" >"$log" 2>&1; then bad "$1 — aplicou, esperado recusa [$3]"
  elif grep -q "$3" "$log"; then ok "$1 — recusou com [$3]"
  else bad "$1 — falhou por outro motivo (esperado [$3])"; grep -m2 -E 'ERROR|ERRO' "$log" | sed 's/^/     /'; fi
}
CORPO_DIVERGENTE="CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE SET search_path = public, pg_temp AS \$\$ SELECT  false \$\$;"
negativo "M5 pré-voo recusa corpo da flag divergente do lido na prod" "$CORPO_DIVERGENTE" "B4B PRE-VOO: corpo da flag diverge"
SEM_B4A="CREATE OR REPLACE FUNCTION public.recibo_exigido(p_sales_order_id uuid DEFAULT NULL, p_order_id uuid DEFAULT NULL) RETURNS boolean LANGUAGE sql AS \$\$ SELECT false \$\$;"
negativo "M6 pré-voo recusa base sem o B4a (recibo_exigido sem B4A_EXIGIDO)" "$SEM_B4A" "sem a marca B4A_EXIGIDO"
# Dente da postcondição: variantes da migration com UMA camada removida pelo próprio teste (não é sabotagem).
sed "s#AS \\\$\\\$ /\* B4B_LIGADA \*/ SELECT true \\\$\\\$;#AS \\\$\\\$ /* B4B_LIGADA */ SELECT false \\\$\\\$;#" "$MIG" > "$TMP/v-flag.sql"
grep -q "B4B_LIGADA \*/ SELECT false" "$TMP/v-flag.sql" || { echo "INFRA: variante v-flag não gerada"; exit 1; }
negativo "M7 postcondição recusa flag que não ficou true" "" "B4B POS FALHOU FLAG" "$TMP/v-flag.sql"
python3 -I - "$MIG" "$TMP/v-acl.sql" <<'PYV'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
i = s.index('DO $acl$'); j = s.index('$acl$;', i) + len('$acl$;')
open(sys.argv[2], 'w', encoding='utf-8').write(s[:i] + '-- (variante: bloco de ACL removido)' + s[j:])
PYV
negativo "M8 postcondição recusa ACL com grantee além do owner (sem o bloco de REVOKE)" \
  "GRANT EXECUTE ON FUNCTION private.recibo_por_conta_habilitado() TO sandbox_exec;" "B4B POS FALHOU ACL" "$TMP/v-acl.sql"
negativo "M9 postcondição recusa quando a âncora das edges não vê a flag (exclusao_os_modo desatualizada)" \
  "CREATE OR REPLACE FUNCTION public.exclusao_os_modo() RETURNS jsonb LANGUAGE sql AS \$\$ SELECT jsonb_build_object('habilitado', false) \$\$;" "B4B POS FALHOU ANCORA"
eq "M10 depois dos negativos a base segue ligada pela migration real" \
  "$(val "SELECT private.recibo_por_conta_habilitado()")/$(val "$MODO")" "t/true"
# Daqui em diante a prova exercita o caminho LIGADO pela migration real (regressão do B4a).

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — seeds e helpers
# ══════════════════════════════════════════════════════════════════
V=00000000-0000-0000-0000-0000000000a1     # vendedor (employee)
T=00000000-0000-0000-0000-0000000000b1     # titular (oben 1001, colacor 2001)
P -q -c "INSERT INTO public.user_roles VALUES ('$V','employee');
         INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','oben',1001), ('$T','colacor',2001);" >/dev/null
SV="SET test.uid='$V'; SET test.role='authenticated'; SET ROLE authenticated;"
SS="SET test.role='service_role'; SET ROLE service_role;"
SD="SET test.role='service_role';"          # dono das tabelas com o JWT de serviço (escrita direta)
campo() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print("null" if v is None else (json.dumps(v) if isinstance(v,(dict,list,bool)) else v))' "$1" "$2" 2>/dev/null || printf '%s' "$1"; }
L_AB='[{"codigo":101,"quantidade":2,"unitario":10.0026},{"codigo":102,"quantidade":1,"unitario":9.9974}]'
ERP_AB='[{"codigo":102,"quantidade":1,"unitario":9.9974},{"codigo":101,"quantidade":2,"unitario":10.0026}]'
so_de() { echo "00000000-0000-0000-0000-0000000e$(printf '%04d' "$1")"; }
rascunho() { campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-b1c-$1')")" rascunho_id; }
preparar() { # $1 rascunho $2 conta $3 contas (SQL) $4 nº do pedido → recibo
  local so; so="$(so_de "$4")"
  P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$so','$2','$1')" >/dev/null
  campo "$(val "$SV SELECT public.preparar_envio('$1','$2',$3,'$L_AB'::jsonb,'$so')")" recibo_id
}
aberto() { # $1 nº → "recibo so rascunho chave" (recibo ABERTO, oben, sem despacho)
  local r rec; r="$(rascunho "$1")"; rec="$(preparar "$r" oben "ARRAY['oben']" "$1")"
  echo "$rec $(so_de "$1") $r PV_$(so_de "$1")"
}
despachar() { campo "$(val "$SS SELECT public.registrar_despacho('$1')")" despacho_id; }
leitura() { campo "$(val "$SS SELECT public.iniciar_leitura_recibo('$1')")" leitura_id; }
confv() { # $1 recibo $2 despacho $3 pid $4 leitura $5 valor (SQL) $6 linhas (SQL) [$7 resposta (SQL)] → JSON ou ERRO
  val "$SS SELECT public.confirmar_recibo('$1','$2',$3,'N$3',$5,$6,'{\"lido\":true,\"leitura_id\":\"$4\"}','criado',NULL,${7:-NULL})"
}
cancelar() { # $1 chave $2 pid $3 cliente $4 leitura (SQL) [$5 conta] → JSON ou ERRO
  local prova; prova="$(printf '{"cancelado":"S","chave_ecoada":"%s","pid":"%s","cliente":"%s"}' "$1" "$2" "$3")"
  val "$SS SELECT public.registrar_cancelamento_observado('${5:-oben}','$1',$2,'$prova'::jsonb,$4)"
}
versao() { val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$1'"; }
resolver() { val "$SS SELECT public.resolver_recibo('$1',$(versao "$1"),$2,'$3')"; }
reserva() { # $1 so $2 checkout $3 sku $4 qtd $5 intervalo de expiração
  P -q -c "INSERT INTO public.estoque_reservas (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id, status, expira_em)
           VALUES ('oben', $3, $4, '$2', '$1', 'ativa', clock_timestamp() + interval '$5')" >/dev/null
}
expirar() { P -q -c "UPDATE public.estoque_reservas SET status='expirada' WHERE sales_order_id='$1' AND status='ativa'" >/dev/null; }
saldo() { # $1 sku $2 saldo
  P -q -c "INSERT INTO public.inventory_position VALUES ($1, 'oben', $2, now() - interval '1 minute')
           ON CONFLICT (omie_codigo_produto, account) DO UPDATE SET saldo = EXCLUDED.saldo, synced_at = EXCLUDED.synced_at" >/dev/null
}
resp() { # $1 sku $2 qtd [$3 nao_movimentar S|N] [$4 cancelado S|N] [$5 etapa] → resposta reconciliada do ConsultarPedido
  printf '{"reconciled":true,"consulta":{"pedido_venda_produto":{"cabecalho":{"etapa":"%s"},"infoCadastro":{"cancelado":"%s"},"det":[{"produto":{"codigo_produto":"%s","quantidade":%s},"inf_adic":{"nao_movimentar_estoque":"%s"}}]}}}' "${5:-10}" "${4:-N}" "$1" "$2" "${3:-N}"
}
novo_so() { # $1 so $2 checkout
  P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$1','oben','$2')" >/dev/null
}
ativas() { val "SELECT coalesce(string_agg(omie_codigo_produto||':'||quantidade::int||':'||coalesce(omie_pedido_id::text,'-'), ',' ORDER BY omie_codigo_produto), '-') FROM public.estoque_reservas WHERE sales_order_id='$1' AND status='ativa'"; }
tipos() { val "SELECT coalesce(string_agg((e->>'tipo') || coalesce('/' || (e->>'sku'), ''), ',' ORDER BY e->>'tipo'), '-') FROM jsonb_array_elements(('$1'::jsonb)->'sem_cobertura') e"; }
ultima_decisao() { val "SELECT coalesce(decisao,'-')||'|'||contexto||'|'||coalesce(jsonb_array_length(atp_snapshot->'recomposta'),-1) FROM public.atp_decisoes WHERE sales_order_id='$1' ORDER BY created_at DESC, id DESC LIMIT 1"; }
estado_ras() { val "SELECT estado FROM public.pedido_rascunho WHERE id='$1'"; }

# ══════════════════════════════════════════════════════════════════
echo "── C: cancelado_no_erp terminal ──"
read -r REC SO R CH <<<"$(aberto 31)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
OUT="$(cancelar "$CH" 8031 1001 "'$L'")"
eq "C1 o cancelamento observado encerra a tentativa (registrado/canceladas/estado/PID)" \
  "$(campo "$OUT" registrado)/$(campo "$OUT" recibos_cancelados)/$(val "SELECT estado||'/'||erp_id FROM public.pedido_recibo_conta WHERE id='$REC'")" "true/1/cancelado_no_erp/8031"
eq "C2 rascunho só com a conta cancelada sai de 'aberto' como descartado (não é mais adotável)" \
  "$(val "SELECT estado||'/'||(encerrado_em IS NOT NULL) FROM public.pedido_rascunho WHERE id='$R'")" "descartado/true"
SO_C1="$SO"; REC_C1="$REC"; DSP_C1="$DSP"; L_C1="$L"
eq "P1 preparar_envio sobre a conta cancelada decide ja_cancelado (nunca enviar/reenviar sobre a chave fixa)" \
  "$(campo "$(val "$SV SELECT public.preparar_envio('$R','oben',ARRAY['oben'],'$L_AB'::jsonb,'$SO')")" decisao)" "ja_cancelado"
read -r REC3 _ _ _ <<<"$(aberto 33)"
despachar "$REC3" >/dev/null
eq "C3 ninguém (nem a service_role direta) marca cancelado_no_erp sem o fato gravado" \
  "$(val "$SD UPDATE public.pedido_recibo_conta SET estado='cancelado_no_erp', erp_id=8033, prova='{}', versao=versao+1 WHERE id='$REC3'")" "ERRO:23514:RECIBO_CANCELADO_SEM_FATO"
eq "C4 a tentativa cancelada é terminal (não volta a despachada)" \
  "$(val "$SD UPDATE public.pedido_recibo_conta SET estado='despachada', versao=versao+1 WHERE id='$REC_C1'")" "ERRO:23514:RECIBO_TERMINAL"
eq "C5 confirmar a tentativa cancelada recusa pela PRÓPRIA marca (antes da leitura já encerrada)" \
  "$(confv "$REC_C1" "$DSP_C1" 8031 "$L_C1" 30.01 "'$ERP_AB'::jsonb")" "ERRO:23514:CONFIRMAR_RECIBO_CANCELADO"
OUT="$(resolver "$REC_C1" 1 ausente_eof)"
eq "C6 o resolver reconhece o terminal (resultado e estado cancelado_no_erp, nunca sem_efeito)" \
  "$(campo "$OUT" resultado)/$(campo "$OUT" estado)" "cancelado_no_erp/cancelado_no_erp"
# C7: fato gravado sem transição (ex.: anterior ao B1c) → o resolver materializa o terminal e encerra o rascunho.
read -r REC7 SO7 R7 CH7 <<<"$(aberto 37)"
despachar "$REC7" >/dev/null
P -q -c "INSERT INTO public.pedido_recibo_cancelamento (account, chave_externa, erp_id, recibo_id, prova)
         VALUES ('oben','$CH7',8037,'$REC7', jsonb_build_object('cancelado','S','chave_ecoada','$CH7','pid','8037'))" >/dev/null
OUT="$(resolver "$REC7" 1 inconclusiva)"
eq "C7 resolver materializa: resultado/estado devolvido/estado gravado/PID/rascunho" \
  "$(campo "$OUT" resultado)/$(campo "$OUT" estado)/$(val "SELECT estado||'/'||erp_id FROM public.pedido_recibo_conta WHERE id='$REC7'")/$(estado_ras "$R7")" \
  "cancelado_no_erp/cancelado_no_erp/cancelado_no_erp/8037/descartado"
# C8: duas contas — Oben cancelada não encerra enquanto a Colacor pode avançar; a Colacor confirmada encerra.
R8="$(rascunho 38)"
REC8O="$(preparar "$R8" oben "ARRAY['oben','colacor']" 38)"
REC8C="$(preparar "$R8" colacor "ARRAY['oben','colacor']" 1038)"
despachar "$REC8O" >/dev/null; L="$(leitura "$REC8O")"
cancelar "PV_$(so_de 38)" 8038 1001 "'$L'" >/dev/null
eq "C8 Oben cancelada com a Colacor ainda pendente: o rascunho segue aberto" "$(estado_ras "$R8")" "aberto"
DSP="$(despachar "$REC8C")"; L="$(leitura "$REC8C")"
OUT="$(confv "$REC8C" "$DSP" 9038 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "C9 ... a Colacor confirmada encerra (há documento vivo → encerrado)" "$(campo "$OUT" estado)/$(estado_ras "$R8")" "confirmada/encerrado"

# ══════════════════════════════════════════════════════════════════
echo "── E: divergente e posse da edição ──"
read -r REC SO R CH <<<"$(aberto 41)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8041 "$L" 31.00 "'$ERP_AB'::jsonb")"
eq "E1 a divergente encerra o rascunho de uma conta (antes: aberto e adotável para sempre)" "$(campo "$OUT" estado)/$(estado_ras "$R")" "divergente/encerrado"
eq "E2 a edição pelo app do PV divergente é reivindicável (a saída da divergente)" \
  "$(val "$SS SELECT public.pedido_edicao_omie_reivindicar('$SO', (SELECT updated_at FROM public.sales_orders WHERE id='$SO'), gen_random_uuid())")" "reivindicado"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8031 WHERE id='$SO_C1'" >/dev/null
eq "E3 a edição do PV visto cancelado segue barrada, com a marca própria" \
  "$(val "$SS SELECT public.pedido_edicao_omie_reivindicar('$SO_C1', (SELECT updated_at FROM public.sales_orders WHERE id='$SO_C1'), gen_random_uuid())")" "ERRO:23514:EDICAO_RECIBO_CANCELADO"
read -r REC SO R CH <<<"$(aberto 44)"
despachar "$REC" >/dev/null
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8044 WHERE id='$SO'" >/dev/null
eq "E4 a edição com recibo pendente segue barrada (B1a preservado)" \
  "$(val "$SS SELECT public.pedido_edicao_omie_reivindicar('$SO', (SELECT updated_at FROM public.sales_orders WHERE id='$SO'), gen_random_uuid())")" "ERRO:23514:EDICAO_RECIBO_PENDENTE"

# ══════════════════════════════════════════════════════════════════
echo "── A: atp_confirmar_pv e a chave cancelada ──"
eq "A1 a aba legada não vincula a chave vista cancelada (recusa e o pedido segue sem PID)" \
  "$(val "$SS SELECT public.atp_confirmar_pv('$SO7','oben',8037,'N8037','{}'::jsonb,'{}'::jsonb)")/$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.sales_orders WHERE id='$SO7'")" \
  "ERRO:23514:ATP_CONFIRMAR_PV_CHAVE_CANCELADA/-"
SOL=00000000-0000-0000-0000-00000000ee52; novo_so "$SOL" "$(val "SELECT gen_random_uuid()")"
eq "A2 legado puro (sem recibo) vincula como antes" \
  "$(campo "$(val "$SS SELECT public.atp_confirmar_pv('$SOL','oben',8052,'N8052','{}'::jsonb,'{}'::jsonb)")" ok)/$(val "SELECT omie_pedido_id FROM public.sales_orders WHERE id='$SOL'")" "true/8052"
# A3: o registro do cancelamento está em voo (não comitado) quando a aba legada confirma: ela espera e recusa.
read -r REC SO R CH <<<"$(aberto 53)"
despachar "$REC" >/dev/null
PROVA53="$(printf '{"cancelado":"S","chave_ecoada":"%s","pid":"8053","cliente":"1001"}' "$CH")"
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -v ON_ERROR_STOP=1 -c \
  "BEGIN; $SS SELECT public.registrar_cancelamento_observado('oben','$CH',8053,'$PROVA53'::jsonb,NULL); SELECT pg_sleep(2); COMMIT;" >"$TMP/a3x.out" 2>&1 &
PID_X=$!
sleep 0.5
PGAPPNAME=b1c_atp "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -tA -v ON_ERROR_STOP=1 -v VERBOSITY=verbose \
  -c "$SS SELECT public.atp_confirmar_pv('$SO','oben',8053,'N8053','{}'::jsonb,'{}'::jsonb)" >"$TMP/a3.out" 2>&1 &
PID_A=$!
esperar_bloqueada b1c_atp || true
wait "$PID_A" || true; wait "$PID_X" || true
eq "A3 confirmação legada concorrente com o registro em voo espera e recusa (pedido sem PID)" \
  "$(grep -Eo 'ATP_CONFIRMAR_PV_CHAVE_CANCELADA' "$TMP/a3.out" | head -1)/$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.sales_orders WHERE id='$SO'")" "ATP_CONFIRMAR_PV_CHAVE_CANCELADA/-"

# ══════════════════════════════════════════════════════════════════
echo "── R: recomposição quando todas as reservas expiraram ──"
SO=00000000-0000-0000-0000-00000000ee61; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3101 2 '-50 minutes'; expirar "$SO"; saldo 3101 5
OUT="$(val "$SS SELECT public.atp_confirmar_pv('$SO','oben',8101,'N8101','{}'::jsonb,'$(resp 3101 2)'::jsonb)")"
eq "R1 todas expiradas + PV legível: recompõe pelo PV, no checkout da expirada, firmada (sku:qtd:PID/checkout/sinal)" \
  "$(ativas "$SO")/$(val "SELECT bool_and(checkout_id='$CK') FROM public.estoque_reservas WHERE sales_order_id='$SO' AND status='ativa'")/$(tipos "$OUT")" "3101:2:8101/t/-"
eq "R2 ... e o ledger registra a recomposição como reservado" "$(ultima_decisao "$SO")" "reservado|reconciliacao|1"
SO=00000000-0000-0000-0000-00000000ee63; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3103 3 '-50 minutes'; expirar "$SO"; saldo 3103 1
OUT="$(val "$SS SELECT public.atp_confirmar_pv('$SO','oben',8103,'N8103','{}'::jsonb,'$(resp 3103 3)'::jsonb)")"
eq "R3 recomposta sem saldo firma igual e vira sinal 'recomposta'" "$(ativas "$SO")/$(tipos "$OUT")" "3103:3:8103/recomposta/3103"
SO=00000000-0000-0000-0000-00000000ee64; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3104 1 '-50 minutes'; expirar "$SO"
OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SO','oben',8104,'N8104','{}'::jsonb,'{}'::jsonb)")"
eq "R4 sem PV legível (envio normal): nada recomposto, pendência todas_expiradas (B1b preservado)" "$(ativas "$SO")/$(tipos "$OUT")" "-/todas_expiradas"
# R5: a recomposição falha (o checkout já tem reserva ativa do SKU por OUTRO pedido — índice único) → write-back OK + pendência com erro.
SO=00000000-0000-0000-0000-00000000ee65; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
SOX=00000000-0000-0000-0000-00000000ee95; novo_so "$SOX" "$CK"
reserva "$SO" "$CK" 3105 1 '-50 minutes'; expirar "$SO"; reserva "$SOX" "$CK" 3105 1 '+30 minutes'
OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SO','oben',8105,'N8105','{}'::jsonb,'$(resp 3105 1)'::jsonb)")"
eq "R5 recomposição que falha não derruba o write-back e volta a ser pendência com o erro" \
  "$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.sales_orders WHERE id='$SO'")/$(tipos "$OUT")/$(val "SELECT (('$OUT'::jsonb)->'sem_cobertura'->0->>'erro') LIKE '23505%'")" "8105/todas_expiradas/t"
SO=00000000-0000-0000-0000-00000000ee66; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3106 1 '-50 minutes'; expirar "$SO"
OUT="$(val "$SS SELECT public.atp_confirmar_pv('$SO','oben',8106,'N8106','{}'::jsonb,'$(resp 3106 1 S)'::jsonb)")"
eq "R6 PV legível que não movimenta estoque: nada a recompor e nada pendente" "$(ativas "$SO")/$(tipos "$OUT")" "-/-"
# R9: PV CANCELADO (a exclusão legada vincula PV cancelado) não recompõe — fica a pendência do B1b.
for caso in "S 10 9" "N 80 8"; do
  read -r CANC ETAPA N <<<"$caso"
  SO="00000000-0000-0000-0000-00000000ee6$N"; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
  reserva "$SO" "$CK" "310$N" 1 '-50 minutes'; expirar "$SO"; saldo "310$N" 5
  OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SO','oben',810$N,'N810$N','{}'::jsonb,'$(resp "310$N" 1 N "$CANC" "$ETAPA")'::jsonb)")"
  R9="${R9:-}$(ativas "$SO")/$(tipos "$OUT");"
done
eq "R9 PV cancelado (marca S ou etapa 80) não ganha reserva firmada; segue todas_expiradas" "$R9" "-/todas_expiradas;-/todas_expiradas;"
# R10: recomposta firmada e depois consumida/liberada → reinvocação para o MESMO PID não recompõe de novo.
SO=00000000-0000-0000-0000-00000000ee70; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3110 2 '-50 minutes'; expirar "$SO"; saldo 3110 9
val "$SS SELECT public.atp_confirmar_pv('$SO','oben',8110,'N8110','{}'::jsonb,'$(resp 3110 2)'::jsonb)" >/dev/null
P -q -c "UPDATE public.estoque_reservas SET status='liberada' WHERE sales_order_id='$SO' AND status='ativa'" >/dev/null
OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SO','oben',8110,'N8110','{}'::jsonb,'$(resp 3110 2)'::jsonb)")"
eq "R10 pedido que já teve reserva firmada não recompõe de novo (sem 2ª reserva viva)" \
  "$(ativas "$SO")/$(val "SELECT count(*) FROM public.estoque_reservas WHERE sales_order_id='$SO'")" "-/2"
# R7: a recomposição espera o advisory do checkout (mesma ordem do reservar_estoque: checkout → SKU).
SO=00000000-0000-0000-0000-00000000ee67; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3107 1 '-50 minutes'; expirar "$SO"
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -c \
  "BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('atp:checkout:$CK', 0)); SELECT pg_sleep(3); COMMIT;" >/dev/null 2>&1 &
PID_HOLD=$!
sleep 0.5
PGAPPNAME=b1c_rec "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -tA \
  -c "$SS SELECT public.atp_confirmar_pv('$SO','oben',8107,'N8107','{}'::jsonb,'$(resp 3107 1)'::jsonb)" >/dev/null 2>&1 &
PID_REC=$!
if esperar_bloqueada b1c_rec; then ok "R7 a recomposição ESPERA o advisory atp:checkout da expirada (ordem global)"; else bad "R7 a recomposição não esperou o checkout"; fi
wait "$PID_REC" || true; wait "$PID_HOLD" || true
# R8: pelo recibo — a reserva expirada está num checkout ≠ do pedido (o do envelope, não o rascunho). O pré-lock do
# confirmar_recibo tem de pegar o checkout ANTES do SKU; sem isso, quem segura checkout→SKU fecha um deadlock.
read -r REC SO R CH <<<"$(aberto 78)"
CK="$(val "SELECT gen_random_uuid()")"
reserva "$SO" "$CK" 3108 1 '-50 minutes'; expirar "$SO"; saldo 3108 5
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -v ON_ERROR_STOP=1 -c \
  "BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('atp:checkout:$CK', 0)); SELECT pg_sleep(1.5); SELECT pg_advisory_xact_lock(hashtextextended('atp:sku:oben:3108', 0)); COMMIT;" >"$TMP/r8x.out" 2>&1 &
PID_X=$!
sleep 0.5
RC_X=0
confv "$REC" "$DSP" 8108 "$L" 30.01 "'$ERP_AB'::jsonb" "'$(resp 3108 1)'::jsonb" > "$TMP/r8.out" &
PID_C=$!
wait "$PID_X" || RC_X=$?
wait "$PID_C" || true
eq "R8 confirmar_recibo pega o checkout da recomposição antes do SKU: sem deadlock, confirmada e recomposta firmada" \
  "$RC_X/$(campo "$(cat "$TMP/r8.out")" estado)/$(ativas "$SO")" "0/confirmada/3108:1:8108"

# ══════════════════════════════════════════════════════════════════
echo "── D: nenhuma função do recibo escreve reserva (só o atp_confirmar_pv) ──"
eq "D1 preparar_envio/concluir_despacho/resolver_recibo/confirmar_recibo/registrar_cancelamento não escrevem em estoque_reservas" \
  "$(val "SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('preparar_envio', 'concluir_despacho', 'resolver_recibo', 'confirmar_recibo', 'registrar_cancelamento_observado') AND prosrc ~* 'update\s+public\.estoque_reservas|delete\s+from\s+public\.estoque_reservas|insert\s+into\s+public\.estoque_reservas'")" "0"

echo "── F: B1d — recomposição só antes do faturamento; o fato do cancelamento barra a edição ──"
F1=""
for caso in "60 1" "70 2"; do
  read -r ETAPA N <<<"$caso"
  SO="00000000-0000-0000-0000-00000000ef6$N"; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
  reserva "$SO" "$CK" "320$N" 1 '-50 minutes'; expirar "$SO"; saldo "320$N" 5
  OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SO','oben',820$N,'N820$N','{}'::jsonb,'$(resp "320$N" 1 N N "$ETAPA")'::jsonb)")"
  F1="$F1$(ativas "$SO")/$(tipos "$OUT");"
done
eq "F1 PV já faturado (etapa 60/70) não ganha reserva: o Omie já baixou o saldo; segue todas_expiradas" "$F1" "-/todas_expiradas;-/todas_expiradas;"
SO=00000000-0000-0000-0000-00000000ef63; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3203 1 '-50 minutes'; expirar "$SO"; saldo 3203 5
OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SO','oben',8203,'N8203','{}'::jsonb,'$(resp 3203 1 N N 99)'::jsonb)")"
eq "F2 etapa desconhecida não recompõe (lista branca, precisão > recall)" "$(ativas "$SO")/$(tipos "$OUT")" "-/todas_expiradas"
F3=""
for caso in "20 4" "50 5"; do
  read -r ETAPA N <<<"$caso"
  SO="00000000-0000-0000-0000-00000000ef6$N"; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
  reserva "$SO" "$CK" "320$N" 1 '-50 minutes'; expirar "$SO"; saldo "320$N" 5
  OUT="$(val "$SS SELECT public.atp_confirmar_pv('$SO','oben',820$N,'N820$N','{}'::jsonb,'$(resp "320$N" 1 N N "$ETAPA")'::jsonb)")"
  F3="$F3$(ativas "$SO")/$(tipos "$OUT");"
done
eq "F3 etapa 20/50 (antes do faturamento) segue recompondo" "$F3" "3204:1:8204/-;3205:1:8205/-;"
# F4: duas recomposições concorrentes do mesmo pedido — serializadas: uma recompõe, a outra já acha a reserva viva
# (sem 23505 no índice único). REGRESSÃO sem sabotagem própria: o advisory do checkout E o do SKU serializam cada um
# sozinho (sabotar o do checkout fica verde aqui; ele tem dente no R7).
SO=00000000-0000-0000-0000-00000000ef66; CK="$(val "SELECT gen_random_uuid()")"; novo_so "$SO" "$CK"
reserva "$SO" "$CK" 3206 2 '-50 minutes'; expirar "$SO"; saldo 3206 9
for i in 1 2; do
  "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -tA -c \
    "BEGIN; $SS SELECT public.atp_confirmar_pv('$SO','oben',8206,'N8206','{}'::jsonb,'$(resp 3206 2)'::jsonb)::text; SELECT pg_sleep(1); COMMIT;" >"$TMP/f4.$i" 2>&1 &
done
wait
eq "F4 recomposições concorrentes: 1 reserva viva, 2 no total, nenhuma colisão 23505 (os locks serializam)" \
  "$(ativas "$SO")/$(val "SELECT count(*) FROM public.estoque_reservas WHERE sales_order_id='$SO'")/$(cat "$TMP/f4.1" "$TMP/f4.2" | grep -c 23505 || true)" "3206:2:8206/2/0"
# F5/F6: tentativa confirmada/divergente e DEPOIS o cancelamento observado — o estado não muda (registra o instante da
# confirmação), mas a posse da edição pelo app é barrada pelo FATO.
F56=""
for caso in "30.01 51" "31.00 52"; do
  read -r VALOR N <<<"$caso"
  read -r REC SO R CH <<<"$(aberto "$N")"
  DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
  OUT="$(confv "$REC" "$DSP" "80$N" "$L" "$VALOR" "'$ERP_AB'::jsonb")"
  cancelar "$CH" "80$N" 1001 NULL >/dev/null
  P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 80$N WHERE id='$SO'" >/dev/null
  F56="$F56$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")/$(val "$SS SELECT public.pedido_edicao_omie_reivindicar('$SO', (SELECT updated_at FROM public.sales_orders WHERE id='$SO'), gen_random_uuid())");"
done
eq "F5 confirmada com cancelamento posterior: segue confirmada, edição barrada pela marca própria" "${F56%%;*}" "confirmada/ERRO:23514:EDICAO_RECIBO_CANCELADO"
eq "F6 divergente com cancelamento posterior: segue divergente, edição barrada pela marca própria" "$(echo "$F56" | cut -d';' -f2)" "divergente/ERRO:23514:EDICAO_RECIBO_CANCELADO"

# ══════════════════════════════════════════════════════════════════
echo "── G: B4a P1-5 — a tentativa terminal responde pelo estado mesmo com as contas mudadas ──"
# rascunho com as contas [colacor, oben]; a Oben chega a um estado; depois o reenvio pede só [oben] (o vendedor tirou a
# Colacor do carrinho). Antes do B4a: indeterminado/contas_mudaram, mesmo com o PV confirmado no Omie.
dois() { # $1 nº → "recibo so rascunho chave" (Oben aberta num rascunho de duas contas)
  local r rec; r="$(rascunho "$1")"; rec="$(preparar "$r" oben "ARRAY['oben','colacor']" "$1")"
  echo "$rec $(so_de "$1") $r PV_$(so_de "$1")"
}
so_oben() { val "$SV SELECT public.preparar_envio('$1','oben',$2,'$L_AB'::jsonb,'$3')"; }
read -r REC SO R CH <<<"$(dois 61)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"; confv "$REC" "$DSP" 8061 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null
OUT="$(so_oben "$R" "ARRAY['oben']" "$SO")"
eq "G1 confirmada + contas mudadas → ja_enviado com o número e o valor do ERP (antes: contas_mudaram)" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" recibo_id)/$(campo "$OUT" valor_observado)/$(estado_ras "$R")" "ja_enviado/$REC/30.01/aberto"
eq "G1b a mesma conta com as contas de sempre segue ja_enviado (regressão do B1c)" \
  "$(campo "$(so_oben "$R" "ARRAY['colacor','oben']" "$SO")" decisao)" "ja_enviado"
read -r REC SO R CH <<<"$(dois 62)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"; confv "$REC" "$DSP" 8062 "$L" 31.00 "'$ERP_AB'::jsonb" >/dev/null
eq "G2 divergente + contas mudadas → ja_enviado_diverge" "$(campo "$(so_oben "$R" "ARRAY['oben']" "$SO")" decisao)" "ja_enviado_diverge"
read -r REC SO R CH <<<"$(dois 63)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"; cancelar "$CH" 8063 1001 "'$L'" >/dev/null
eq "G3 cancelada no ERP + contas mudadas → ja_cancelado (estado da tentativa conferido)" \
  "$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")/$(campo "$(so_oben "$R" "ARRAY['oben']" "$SO")" decisao)" "cancelado_no_erp/ja_cancelado"
read -r REC SO R CH <<<"$(dois 64)"
N0="$(val "SELECT count(*) FROM public.pedido_recibo_conta WHERE rascunho_id='$R'")"
OUT="$(so_oben "$R" "ARRAY['oben']" "$SO")"
eq "G4 aberta (sem despacho) + contas mudadas → segue contas_mudaram: nunca 'enviar' num pedido que mudou" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$N0/$(val "SELECT count(*) FROM public.pedido_recibo_conta WHERE rascunho_id='$R'")" "indeterminado/contas_mudaram/1/1"
read -r REC SO R CH <<<"$(dois 65)"
despachar "$REC" >/dev/null
OUT="$(so_oben "$R" "ARRAY['oben']" "$SO")"
eq "G5 despachada + contas mudadas → segue contas_mudaram: nunca 'reenviar_mesma'" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$(val "SELECT count(*) FROM public.pedido_recibo_despacho WHERE recibo_id='$REC'")" "indeterminado/contas_mudaram/1"
# a outra conta do rascunho do G1, sem tentativa: contas mudadas barram como antes, e nada nasce.
R61="$(rascunho 61)"; SOC="$(so_de 66)"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOC','colacor','$R61')" >/dev/null
OUT="$(val "$SV SELECT public.preparar_envio('$R61','colacor',ARRAY['colacor'],'$L_AB'::jsonb,'$SOC')")"
eq "G6 conta sem tentativa + contas mudadas → contas_mudaram e nenhuma tentativa nasce" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$(val "SELECT count(*) FROM public.pedido_recibo_conta WHERE rascunho_id='$R61' AND account='colacor'")" "indeterminado/contas_mudaram/0"

# ══════════════════════════════════════════════════════════════════
echo "── L: B4a P1-4 — checkout com documento legado não abre rascunho ──"
abrir() { val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, '$1')"; }
ras_da_chave() { val "SELECT count(*) FROM public.pedido_rascunho WHERE chave_comando='$1'"; }
novo_ck() { val "SELECT gen_random_uuid()"; }
CK="$(novo_ck)"; P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES (gen_random_uuid(),'colacor','$CK')" >/dev/null
OUT="$(abrir "$CK")"
eq "L1 checkout com PV legado (sales_orders.checkout_id) → legado, sem rascunho" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" rascunho_id)/$(campo "$OUT" motivo)/$(ras_da_chave "$CK")" "legado/null/checkout_com_documento_legado/0"
CK="$(novo_ck)"; P -q -c "INSERT INTO public.orders (id) VALUES ('$CK')" >/dev/null
eq "L2 checkout com OS legada (orders.id) → legado, sem rascunho" "$(campo "$(abrir "$CK")" decisao)/$(ras_da_chave "$CK")" "legado/0"
CK="$(novo_ck)"; P -q -c "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente) VALUES ('$CK','OS_legado','legado',2001)" >/dev/null
eq "L3 checkout com reserva de OS legada (afiacao_os_envio, sem orders ainda) → legado" "$(campo "$(abrir "$CK")" decisao)/$(ras_da_chave "$CK")" "legado/0"
CK="$(novo_ck)"; P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id, deleted_at) VALUES (gen_random_uuid(),'oben','$CK',now())" >/dev/null
eq "L4 PV legado APAGADO também prende o checkout ao legado (o UNIQUE o vê)" "$(campo "$(abrir "$CK")" decisao)/$(ras_da_chave "$CK")" "legado/0"
CK="$(novo_ck)"
A1="$(campo "$(abrir "$CK")" rascunho_id)"; OUT="$(abrir "$CK")"
eq "L5 checkout novo → criado; o reenvio do mesmo checkout devolve o MESMO rascunho" \
  "$(campo "$OUT" decisao)/$([ "$(campo "$OUT" rascunho_id)" = "$A1" ] && echo mesmo || echo outro)/$(ras_da_chave "$CK")" "criado/mesmo/1"
CKU="$(novo_ck)"; P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES (gen_random_uuid(),'oben','$CKU')" >/dev/null
CKU="$(printf '%s' "$CKU" | tr 'a-f' 'A-F')"
eq "L6 a chave em MAIÚSCULAS é o mesmo uuid → legado" "$(campo "$(abrir "$CKU")" decisao)" "legado"
# Rascunho PRIMEIRO, legado DEPOIS com a mesma chave (aba de bundle antigo, rollback do gate): os dois tocaram o envelope.
CK="$(novo_ck)"; R8="$(campo "$(abrir "$CK")" rascunho_id)"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES (gen_random_uuid(),'oben','$CK')" >/dev/null
OUT="$(abrir "$CK")"
eq "L8 rascunho existente + PV legado tardio na mesma chave → indeterminado (nem retoma nem vai ao legado)" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$(campo "$OUT" rascunho_id)/$(ras_da_chave "$CK")/$(val "SELECT count(*) FROM public.pedido_rascunho WHERE id='$R8'")" "indeterminado/checkout_legado_e_rascunho/null/1/1"
CK="$(novo_ck)"; abrir "$CK" >/dev/null; P -q -c "INSERT INTO public.orders (id) VALUES ('$CK')" >/dev/null
eq "L9 rascunho existente + OS legada tardia na mesma chave → indeterminado" "$(campo "$(abrir "$CK")" decisao)" "indeterminado"
eq "L7 a chave que não é uuid nunca foi checkout legado → criado" "$(campo "$(abrir "cmd-b4a-nao-uuid")" decisao)" "criado"

# ══════════════════════════════════════════════════════════════════
echo "── X: B4a — recibo_exigido: o documento que nasceu do recibo só sai pelo recibo ──"
exig() { val "$SS SELECT public.recibo_exigido($1)"; }
R61="$(rascunho 61)"
eq "X1 PV de rascunho (checkout_id = rascunho) exige recibo" "$(exig "p_sales_order_id => '$(so_de 61)'")" "t"
SOL="$(val "SELECT gen_random_uuid()")"; CKL="$(val "SELECT gen_random_uuid()")"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOL','oben','$CKL')" >/dev/null
SON="$(val "SELECT gen_random_uuid()")"; P -q -c "INSERT INTO public.sales_orders (id, account) VALUES ('$SON','oben')" >/dev/null
eq "X2 PV legado (checkout do envelope) e PV sem checkout (orçamento, programado) seguem no legado; PV ausente idem" \
  "$(exig "p_sales_order_id => '$SOL'")/$(exig "p_sales_order_id => '$SON'")/$(exig "p_sales_order_id => gen_random_uuid()")" "f/f/f"
eq "X3 OS de rascunho (order_id = rascunho) exige recibo; OS legada não" \
  "$(exig "p_order_id => '$R61'")/$(exig "p_order_id => gen_random_uuid()")" "t/f"
# O legado tardio (chave do rascunho reusada como checkout/OS) é barrado na edge.
CKX="$(novo_ck)"; abrir "$CKX" >/dev/null
SOX="$(val "SELECT gen_random_uuid()")"; P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOX','oben','$CKX')" >/dev/null
eq "X8 PV legado cujo checkout é a CHAVE de um rascunho exige recibo" "$(exig "p_sales_order_id => '$SOX'")" "t"
eq "X9 OS legada cujo order_id é a CHAVE de um rascunho exige recibo" "$(exig "p_order_id => '$CKX'")" "t"
CKU2="$(novo_ck)"; abrir "$(printf '%s' "$CKU2" | tr 'a-f' 'A-F')" >/dev/null
SOU="$(val "SELECT gen_random_uuid()")"; P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOU','oben','$CKU2')" >/dev/null
eq "X10 chave guardada em MAIÚSCULAS casa com o checkout uuid" "$(exig "p_sales_order_id => '$SOU'")" "t"
eq "X4 sem alvo ou com os dois → 22023 RECIBO_EXIGIDO_ARGS" \
  "$(exig "")/$(exig "p_sales_order_id => '$SOL', p_order_id => '$R61'")" "ERRO:22023:RECIBO_EXIGIDO_ARGS/ERRO:22023:RECIBO_EXIGIDO_ARGS"
eq "X5 papel com EXECUTE mas JWT de outro papel → 42501 RECIBO_EXIGIDO_ACESSO" \
  "$(val "SET test.role='authenticated'; SET ROLE service_role; SELECT public.recibo_exigido(p_order_id => '$R61')")" "ERRO:42501:RECIBO_EXIGIDO_ACESSO"
eq "X6 ACL: anon/authenticated/sandbox_exec sem EXECUTE; service_role com" \
  "$(val "SELECT has_function_privilege('anon','public.recibo_exigido(uuid,uuid)','EXECUTE')::text||'/'||has_function_privilege('authenticated','public.recibo_exigido(uuid,uuid)','EXECUTE')::text||'/'||has_function_privilege('sandbox_exec','public.recibo_exigido(uuid,uuid)','EXECUTE')::text||'/'||has_function_privilege('service_role','public.recibo_exigido(uuid,uuid)','EXECUTE')::text")" "false/false/false/true"
eq "X7 authenticated chamando direto → 42501 (o REVOKE morde antes do gate)" \
  "$(val "$SV SELECT public.recibo_exigido(p_order_id => '$R61')" | cut -d: -f1-2)" "ERRO:42501"

echo "── D: rollback (db/2026-12-07-recibo-b4b-rollback-flag.sql) ──"
if P -q -1 -f "$RBK" >"$TMP/rbk.log" 2>&1; then ok "D1 rollback aplica (postcondição verde)"
else bad "D1 rollback NÃO aplicou"; sed 's/^/     /' "$TMP/rbk.log" | head -8; fi
eq "D2 desligada: false, marca B4B_DESLIGADA, exclusao_os_modo() diz não habilitado, ACL só do owner" \
  "$(val "SELECT private.recibo_por_conta_habilitado()")/$(val "SELECT position('B4B_DESLIGADA' in prosrc) > 0 FROM pg_proc WHERE oid = 'private.recibo_por_conta_habilitado()'::regprocedure")/$(val "$MODO")/$(val "SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a WHERE p.oid = 'private.recibo_por_conta_habilitado()'::regprocedure AND a.grantee <> p.proowner")" \
  "f/t/false/0"
eq "D3 desligada: preparar_envio volta a recusar com PREPARAR_ENVIO_DESLIGADO (55000)" \
  "$(val "SET test.role = 'service_role'; SELECT public.preparar_envio('00000000-0000-0000-0000-0000000000f1'::uuid, 'oben', ARRAY['oben'], '[]'::jsonb, NULL, '{}'::jsonb)")" \
  "ERRO:55000:PREPARAR_ENVIO_DESLIGADO"
if P -q -1 -f "$MIG" >"$TMP/religa.log" 2>&1 && [ "$(val "SELECT private.recibo_por_conta_habilitado()")" = "t" ]; then
  ok "D4 religar depois do rollback passa (pré-voo aceita B4B_DESLIGADA) e a flag volta a true"
else bad "D4 religar falhou"; sed 's/^/     /' "$TMP/religa.log" | head -8; fi
negativo "D5 rollback recusa corpo da flag que não é o do B4b" "$CORPO_DIVERGENTE" "B4B ROLLBACK PRE-VOO" "$RBK"

echo
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
