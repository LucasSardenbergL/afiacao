#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261211090000_recibo_b12_nao_visto_sem_janela.sql (B12 do 2.2: a conta confirmada no Omie e não
# ║  vista para o pedido seguinte SEM prazo; a saída é a ciência explícita do B9)
# ║  (setup da prova do B11: B1a→B6 REAIS, o B8, o B9, o B10 e o B11 REAIS por cima (= prod, recibos
# ║   #1851/#1853/#1855/#1857) e o B12 sabotável. Um TITULAR por cenário: o B9_ANTERIOR olha vendedor+titular.)
# ║      bash db/test-recibo-b12.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-recibo-b12.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-recibo-b12.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   B  migration: base = prod (md5 lido na prod), aplica, idempotente, pré-voo e postcondição com dente.
# ║   R  ANTES do B12 (B11 no ar): confirmada sem marca e sem visto → refazer 8 dias depois → 2º PV calado.
# ║   S  o achado: o não visto para sem prazo; a ciência (B9) é a saída; o visto libera; a marca segue; só PV.
# ║   M  multi-conta: uma conta vista e outra não, encerrado há 30 dias.
# ╚══════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-6590}"
SLUG="recibo-b12"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261211090000_recibo_b12_nao_visto_sem_janela.sql"
MIG_B11="$REPO_ROOT/supabase/migrations/20261210120000_recibo_b11_pendente_mostrado.sql"
MIG_B10="$REPO_ROOT/supabase/migrations/20261209180000_recibo_b10_visto_sem_segundo_pv.sql"
MIG_B9="$REPO_ROOT/supabase/migrations/20261209120000_recibo_b9_pedido_anterior_ciencia.sql"
MIG_B8="$REPO_ROOT/supabase/migrations/20261208230000_recibo_b8_conflito_sem_segundo_pv.sql"
MIG_B6="$REPO_ROOT/supabase/migrations/20261208200000_recibo_b6_despacho_orfao.sql"
MIG_B5="$REPO_ROOT/supabase/migrations/20261208120000_recibo_b5_saida_do_beco.sql"
MIG_B4B="$REPO_ROOT/supabase/migrations/20261207230000_recibo_b4b_liga_flag.sql"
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
for f in "$MIG_REAL" "$MIG_B11" "$MIG_B10" "$MIG_B9" "$MIG_B8" "$MIG_B6" "$MIG_B5" "$MIG_B4B" "$MIG_B4A" "$MIG_OSX" "$MIG_B1D" "$MIG_B1C" "$MIG_B1B" "$MIG_B1A" "$MIG_ATP31" "$MIG_A" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="janela_volta:S1,S2,M1 nao_visto_cego:S1,S2,M1 visto_ignorado:S4,M2 ciencia_ignorada:S3 os_entra:S6 prevoo_sem_md5:B3 pos_sem_marca:B4,B4b pos_sem_ciencia:B5 pos_sem_dono:B6 revoke_some:B7"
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



# ── Sabotagem (no modo normal, SABOTAGEM vazia = a migration real). Quando a sabotagem toca o que a postcondição
#    confere, a postcondição é neutralizada junto: senão quem pega é o B1, e não o cenário declarado. ──
MIG="$TMP/migration.sql"
cp "$MIG_REAL" "$MIG"
MIG5="$MIG_B5"
SAB="${SABOTAGEM:-}"
case "$SAB" in
  "") ;;
  janela_volta)            # o prazo de 7 dias do B11 volta (o 2º PV calado depois da semana)
    trocar "$MIG" "            OR c.visto_em IS NULL);" "            OR (c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '7 days'));"
    trocar "$MIG" "     OR position('encerrado_em >= clock_timestamp()' in v_p.prosrc) > 0" "     OR false"
    trocar "$MIG" "     OR position('OR c.visto_em IS NULL);' in v_p.prosrc) = 0" "     OR false" ;;
  nao_visto_cego)          # o ramo do não visto some (só a marca e o rascunho aberto param)
    trocar "$MIG" "            OR c.visto_em IS NULL);" "            OR (false AND c.visto_em IS NULL));"
    trocar "$MIG" "     OR position('OR c.visto_em IS NULL);' in v_p.prosrc) = 0" "     OR false" ;;
  visto_ignorado)          # o visto não libera mais (todo pedido seguinte para, inclusive o que a tela mostrou)
    trocar "$MIG" "            OR c.visto_em IS NULL);" "            OR c.visto_em IS NULL OR true);"
    trocar "$MIG" "     OR position('OR c.visto_em IS NULL);' in v_p.prosrc) = 0" "     OR false" ;;
  ciencia_ignorada)        # a ciência do B9 não tira mais a tentativa: o app sem visto fica PRESO para sempre
    trocar "$MIG" "       AND c.ciente_em IS NULL
       AND (r.estado = 'aberto'" "       AND (r.estado = 'aberto'" ;;
  os_entra)                # a OS também para o pedido seguinte (B8..B12 são só PV)
    trocar "$MIG" "       AND o.account IN ('oben', 'colacor')
       AND o.estado IN ('confirmada', 'divergente')
       AND c.ciente_em IS NULL" "       AND o.estado IN ('confirmada', 'divergente')
       AND c.ciente_em IS NULL" ;;
  prevoo_sem_md5)          # pré-voo cego ao corpo divergente da prod
    trocar "$MIG" "  IF v_src IS NULL OR (md5(v_src) <> '7ecae3ff29007ee4a8d05347e01b2d87' AND position('B12_SEM_JANELA' in v_src) = 0) THEN" "  IF v_src IS NULL THEN" ;;
  pos_sem_marca)           # postcondição não confere a marca/prazo do abrir
    trocar "$MIG" "    RAISE EXCEPTION 'B12 POS FALHOU MARCA:" "    RAISE NOTICE 'B12 POS FALHOU MARCA:" ;;
  pos_sem_ciencia)         # postcondição não confere a saída (a ciência)
    trocar "$MIG" "    RAISE EXCEPTION 'B12 POS FALHOU CIENCIA:" "    RAISE NOTICE 'B12 POS FALHOU CIENCIA:" ;;
  pos_sem_dono)            # postcondição não confere o dono contra a RLS
    trocar "$MIG" "    RAISE EXCEPTION 'B12 POS FALHOU DONO:" "    RAISE NOTICE 'B12 POS FALHOU DONO:" ;;
  revoke_some)             # o REVOKE vira GRANT ao PUBLIC e a postcondição do ACL é calada
    trocar "$MIG" "REVOKE ALL ON FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) FROM PUBLIC, anon;" "GRANT EXECUTE ON FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) TO PUBLIC;"
    trocar "$MIG" "    RAISE EXCEPTION 'B12 POS FALHOU ABRIR:" "    RAISE NOTICE 'B12 POS FALHOU ABRIR:" ;;
  *) echo "INFRA: sabotagem desconhecida: $SAB"; exit 1 ;;
esac

[ -n "$SAB" ] && echo "  SABOTAGEM ATIVA em migration: $SAB"
cmp -s "$MIG" "$MIG_REAL" && [ -n "$SAB" ] && { echo "INFRA: sabotagem $SAB não mudou nada"; exit 1; }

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
  items jsonb NOT NULL DEFAULT '[]', subtotal numeric NOT NULL DEFAULT 0, total numeric NOT NULL DEFAULT 0, status text NOT NULL DEFAULT 'rascunho',
  envio_omie_reivindicado_em timestamptz,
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
# B4b REAL (a virada) na base: o B5 vai a uma prod LIGADA.
if ! P -q -1 -f "$MIG_B4B" >"$TMP/b4b.log" 2>&1; then echo "INFRA: B4b real não aplicou"; head -20 "$TMP/b4b.log"; exit 1; fi
# B5 (a cópia sabotável) na base: o B6 vai a uma prod com o B5 no ar.
if ! P -q -1 -f "$MIG5" >"$TMP/b5.log" 2>&1; then echo "INFRA: B5 (base) não aplicou"; head -20 "$TMP/b5.log"; exit 1; fi
if ! P -q -1 -f "$MIG_B6" >"$TMP/b6.log" 2>&1; then echo "INFRA: B6 real não aplicou"; head -20 "$TMP/b6.log"; exit 1; fi
# O sandbox_exec da prod tem EXECUTE nas 8 funções do recibo (lido por psql-ro em 2026-12-08): a base espelha isso.
P -q -c "GRANT EXECUTE ON FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text), public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb),
           public.registrar_despacho(uuid), public.concluir_despacho(uuid,text),
           public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb),
           public.resolver_recibo(uuid,integer,integer,text), public.recibo_para_envio(uuid),
           public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) TO sandbox_exec;" >/dev/null
# B8 REAL (= prod, recibo #1851): o B9 vai a uma prod com o B8 no ar.
if ! P -q -1 -f "$MIG_B8" >"$TMP/b8.log" 2>&1; then echo "INFRA: B8 real não aplicou"; head -20 "$TMP/b8.log"; exit 1; fi
# Os escritores reais de sales_orders.items na prod, com a FORMA lida por psql-ro em 2026-12-09 (3 overloads):
#   aplicar_edicao_pedido_omie(8 args) INVOKER, EXECUTE só do dono;
#   aplicar_edicao_pedido_omie(9 args, a da posse) SECURITY DEFINER, EXECUTE da service_role;
#   reconciliar_pedidos_omie(3 args) INVOKER, EXECUTE da service_role.
# Os corpos não importam aqui; a postcondição do B9 confere existência e ACL. (Revisão Fable final, P1-1: o stub de 1
# overload só INVOKER escondia o DEFINER de 9 args, e a postcondição antiga abortaria na prod.)
P -q <<'SQL' >/dev/null
CREATE FUNCTION public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz) RETURNS jsonb
  LANGUAGE sql SET search_path = public AS $$ SELECT '{}'::jsonb $$;
CREATE FUNCTION public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz,uuid) RETURNS jsonb
  LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$ SELECT '{}'::jsonb $$;
CREATE FUNCTION public.reconciliar_pedidos_omie(jsonb,text[],timestamptz) RETURNS jsonb
  LANGUAGE sql SET search_path = public AS $$ SELECT '{}'::jsonb $$;
REVOKE ALL ON FUNCTION public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz),
  public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz,uuid),
  public.reconciliar_pedidos_omie(jsonb,text[],timestamptz) FROM PUBLIC, anon, authenticated, sandbox_exec;
GRANT EXECUTE ON FUNCTION public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz,uuid),
  public.reconciliar_pedidos_omie(jsonb,text[],timestamptz) TO service_role;
SQL
eq "B0b os escritores de items espelham a prod: 3 overloads, 1 DEFINER, nenhum executável pelo app" \
  "$(val "SELECT count(*) || '/' || count(*) FILTER (WHERE prosecdef) || '/' || count(*) FILTER (WHERE has_function_privilege('authenticated', oid, 'EXECUTE') OR has_function_privilege('anon', oid, 'EXECUTE')) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('aplicar_edicao_pedido_omie','reconciliar_pedidos_omie')")" "3/1/0"
# B9 REAL (= prod, recibo #1853): o B10 vai a uma prod com o B9 no ar.
if ! P -q -1 -f "$MIG_B9" >"$TMP/b9.log" 2>&1; then echo "INFRA: B9 real não aplicou"; head -20 "$TMP/b9.log"; exit 1; fi
# B10 REAL (= prod, recibo #1855): o B11 vai a uma prod com o B10 no ar.
if ! P -q -1 -f "$MIG_B10" >"$TMP/b10.log" 2>&1; then echo "INFRA: B10 real não aplicou"; head -20 "$TMP/b10.log"; exit 1; fi
# B11 REAL (= prod, recibo #1857): o B12 vai a uma prod com o B11 no ar.
if ! P -q -1 -f "$MIG_B11" >"$TMP/b11.log" 2>&1; then echo "INFRA: B11 real não aplicou"; head -20 "$TMP/b11.log"; exit 1; fi

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — seeds e helpers (os do B8/B9)
# ══════════════════════════════════════════════════════════════════
# ══════════════════════════════════════════════════════════════════
# ZONA 3 — seeds e helpers (os do B8)
# ══════════════════════════════════════════════════════════════════
V=00000000-0000-0000-0000-0000000000a1     # vendedor (employee)
T=00000000-0000-0000-0000-0000000000b1     # titular (oben 1001, colacor 2001)
P -q -c "INSERT INTO public.user_roles VALUES ('$V','employee');
         INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','oben',1001), ('$T','colacor',2001);" >/dev/null
SV="SET test.uid='$V'; SET test.role='authenticated'; SET ROLE authenticated;"
SS="SET test.role='service_role'; SET ROLE service_role;"
# (SD do setup do B6 não é usado aqui)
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
# ZONA 4 — B8. Cada cenário usa um TITULAR próprio: o B8_PENDENTE olha os pedidos anteriores do vendedor+titular.
# ══════════════════════════════════════════════════════════════════
V2=00000000-0000-0000-0000-0000000000a2    # 2º vendedor (employee)
P -q -c "INSERT INTO public.user_roles VALUES ('$V2','employee')" >/dev/null
GRANT_AUTH="GRANT SELECT, UPDATE ON public.sales_orders TO authenticated;"
P -q -c "$GRANT_AUTH" >/dev/null
titular() { # $1 nº → define T (titular novo, oben 5000+n, colacor 6000+n)
  T="00000000-0000-0000-0000-00000000c$(printf '%03d' "$1")"
  P -q -c "INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente)
           VALUES ('$T','oben',$((5000 + $1))), ('$T','colacor',$((6000 + $1)))" >/dev/null
}
abrir_ck() { val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, '$1')"; }
pendentes() { val "SELECT coalesce(string_agg(e->>'recibo_id', ',' ORDER BY e->>'recibo_id'), '-') FROM jsonb_array_elements(('$1'::jsonb)->'pendentes') e"; }
candidatos() { val "SELECT coalesce(string_agg(e #>> '{}', ',' ORDER BY e #>> '{}'), '-') FROM jsonb_array_elements(('$1'::jsonb)->'candidatos') e"; }

anteriores() { val "SELECT coalesce(string_agg((e->>'account') || ':' || (e->>'estado') || ':' || coalesce(e->>'erp_numero','-') || ':' || (e->>'rascunho_aberto'), ',' ORDER BY e->>'recibo_id'), '-') FROM jsonb_array_elements(('$1'::jsonb)->'anteriores') e"; }
faltando() { val "SELECT coalesce(string_agg(e->>'account', ',' ORDER BY e->>'account'), '-') FROM jsonb_array_elements(('$1'::jsonb)->'faltando') e"; }
ciencia() { val "SELECT coalesce(avisado_chave,'-') || '|' || coalesce(ciente_chave,'-') || '|' || (pendente_em IS NOT NULL) FROM public.pedido_recibo_ciencia WHERE recibo_id='$1'"; }
ciente() { campo "$(val "$SV SELECT public.ciente_do_anterior('$T','$1')")" x; }
desfecho() { local o; o="$(abrir_ck "$1")"; printf '%s/%s' "$(campo "$o" decisao)" "$(campo "$o" motivo)"; }
metade() { # $1 nº → "recibo_oben rascunho" (rascunho oben+colacor: oben confirmada, colacor aberta sem despacho)
  local r ro dsp l
  r="$(rascunho "$1")"
  ro="$(preparar "$r" oben "ARRAY['oben','colacor']" "$1")"
  preparar "$r" colacor "ARRAY['oben','colacor']" "$(( $1 + 500 ))" >/dev/null
  dsp="$(despachar "$ro")"; l="$(leitura "$ro")"
  confv "$ro" "$dsp" "$(( 9000 + $1 ))" "$l" 30.01 "'$ERP_AB'::jsonb" >/dev/null
  echo "$ro $r"
}
negativo() {  # $1 rótulo, $2 SQL de preparo, $3 marca esperada no erro, $4 arquivo (default $MIG)
  local arq="${4:-$MIG}" log="$TMP/neg-${1%% *}.log"
  { echo "BEGIN;"; printf '%s\n' "$2"; cat "$arq"; echo "ROLLBACK;"; } > "$TMP/neg-${1%% *}.sql"
  if P -q -f "$TMP/neg-${1%% *}.sql" >"$log" 2>&1; then bad "$1 — aplicou, esperado recusa [$3]"
  elif grep -q "$3" "$log"; then ok "$1 — recusou com [$3]"
  else bad "$1 — falhou por outro motivo (esperado [$3])"; grep -m2 -E 'ERROR|ERRO' "$log" | sed 's/^/     /'; fi
}
variante() { # $1 saída, $2 de, $3 para, $4 ocorrências esperadas do "para"
  python3 -I - "$MIG" "$1" "$2" "$3" "$SAB" <<'PYV'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
# Sob uma sabotagem que já mexeu no MESMO trecho, a variante não se aplica: segue a migration como está (o negativo
# fica vermelho a mais, mas a suíte roda inteira). Sem sabotagem o trecho TEM de existir — senão é INFRA.
if s.count(sys.argv[3]) != 1:
    if sys.argv[5] == '':
        print('INFRA: variante sem o trecho na migration real: ' + sys.argv[3][:60]); sys.exit(1)
    open(sys.argv[2], 'w', encoding='utf-8').write(s); sys.exit(0)
open(sys.argv[2], 'w', encoding='utf-8').write(s.replace(sys.argv[3], sys.argv[4]))
PYV
}
# ══════════════════════════════════════════════════════════════════
# ZONA B — base = prod e a migration do B12
# ══════════════════════════════════════════════════════════════════
md5_de() { val "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('$1')"; }
eq "B0 base = prod de 2026-12-09 (md5 lido por psql-ro): abrir (B11), recibo_pendente_mostrado (B11), recibo_visto (B10), ciente_do_anterior (B9)" \
  "$(md5_de 'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)')/$(md5_de 'public.recibo_pendente_mostrado(uuid)')/$(md5_de 'public.recibo_visto(uuid)')/$(md5_de 'public.ciente_do_anterior(uuid,text)')" \
  "7ecae3ff29007ee4a8d05347e01b2d87/ec45c31f7e96c86e8f9be72e0d3a726a/74878b62a718145a7c93fd34a921679f/c8da7507ba4725186e56ae6349ad1626"

visto() { val "$SV SELECT public.recibo_visto('$1')"; }
marca() { val "$SV SELECT public.recibo_pendente_mostrado('$1')"; }
completo() { # $1 nº → "recibo rascunho": oben confirmada, rascunho ENCERRADO, sem marca e sem visto (a tela não gravou nada)
  local rec r dsp l
  read -r rec _ r _ <<<"$(aberto "$1")"
  dsp="$(despachar "$rec")"; l="$(leitura "$rec")"
  confv "$rec" "$dsp" "$(( 9000 + $1 ))" "$l" 30.01 "'$ERP_AB'::jsonb" >/dev/null
  echo "$rec $r"
}
envelhecer() { # $1 rascunho $2 intervalo: o rascunho encerrou há $2
  P -q -c "SET session_replication_role = replica; UPDATE public.pedido_rascunho SET encerrado_em = clock_timestamp() - interval '$2' WHERE id='$1'" >/dev/null
}

echo "── R: ANTES do B12 (B11 no ar) ──"
titular 1
read -r REC R <<<"$(completo 501)"
envelhecer "$R" '8 days'                                # a tela não gravou marca nem visto; o vendedor refaz na outra semana
eq "R1 sem o B12: confirmada sem marca e sem visto → refazer 8 dias depois → o envelope novo abre (o 2º PV calado)" \
  "$(estado_ras "$R")/$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")/$(desfecho cmd-b12-r1)" "encerrado/0/criado/null"

echo "── B: migration do B12 ──"
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "B1 migration aplica sobre o B11 real (pré-voo + postcondição verdes)"
else bad "B1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -8
  P -q -1 -f "$MIG_REAL" >/dev/null 2>&1 || { echo "INFRA: B12 real também não aplicou"; exit 1; }
fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "B2 re-aplicar é idempotente (o pré-voo aceita a marca do B12)"
else bad "B2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -8; fi
negativo "B3 pré-voo recusa abrir divergente do lido na prod" \
  "CREATE OR REPLACE FUNCTION public.abrir_ou_retomar_rascunho(p_titular uuid, p_novo boolean DEFAULT false, p_rascunho_id uuid DEFAULT NULL, p_chave_comando text DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS \$\$ SELECT '{}'::jsonb \$\$;" \
  "B12 PRE-VOO: public.abrir_ou_retomar_rascunho ausente ou diverge"
variante "$TMP/v-marca.sql" "    --     B12_SEM_JANELA: SEM prazo" "    --     B12_SEM_JANEL4: SEM prazo"
negativo "B4 postcondição recusa abrir sem a marca do B12" "" "B12 POS FALHOU MARCA" "$TMP/v-marca.sql"
variante "$TMP/v-7d.sql" "            OR c.visto_em IS NULL);" "            OR (c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '7 days'));"
negativo "B4b postcondição recusa abrir com o prazo do não visto de volta (7 dias)" "" "B12 POS FALHOU MARCA" "$TMP/v-7d.sql"
negativo "B5 postcondição recusa a saída (ciente_do_anterior) aberta ao anon" \
  "GRANT EXECUTE ON FUNCTION public.ciente_do_anterior(uuid,text) TO anon;" "B12 POS FALHOU CIENCIA"
negativo "B6 postcondição recusa o dono do abrir sem passagem pela RLS da ciência (CREATE OR REPLACE preserva o dono)" \
  "CREATE ROLE dono_b12 NOLOGIN; ALTER FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) OWNER TO dono_b12;" "B12 POS FALHOU DONO"
eq "B7 ACL do abrir: authenticated executa; anon e PUBLIC não; DEFINER + search_path" \
  "$(val "SELECT has_function_privilege('authenticated','public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)','EXECUTE') || '/' || has_function_privilege('anon','public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)','EXECUTE') || '/' || (SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a WHERE p.oid = 'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)'::regprocedure AND a.grantee = 0) || '/' || (SELECT prosecdef || ':' || array_to_string(proconfig, ',') FROM pg_proc WHERE oid = 'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)'::regprocedure)")" \
  "true/false/0/true:search_path=public, pg_temp"
echo "  (md5 do abrir B12 no laboratório: $(md5_de 'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)'))"

# ══════════════════════════════════════════════════════════════════
# ZONA S — o achado: o não visto para sem prazo, e a ciência é a saída
# ══════════════════════════════════════════════════════════════════
echo "── S: o não visto sem prazo ──"
titular 41
read -r REC R <<<"$(completo 541)"; envelhecer "$R" '8 days'
OUT="$(abrir_ck cmd-b12-s1)"
eq "S1 confirmada sem marca e sem visto, encerrado há 8 dias: o envelope novo PARA com o PV (no B11 escapava)" \
  "$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$(anteriores "$OUT")/$(val "SELECT count(*) FROM public.pedido_rascunho WHERE chave_comando='cmd-b12-s1'")" \
  "indeterminado/anterior_no_omie/oben:confirmada:N9541:false/0"
titular 42
read -r REC R <<<"$(completo 542)"; envelhecer "$R" '400 days'
eq "S2 ... encerrado há 400 dias ainda para (sem prazo)" "$(desfecho cmd-b12-s2)" "indeterminado/anterior_no_omie"
titular 43
read -r REC R <<<"$(completo 543)"; envelhecer "$R" '30 days'
eq "S3 o app que não grava visto (B9) NÃO fica preso: para 1x, a ciência (2º clique) libera ESTE envelope, e o seguinte abre" \
  "$(desfecho cmd-b12-s3)|$(ciente cmd-b12-s3)|$(desfecho cmd-b12-s3)|$(desfecho cmd-b12-s3b)" \
  "indeterminado/anterior_no_omie|1|criado/null|criado/null"
titular 44
read -r REC R <<<"$(completo 544)"; envelhecer "$R" '30 days'
eq "S4 o visto libera (o sucesso que a tela mostrou não para: P7b do B8 preservado)" "$(visto "$REC")|$(desfecho cmd-b12-s4)" "t|criado/null"
titular 45
read -r REC _ R _ <<<"$(aberto 545)"
DSP="$(despachar "$REC")"; marca "$REC" >/dev/null
L="$(leitura "$REC")"; confv "$REC" "$DSP" 9545 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null
visto "$REC" >/dev/null; envelhecer "$R" '30 days'
eq "S5 a marca do B11 segue valendo mesmo com o visto (o B12 não mexe nela)" "$(desfecho cmd-b12-s5)" "indeterminado/anterior_no_omie"
titular 46
P -q -c "INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','colacor_sc',7546)" >/dev/null
RO="$(rascunho 546)"
REC="$(campo "$(val "$SV SELECT public.preparar_envio('$RO','afiacao',ARRAY['afiacao'],'[{\"codigo\":501,\"quantidade\":2,\"unitario\":10.121}]'::jsonb,NULL)")" recibo_id)"
despachar "$REC" >/dev/null
P -q -c "SET session_replication_role = replica;
         UPDATE public.pedido_recibo_conta SET estado='confirmada', erp_id=8546, erp_numero='OS8546', valor_observado=total_enviado,
                prova='{}'::jsonb, confirmada_em=clock_timestamp() WHERE id='$REC';
         UPDATE public.pedido_rascunho SET estado='encerrado', encerrado_em = clock_timestamp() - interval '30 days' WHERE id='$RO'" >/dev/null
eq "S6 a OS confirmada e não vista NÃO para o pedido seguinte (B8..B12 são só PV)" \
  "$(val "SELECT account || '/' || estado FROM public.pedido_recibo_conta WHERE id='$REC'")|$(desfecho cmd-b12-s6)" "afiacao/confirmada|criado/null"
titular 47
read -r REC R <<<"$(completo 547)"; envelhecer "$R" '30 days'
eq "S7 outro vendedor, mesmo titular → criado (o não visto é do vendedor do pedido)" \
  "$(campo "$(val "SET test.uid='$V2'; SET test.role='authenticated'; SET ROLE authenticated; SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-b12-s7')")" decisao)" "criado"
titular 48
read -r REC R <<<"$(completo 548)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_conta SET estado='divergente' WHERE id='$REC'" >/dev/null
envelhecer "$R" '30 days'
eq "S8 a divergente não vista, encerrada há 30 dias, também para" "$(desfecho cmd-b12-s8)" "indeterminado/anterior_no_omie"

# ══════════════════════════════════════════════════════════════════
# ZONA M — multi-conta: uma vista e outra não, rascunho encerrado há 30 dias
# ══════════════════════════════════════════════════════════════════
echo "── M: multi-conta ──"
titular 51
R="$(rascunho 551)"
RO="$(preparar "$R" oben "ARRAY['oben','colacor']" 551)"
RC="$(preparar "$R" colacor "ARRAY['oben','colacor']" 951)"
DO="$(despachar "$RO")"; LO="$(leitura "$RO")"; confv "$RO" "$DO" 9551 "$LO" 30.01 "'$ERP_AB'::jsonb" >/dev/null
DC="$(despachar "$RC")"; LC="$(leitura "$RC")"; confv "$RC" "$DC" 9951 "$LC" 30.01 "'$ERP_AB'::jsonb" >/dev/null
visto "$RO" >/dev/null                      # a tela mostrou só a oben (a colacor não gravou o visto)
envelhecer "$R" '30 days'
OUT="$(abrir_ck cmd-b12-m1)"
eq "M1 oben vista + colacor não vista, encerrado há 30 dias: para, e o aviso cita as duas" \
  "$(estado_ras "$R")/$(campo "$OUT" motivo)/$(val "SELECT string_agg(x, ',' ORDER BY x) FROM (SELECT (e->>'account') || ':' || (e->>'erp_numero') AS x FROM jsonb_array_elements(('$OUT'::jsonb)->'anteriores') e) s")" \
  "encerrado/anterior_no_omie/colacor:N9951,oben:N9551"
visto "$RC" >/dev/null
eq "M2 com as duas vistas, o envelope novo abre" "$(desfecho cmd-b12-m2)" "criado/null"

echo
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
