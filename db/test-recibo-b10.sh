#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261209180000_recibo_b10_visto_sem_segundo_pv.sql (B10 do 2.2: o pedido confirmado e NÃO visto
# ║  não duplica o PV, + os P3 da revisão do B8/B9)
# ║  (setup da prova do B9: B1a→B1d→B4a→B4b→B5→B6 REAIS, o B8 e o B9 REAIS por cima (= prod, recibos #1851/#1853) e o
# ║   B10 sabotável. Um TITULAR por cenário, porque o B9_ANTERIOR olha os pedidos anteriores do vendedor+titular.)
# ║      bash db/test-recibo-b10.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-recibo-b10.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-recibo-b10.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   B  migration: base = prod (md5 das 5 funções lidas na prod), aplica, idempotente, pré-voo e postcondição com dente.
# ║   R  ANTES do B10: a corrida claim × UPDATE de items passa e o CONFIRMAR_RECIBO_PEDIDO_ALTERADO NÃO a pega.
# ║   V  o achado: o pedido confirmado que o vendedor não viu para o envelope novo uma vez (o A9 do B9, agora com
# ║      aviso); o visto do front o libera; janela de 24h.
# ║   A  P3: o aviso cita todas as tentativas PV no Omie dos pedidos candidatos.
# ║   T  P3: a recusa definitiva devolve a reserva à janela comum.
# ║   C  P3: o claim recente barra a troca de items pelo app.
# ║   Z  P3: B5_VALOR_ZERO na OS — fica despachada, não prende o vendedor, e a leitura real confirma.
# ╚══════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-6520}"
SLUG="recibo-b10"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261209180000_recibo_b10_visto_sem_segundo_pv.sql"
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
for f in "$MIG_REAL" "$MIG_B9" "$MIG_B8" "$MIG_B6" "$MIG_B5" "$MIG_B4B" "$MIG_B4A" "$MIG_OSX" "$MIG_B1D" "$MIG_B1C" "$MIG_B1B" "$MIG_B1A" "$MIG_ATP31" "$MIG_A" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="nao_visto_cego:V1,V7,A3 visto_ignorado:V3 sem_janela:V6 visto_outro_vendedor:V5 visto_despachada:V5c visto_reescreve:V4 aviso_parcial:A1 aviso_sobrescreve_ciente:A2 ttl_cego:T1 ttl_sem_voo:T2 ttl_alonga:T4 ttl_ignora_transporte:T6 claim_cego:C1 claim_sem_janela:C2 claim_prende_nova:C3 prevoo_sem_md5:B3 pos_sem_marca:B4 pos_sem_visto:B5 pos_sem_concluir:B6 pos_sem_gatilho:B7 pos_sem_dono:B8"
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
  nao_visto_cego)          # o pedido encerrado e não visto deixa de parar (volta o residual do B9: 2º PV calado)
    trocar "$MIG" "            OR (c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '24 hours'));" ");" ;;
  visto_ignorado)          # o visto do front não tira o pedido do aviso (todo pedido seguinte para)
    trocar "$MIG" "            OR (c.visto_em IS NULL AND r.encerrado_em" "            OR (true AND r.encerrado_em" ;;
  sem_janela)              # sem a janela: o bundle que não grava visto para em todo pedido seguinte, para sempre
    trocar "$MIG" "            OR (c.visto_em IS NULL AND r.encerrado_em >= clock_timestamp() - interval '24 hours'));" "            OR (c.visto_em IS NULL));" ;;
  visto_outro_vendedor)    # o visto de outro vendedor (gestor) libera o aviso deste
    trocar "$MIG" "  IF v_dono IS DISTINCT FROM v_vend THEN" "  IF false THEN" ;;
  visto_despachada)        # o visto de uma tentativa ainda despachada vale para o desfecho que veio depois
    trocar "$MIG" "                  WHERE o.id = p_recibo_id AND o.estado IN ('confirmada', 'divergente')) THEN" "                  WHERE o.id = p_recibo_id) THEN" ;;
  visto_reescreve)         # o 2º visto reescreve a hora do 1º (a auditoria perde quando ele viu)
    trocar "$MIG" "    SET visto_em = COALESCE(public.pedido_recibo_ciencia.visto_em, EXCLUDED.visto_em)," "    SET visto_em = EXCLUDED.visto_em," ;;
  aviso_parcial)           # o aviso cita só as tentativas que casaram o filtro (o P3: oben vista some do aviso)
    trocar "$MIG" "         WHERE r.id IN (SELECT (e #>> '{}')::uuid FROM jsonb_array_elements(v_cands) e)
           AND o.account IN ('oben', 'colacor')" "         WHERE o.id = ANY (v_ant_ids)
           AND o.account IN ('oben', 'colacor')" ;;
  aviso_sobrescreve_ciente) # o aviso reescreve a ciência dada por outro envelope (viola ciente_chave = avisado_chave)
    trocar "$MIG" "
         WHERE public.pedido_recibo_ciencia.ciente_em IS NULL;" ";" ;;
  ttl_cego)                # a recusa definitiva deixa a reserva presa por 240 min
    trocar "$MIG" "  IF v_n = 1 AND p_desfecho = 'recusado' AND v_acc = 'oben'" "  IF false AND v_n = 1 AND p_desfecho = 'recusado' AND v_acc = 'oben'" ;;
  ttl_sem_voo)             # encurta a reserva com outro despacho do pedido ainda em voo
    trocar "$MIG" "                        AND (d.concluido_em IS NULL OR d.desfecho IN ('criado', 'duplicidade')" "                        AND (d.desfecho IN ('criado', 'duplicidade')" ;;
  ttl_ignora_transporte)   # encurta com um despacho anterior ambíguo (erro_transporte) numa tentativa viva
    trocar "$MIG" "
                             OR (d.desfecho = 'erro_transporte' AND o.estado <> 'sem_efeito'))) THEN" ")) THEN" ;;
  ttl_alonga)              # a reserva que já vencia antes passa a durar 30 min
    trocar "$MIG" "
       AND r.expira_em > clock_timestamp() + interval '30 minutes';" ";" ;;
  claim_cego)              # o claim recente não barra a troca de items (volta a corrida)
    trocar "$MIG" "  IF OLD.envio_omie_reivindicado_em IS NOT NULL AND OLD.envio_omie_reivindicado_em > clock_timestamp() - interval '10 minutes' THEN" "  IF false THEN" ;;
  claim_sem_janela)        # um claim antigo (voo que acabou sem despacho) prende os items para sempre
    trocar "$MIG" "  IF OLD.envio_omie_reivindicado_em IS NOT NULL AND OLD.envio_omie_reivindicado_em > clock_timestamp() - interval '10 minutes' THEN" "  IF OLD.envio_omie_reivindicado_em IS NOT NULL THEN" ;;
  claim_prende_nova)       # a tentativa preparada DEPOIS do claim também fica presa
    trocar "$MIG" "     WHERE o.sales_order_id = OLD.id AND o.estado = 'aberta' AND o.criado_em <= OLD.envio_omie_reivindicado_em" "     WHERE o.sales_order_id = OLD.id AND o.estado = 'aberta'" ;;
  prevoo_sem_md5)          # pré-voo cego ao corpo divergente da prod
    trocar "$MIG" "  IF v_src IS NULL OR (md5(v_src) <> '730977ab3002e11c5a2f7713306042a8' AND position('B10_NAO_VISTO' in v_src) = 0) THEN" "  IF v_src IS NULL THEN" ;;
  pos_sem_marca)           # postcondição não confere as marcas do abrir
    trocar "$MIG" "    RAISE EXCEPTION 'B10 POS FALHOU MARCA:" "    RAISE NOTICE 'B10 POS FALHOU MARCA:" ;;
  pos_sem_visto)           # postcondição não confere a função do visto
    trocar "$MIG" "    RAISE EXCEPTION 'B10 POS FALHOU VISTO:" "    RAISE NOTICE 'B10 POS FALHOU VISTO:" ;;
  pos_sem_concluir)        # postcondição não confere o concluir_despacho
    trocar "$MIG" "    RAISE EXCEPTION 'B10 POS FALHOU CONCLUIR:" "    RAISE NOTICE 'B10 POS FALHOU CONCLUIR:" ;;
  pos_sem_gatilho)         # postcondição não confere o gatilho
    trocar "$MIG" "    RAISE EXCEPTION 'B10 POS FALHOU GATILHO:" "    RAISE NOTICE 'B10 POS FALHOU GATILHO:" ;;
  pos_sem_dono)            # postcondição não confere o dono das funções contra a RLS da tabela
    trocar "$MIG" "    RAISE EXCEPTION 'B10 POS FALHOU DONO:" "    RAISE NOTICE 'B10 POS FALHOU DONO:" ;;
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
# ZONA B — base = prod e a migration do B10
# ══════════════════════════════════════════════════════════════════
md5_de() { val "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('$1')"; }
eq "B0 base = prod de 2026-12-09 (md5 lido por psql-ro): abrir (B9), concluir_despacho (PR-A), gatilho (B8), registrar_despacho (B1b), confirmar_recibo (B5)" \
  "$(md5_de 'public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)')/$(md5_de 'public.concluir_despacho(uuid,text)')/$(md5_de 'private.sales_orders_itens_respeitam_recibo()')/$(md5_de 'public.registrar_despacho(uuid)')/$(md5_de 'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)')" \
  "730977ab3002e11c5a2f7713306042a8/4fcd6f42f6b7454e66f96b4c15b7381c/fe402c07e3f24dcebad7e53466104272/c204bc2efe683ecb6fb33eb080c51fb4/aeb3c0d74f6f7387ad4aa1c72a622c95"

echo "── R: ANTES do B10 — a corrida claim × items e o residual do B9 ──"
titular 1
read -r REC SO R _ <<<"$(aberto 401)"
P -q -c "UPDATE public.sales_orders SET envio_omie_reivindicado_em = now() WHERE id='$SO'" >/dev/null   # o claim da edge
UPD="$(val "$SV UPDATE public.sales_orders SET items='[{\"codigo\":999,\"quantidade\":7}]' WHERE id='$SO' RETURNING 1")"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
OUT="$(confv "$REC" "$DSP" 9401 "$L" 30.01 "'$ERP_AB'::jsonb")"
eq "R0 sem o B10: o app troca os items entre o claim e o despacho, e o CONFIRMAR_RECIBO_PEDIDO_ALTERADO NÃO pega (a leitura é depois): confirmada com o carrinho errado" \
  "$UPD/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")/$(val "SELECT items->0->>'codigo' FROM public.sales_orders WHERE id='$SO'")" "1/confirmada/999"
titular 2
read -r REC _ R _ <<<"$(aberto 402)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"; confv "$REC" "$DSP" 9402 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null
eq "R1 sem o B10: o pedido confirmado que a tela mostrou como pendente não para o envelope novo (o residual, A9 do B9)" \
  "$(estado_ras "$R")/$(desfecho cmd-b10-r1)" "encerrado/criado/null"

echo "── B: migration do B10 ──"
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "B1 migration aplica sobre o B9 real (pré-voo + postcondição verdes)"
else bad "B1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -8
  P -q -1 -f "$MIG_REAL" >/dev/null 2>&1 || { echo "INFRA: B10 real também não aplicou"; exit 1; }
fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "B2 re-aplicar é idempotente (o pré-voo aceita as marcas do B10)"
else bad "B2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -8; fi
negativo "B3 pré-voo recusa abrir divergente do lido na prod" \
  "CREATE OR REPLACE FUNCTION public.abrir_ou_retomar_rascunho(p_titular uuid, p_novo boolean DEFAULT false, p_rascunho_id uuid DEFAULT NULL, p_chave_comando text DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS \$\$ SELECT '{}'::jsonb \$\$;" \
  "B10 PRE-VOO: public.abrir_ou_retomar_rascunho ausente ou diverge"
negativo "B3b pré-voo recusa concluir_despacho divergente do lido na prod" \
  "CREATE OR REPLACE FUNCTION public.concluir_despacho(p_despacho_id uuid, p_desfecho text) RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS \$\$ SELECT true \$\$;" \
  "B10 PRE-VOO: public.concluir_despacho ausente ou diverge"
variante "$TMP/v-marca.sql" "    --   · B10_NAO_VISTO: do pedido" "    --   · B10_NAO_VIST0: do pedido"
negativo "B4 postcondição recusa abrir sem a marca do B10" "" "B10 POS FALHOU MARCA" "$TMP/v-marca.sql"
variante "$TMP/v-vi.sql" "GRANT EXECUTE ON FUNCTION public.recibo_visto(uuid) TO authenticated, service_role;" "GRANT EXECUTE ON FUNCTION public.recibo_visto(uuid) TO authenticated, service_role, anon;"
negativo "B5 postcondição recusa o visto executável pelo anon" "" "B10 POS FALHOU VISTO" "$TMP/v-vi.sql"
variante "$TMP/v-co.sql" "GRANT EXECUTE ON FUNCTION public.concluir_despacho(uuid,text) TO service_role;" "GRANT EXECUTE ON FUNCTION public.concluir_despacho(uuid,text) TO service_role, authenticated;"
negativo "B6 postcondição recusa o concluir_despacho executável pelo app" "" "B10 POS FALHOU CONCLUIR" "$TMP/v-co.sql"
negativo "B7 postcondição recusa o gatilho de items desligado" \
  "ALTER TABLE public.sales_orders DISABLE TRIGGER sales_orders_itens_respeitam_recibo;" "B10 POS FALHOU GATILHO"
negativo "B8 postcondição recusa o dono da função sem passagem pela RLS da ciência (CREATE OR REPLACE preserva o dono)" \
  "CREATE ROLE dono_b10 NOLOGIN; ALTER FUNCTION public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text) OWNER TO dono_b10;" "B10 POS FALHOU DONO"

# ══════════════════════════════════════════════════════════════════
# ZONA V — o achado: confirmado e não visto
# ══════════════════════════════════════════════════════════════════
visto() { val "$SV SELECT public.recibo_visto('$1')"; }
completo() { # $1 nº → "recibo rascunho": oben confirmada, rascunho ENCERRADO (a edge confirmou fora da vista)
  local rec r dsp l
  read -r rec _ r _ <<<"$(aberto "$1")"
  dsp="$(despachar "$rec")"; l="$(leitura "$rec")"
  confv "$rec" "$dsp" "$(( 9000 + $1 ))" "$l" 30.01 "'$ERP_AB'::jsonb" >/dev/null
  echo "$rec $r"
}
echo "── V: o pedido confirmado e não visto ──"
titular 41
read -r REC R <<<"$(completo 411)"
OUT="$(abrir_ck cmd-b10-v1)"
eq "V1 a tela mostrou pendente, a edge confirmou depois (rascunho encerrado, sem visto): o envelope novo para com o PV (A9 do B9, agora com aviso)" \
  "$(estado_ras "$R")/$(campo "$OUT" decisao)/$(campo "$OUT" motivo)/$(anteriores "$OUT")/$(faltando "$OUT")/$(val "SELECT count(*) FROM public.pedido_rascunho WHERE chave_comando='cmd-b10-v1'")" \
  "encerrado/indeterminado/anterior_no_omie/oben:confirmada:N9411:false/-/0"
eq "V2 a ciência deste envelope (2º clique do B9) e ele segue; o seguinte não para mais" \
  "$(ciente cmd-b10-v1)|$(desfecho cmd-b10-v1)|$(desfecho cmd-b10-v2)" "1|criado/null|criado/null"
titular 42
read -r REC R <<<"$(completo 412)"
eq "V3 o front MOSTROU a conta no Omie (visto): o envelope novo abre direto (P7b do B8 preservado)" \
  "$(visto "$REC")|$(desfecho cmd-b10-v3)" "t|criado/null"
V1T="$(val "SELECT visto_em FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")"
eq "V4 o visto é idempotente e auditável: o 2º não reescreve a hora; quem viu = o vendedor" \
  "$(visto "$REC")|$([ "$(val "SELECT visto_em FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" = "$V1T" ] && echo mesma || echo outra)|$(val "SELECT visto_por FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC'")" \
  "t|mesma|$V"
titular 43
read -r REC R <<<"$(completo 413)"
eq "V5 o visto de OUTRO vendedor é recusado (VISTO_ACESSO) e o aviso continua" \
  "$(val "SET test.uid='$V2'; SET test.role='authenticated'; SET ROLE authenticated; SELECT public.recibo_visto('$REC')")|$(desfecho cmd-b10-v5)" \
  "ERRO:42501:VISTO_ACESSO|indeterminado/anterior_no_omie"
eq "V5b o anon não grava visto; recibo ausente → P0002; sem recibo → 22023" \
  "$(val "SET test.role='anon'; SET ROLE anon; SELECT public.recibo_visto('$REC')")|$(visto 00000000-0000-0000-0000-00000000dead)|$(val "$SV SELECT public.recibo_visto(NULL)")" \
  "ERRO:42501:|ERRO:P0002:VISTO_AUSENTE|ERRO:22023:VISTO_ARGS"
titular 44
read -r REC _ R _ <<<"$(aberto 414)"
DSP="$(despachar "$REC")"
VD="$(visto "$REC")"
L="$(leitura "$REC")"; confv "$REC" "$DSP" 9414 "$L" 30.01 "'$ERP_AB'::jsonb" >/dev/null
eq "V5c o visto de uma tentativa ainda DESPACHADA não vale (false, nada gravado): confirmada depois, o envelope novo para" \
  "$VD|$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id='$REC' AND visto_em IS NOT NULL")|$(desfecho cmd-b10-v5c)" \
  "f|0|indeterminado/anterior_no_omie"
titular 45
read -r REC R <<<"$(completo 415)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_rascunho SET encerrado_em = clock_timestamp() - interval '25 hours' WHERE id='$R'" >/dev/null
eq "V6 janela: pedido encerrado há mais de 24h sem visto não para (o bundle antigo não prende o cliente para sempre)" \
  "$(desfecho cmd-b10-v6)" "criado/null"
titular 46
read -r REC R <<<"$(completo 416)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_rascunho SET encerrado_em = clock_timestamp() - interval '23 hours' WHERE id='$R'" >/dev/null
eq "V6b ... há 23h ainda para" "$(desfecho cmd-b10-v6b)" "indeterminado/anterior_no_omie"
titular 47
read -r REC _ R _ <<<"$(aberto 417)"
DSP="$(despachar "$REC")"; L="$(leitura "$REC")"
confv "$REC" "$DSP" 9417 "$L" 99.99 "'[{\"codigo\":555,\"quantidade\":1,\"unitario\":99.99}]'::jsonb" >/dev/null
eq "V7 anterior DIVERGENTE não visto também para" \
  "$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")/$(desfecho cmd-b10-v7)" "divergente/indeterminado/anterior_no_omie"
eq "V8 outro vendedor, mesmo titular → criado (o aviso é do vendedor do pedido anterior)" \
  "$(campo "$(val "SET test.uid='$V2'; SET test.role='authenticated'; SET ROLE authenticated; SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-b10-v8')")" decisao)" "criado"

echo "── A: P3 — o aviso cita todas as tentativas PV no Omie ──"
titular 51
R="$(rascunho 421)"
RO="$(preparar "$R" oben "ARRAY['oben','colacor']" 421)"
RC="$(preparar "$R" colacor "ARRAY['oben','colacor']" 921)"
DO="$(despachar "$RO")"; LO="$(leitura "$RO")"; confv "$RO" "$DO" 9421 "$LO" 30.01 "'$ERP_AB'::jsonb" >/dev/null
visto "$RO" >/dev/null                      # a tela mostrou a oben no Omie
DC="$(despachar "$RC")"
desfecho cmd-b10-a0 >/dev/null              # colacor despachada → pendente_anterior (pendente_em gravado)
LC="$(leitura "$RC")"; confv "$RC" "$DC" 9921 "$LC" 30.01 "'$ERP_AB'::jsonb" >/dev/null
OUT="$(abrir_ck cmd-b10-a1)"
eq "A1 oben confirmada E VISTA + colacor que foi pendente e confirmou: o aviso cita as DUAS (antes só a colacor)" \
  "$(estado_ras "$R")/$(campo "$OUT" motivo)/$(val "SELECT string_agg(x, ',' ORDER BY x) FROM (SELECT (e->>'account') || ':' || (e->>'erp_numero') AS x FROM jsonb_array_elements(('$OUT'::jsonb)->'anteriores') e) s")" \
  "encerrado/anterior_no_omie/colacor:N9921,oben:N9421"
titular 52
read -r RO R <<<"$(metade 422)"            # oben confirmada, colacor aberta sem despacho (rascunho aberto)
eq "A2a pedido pela metade: aviso ao K1 e a ciência de K1" "$(desfecho cmd-b10-k1)|$(ciente cmd-b10-k1)" "indeterminado/anterior_no_omie|1"
RC="$(val "SELECT id FROM public.pedido_recibo_conta WHERE rascunho_id='$R' AND account='colacor'")"
DC="$(despachar "$RC")"
desfecho cmd-b10-k2 >/dev/null              # colacor pendente
LC="$(leitura "$RC")"; confv "$RC" "$DC" 9922 "$LC" 30.01 "'$ERP_AB'::jsonb" >/dev/null
OUT="$(abrir_ck cmd-b10-k2)"
eq "A2 o aviso ao K2 cita a oben já ciente por K1 SEM reescrever a ciência dela (ciente_chave = avisado_chave)" \
  "$(campo "$OUT" motivo)/$(val "SELECT jsonb_array_length(('$OUT'::jsonb)->'anteriores')")/$(ciencia "$RO")" \
  "anterior_no_omie/2/cmd-b10-k1|cmd-b10-k1|false"

titular 53
R="$(rascunho 423)"
RO="$(preparar "$R" oben "ARRAY['oben','colacor']" 423)"
RC="$(preparar "$R" colacor "ARRAY['oben','colacor']" 923)"
DO="$(despachar "$RO")"; LO="$(leitura "$RO")"; confv "$RO" "$DO" 9423 "$LO" 30.01 "'$ERP_AB'::jsonb" >/dev/null
DC="$(despachar "$RC")"; LC="$(leitura "$RC")"; confv "$RC" "$DC" 9923 "$LC" 30.01 "'$ERP_AB'::jsonb" >/dev/null
visto "$RO" >/dev/null                      # a tela mostrou só a oben; a colacor (sem pendente_em) não gravou visto
OUT="$(abrir_ck cmd-b10-a3)"
eq "A3 (P3-2 da revisão) multi-conta encerrado: oben vista + colacor não vista e sem pendente_em → para só pelo ramo do não visto, citando as duas" \
  "$(estado_ras "$R")/$(val "SELECT count(*) FROM public.pedido_recibo_ciencia WHERE recibo_id IN ('$RO','$RC') AND pendente_em IS NOT NULL")/$(campo "$OUT" motivo)/$(val "SELECT string_agg(x, ',' ORDER BY x) FROM (SELECT (e->>'account') || ':' || (e->>'erp_numero') AS x FROM jsonb_array_elements(('$OUT'::jsonb)->'anteriores') e) s")" \
  "encerrado/0/anterior_no_omie/colacor:N9923,oben:N9423"

echo "── T: P3 — a recusa definitiva devolve a reserva ──"
minutos() { val "SELECT round(extract(epoch FROM expira_em - clock_timestamp()) / 60) FROM public.estoque_reservas WHERE sales_order_id='$1' AND omie_codigo_produto=$2 AND status='ativa'"; }
concluir() { val "$SS SELECT public.concluir_despacho('$1','$2')"; }
titular 61
read -r REC SO R _ <<<"$(aberto 431)"
reserva "$SO" "$R" 101 2 '20 minutes'
DSP="$(despachar "$REC")"
EST="$(minutos "$SO" 101)"
eq "T1 o despacho estende a reserva a 240 min; a recusa definitiva a devolve a 30 min" \
  "$EST/$(concluir "$DSP" recusado)/$(minutos "$SO" 101)" "240/t/30"
titular 62
read -r REC SO R _ <<<"$(aberto 432)"
reserva "$SO" "$R" 101 2 '20 minutes'
D1="$(despachar "$REC")"; D2="$(despachar "$REC")"
eq "T2 com outro despacho do pedido ainda em voo, a recusa do 1º não encurta; a do último, sim" \
  "$(concluir "$D1" recusado)/$(minutos "$SO" 101)/$(concluir "$D2" recusado)/$(minutos "$SO" 101)" "t/240/t/30"
titular 63
read -r REC SO R _ <<<"$(aberto 433)"
reserva "$SO" "$R" 101 2 '20 minutes'
DSP="$(despachar "$REC")"
eq "T3 erro de transporte (o PV pode existir) não encurta" "$(concluir "$DSP" erro_transporte)/$(minutos "$SO" 101)" "t/240"
titular 64
read -r REC SO R _ <<<"$(aberto 434)"
reserva "$SO" "$R" 101 2 '20 minutes'
DSP="$(despachar "$REC")"
reserva "$SO" "$R" 103 1 '10 minutes'   # entrou depois do despacho e vence antes
eq "T4 só encurta: a reserva que já vencia antes de 30 min fica como estava" \
  "$(concluir "$DSP" recusado)/$(minutos "$SO" 101)/$(minutos "$SO" 103)" "t/30/10"
eq "T5 a recusa repetida (despacho já concluído) não mexe de novo" "$(concluir "$DSP" recusado)" "f"
titular 65
read -r REC SO R _ <<<"$(aberto 435)"
reserva "$SO" "$R" 101 2 '20 minutes'
D1="$(despachar "$REC")"; concluir "$D1" erro_transporte >/dev/null   # o PV pode ter nascido tarde
D2="$(despachar "$REC")"
eq "T6 despacho anterior ambíguo (erro_transporte) numa tentativa viva: a recusa do reenvio não encurta (revisão Fable, A2)" \
  "$(concluir "$D2" recusado)/$(minutos "$SO" 101)" "t/240"

echo "── C: P3 — o claim recente barra a troca de items ──"
titular 71
read -r REC SO R _ <<<"$(aberto 441)"
P -q -c "UPDATE public.sales_orders SET envio_omie_reivindicado_em = now() WHERE id='$SO'" >/dev/null
eq "C1 com o claim recente e a tentativa aberta sem despacho, o app não troca os items (a corrida do R0 fechada)" \
  "$(val "$SV UPDATE public.sales_orders SET items='[{\"codigo\":999,\"quantidade\":7}]' WHERE id='$SO' RETURNING 1")" "ERRO:23514:SALES_ORDER_ITENS_RECIBO"
eq "C1b a service_role (edges) e o reenvio idêntico seguem livres" \
  "$(val "$SS UPDATE public.sales_orders SET notes='x' WHERE id='$SO' RETURNING 1")|$(val "$SV UPDATE public.sales_orders SET items=items WHERE id='$SO' RETURNING 1")" "1|1"
titular 72
read -r REC SO R _ <<<"$(aberto 442)"
# a tentativa nasceu ANTES do claim (como no voo real), e o claim é de 11 min atrás: só a janela decide
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_conta SET criado_em = clock_timestamp() - interval '20 minutes' WHERE id='$REC';
         UPDATE public.sales_orders SET envio_omie_reivindicado_em = now() - interval '11 minutes' WHERE id='$SO'" >/dev/null
eq "C2 claim de mais de 10 min (o voo acabou sem despacho) não prende" \
  "$(val "$SV UPDATE public.sales_orders SET items='[{\"codigo\":999,\"quantidade\":7}]' WHERE id='$SO' RETURNING 1")" "1"
titular 73
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id, envio_omie_reivindicado_em) VALUES ('$(so_de 443)','oben',NULL, now() - interval '1 minute')" >/dev/null
R="$(rascunho 443)"
P -q -c "UPDATE public.sales_orders SET checkout_id='$R' WHERE id='$(so_de 443)'" >/dev/null
REC="$(campo "$(val "$SV SELECT public.preparar_envio('$R','oben',ARRAY['oben'],'$L_AB'::jsonb,'$(so_de 443)')")" recibo_id)"
eq "C3 a tentativa preparada DEPOIS do claim não fica presa (o front novo grava o carrinho dela depois do enviar)" \
  "$([ -n "$REC" ] && [ "$REC" != null ] && echo prep || echo semprep)/$(val "$SV UPDATE public.sales_orders SET items='[{\"codigo\":999,\"quantidade\":7}]' WHERE id='$(so_de 443)' RETURNING 1")" "prep/1"

echo "── Z: P3 — B5_VALOR_ZERO na OS ──"
L_OS='[{"codigo":501,"quantidade":2,"unitario":10.121}]'
os_despachada() { # $1 nº → "recibo despacho rascunho" (OS completa de 20,24, despachada)
  local r rec
  # a OS sai na Colacor SC: o titular do cenário ganha o cadastro dela
  P -q -c "INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','colacor_sc',$((7000 + $1))) ON CONFLICT DO NOTHING" >/dev/null
  r="$(rascunho "$1")"
  rec="$(campo "$(val "$SV SELECT public.preparar_envio('$r','afiacao',ARRAY['afiacao'],'$L_OS'::jsonb,NULL)")" recibo_id)"
  echo "$rec $(despachar "$rec") $r"
}
conf_os() { val "$SS SELECT public.confirmar_recibo('$1','$2',$3,'OS-$3',$4,'$5'::jsonb,'{}','criado')"; }
titular 81
read -r REC DSP R <<<"$(os_despachada 451)"
OUT="$(conf_os "$REC" "$DSP" 8451 0 "$L_OS")"
eq "Z1 OS completa (20,24) com o ERP lido em 0 e as mesmas linhas → despachada com o erp_id; valor não observado (ausente ≠ zero)" \
  "$(campo "$OUT" estado)/$(val "SELECT coalesce(erp_id::text,'-') || '/' || coalesce(valor_observado::text,'null') || '/' || total_enviado FROM public.pedido_recibo_conta WHERE id='$REC'")" \
  "despachada/8451/null/20.24"
titular 82
read -r REC DSP R <<<"$(os_despachada 452)"
OUT="$(conf_os "$REC" "$DSP" 8452 0 '[{"codigo":501,"quantidade":2,"unitario":0}]')"
eq "Z1b o \"0 real\" (linhas do ERP também a 0) é indistinguível da leitura quebrada: despachada, nunca divergente/confirmada" \
  "$(campo "$OUT" estado)/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")" "despachada/despachada"
eq "Z2 a OS despachada não prende o vendedor: o envelope novo do mesmo cliente abre (B8/B9/B10 são só PV)" \
  "$(desfecho cmd-b10-z2)" "criado/null"
OUT="$(conf_os "$REC" "$DSP" 8452 20.24 "$L_OS")"
eq "Z3 a saída existe: a leitura seguinte com o valor real confirma" \
  "$(campo "$OUT" estado)/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC'")" "confirmada/confirmada"

echo "── N: a ciência do B9 segue igual ──"
titular 91
read -r REC R <<<"$(metade 461)"
eq "N1 o pedido pela metade (achado 1 do B9) segue parando sem janela, mesmo com visto" \
  "$(visto "$REC")|$(desfecho cmd-b10-n1)" "t|indeterminado/anterior_no_omie"
eq "N2 o app não lê nem escreve a ciência (RLS, sem policy)" \
  "$(val "$SV SELECT count(*) FROM public.pedido_recibo_ciencia")|$(val "$SV UPDATE public.pedido_recibo_ciencia SET visto_em = NULL")" "ERRO:42501:|ERRO:42501:"

echo
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
