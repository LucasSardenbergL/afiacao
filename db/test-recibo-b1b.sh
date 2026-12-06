#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261206200000_recibo_b1b_reserva_coberta_total_erp.sql (PR-B1b do 2.2)
# ║      bash db/test-recibo-b1b.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-recibo-b1b.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-recibo-b1b.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   M  aplica sobre o B1a real (pré-voo por md5 das 3 funções da prod), re-aplica, ACL, flag desligada.
# ║   T  registrar_despacho estende SÓ a reserva vigente do PV (240 min), sob o advisory do SKU.
# ║   R  atp_confirmar_pv FIRMA sempre (o PV existe) e MEDE a cobertura: prova excluindo o próprio checkout,
# ║      sinal no retorno e no ledger, replay devolve a pendência, auditoria nunca derruba o write-back.
# ║   V  total do ERP na despachada só com valor > 0; confirmada preservada.
# ║   D  nenhuma função do recibo devolve reserva.
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5961}"
SLUG="recibo-b1b"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261206200000_recibo_b1b_reserva_coberta_total_erp.sql"
MIG_B1A="$REPO_ROOT/supabase/migrations/20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql"
MIG_ATP31="$REPO_ROOT/supabase/migrations/20261009120000_atp_fase3_1_elo_pid.sql"
MIG_A="$REPO_ROOT/supabase/migrations/20261203230000_pedido_recibo_por_conta.sql"
MIG_F1="$REPO_ROOT/supabase/migrations/20261203000000_valor_da_linha_dono_unico.sql"
MIG_OS="$REPO_ROOT/supabase/migrations/20261121120002_afiacao_os_envio_reserva.sql"
FIX_ATP="$REPO_ROOT/db/fixtures/atp-confirmar-pv-prod-20261203.sql"
for f in "$MIG_REAL" "$MIG_B1A" "$MIG_ATP31" "$MIG_A" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# ══════════════════════════════════════════════════════════════════
# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="prova_contra_si:R1 carimbo_so_vigente:R1,R2 contexto_invalido:R4 auditoria_sem_bloco:R9
              checkout_nulo:R7 sem_todas_expiradas:R7 sem_medir_ajuste:R11 insert_vencido:R12 sem_ttl:T1
              ttl_estende_vencida:T2 ttl_outro_pedido:T3 despacho_sem_lock_atp:T5 total_so_terminal:V1
              total_zero:V2 replay_sem_aviso:R5 linha_sem_lock:R13 reconf_sem_aviso:R14"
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
cp "$MIG_REAL" "$MIG"
SAB="${SABOTAGEM:-}"
case "$SAB" in
  "") ;;
  prova_contra_si)          # a prova sem excluir o próprio checkout: a vencida desconta de si mesma
    trocar "$MIG" "(SELECT d.disponivel FROM private.atp_disponivel(r.pool, r.omie_codigo_produto, r.checkout_id) d)" \
                  "(SELECT d.disponivel FROM private.atp_disponivel(r.pool, r.omie_codigo_produto, NULL) d)" ;;
  carimbo_so_vigente)       # o D1 recusado: a vencida não firma (PV real sem reserva)
    trocar "$MIG" "     AND r.status = 'ativa';
  GET DIAGNOSTICS v_n_res = ROW_COUNT;" "     AND r.status = 'ativa' AND r.expira_em > clock_timestamp();
  GET DIAGNOSTICS v_n_res = ROW_COUNT;" ;;
  contexto_invalido)        # auditoria com contexto fora do CHECK: o bloco engole, o ledger fica vazio
    trocar "$MIG" "         'reconciliacao', true,
         jsonb_build_object('reserva_ajustada', v_falha IS NULL AND" "         'confirmar_pv', true,
         jsonb_build_object('reserva_ajustada', v_falha IS NULL AND" ;;
  auditoria_sem_bloco)      # auditoria que lança derruba o write-back de um PV que existe
    trocar "$MIG" "    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'atp_confirmar_pv: auditoria" "    EXCEPTION WHEN division_by_zero THEN
      RAISE WARNING 'atp_confirmar_pv: auditoria" ;;
  checkout_nulo)            # sem o COALESCE do checkout: 'todas expiradas' não audita (NOT NULL)
    trocar "$MIG" "      v_ck_ref := COALESCE(v_cks_sob_lock[1]," "      v_ck_ref := v_cks_sob_lock[1]; PERFORM COALESCE(v_cks_sob_lock[1]," ;;
  sem_todas_expiradas)
    trocar "$MIG" "    IF p_account = 'oben' AND v_cks_sob_lock IS NULL" "    IF false AND v_cks_sob_lock IS NULL" ;;
  sem_medir_ajuste)         # acréscimo do ajuste ao PV sem medição
    trocar "$MIG" "AND (r.expira_em <= clock_timestamp() OR r.omie_codigo_produto = ANY (v_novos))) m" \
                  "AND (r.expira_em <= clock_timestamp())) m" ;;
  insert_vencido)           # a reserva criada pelo ajuste nasce com o max(expira_em) passado
    trocar "$MIG" "'ativa', GREATEST(v_expira, clock_timestamp() + interval '30 minutes')" "'ativa', v_expira" ;;
  sem_ttl)                  # registrar_despacho não estende
    trocar "$MIG" "       SET expira_em = clock_timestamp() + interval '240 minutes', atualizado_em = now()" \
                  "       SET expira_em = r.expira_em, atualizado_em = now()" ;;
  ttl_estende_vencida)      # estende também a vencida (que pode já ter ido a outro checkout)
    trocar "$MIG" "       AND r.expira_em > clock_timestamp()
       AND r.expira_em < clock_timestamp() + interval '240 minutes';" "       AND r.expira_em < clock_timestamp() + interval '240 minutes';" ;;
  ttl_outro_pedido)         # estende reserva de outro pedido do mesmo checkout/SKU
    trocar "$MIG" "     WHERE r.sales_order_id = v_o.sales_order_id AND r.status = 'ativa' AND r.omie_pedido_id IS NULL
       AND r.checkout_id = ANY" "     WHERE r.status = 'ativa' AND r.omie_pedido_id IS NULL
       AND r.checkout_id = ANY" ;;
  despacho_sem_lock_atp)    # extensão sem o advisory do SKU certo (chave errada; o PÓS segue vendo a marca): corre contra o reservar_estoque
    trocar "$MIG" "      PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
    END LOOP;
  END IF;
  -- OS: a reserva ANTES do recibo," "      PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || 'chave_errada', 0));
    END LOOP;
  END IF;
  -- OS: a reserva ANTES do recibo," ;;
  total_so_terminal)        # o total do ERP só na confirmada/divergente (o P0-3c de volta)
    trocar "$MIG" "     AND (v_estado IN ('confirmada', 'divergente') OR v_valor > 0) THEN" \
                  "     AND v_estado IN ('confirmada', 'divergente') THEN" ;;
  total_zero)               # zero fabricado vira total
    trocar "$MIG" "OR v_valor > 0) THEN" "OR v_valor >= 0) THEN" ;;
  replay_sem_aviso)
    trocar "$MIG" "AND d.atp_snapshot ->> 'omie_pedido_id' = v_o.erp_id::text" "AND false" ;;
  linha_sem_lock)           # sem o FOR UPDATE das reservas: o cron expira no meio e o PV fica sem reserva e sem sinal
    trocar "$MIG" "        ORDER BY r.id
        FOR UPDATE OF r;" "        ORDER BY r.id;" ;;
  reconf_sem_aviso)         # reconfirmação da despachada sem o aviso do ledger
    trocar "$MIG" "      IF v_sem_ledger IS NOT NULL THEN" "      IF false THEN" ;;
  *) echo "INFRA: sabotagem desconhecida: $SAB"; exit 1 ;;
esac

[ -n "$SAB" ] && echo "  SABOTAGEM ATIVA em migration: $SAB"

# ══════════════════════════════════════════════════════════════════
# ZONA 1 — pré-requisitos (stubs do que a migration lê e não cria) + PR-A REAL + posse da edição
# ══════════════════════════════════════════════════════════════════
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL' >/dev/null
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('test.role', true), '') $$;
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

# ══════════════════════════════════════════════════════════════════
# ZONA 2 — a MIGRATION do B1b (transação do executor, como o db:aplicar)
# ══════════════════════════════════════════════════════════════════
echo "── M: migration ──"
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "M1 migration aplica sobre o B1a real (pré-voo por md5 + postcondição verde)"
else bad "M1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -20; echo "PASS=$PASS  FAIL=$FAIL"; exit 1; fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "M2 re-aplicar é idempotente (pré-voo aceita o B1b já aplicado)"
else bad "M2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -10; fi
eq "M3 a flag segue DESLIGADA depois do B1b" "$(val "SELECT private.recibo_por_conta_habilitado()")" "f"
eq "M4 anon/authenticated não executam as 3 funções; service_role executa" \
  "$(val "SELECT bool_or(has_function_privilege(r, f::regprocedure, 'EXECUTE')) FROM unnest(ARRAY['anon','authenticated']) r, unnest(ARRAY['public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)','public.registrar_despacho(uuid)','public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)']) f")/$(val "SELECT bool_and(has_function_privilege('service_role', f::regprocedure, 'EXECUTE')) FROM unnest(ARRAY['public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)','public.registrar_despacho(uuid)','public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)']) f")" "f/t"
# Numa transação que nunca comita (ON_ERROR_STOP aborta e a desconexão desfaz): a base fica intacta.
{ echo "BEGIN;"
  echo "CREATE OR REPLACE FUNCTION public.registrar_despacho(p_recibo_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS \$\$ BEGIN RETURN NULL; END \$\$;"
  cat "$MIG_REAL"
  echo "ROLLBACK;"; } > "$TMP/predivergente.sql"
if P -q -f "$TMP/predivergente.sql" >"$TMP/mig3.log" 2>&1; then bad "M5 pré-voo deixou passar registrar_despacho divergente da prod"
elif grep -q 'B1B PRE-VOO' "$TMP/mig3.log"; then ok "M5 pré-voo recusa função da base que diverge do repo (B1B PRE-VOO)"
else bad "M5 falhou por outro motivo"; head -5 "$TMP/mig3.log"; fi
eq "M6 depois do M5 a base segue com o B1b" "$(val "SELECT position('B1B_TTL' in prosrc) > 0 FROM pg_proc WHERE oid = 'public.registrar_despacho(uuid)'::regprocedure")" "t"
# Daqui em diante a prova exercita o caminho LIGADO (o que o B4 habilita).
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT true \$\$" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — seeds e helpers
# ══════════════════════════════════════════════════════════════════
V=00000000-0000-0000-0000-0000000000a1     # vendedor (employee)
T=00000000-0000-0000-0000-0000000000b1     # titular oben
P -q -c "INSERT INTO public.user_roles VALUES ('$V','employee');
         INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','oben',1001);" >/dev/null
SV="SET test.uid='$V'; SET test.role='authenticated'; SET ROLE authenticated;"
SS="SET test.role='service_role'; SET ROLE service_role;"
campo() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print("null" if v is None else (json.dumps(v) if isinstance(v,(dict,list,bool)) else v))' "$1" "$2" 2>/dev/null || printf '%s' "$1"; }
L_AB='[{"codigo":101,"quantidade":2,"unitario":10.0026},{"codigo":102,"quantidade":1,"unitario":9.9974}]'
ERP_AB='[{"codigo":102,"quantidade":1,"unitario":9.9974},{"codigo":101,"quantidade":2,"unitario":10.0026}]'
aberto() { # $1 nº → "recibo so rascunho chave" (recibo ABERTO, sem despacho)
  local N="$1" so r rec
  so="00000000-0000-0000-0000-0000000e$(printf '%04d' "$N")"
  r="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-b1b-$N')")" rascunho_id)"
  P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$so','oben','$r')" >/dev/null
  rec="$(campo "$(val "$SV SELECT public.preparar_envio('$r','oben',ARRAY['oben'],'$L_AB'::jsonb,'$so')")" recibo_id)"
  echo "$rec $so $r PV_$so"
}
despachar() { campo "$(val "$SS SELECT public.registrar_despacho('$1')")" despacho_id; }
leitura() { campo "$(val "$SS SELECT public.iniciar_leitura_recibo('$1')")" leitura_id; }
confv() { # $1 recibo $2 despacho $3 pid $4 leitura $5 valor (SQL) $6 linhas (SQL) → JSON ou ERRO
  val "$SS SELECT public.confirmar_recibo('$1','$2',$3,'N$3',$5,$6,'{\"lido\":true,\"leitura_id\":\"$4\"}','criado',NULL,NULL)"
}
reserva() { # $1 so $2 checkout $3 sku $4 qtd $5 intervalo de expiração (ex.: '+20 minutes', '-5 minutes')
  P -q -c "INSERT INTO public.estoque_reservas (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id, status, expira_em)
           VALUES ('oben', $3, $4, '$2', $( [ "$1" = NULL ] && echo NULL || echo "'$1'" ), 'ativa', clock_timestamp() + interval '$5')" >/dev/null
}
saldo() { # $1 sku $2 saldo $3 idade (ex.: '1 minute', '30 hours')
  P -q -c "INSERT INTO public.inventory_position VALUES ($1, 'oben', $2, now() - interval '$3')
           ON CONFLICT (omie_codigo_produto, account) DO UPDATE SET saldo = EXCLUDED.saldo, synced_at = EXCLUDED.synced_at" >/dev/null
}
ultima_decisao() { val "SELECT coalesce(decisao,'-')||'|'||contexto||'|'||(checkout_id IS NOT NULL)||'|'||coalesce(jsonb_array_length(atp_snapshot->'sem_cobertura'),-1) FROM public.atp_decisoes WHERE sales_order_id='$1' ORDER BY created_at DESC, id DESC LIMIT 1"; }

# ══════════════════════════════════════════════════════════════════
echo "── T: TTL no despacho (P0-3b) ──"
read -r REC SO R CH <<<"$(aberto 1)"
OUTRO=00000000-0000-0000-0000-00000000ff01
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$OUTRO','oben',gen_random_uuid())" >/dev/null
reserva "$SO" "$R" 3001 2 '+10 minutes'                 # vigente → estende
reserva "$SO" "$R" 3002 1 '-5 minutes'                  # vencida → NÃO estende (pode ter ido a outro checkout)
reserva "$OUTRO" "$R" 3003 1 '+10 minutes'              # outro pedido no MESMO checkout → intocado
DSP1="$(despachar "$REC")"
eq "T1 a reserva VIGENTE do PV vai a ~240 min" \
  "$(val "SELECT expira_em > clock_timestamp() + interval '230 minutes' FROM public.estoque_reservas WHERE sales_order_id='$SO' AND omie_codigo_produto=3001")" "t"
eq "T2 a reserva VENCIDA não é estendida" \
  "$(val "SELECT expira_em < clock_timestamp() FROM public.estoque_reservas WHERE sales_order_id='$SO' AND omie_codigo_produto=3002")" "t"
eq "T3 reserva de OUTRO pedido no mesmo SKU fica intocada" \
  "$(val "SELECT expira_em < clock_timestamp() + interval '20 minutes' FROM public.estoque_reservas WHERE sales_order_id='$OUTRO'")" "t"
eq "T4 o despacho foi registrado (recibo despachada)" "$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")" "despachada"
# T5: o despacho espera o advisory do SKU (mesma ordem do reservar_estoque/confirmar_recibo).
read -r REC5 SO5 R5 CH5 <<<"$(aberto 5)"
reserva "$SO5" "$R5" 3005 1 '+10 minutes'
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -c \
  "BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('atp:sku:oben:3005', 0)); SELECT pg_sleep(3); COMMIT;" >/dev/null 2>&1 &
PID_HOLD=$!
sleep 0.5
PGAPPNAME=b1b_desp "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -tA -c "$SS SELECT public.registrar_despacho('$REC5')" >/dev/null 2>&1 &
PID_DESP=$!
if esperar_bloqueada b1b_desp; then ok "T5 registrar_despacho ESPERA o advisory atp:sku do PV (ordem global)"; else bad "T5 registrar_despacho não esperou o advisory do SKU"; fi
wait "$PID_DESP" || true; wait "$PID_HOLD" || true

# ══════════════════════════════════════════════════════════════════
echo "── R: atp_confirmar_pv firma sempre e mede a cobertura (P0-3a) ──"
# R1: vencida com saldo EXATO = quantidade → coberta (a prova exclui o próprio checkout; sem isso daria 0 < 2).
read -r REC SO R CH <<<"$(aberto 11)"
DSP="$(despachar "$REC")"
reserva "$SO" "$R" 3011 2 '-5 minutes'
saldo 3011 2 '1 minute'
L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8011 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "R1 vencida com saldo exato firma SEM pendência (prova exclui o próprio checkout)" \
  "$(campo "$(campo "$OUT" write_back)" sem_cobertura)/$(val "SELECT omie_pedido_id FROM public.estoque_reservas WHERE sales_order_id='$SO'")" "[]/8011"
# R2: vencida cuja unidade foi prometida a outro checkout → FIRMA igual (o PV existe) e vira sinal.
read -r REC SO R CH <<<"$(aberto 12)"
DSP="$(despachar "$REC")"
reserva "$SO" "$R" 3012 2 '-5 minutes'
reserva NULL "$(val "SELECT gen_random_uuid()")" 3012 2 '+20 minutes'
saldo 3012 3 '1 minute'
L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8012 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "R2 vencida sem cobertura FIRMA (status ativa + PID): o PV existe, a demanda não some" \
  "$(val "SELECT status||'/'||omie_pedido_id FROM public.estoque_reservas WHERE sales_order_id='$SO'")" "ativa/8012"
eq "R3 ... e a falta vira sinal no retorno (sku, tipo vencida, disponível 1)" \
  "$(val "SELECT (e->>'sku')||'/'||(e->>'tipo')||'/'||(e->>'disponivel') FROM jsonb_array_elements(('$(campo "$OUT" write_back)'::jsonb)->'sem_cobertura') e")" "3012/vencida/1"
eq "R4 ... e no ledger atp_decisoes (contexto válido no CHECK, checkout não nulo)" "$(ultima_decisao "$SO")" "verificacao_indisponivel|reconciliacao|true|1"
eq "R5 replay ja_resolvida devolve a mesma pendência (do ledger)" \
  "$(OUT2="$(confv "$REC" "$DSP" 8012 "$L" 30.01 "'$ERP_AB'::jsonb")"; echo "$(campo "$OUT2" ja_resolvida)/$(val "SELECT jsonb_array_length(('$(campo "$OUT2" write_back)'::jsonb)->'sem_cobertura')")")" "true/1"
# R6: saldo não confiável (sync de 30h) → firma e sinaliza com disponível null.
read -r REC SO R CH <<<"$(aberto 13)"
DSP="$(despachar "$REC")"
reserva "$SO" "$R" 3013 1 '-5 minutes'
saldo 3013 50 '30 hours'
L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8013 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "R6 saldo não confiável: firma e sinaliza (disponível null, nunca 'coberta' por ausência de dado)" \
  "$(val "SELECT omie_pedido_id FROM public.estoque_reservas WHERE sales_order_id='$SO'")/$(val "SELECT (('$(campo "$OUT" write_back)'::jsonb)->'sem_cobertura'->0->>'disponivel') IS NULL")" "8013/t"
# R7: todas as reservas já expiraram (cron) → write-back OK, pendência 'todas_expiradas', auditoria com checkout.
read -r REC SO R CH <<<"$(aberto 14)"
DSP="$(despachar "$REC")"
reserva "$SO" "$R" 3014 2 '-50 minutes'
P -q -c "UPDATE public.estoque_reservas SET status='expirada' WHERE sales_order_id='$SO'" >/dev/null
L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8014 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "R7 todas expiradas: PV vinculado e pendência 'todas_expiradas' registrada com checkout" \
  "$(val "SELECT omie_pedido_id FROM public.sales_orders WHERE id='$SO'")/$(campo "$OUT" estado)/$(ultima_decisao "$SO")" "8014/confirmada/verificacao_indisponivel|reconciliacao|true|1"
eq "R8 a reserva expirada continua expirada (não ressuscita)" "$(val "SELECT status FROM public.estoque_reservas WHERE sales_order_id='$SO'")" "expirada"
# R9: LEGADO direto, auditoria que LANÇA não derruba o write-back de um PV que existe.
SOL=00000000-0000-0000-0000-00000000ee09; CKL="$(val "SELECT gen_random_uuid()")"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOL','oben','$CKL')" >/dev/null
reserva "$SOL" "$CKL" 3019 4 '-5 minutes'
saldo 3019 1 '1 minute'
P -q -c "CREATE FUNCTION public.b1b_falha() RETURNS trigger LANGUAGE plpgsql AS \$\$ BEGIN RAISE EXCEPTION 'auditoria fora'; END \$\$;
         CREATE TRIGGER b1b_falha BEFORE INSERT ON public.atp_decisoes FOR EACH ROW EXECUTE FUNCTION public.b1b_falha();" >/dev/null
OUT="$(val "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SOL','oben',8019,'N8019','{}'::jsonb,'{}'::jsonb)")"
P -q -c "DROP TRIGGER b1b_falha ON public.atp_decisoes; DROP FUNCTION public.b1b_falha();" >/dev/null
eq "R9 legado: auditoria que lança NÃO desfaz o write-back (ok + PID gravado + reserva firmada)" \
  "$(campo "$OUT" ok)/$(val "SELECT omie_pedido_id FROM public.sales_orders WHERE id='$SOL'")/$(val "SELECT omie_pedido_id FROM public.estoque_reservas WHERE sales_order_id='$SOL'")" "true/8019/8019"
# R10: PV reconciliado com MAIS do que a reserva e um SKU novo, sem saldo → o ajuste acompanha o PV (firma) e sinaliza;
#      o SKU novo nasce vigente mesmo com a reserva original vencida.
SOR=00000000-0000-0000-0000-00000000ee10; CKR="$(val "SELECT gen_random_uuid()")"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOR','oben','$CKR')" >/dev/null
reserva "$SOR" "$CKR" 3020 2 '-5 minutes'
saldo 3020 3 '1 minute'; saldo 3021 0 '1 minute'
RESP='{"reconciled":true,"consulta":{"pedido_venda_produto":{"det":[{"produto":{"codigo_produto":"3020","quantidade":5}},{"produto":{"codigo_produto":"3021","quantidade":1}}]}}}'
OUT="$(val "$SS SELECT public.atp_confirmar_pv('$SOR','oben',8020,'N8020','{}'::jsonb,'$RESP'::jsonb)")"
eq "R10 ajuste ao PV: 3020 vai a 5 e 3021 nasce, ambos firmados" \
  "$(val "SELECT string_agg(omie_codigo_produto||':'||quantidade::int||':'||omie_pedido_id, ',' ORDER BY omie_codigo_produto) FROM public.estoque_reservas WHERE sales_order_id='$SOR' AND status='ativa'")" "3020:5:8020,3021:1:8020"
eq "R11 o acréscimo e o SKU novo sem saldo viram sinal (ajuste_ao_pv)" \
  "$(val "SELECT string_agg((e->>'sku')||'/'||(e->>'tipo'), ',' ORDER BY e->>'sku') FROM jsonb_array_elements(('$OUT'::jsonb)->'sem_cobertura') e")" "3020/ajuste_ao_pv,3021/ajuste_ao_pv"
eq "R12 o SKU criado pelo ajuste nasce VIGENTE (não herda o max(expira_em) vencido)" \
  "$(val "SELECT expira_em > clock_timestamp() FROM public.estoque_reservas WHERE sales_order_id='$SOR' AND omie_codigo_produto=3021")" "t"

# R13 (P2-1 da revisão): o cron de expiração (sem advisory) expira a vencida no meio da confirmação. Sem o lock de
# LINHA a releitura via a reserva ativa, a medição a achava coberta e o carimbo a pulava: PV sem reserva e sem sinal.
SOK=00000000-0000-0000-0000-00000000ee13; CKK="$(val "SELECT gen_random_uuid()")"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SOK','oben','$CKK')" >/dev/null
reserva "$SOK" "$CKK" 3033 1 '-5 minutes'
saldo 3033 5 '1 minute'
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -c \
  "BEGIN; UPDATE public.estoque_reservas SET status='expirada', motivo='expirada por TTL' WHERE sales_order_id='$SOK' AND status='ativa'; SELECT pg_sleep(2); COMMIT;" >/dev/null 2>&1 &
PID_CRON=$!
sleep 0.5
PGAPPNAME=b1b_conf "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -q -tA -v ON_ERROR_STOP=1 \
  -c "SET client_min_messages = error; $SS SELECT public.atp_confirmar_pv('$SOK','oben',8013,'N8013','{}'::jsonb,'{}'::jsonb)" > "$TMP/r13.out" 2>&1 &
PID_CONF=$!
esperar_bloqueada b1b_conf || true
wait "$PID_CONF" || true; wait "$PID_CRON" || true
eq "R13 cron expira no meio: write-back OK e o PV sem reserva VIRA sinal (todas_expiradas)" \
  "$(val "SELECT omie_pedido_id FROM public.sales_orders WHERE id='$SOK'")/$(val "SELECT string_agg(e->>'tipo', ',') FROM jsonb_array_elements(('$(tail -1 "$TMP/r13.out")'::jsonb)->'sem_cobertura') e")" "8013/todas_expiradas"
# R14 (P2-2 da revisão): reconfirmação de um recibo que ficou 'despachada' (sem replay): a reserva já firmada não é
# medida de novo — a pendência da 1ª vez volta do ledger.
read -r REC SO R CH <<<"$(aberto 23)"
DSP="$(despachar "$REC")"
reserva "$SO" "$R" 3023 2 '-5 minutes'
reserva NULL "$(val "SELECT gen_random_uuid()")" 3023 2 '+20 minutes'
saldo 3023 3 '1 minute'
L="$(leitura "$REC")"
OUT1="$(confv "$REC" "$DSP" 8023 "$L" 30.01 NULL)"
L="$(leitura "$REC")"
OUT2="$(confv "$REC" "$DSP" 8023 "$L" 30.01 NULL)"
eq "R14 reconfirmação da despachada devolve a pendência do ledger (1ª: 1 · 2ª: 1, estado despachada)" \
  "$(val "SELECT jsonb_array_length(('$(campo "$OUT1" write_back)'::jsonb)->'sem_cobertura')")/$(val "SELECT jsonb_array_length(('$(campo "$OUT2" write_back)'::jsonb)->'sem_cobertura')")/$(campo "$OUT2" estado)" "1/1/despachada"

# ══════════════════════════════════════════════════════════════════
echo "── V: total do ERP (P0-3c) ──"
read -r REC SO R CH <<<"$(aberto 21)"
P -q -c "UPDATE public.sales_orders SET total = 30.01 WHERE id='$SO'" >/dev/null
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8021 "$L" 33.50 NULL)"
eq "V1 linhas inconclusivas + valor 33,50: recibo segue PENDENTE e sales_orders.total = 33,50" \
  "$(campo "$OUT" estado)/$(val "SELECT total FROM public.sales_orders WHERE id='$SO'")" "despachada/33.50"
read -r REC SO R CH <<<"$(aberto 22)"
P -q -c "UPDATE public.sales_orders SET total = 30.01 WHERE id='$SO'" >/dev/null
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8022 "$L" 0 NULL)"
eq "V2 valor 0 numa despachada NÃO vira total (ausente ≠ zero)" \
  "$(campo "$OUT" estado)/$(val "SELECT total FROM public.sales_orders WHERE id='$SO'")" "despachada/30.01"
read -r REC SO R CH <<<"$(aberto 23)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 8023 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "V3 confirmada: total = o observado (comportamento do B1a preservado)" \
  "$(campo "$OUT" estado)/$(val "SELECT total FROM public.sales_orders WHERE id='$SO'")" "confirmada/30.01"

# ══════════════════════════════════════════════════════════════════
echo "── D: nenhuma função do recibo devolve reserva (sem_efeito não solta a aba legada) ──"
eq "D1 preparar_envio/concluir_despacho/resolver_recibo/confirmar_recibo não escrevem em estoque_reservas" \
  "$(val "SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('preparar_envio', 'concluir_despacho', 'resolver_recibo', 'confirmar_recibo') AND prosrc ~* 'update\s+public\.estoque_reservas|delete\s+from\s+public\.estoque_reservas|insert\s+into\s+public\.estoque_reservas'")" "0"

echo
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
