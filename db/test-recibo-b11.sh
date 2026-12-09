#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261210120000_recibo_b11_pendente_mostrado.sql (B11 do 2.2: a conta que a tela mostrou como
# ║  "pendente" não escapa pela janela de 24h do B10)
# ║  (setup da prova do B10: B1a→B6 REAIS, o B8, o B9 e o B10 REAIS por cima (= prod, recibos #1851/#1853/#1855) e o
# ║   B11 sabotável. Um TITULAR por cenário, porque o B9_ANTERIOR olha os pedidos anteriores do vendedor+titular.)
# ║      bash db/test-recibo-b11.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-recibo-b11.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-recibo-b11.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   B  migration: base = prod (md5 lido na prod), aplica, idempotente, pré-voo e postcondição com dente.
# ║   R  ANTES do B11 (B10 no ar): pendente → confirmada → refazer depois de 24h → 2º PV calado.
# ║   P  o achado: a marca positiva da tela ("mostrei pendente") para o envelope novo SEM janela, até a ciência.
# ║   J  a janela do não visto (fallback do visto que falhou): 7 dias.
# ║   M  multi-conta: uma conta vista e outra não, rascunho encerrado, só pelo ramo do não visto (P3-2).
# ╚══════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-6560}"
SLUG="recibo-b11"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261210120000_recibo_b11_pendente_mostrado.sql"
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
for f in "$MIG_REAL" "$MIG_B10" "$MIG_B9" "$MIG_B8" "$MIG_B6" "$MIG_B5" "$MIG_B4B" "$MIG_B4A" "$MIG_OSX" "$MIG_B1D" "$MIG_B1C" "$MIG_B1B" "$MIG_B1A" "$MIG_ATP31" "$MIG_A" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="pendente_ignorado:P1,P6 pendente_reescreve:P3 pendente_outro_vendedor:P4 pendente_sem_efeito:P5 pendente_recusa_aberta:P5c pendente_os:P5b janela_curta:J1,M1 janela_sem_fim:J3 nao_visto_cego:J1,M1 prevoo_sem_md5:B3 pos_sem_marca:B4,B4b pos_sem_pendente:B5 pos_sem_dono:B6"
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
MIG5="$MIG_B5"
SAB="${SABOTAGEM:-}"
case "$SAB" in
  "") ;;
  pendente_ignorado)       # a marca da tela não grava nada (volta o P2-1: fora da janela, 2º PV calado)
    trocar "$MIG" "    VALUES (p_recibo_id, v_vend, v_tit, clock_timestamp())
  ON CONFLICT (recibo_id) DO UPDATE" "    VALUES (p_recibo_id, v_vend, v_tit, NULL)
  ON CONFLICT (recibo_id) DO UPDATE" ;;
  pendente_reescreve)      # a 2ª marca reescreve a hora da 1ª (a auditoria perde quando a tela mostrou)
    trocar "$MIG" "    VALUES (p_recibo_id, v_vend, v_tit, clock_timestamp())
  ON CONFLICT (recibo_id) DO UPDATE
    SET pendente_em = COALESCE(public.pedido_recibo_ciencia.pendente_em, EXCLUDED.pendente_em);" "    VALUES (p_recibo_id, v_vend, v_tit, clock_timestamp())
  ON CONFLICT (recibo_id) DO UPDATE
    SET pendente_em = EXCLUDED.pendente_em;" ;;
  pendente_recusa_aberta)  # a marca recusa a tentativa ainda aberta (o P2-2: a edge segue e a marca nunca volta)
    trocar "$MIG" "                    AND o.estado <> 'sem_efeito') THEN" "                    AND o.estado NOT IN ('sem_efeito', 'aberta')) THEN" ;;
  pendente_outro_vendedor) # a marca de outro vendedor (gestor) é aceita
    trocar "$MIG" "  IF v_dono IS DISTINCT FROM v_vend THEN" "  IF false THEN" ;;
  pendente_sem_efeito)     # a tentativa provada sem documento (sem_efeito) também é marcada → aviso espúrio
    trocar "$MIG" "
                    AND o.estado <> 'sem_efeito') THEN" ") THEN" ;;
  pendente_os)             # a OS também é marcada (B8/B9/B10/B11 são só PV)
    trocar "$MIG" "                  WHERE o.id = p_recibo_id AND o.account IN ('oben', 'colacor')
                    AND o.estado" "                  WHERE o.id = p_recibo_id
                    AND o.estado" ;;
  janela_curta)            # a janela do não visto encolhe a ~1h (o "sexta → segunda" volta, e o 25h também)
    trocar "$MIG" "r.encerrado_em >= clock_timestamp() - interval '7 days'));" "r.encerrado_em >= clock_timestamp() - interval '7 days' + interval '6 days 23 hours'));" ;;
  janela_sem_fim)          # sem janela: o bundle que não grava visto para em todo pedido seguinte, para sempre
    trocar "$MIG" "r.encerrado_em >= clock_timestamp() - interval '7 days'));" "r.encerrado_em >= clock_timestamp() - interval '7 days' - interval '100 years'));" ;;
  nao_visto_cego)          # o ramo do não visto some (só a marca positiva e o rascunho aberto param); o texto da
                           # janela fica, senão quem pega é a postcondição (B1) e não o cenário
    trocar "$MIG" "            OR (c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '7 days'));" "            OR (false AND c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '7 days'));" ;;
  prevoo_sem_md5)          # pré-voo cego ao corpo divergente da prod
    trocar "$MIG" "  IF v_src IS NULL OR (md5(v_src) <> '41c389b87d1011002d4b267e7209c208' AND position('B11_JANELA' in v_src) = 0) THEN" "  IF v_src IS NULL THEN" ;;
  pos_sem_marca)           # postcondição não confere as marcas/janela do abrir
    trocar "$MIG" "    RAISE EXCEPTION 'B11 POS FALHOU MARCA:" "    RAISE NOTICE 'B11 POS FALHOU MARCA:" ;;
  pos_sem_pendente)        # postcondição não confere a função da marca
    trocar "$MIG" "    RAISE EXCEPTION 'B11 POS FALHOU PENDENTE:" "    RAISE NOTICE 'B11 POS FALHOU PENDENTE:" ;;
  pos_sem_dono)            # postcondição não confere o dono das funções contra a RLS da tabela
    trocar "$MIG" "    RAISE EXCEPTION 'B11 POS FALHOU DONO:" "    RAISE NOTICE 'B11 POS FALHOU DONO:" ;;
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
# ZONA B — base = prod e a migration do B11
# ══════════════════════════════════════════════════════════════════
md5_de() { val "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('$1')"; }
eq "B0 base = prod de 2026-12-09 (md5 lido por psql-ro): abrir (B10), recibo_visto (B10), ciente_do_anterior (B9)" \
  "$(md5_de 'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)')/$(md5_de 'public.recibo_visto(uuid)')/$(md5_de 'public.ciente_do_anterior(uuid,text)')" \
  "41c389b87d1011002d4b267e7209c208/74878b62a718145a7c93fd34a921679f/c8da7507ba4725186e56ae6349ad1626"

visto() { val "$SV SELECT public.recibo_visto('$1')"; }
completo() { # $1 nº → "recibo rascunho": oben confirmada, rascunho ENCERRADO (a edge confirmou fora da vista)
  local rec r dsp l
  read -r rec _ r _ <<<"$(aberto "$1")"
  dsp="$(despachar "$rec")"; l="$(leitura "$rec")"
  confv "$rec" "$dsp" "$(( 9000 + $1 ))" "$l" 30.01 "'$ERP_AB'::jsonb" >/dev/null
  echo "$rec $r"
}
envelhecer() { # $1 rascunho $2 intervalo: o rascunho encerrou há $2
  P -q -c "SET session_replication_role = replica; UPDATE public.pedido_rascunho SET encerrado_em = clock_timestamp() - interval '$2' WHERE id='$1'" >/dev/null
}

echo "── R: ANTES do B11 (B10 no ar) ──"
titular 1
read -r REC _ R _ <<<"$(aberto 501)"
DSP="$(despachar "$REC")"                               # a tela leu `despachada` e mostrou "pendente ERP"
L="$(leitura "$REC")"; confv "$REC" "$DSP" 9501 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null   # a edge confirmou depois
envelhecer "$R" '25 hours'                              # sexta → segunda
eq "R1 sem o B11: pendente → confirmada → refazer depois de 24h → o envelope novo abre (o 2º PV calado do P2-1)" \
  "$(estado_ras "$R")/$(desfecho cmd-b11-r1)" "encerrado/criado/null"

echo "── B: migration do B11 ──"
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "B1 migration aplica sobre o B10 real (pré-voo + postcondição verdes)"
else bad "B1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -8
  P -q -1 -f "$MIG_REAL" >/dev/null 2>&1 || { echo "INFRA: B11 real também não aplicou"; exit 1; }
fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "B2 re-aplicar é idempotente (o pré-voo aceita a marca do B11)"
else bad "B2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -8; fi
negativo "B3 pré-voo recusa abrir divergente do lido na prod" \
  "CREATE OR REPLACE FUNCTION public.abrir_ou_retomar_rascunho(p_titular uuid, p_novo boolean DEFAULT false, p_rascunho_id uuid DEFAULT NULL, p_chave_comando text DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS \$\$ SELECT '{}'::jsonb \$\$;" \
  "B11 PRE-VOO: public.abrir_ou_retomar_rascunho ausente ou diverge"
variante "$TMP/v-marca.sql" "    --     B11_JANELA: por 7 dias" "    --     B11_JANEL4: por 7 dias"
negativo "B4 postcondição recusa abrir sem a marca do B11" "" "B11 POS FALHOU MARCA" "$TMP/v-marca.sql"
variante "$TMP/v-24h.sql" "r.encerrado_em >= clock_timestamp() - interval '7 days'));" "r.encerrado_em >= clock_timestamp() - interval '24 hours'));"
negativo "B4b postcondição recusa abrir com a janela antiga de 24h" "" "B11 POS FALHOU MARCA" "$TMP/v-24h.sql"
variante "$TMP/v-pe.sql" "GRANT EXECUTE ON FUNCTION public.recibo_pendente_mostrado(uuid) TO authenticated, service_role;" "GRANT EXECUTE ON FUNCTION public.recibo_pendente_mostrado(uuid) TO authenticated, service_role, anon;"
negativo "B5 postcondição recusa a marca executável pelo anon" "" "B11 POS FALHOU PENDENTE" "$TMP/v-pe.sql"
negativo "B6 postcondição recusa o dono da função sem passagem pela RLS da ciência (CREATE OR REPLACE preserva o dono)" \
  "CREATE ROLE dono_b11 NOLOGIN; ALTER FUNCTION public.recibo_pendente_mostrado(uuid) OWNER TO dono_b11;" "B11 POS FALHOU DONO"
eq "B7 ACL da marca: authenticated e service_role executam; anon, PUBLIC e sandbox_exec não" \
  "$(val "SELECT has_function_privilege('authenticated','public.recibo_pendente_mostrado(uuid)','EXECUTE') || '/' || has_function_privilege('service_role','public.recibo_pendente_mostrado(uuid)','EXECUTE') || '/' || has_function_privilege('anon','public.recibo_pendente_mostrado(uuid)','EXECUTE') || '/' || has_function_privilege('sandbox_exec','public.recibo_pendente_mostrado(uuid)','EXECUTE') || '/' || (SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a WHERE p.oid = 'public.recibo_pendente_mostrado(uuid)'::regprocedure AND a.grantee = 0)")" \
  "true/true/false/false/0"

# ══════════════════════════════════════════════════════════════════
# ZONA P — o achado: a tela mostrou "pendente"
# ══════════════════════════════════════════════════════════════════
marca() { val "$SV SELECT public.recibo_pendente_mostrado('$1')"; }
echo "── P: a marca positiva da tela ──"
titular 11
read -r REC _ R _ <<<"$(aberto 511)"
DSP="$(despachar "$REC")"
M1="$(marca "$REC")"                                    # a tela mostrou "pendente ERP"
L="$(leitura "$REC")"; confv "$REC" "$DSP" 9511 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null   # a edge confirmou depois
envelhecer "$R" '8 days'                                # bem além de qualquer janela
OUT="$(abrir_ck cmd-b11-p1)"
eq "P1 pendente → confirmada → refazer 8 dias depois: o envelope novo PARA com o PV (marca sem janela)" \
  "$M1/$(estado_ras "$R")/$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$(anteriores "$OUT")/$(val "SELECT count(*) FROM public.pedido_rascunho WHERE chave_comando='cmd-b11-p1'")" \
  "t/encerrado/indeterminado/anterior_no_omie/oben:confirmada:N9511:false/0"
eq "P2 a ciência deste envelope (2º clique) e ele segue; o seguinte não para mais" \
  "$(ciente cmd-b11-p1)|$(desfecho cmd-b11-p1)|$(desfecho cmd-b11-p2)" "1|criado/null|criado/null"
titular 12
read -r REC _ R _ <<<"$(aberto 512)"
DSP="$(despachar "$REC")"
marca "$REC" >/dev/null
T1="$(val "SELECT pendente_em FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")"
eq "P3 a marca é idempotente e auditável: a 2ª devolve t e não reescreve a hora" \
  "$(marca "$REC")|$([ "$(val "SELECT pendente_em FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" = "$T1" ] && echo mesma || echo outra)|$(val "SELECT vendedor_id FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" \
  "t|mesma|$V"
titular 13
read -r REC _ R _ <<<"$(aberto 513)"
DSP="$(despachar "$REC")"
eq "P4 a marca de OUTRO vendedor é recusada (PENDENTE_ACESSO) e nada é gravado" \
  "$(val "SET test.uid='$V2'; SET test.role='authenticated'; SET ROLE authenticated; SELECT public.recibo_pendente_mostrado('$REC')")|$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" \
  "ERRO:42501:PENDENTE_ACESSO|0"
eq "P4b o anon não marca; recibo ausente → P0002; sem recibo → 22023; quem não escreve pedido → 42501" \
  "$(val "SET test.role='anon'; SET ROLE anon; SELECT public.recibo_pendente_mostrado('$REC')")|$(marca 00000000-0000-0000-0000-00000000dead)|$(val "$SV SELECT public.recibo_pendente_mostrado(NULL)")|$(val "SET test.uid='00000000-0000-0000-0000-0000000000ff'; SET test.role='authenticated'; SET ROLE authenticated; SELECT public.recibo_pendente_mostrado('$REC')")" \
  "ERRO:42501:|ERRO:P0002:PENDENTE_AUSENTE|ERRO:22023:PENDENTE_ARGS|ERRO:42501:PENDENTE_ACESSO"
titular 14
read -r REC _ R _ <<<"$(aberto 514)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_conta SET estado='sem_efeito' WHERE id='$REC'" >/dev/null
eq "P5 a tentativa provada SEM documento (sem_efeito) não é marcada: false, nada gravado" \
  "$(marca "$REC")|$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" "f|0"
P -q -c "INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','colacor_sc',7514)" >/dev/null
RO="$(rascunho 515)"
REC="$(campo "$(val "$SV SELECT public.preparar_envio('$RO','afiacao',ARRAY['afiacao'],'[{\"codigo\":501,\"quantidade\":2,\"unitario\":10.121}]'::jsonb,NULL)")" recibo_id)"
despachar "$REC" >/dev/null
eq "P5b a OS despachada não é marcada (só PV): false, nada gravado" \
  "$(val "SELECT account || '/' || estado FROM public.pedido_recibo_conta WHERE id='$REC'")|$(marca "$REC")|$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" \
  "afiacao/despachada|f|0"
titular 18
read -r REC _ R _ <<<"$(aberto 518)"
M5="$(marca "$REC")"                                    # a tela marcou com a tentativa ainda ABERTA (P2-2 da revisão)
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"; confv "$REC" "$DSP" 9518 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null
envelhecer "$R" '8 days'
eq "P5c a marca com a tentativa ainda ABERTA vale: a edge seguiu, confirmou, e o envelope novo 8 dias depois para" \
  "$M5|$(desfecho cmd-b11-p5c)" "t|indeterminado/anterior_no_omie"
titular 16
read -r REC _ R _ <<<"$(aberto 516)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"; confv "$REC" "$DSP" 9516 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null
eq "P6 a marca que chega DEPOIS da confirmação (a tela leu pendente, a RPC chegou depois) também vale e para 8 dias depois" \
  "$(marca "$REC")|$(envelhecer "$R" '8 days')$(desfecho cmd-b11-p6)" "t|indeterminado/anterior_no_omie"
titular 17
read -r REC _ R _ <<<"$(aberto 517)"
DSP="$(despachar "$REC")"; marca "$REC" >/dev/null
eq "P7 a tentativa marcada ainda despachada: o envelope novo cai no B8_PENDENTE (inalterado)" \
  "$(desfecho cmd-b11-p7)" "indeterminado/pendente_anterior"
eq "P8 outro vendedor, mesmo titular → criado (a marca é do vendedor do pedido)" \
  "$(campo "$(val "SET test.uid='$V2'; SET test.role='authenticated'; SET ROLE authenticated; SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-b11-p8')")" decisao)" "criado"

# ══════════════════════════════════════════════════════════════════
# ZONA J — a janela do não visto (fallback): 7 dias
# ══════════════════════════════════════════════════════════════════
echo "── J: a janela do não visto ──"
titular 21
read -r REC R <<<"$(completo 521)"; envelhecer "$R" '25 hours'
eq "J1 sem marca e sem visto, encerrado há 25h: para (no B10 escapava)" "$(desfecho cmd-b11-j1)" "indeterminado/anterior_no_omie"
titular 22
read -r REC R <<<"$(completo 522)"; envelhecer "$R" '6 days 23 hours'
eq "J2 ... há 6 dias e 23h ainda para" "$(desfecho cmd-b11-j2)" "indeterminado/anterior_no_omie"
titular 23
read -r REC R <<<"$(completo 523)"; envelhecer "$R" '7 days 1 hour'
eq "J3 ... há mais de 7 dias não para (o bundle que não grava visto não prende o cliente para sempre)" "$(desfecho cmd-b11-j3)" "criado/null"
titular 24
read -r REC R <<<"$(completo 524)"; envelhecer "$R" '25 hours'
eq "J4 o visto libera (P7b do B8 preservado)" "$(visto "$REC")|$(desfecho cmd-b11-j4)" "t|criado/null"

# ══════════════════════════════════════════════════════════════════
# ZONA M — P3-2: multi-conta, uma vista e outra não, rascunho encerrado
# ══════════════════════════════════════════════════════════════════
echo "── M: multi-conta (P3-2) ──"
titular 31
R="$(rascunho 531)"
RO="$(preparar "$R" oben "ARRAY['oben','colacor']" 531)"
RC="$(preparar "$R" colacor "ARRAY['oben','colacor']" 931)"
DO="$(despachar "$RO")"; LO="$(leitura "$RO")"; confv "$RO" "$DO" 9531 "$LO" 30.01 "'$ERP_AB'::jsonb" >/dev/null
DC="$(despachar "$RC")"; LC="$(leitura "$RC")"; confv "$RC" "$DC" 9931 "$LC" 30.01 "'$ERP_AB'::jsonb" >/dev/null
visto "$RO" >/dev/null                      # a tela mostrou só a oben (a colacor não gravou o visto)
envelhecer "$R" '2 days'
OUT="$(abrir_ck cmd-b11-m1)"
eq "M1 oben vista + colacor não vista (sem marca), encerrado há 2 dias: para pelo ramo do não visto, e o aviso cita as duas" \
  "$(estado_ras "$R")/$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id IN ('$RO','$RC') AND pendente_em IS NOT NULL")/$(campo "$OUT" motivo)/$(val "SELECT string_agg(x, ',' ORDER BY x) FROM (SELECT (e->>'account') || ':' || (e->>'erp_numero') AS x FROM jsonb_array_elements(('$OUT'::jsonb)->'anteriores') e) s")" \
  "encerrado/0/anterior_no_omie/colacor:N9931,oben:N9531"
visto "$RC" >/dev/null
eq "M2 com as duas vistas, o envelope novo abre" "$(desfecho cmd-b11-m2)" "criado/null"

echo
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
