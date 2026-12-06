#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql (PR-B1a do 2.2)
# ║      bash db/test-recibo-b1a.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-recibo-b1a.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-recibo-b1a.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   M  aplica sobre o PR-A real, re-aplica, flag segue desligada, ACL/RLS.
# ║   L  leitura registrada antes do HTTP: obrigatória no PV, desta chave, aberta, recente; outra leitura em
# ║      aberto mais nova barra a confirmação (a que viu 'S' e não gravou).
# ║   C  cancelamento observado: prova explícita, write-once por (conta, chave), imutável, sobrevive ao terminal,
# ║      confirmar recusa ANTES do ATP, resolver nunca sem_efeito.
# ║   E  edição: posse barrada com recibo pendente (aberta/despachada/divergente), lápide livre; confirmar recusa
# ║      edição reservada/em voo/divergente e pedido local alterado depois da leitura.
# ║   X  DELETE do pedido sem PID com prova de documento no recibo.
# ║   S  duas conexões com BARREIRA: cancelamento × confirmação; confirmação × reivindicação da edição;
# ║      confirmação × importador do gêmeo (40P01).
# ║   r2 (Codex r1 do código): M5/M6 tabela fechada a sandbox_exec* + CHECK da prova; C10 identidade ecoada;
# ║      X7 despacho barrado sobre chave cancelada; E9 payload enviado preservado; C2/E6 com ATP-sentinela.
# ║  Todo negativo casa SQLSTATE + MARCA (a 1ª palavra da mensagem).
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5921}"
SLUG="recibo-b1a"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql"
MIG_A="$REPO_ROOT/supabase/migrations/20261203230000_pedido_recibo_por_conta.sql"
MIG_F1="$REPO_ROOT/supabase/migrations/20261203000000_valor_da_linha_dono_unico.sql"
MIG_OS="$REPO_ROOT/supabase/migrations/20261121120002_afiacao_os_envio_reserva.sql"
FIX_ATP="$REPO_ROOT/db/fixtures/atp-confirmar-pv-prod-20261203.sql"
for f in "$MIG_REAL" "$MIG_A" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# ══════════════════════════════════════════════════════════════════
# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="sem_trigger_edicao:E1,E2,E3 trigger_barra_lapide:E5 sem_leitura_obrigatoria:L1
              leitura_de_outra_chave:L3 leitura_reusada:L4 leitura_vencida:L5 sem_concorrente:L6
              aceita_sem_prova:C1 sem_check_cancelado:C2 sem_write_once:C3 cancelamento_mutavel:C4
              resolver_ignora_cancelado:C6 sem_versao:E7 sem_edicao_viva:E6,E6b delete_sem_recibo:X1,X4
              delete_ignora_cancelado:X2 cancelamento_sem_lock:S1 resolver_ignora_leitura:C9 delete_ignora_pid:X6
              tabela_aberta:M5 sem_check_prova:M6 identidade_ignorada:C10 despacho_ignora_cancelado:X7
              payload_sobrescrito:E9 sem_advisory_gemeo:S3 cancelado_depois_do_atp:C2 edicao_depois_do_atp:E6
              sem_trigger_edicao_s2:S2"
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
  sem_trigger_edicao)
    trocar "$MIG" "  IF NEW.desfecho IS NOT NULL THEN
    RETURN NEW;
  END IF;" "  RETURN NEW;" ;;
  trigger_barra_lapide)
    trocar "$MIG" "  IF NEW.desfecho IS NOT NULL THEN
    RETURN NEW;
  END IF;" "  NULL;" ;;
  sem_leitura_obrigatoria)
    trocar "$MIG" "      RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: prova.leitura_id obrigatoria no PV (leitura registrada antes da consulta)'
        USING ERRCODE = '22023';
    END IF;
    v_leitura_id := (p_prova->>'leitura_id')::uuid;" "      v_leitura_id := NULL;
    ELSE v_leitura_id := (p_prova->>'leitura_id')::uuid;
    END IF;"
    trocar "$MIG" "    SELECT * INTO v_lei FROM public.pedido_recibo_leitura l WHERE l.id = v_leitura_id;
    IF NOT FOUND OR" "    SELECT * INTO v_lei FROM public.pedido_recibo_leitura l WHERE l.id = v_leitura_id;
    IF v_leitura_id IS NULL THEN v_lei.chave_externa := v_o.chave_externa; v_lei.account := v_o.account; v_lei.iniciada_em := clock_timestamp(); SELECT so.updated_at INTO v_lei.so_versao FROM public.sales_orders so WHERE so.id = v_o.sales_order_id;
    ELSIF NOT FOUND OR" ;;
  leitura_de_outra_chave)
    trocar "$MIG" "    IF NOT FOUND OR v_lei.account <> v_o.account OR v_lei.chave_externa <> v_o.chave_externa THEN" \
      "    IF NOT FOUND THEN" ;;
  leitura_reusada)
    trocar "$MIG" "    IF v_lei.concluida_em IS NOT NULL THEN" "    IF false THEN" ;;
  leitura_vencida)
    trocar "$MIG" "    IF v_lei.iniciada_em < clock_timestamp() - interval '10 minutes' THEN" "    IF false THEN" ;;
  sem_concorrente)
    trocar "$MIG" "                  AND l.concluida_em IS NULL AND l.iniciada_em > v_lei.iniciada_em - interval '10 minutes') THEN" \
      "                  AND l.concluida_em IS NULL AND false) THEN" ;;
  aceita_sem_prova)
    trocar "$MIG" "  IF NOT (p_prova->>'cancelado' IS NOT DISTINCT FROM 'S' OR p_prova->>'etapa' IS NOT DISTINCT FROM '80') THEN" "  IF false THEN" ;;
  sem_check_cancelado)
    trocar "$MIG" "    IF FOUND THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO" "    IF false THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO" ;;
  sem_write_once)
    trocar "$MIG" "    IF v_atual <> p_erp_id THEN" "    IF false THEN" ;;
  cancelamento_mutavel)
    trocar "$MIG" "  RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_IMUTAVEL: a observacao de cancelamento nao muda nem sai' USING ERRCODE = '23514';" \
      "  RETURN NEW;" ;;
  resolver_ignora_cancelado)
    trocar "$MIG" "                  WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa) THEN 'cancelado_no_erp'" \
      "                  WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa AND false) THEN 'cancelado_no_erp'" ;;
  sem_versao)
    trocar "$MIG" "    IF v_versao IS DISTINCT FROM v_lei.so_versao THEN" "    IF false THEN" ;;
  sem_edicao_viva)
    trocar "$MIG" "                      IN ('reservada', 'em_voo', 'divergente')) THEN" "                      IN ('reservada', 'em_voo', 'divergente') AND false) THEN" ;;
  delete_sem_recibo)
    trocar "$MIG" "  IF OLD.omie_pedido_id IS NOT NULL THEN
    RETURN OLD;
  END IF;" "  RETURN OLD;" ;;
  resolver_ignora_leitura)
    trocar "$MIG" "                    AND l.concluida_em IS NULL AND l.iniciada_em > clock_timestamp() - interval '10 minutes') THEN 'leitura_em_aberto'" \
      "                    AND l.concluida_em IS NULL AND false) THEN 'leitura_em_aberto'" ;;
  delete_ignora_pid)
    trocar "$MIG" "  IF OLD.omie_pedido_id IS NOT NULL THEN
    RETURN OLD;
  END IF;" "  NULL;" ;;
  delete_ignora_cancelado)
    trocar "$MIG" "     AND NOT EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
                      WHERE c.account = o.account AND c.chave_externa = o.chave_externa)
   LIMIT 1;" "   LIMIT 1;" ;;
  cancelamento_sem_lock)
    # Uma camada = toda serialização com a confirmação: o advisory, o FOR UPDATE do recibo E o KEY SHARE que a FK
    # recibo_id toma no INSERT (sozinho, ele já serializa — medido: sabotar só os dois primeiros ficou VERDE).
    # (r2: v_recibo segue preenchido — a RPC exige recibo da chave; só o INSERT deixa de apontá-lo, sem o KEY SHARE.)
    trocar "$MIG" "    VALUES (p_account, p_chave, p_erp_id, v_recibo, p_prova)" \
      "    VALUES (p_account, p_chave, p_erp_id, NULL, p_prova)"
    trocar "$MIG" "    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_lock.rascunho_id::text, 0));
  END LOOP;
  FOR v_lock IN SELECT o.id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY o.id FOR UPDATE LOOP" \
      "    NULL;
  END LOOP;
  FOR v_lock IN SELECT o.id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY o.id LOOP" ;;
  tabela_aberta)
    # Uma camada = o fecho da escrita direta: o REVOKE por grantee E a postcondição que o confere.
    trocar "$MIG" "      EXECUTE format('REVOKE ALL ON TABLE %s FROM %s', t, g);" "      NULL;"
    trocar "$MIG" "    RAISE EXCEPTION 'B1A POS: tabela nova com escrita direta para papel alem do dono';" "    NULL;" ;;
  sem_check_prova)
    trocar "$MIG" "  CONSTRAINT pedido_recibo_cancelamento_prova CHECK (
    (prova->>'cancelado' IS NOT DISTINCT FROM 'S' OR prova->>'etapa' IS NOT DISTINCT FROM '80')
    AND prova->>'chave_ecoada' IS NOT DISTINCT FROM chave_externa
    AND prova->>'pid' IS NOT DISTINCT FROM erp_id::text)" "  CONSTRAINT pedido_recibo_cancelamento_prova CHECK (true)"
    trocar "$MIG" "    RAISE EXCEPTION 'B1A POS: pedido_recibo_cancelamento sem o CHECK da prova (S/80 + identidade ecoada)';" "    NULL;" ;;
  identidade_ignorada)
    # A camada da RPC; a do CHECK fica (por isso C10 casa a MARCA da RPC, não só a SQLSTATE).
    trocar "$MIG" "  IF p_prova->>'chave_ecoada' IS DISTINCT FROM p_chave OR p_prova->>'pid' IS DISTINCT FROM p_erp_id::text
     OR EXISTS (SELECT 1 FROM public.pedido_recibo_conta o" "  IF false AND EXISTS (SELECT 1 FROM public.pedido_recibo_conta o" ;;
  despacho_ignora_cancelado)
    trocar "$MIG" "  IF FOUND THEN
    RAISE EXCEPTION 'DESPACHO_CHAVE_CANCELADA" "  IF false THEN
    RAISE EXCEPTION 'DESPACHO_CHAVE_CANCELADA" ;;
  payload_sobrescrito)
    trocar "$MIG" "    IF v_pid_local IS NOT NULL AND v_payload_local IS NOT NULL THEN
      v_payload := v_payload_local;" "    IF false THEN
      v_payload := v_payload_local;" ;;
  sem_advisory_gemeo)
    trocar "$MIG" "    PERFORM pg_advisory_xact_lock(hashtextextended('sales_orders.gemeo:' || v_o.account || ':' || p_erp_id, 0));" "    NULL;" ;;
  cancelado_depois_do_atp)
    # A recusa existe, mas DEPOIS do write-back: a exceção o desfaz — só o ATP-sentinela distingue.
    trocar "$MIG" "    IF FOUND THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO" "    IF FOUND AND false THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO"
    trocar "$MIG" "                                    v_payload, v_resp);   -- P0002 se não casar 1 linha" "                                    v_payload, v_resp);   -- P0002 se não casar 1 linha
    IF v_cancelado IS NOT NULL THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO: tarde' USING ERRCODE = '23514';
    END IF;" ;;
  edicao_depois_do_atp)
    trocar "$MIG" "                      IN ('reservada', 'em_voo', 'divergente')) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_EDICAO_EM_CURSO" "                      IN ('reservada', 'em_voo', 'divergente') AND false) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_EDICAO_EM_CURSO"
    trocar "$MIG" "                                    v_payload, v_resp);   -- P0002 se não casar 1 linha" "                                    v_payload, v_resp);   -- P0002 se não casar 1 linha
    IF EXISTS (SELECT 1 FROM public.pedido_edicao_omie_tentativa t
                WHERE t.sales_order_id = v_o.sales_order_id
                  AND public.pedido_edicao_omie_situacao(t.reivindicada_em, t.despachada_em, t.desfecho)
                      IN ('reservada', 'em_voo', 'divergente')) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_EDICAO_EM_CURSO: tarde' USING ERRCODE = '23514';
    END IF;" ;;
  sem_trigger_edicao_s2)
    # O mesmo do sem_trigger_edicao, declarado contra o S2 (a corrida, não só o sequencial).
    trocar "$MIG" "  IF NEW.desfecho IS NOT NULL THEN
    RETURN NEW;
  END IF;" "  RETURN NEW;" ;;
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
# ZONA 2 — a MIGRATION do B1a (transação do executor, como o db:aplicar)
# ══════════════════════════════════════════════════════════════════
echo "── M: migration ──"
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "M1 migration aplica sobre o PR-A real (postcondição verde)"
else bad "M1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -20; echo "PASS=$PASS  FAIL=$FAIL"; exit 1; fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "M2 re-aplicar é idempotente (pré-voo aceita o B1a já aplicado)"
else bad "M2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -10; fi
eq "M3 a flag segue DESLIGADA depois do B1a" "$(val "SELECT private.recibo_por_conta_habilitado()")" "f"
eq "M4 anon/authenticated não executam as RPCs novas nem leem as tabelas novas" \
  "$(val "SELECT bool_or(has_function_privilege(r, f, 'EXECUTE')) FROM unnest(ARRAY['anon','authenticated']) r, unnest(ARRAY['public.iniciar_leitura_recibo(uuid)','public.concluir_leitura_recibo(uuid)','public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)']::regprocedure[]) f")/$(val "SET ROLE authenticated; SELECT count(*) FROM public.pedido_recibo_cancelamento")" \
  "f/ERRO:42501:"
eq "M5 sandbox_exec (BYPASSRLS, default ACL da prod) e service_role não escrevem direto nas tabelas novas" \
  "$(val "SELECT bool_or(has_table_privilege(r, t, p)) FROM unnest(ARRAY['sandbox_exec','service_role']) r, unnest(ARRAY['public.pedido_recibo_cancelamento','public.pedido_recibo_leitura']) t, unnest(ARRAY['INSERT','UPDATE','DELETE','TRUNCATE']) p")/$(val "SET ROLE sandbox_exec; INSERT INTO public.pedido_recibo_cancelamento (account, chave_externa, erp_id, prova) VALUES ('oben','PV_x',1,'{}')")" \
  "f/ERRO:42501:"
eq "M6 nem o dono grava fato sem S/80 ou com identidade ≠ da linha (CHECK pedido_recibo_cancelamento_prova)" \
  "$(val "INSERT INTO public.pedido_recibo_cancelamento (account, chave_externa, erp_id, prova) VALUES ('oben','PV_x',1,'{\"chave_ecoada\":\"PV_x\",\"pid\":\"1\"}')")/$(val "INSERT INTO public.pedido_recibo_cancelamento (account, chave_externa, erp_id, prova) VALUES ('oben','PV_x',1,'{\"cancelado\":\"S\",\"chave_ecoada\":\"PV_y\",\"pid\":\"1\"}')")" \
  "ERRO:23514:/ERRO:23514:"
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
PROVA_S='{"cancelado":"S","etapa":"10"}'

aberto() { # $1 nº do cenário → ecoa "recibo so rascunho chave" (recibo ABERTO, sem despacho)
  local N="$1" so r rec
  so="00000000-0000-0000-0000-0000000e$(printf '%04d' "$N")"
  r="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-b1a-$N')")" rascunho_id)"
  P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$so','oben','$r')" >/dev/null
  rec="$(campo "$(val "$SV SELECT public.preparar_envio('$r','oben',ARRAY['oben'],'$L_AB'::jsonb,'$so')")" recibo_id)"
  echo "$rec $so $r PV_$so"
}
cenario() { # $1 nº → ecoa "recibo despacho so chave" (recibo DESPACHADO)
  local rec so r ch dsp
  read -r rec so r ch <<<"$(aberto "$1")"
  dsp="$(campo "$(val "$SS SELECT public.registrar_despacho('$rec')")" despacho_id)"
  echo "$rec $dsp $so $ch"
}
leitura() { campo "$(val "$SS SELECT public.iniciar_leitura_recibo('$1')")" leitura_id; }
conf() { # $1 recibo $2 despacho $3 pid $4 leitura_id (ou vazio) → JSON ou ERRO:STATE:MARCA
  local prova='{"lido":true}'
  [ -n "$4" ] && prova="{\"lido\":true,\"leitura_id\":\"$4\"}"
  val "$SS SELECT public.confirmar_recibo('$1','$2',$3,'N$3',30.01,'$ERP_AB'::jsonb,'$prova','criado',NULL,NULL)"
}
cancelar() { # $1 chave $2 pid $3 marca (JSON) $4 leitura (ou NULL) — a prova leva a identidade ecoada (cliente 1001)
  val "$SS SELECT public.registrar_cancelamento_observado('oben','$1',$2,'$3'::jsonb || jsonb_build_object('chave_ecoada','$1','pid','$2','cliente','1001'),$4)"; }
cancelar_cru() { # $1 chave $2 pid $3 prova inteira (JSON)
  val "$SS SELECT public.registrar_cancelamento_observado('oben','$1',$2,'$3'::jsonb,NULL)"; }
# ATP-sentinela: a confirmação roda com um atp_confirmar_pv que LANÇA — a recusa que vem ANTES dele casa a marca
# dela; a que viesse depois (o write-back desfeito pela exceção) casaria ATP_CHAMADO (Codex r1 do código, P1-4).
conf_sentinela() { # $1 recibo $2 despacho $3 pid $4 leitura_id
  val "BEGIN; ALTER FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) RENAME TO atp_confirmar_pv_real;
       CREATE FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) RETURNS jsonb LANGUAGE plpgsql AS
         \$\$ BEGIN RAISE EXCEPTION 'ATP_CHAMADO: a recusa veio depois do write-back' USING ERRCODE = 'P0001'; END \$\$;
       GRANT EXECUTE ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) TO service_role;
       $SS SELECT public.confirmar_recibo('$1','$2',$3,'N$3',30.01,'$ERP_AB'::jsonb,'{\"lido\":true,\"leitura_id\":\"$4\"}','criado',NULL,NULL); ROLLBACK;"
}

# ══════════════════════════════════════════════════════════════════
echo "── L: leitura registrada ──"
read -r R1 D1 SO1 _ <<<"$(cenario 1)"
eq "L1 confirmar no PV sem leitura registrada → 22023 CONFIRMAR_RECIBO_ARGS" "$(conf "$R1" "$D1" 8001 "")" "ERRO:22023:CONFIRMAR_RECIBO_ARGS"
L1="$(leitura "$R1")"
C1J="$(conf "$R1" "$D1" 8001 "$L1")"
eq "L2 com leitura registrada → confirmada; leitura usada; PID e total em sales_orders" \
  "$(campo "$C1J" estado)/$(val "SELECT desfecho FROM public.pedido_recibo_leitura WHERE id='$L1'")/$(val "SELECT omie_pedido_id || '/' || total FROM public.sales_orders WHERE id='$SO1'")" \
  "confirmada/usada/8001/30.01"
read -r R2 D2 _ _ <<<"$(cenario 2)"
read -r R2B _ _ _ <<<"$(cenario 20)"
L2B="$(leitura "$R2B")"   # aberta e recente, mas de OUTRA chave
eq "L3 leitura aberta de OUTRA chave → 23514 CONFIRMAR_RECIBO_LEITURA" "$(conf "$R2" "$D2" 8002 "$L2B")" "ERRO:23514:CONFIRMAR_RECIBO_LEITURA"
val "$SS SELECT public.concluir_leitura_recibo('$L2B')" >/dev/null
L2="$(leitura "$R2")"; val "$SS SELECT public.concluir_leitura_recibo('$L2')" >/dev/null
eq "L4 leitura já encerrada (sem_cancelamento) não confirma → 23514 CONFIRMAR_RECIBO_LEITURA" "$(conf "$R2" "$D2" 8002 "$L2")" "ERRO:23514:CONFIRMAR_RECIBO_LEITURA"
L2V="$(val "INSERT INTO public.pedido_recibo_leitura (recibo_id, account, chave_externa, sales_order_id, so_versao, iniciada_em) SELECT id, account, chave_externa, sales_order_id, (SELECT updated_at FROM public.sales_orders WHERE id = sales_order_id), clock_timestamp() - interval '11 minutes' FROM public.pedido_recibo_conta WHERE id='$R2' RETURNING id")"
eq "L5 leitura vencida (iniciada há 11 min) → 23514 CONFIRMAR_RECIBO_LEITURA" "$(conf "$R2" "$D2" 8002 "$L2V")" "ERRO:23514:CONFIRMAR_RECIBO_LEITURA"
val "$SS SELECT public.concluir_leitura_recibo('$L2V')" >/dev/null
# L6: a leitura X (mais antiga) com outra Y em aberto, mais nova (a que pode ter visto 'S' sem gravar).
read -r R3 D3 _ _ <<<"$(cenario 3)"
X3="$(leitura "$R3")"; Y3="$(leitura "$R3")"
L6A="$(conf "$R3" "$D3" 8003 "$X3")"
val "$SS SELECT public.concluir_leitura_recibo('$Y3')" >/dev/null
L6B="$(campo "$(conf "$R3" "$D3" 8003 "$X3")" estado)"
eq "L6 outra leitura em aberto mais nova barra (23514 CONFIRMAR_RECIBO_LEITURA_CONCORRENTE); concluída ela, confirma" \
  "$L6A/$L6B" "ERRO:23514:CONFIRMAR_RECIBO_LEITURA_CONCORRENTE/confirmada"
read -r R4 D4 _ _ <<<"$(cenario 4)"
val "INSERT INTO public.pedido_recibo_leitura (recibo_id, account, chave_externa, iniciada_em) SELECT id, account, chave_externa, clock_timestamp() - interval '21 minutes' FROM public.pedido_recibo_conta WHERE id='$R4'" >/dev/null
X4="$(leitura "$R4")"
eq "L7 leitura em aberto que começou >10 min antes desta (invocação já morta) não barra" "$(campo "$(conf "$R4" "$D4" 8004 "$X4")" estado)" "confirmada"
eq "L8 leitura é imutável fora do desfecho (UPDATE iniciada_em, pelo dono) → 23514 LEITURA_IMUTAVEL" \
  "$(val "UPDATE public.pedido_recibo_leitura SET iniciada_em = now() WHERE id='$X4'")" "ERRO:23514:LEITURA_IMUTAVEL"

# ══════════════════════════════════════════════════════════════════
echo "── C: cancelamento observado ──"
read -r R5 D5 SO5 CH5 <<<"$(cenario 5)"
eq "C1 sem prova explícita (marca 'N' / ausente) → 22023 CANCELAMENTO_OBSERVADO_SEM_PROVA" \
  "$(cancelar "$CH5" 8005 '{"cancelado":"N"}' NULL)/$(cancelar "$CH5" 8005 '{}' NULL)" \
  "ERRO:22023:CANCELAMENTO_OBSERVADO_SEM_PROVA/ERRO:22023:CANCELAMENTO_OBSERVADO_SEM_PROVA"
L5="$(leitura "$R5")"
P -q -c "INSERT INTO public.estoque_reservas (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id, expira_em) SELECT 'oben',101,2,checkout_id,id,now()+interval '1 day' FROM public.sales_orders WHERE id='$SO5'" >/dev/null
CAN5="$(campo "$(cancelar "$CH5" 8005 "$PROVA_S" "'$L5'")" registrado)"
L5B="$(leitura "$R5")"
eq "C2 cancelamento gravado → confirmar recusa ANTES do ATP (ATP-sentinela: 23514 CONFIRMAR_RECIBO_CANCELADO): sem PID, reserva sem carimbo, recibo despachada" \
  "$CAN5/$(conf_sentinela "$R5" "$D5" 8005 "$L5B")/$(val "SELECT coalesce(omie_pedido_id::text,'-') || '/' || status FROM public.sales_orders WHERE id='$SO5'")/$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.estoque_reservas WHERE sales_order_id='$SO5'")/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$R5'")" \
  "true/ERRO:23514:CONFIRMAR_RECIBO_CANCELADO/-/rascunho/-/despachada"
eq "C3 write-once: mesmo PID é no-op; OUTRO PID na mesma chave → 23514 CANCELAMENTO_OBSERVADO_PID_CONFLITANTE" \
  "$(campo "$(cancelar "$CH5" 8005 "$PROVA_S" NULL)" registrado)/$(cancelar "$CH5" 9995 "$PROVA_S" NULL)/$(val "SELECT erp_id FROM public.pedido_recibo_cancelamento WHERE chave_externa='$CH5'")" \
  "false/ERRO:23514:CANCELAMENTO_OBSERVADO_PID_CONFLITANTE/8005"
eq "C4 a observação não muda nem sai, nem pelo dono da tabela → 23514 CANCELAMENTO_OBSERVADO_IMUTAVEL" \
  "$(val "UPDATE public.pedido_recibo_cancelamento SET erp_id = 1 WHERE chave_externa='$CH5'")/$(val "DELETE FROM public.pedido_recibo_cancelamento WHERE chave_externa='$CH5'")" \
  "ERRO:23514:CANCELAMENTO_OBSERVADO_IMUTAVEL/ERRO:23514:CANCELAMENTO_OBSERVADO_IMUTAVEL"
eq "C5 a leitura que viu o cancelamento fecha como 'cancelado'" "$(val "SELECT desfecho FROM public.pedido_recibo_leitura WHERE id='$L5'")" "cancelado"
# C6: recibo só com despacho de erro_transporte + cancelamento observado + EOF depois → nunca sem_efeito.
read -r R6 D6 _ CH6 <<<"$(cenario 6)"
val "$SS SELECT public.concluir_despacho('$D6','erro_transporte')" >/dev/null
cancelar "$CH6" 8006 '{"etapa":"80"}' NULL >/dev/null
V6="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$R6'")"
eq "C6 cancelamento observado (etapa 80) + EOF posterior → resolver diz cancelado_no_erp, nunca sem_efeito" \
  "$(campo "$(val "$SS SELECT public.resolver_recibo('$R6',$V6,1,'ausente_eof')")" resultado)/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$R6'")" \
  "cancelado_no_erp/despachada"
eq "C7 cancelamento depois do recibo TERMINAL (confirmada) grava a observação e não toca o recibo" \
  "$(campo "$(cancelar "PV_$SO1" 8001 "$PROVA_S" NULL)" registrado)/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$R1'")" "true/confirmada"
# C9: a leitura que pode ter visto 'S' sem gravar ainda está em aberto → o EOF de uma consulta anterior não libera.
read -r R21 D21 _ _ <<<"$(cenario 21)"
val "$SS SELECT public.concluir_despacho('$D21','erro_transporte')" >/dev/null
L21="$(leitura "$R21")"
V21="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$R21'")"
C9A="$(campo "$(val "$SS SELECT public.resolver_recibo('$R21',$V21,1,'ausente_eof')")" resultado)"
val "$SS SELECT public.concluir_leitura_recibo('$L21')" >/dev/null
eq "C9 leitura em aberto barra o sem_efeito (leitura_em_aberto); encerrada ela, o EOF prova ausência" \
  "$C9A/$(campo "$(val "$SS SELECT public.resolver_recibo('$R21',$V21,1,'ausente_eof')")" resultado)" "leitura_em_aberto/sem_efeito"
eq "C8 authenticated não registra cancelamento → 42501 CANCELAMENTO_OBSERVADO_ACESSO" \
  "$(val "SET test.role='authenticated'; SELECT public.registrar_cancelamento_observado('oben','$CH6',8006,'$PROVA_S'::jsonb,NULL)")" \
  "ERRO:42501:CANCELAMENTO_OBSERVADO_ACESSO"
# C10: o caso do Codex — a consulta de PV_A devolve 'S' com a chave, o PID ou o cliente de OUTRO documento.
read -r _ _ _ CH23 <<<"$(cenario 23)"
# JSON em variáveis (aspas simples): um "{…,…}" dentro de $( ) sofreria brace expansion — virava 4 palavras, JSON
# inválido (22P02) e argumentos deslocados no eq (verde falso medido pela 1ª falsificação do r2).
J_CHAVE='{"cancelado":"S","chave_ecoada":"PV_B","pid":"8023","cliente":"1001"}'
J_PID="{\"cancelado\":\"S\",\"chave_ecoada\":\"$CH23\",\"pid\":\"9999\",\"cliente\":\"1001\"}"
J_CLI="{\"cancelado\":\"S\",\"chave_ecoada\":\"$CH23\",\"pid\":\"8023\",\"cliente\":\"2002\"}"
C10A="$(cancelar_cru "$CH23" 8023 "$J_CHAVE")"
C10B="$(cancelar_cru "$CH23" 8023 "$J_PID")"
C10C="$(cancelar_cru "$CH23" 8023 "$J_CLI")"
C10D="$(cancelar "PV_sem_recibo" 8023 "$PROVA_S" NULL)"
C10N="$(val "SELECT count(*) FROM public.pedido_recibo_cancelamento WHERE chave_externa IN ('$CH23','PV_sem_recibo')")"
eq "C10 identidade não ecoada (outra chave · outro PID · outro cliente · sem recibo da chave) → 22023, nada gravado" \
  "$C10A/$C10B/$C10C/$C10D/$C10N" \
  "ERRO:22023:CANCELAMENTO_OBSERVADO_IDENTIDADE/ERRO:22023:CANCELAMENTO_OBSERVADO_IDENTIDADE/ERRO:22023:CANCELAMENTO_OBSERVADO_IDENTIDADE/ERRO:22023:CANCELAMENTO_OBSERVADO_SEM_RECIBO/0"

# ══════════════════════════════════════════════════════════════════
echo "── E: edição ──"
reivindicar() { # $1 so → resultado (ou ERRO)
  val "$SS SELECT public.pedido_edicao_omie_reivindicar('$1', (SELECT updated_at FROM public.sales_orders WHERE id='$1'), gen_random_uuid())"; }
# E1: recibo ABERTO e PID gravado por aba legada.
read -r _ SO7 _ _ <<<"$(aberto 7)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8007 WHERE id='$SO7'" >/dev/null
eq "E1 recibo 'aberta' com PID legado → posse da edição recusada (23514 EDICAO_RECIBO_PENDENTE)" "$(reivindicar "$SO7")" "ERRO:23514:EDICAO_RECIBO_PENDENTE"
read -r _ _ SO8 _ <<<"$(cenario 8)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8008 WHERE id='$SO8'" >/dev/null
eq "E2 recibo 'despachada' → posse recusada (23514 EDICAO_RECIBO_PENDENTE)" "$(reivindicar "$SO8")" "ERRO:23514:EDICAO_RECIBO_PENDENTE"
read -r R9 D9 SO9 _ <<<"$(cenario 9)"
L9="$(leitura "$R9")"
val "$SS SELECT public.confirmar_recibo('$R9','$D9',8009,'N8009',31.00,'$ERP_AB'::jsonb,'{\"leitura_id\":\"$L9\"}','criado',NULL,NULL)" >/dev/null
eq "E3 recibo 'divergente' (o total do Omie ≠ recibo) → posse recusada; 'confirmada' (cenário 1) → reivindicado" \
  "$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$R9'")/$(reivindicar "$SO9")/$(reivindicar "$SO1")" \
  "divergente/ERRO:23514:EDICAO_RECIBO_PENDENTE/reivindicado"
eq "E4 sem recibo nenhum o legado segue (reivindicado)" \
  "$(P -q -c "INSERT INTO public.sales_orders (id, account, omie_pedido_id) VALUES ('00000000-0000-0000-0000-00000000aaa4','oben',8104)" >/dev/null; reivindicar 00000000-0000-0000-0000-00000000aaa4)" "reivindicado"
eq "E5 a lápide 'abandonada' do encerrar_envio nasce mesmo com recibo pendente" \
  "$(val "$SS INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, reivindicada_em, desfecho, desfecho_em) VALUES (gen_random_uuid(),'oben',8008,'$SO8',now(),'abandonada',now()) RETURNING desfecho")" "abandonada"
# E6: posse concedida ANTES (o trigger não a viu) e o recibo chega à confirmação com ela viva.
read -r R10 D10 SO10 _ <<<"$(cenario 10)"
P -q -c "SET session_replication_role = replica; INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, reivindicada_em) VALUES (gen_random_uuid(),'oben',8010,'$SO10',now())" >/dev/null
L10="$(leitura "$R10")"
eq "E6 edição reservada viva → confirmar recusa ANTES do ATP (ATP-sentinela: 23514 CONFIRMAR_RECIBO_EDICAO_EM_CURSO), sem PID" \
  "$(conf_sentinela "$R10" "$D10" 8010 "$L10")/$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.sales_orders WHERE id='$SO10'")" \
  "ERRO:23514:CONFIRMAR_RECIBO_EDICAO_EM_CURSO/-"
read -r R11 D11 SO11 _ <<<"$(cenario 11)"
P -q -c "SET session_replication_role = replica; INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, reivindicada_em, despachada_em, desfecho, desfecho_em) VALUES (gen_random_uuid(),'oben',8011,'$SO11',now()-interval '1 hour',now()-interval '1 hour','divergente',now())" >/dev/null
L11="$(leitura "$R11")"
eq "E6b edição DIVERGENTE do mesmo PV (posse encerrada há 1 h) → 23514 CONFIRMAR_RECIBO_EDICAO_EM_CURSO" \
  "$(conf "$R11" "$D11" 8011 "$L11")" "ERRO:23514:CONFIRMAR_RECIBO_EDICAO_EM_CURSO"
read -r R12 D12 SO12 _ <<<"$(cenario 12)"
L12="$(leitura "$R12")"
P -q -c "UPDATE public.sales_orders SET notes = 'editado depois da leitura' WHERE id='$SO12'" >/dev/null
eq "E7 pedido local mudou depois da leitura → 23514 CONFIRMAR_RECIBO_PEDIDO_ALTERADO; leitura nova confirma" \
  "$(conf "$R12" "$D12" 8012 "$L12")/$(val "$SS SELECT public.concluir_leitura_recibo('$L12')")/$(campo "$(conf "$R12" "$D12" 8012 "$(leitura "$R12")")" estado)" \
  "ERRO:23514:CONFIRMAR_RECIBO_PEDIDO_ALTERADO/t/confirmada"
read -r R13 D13 SO13 _ <<<"$(cenario 13)"
P -q -c "SET session_replication_role = replica; INSERT INTO public.pedido_edicao_omie_tentativa (token, account, omie_pedido_id, sales_order_id, reivindicada_em, despachada_em, desfecho, desfecho_em) VALUES (gen_random_uuid(),'oben',8013,'$SO13',now()-interval '1 hour',now()-interval '1 hour','concluida',now())" >/dev/null
L13="$(leitura "$R13")"
eq "E8 edição ENCERRADA (concluída) não barra" "$(campo "$(conf "$R13" "$D13" 8013 "$L13")" estado)" "confirmada"
# E9: recibo 'aberta' com o PID já gravado por uma aba legada (que gravou o payload ENVIADO): a recuperação confirma
# com o payload consultado, mas o enviado fica e a origem segue 'enviado' — a edição seguinte não perde a âncora.
read -r R24 SO24 _ _ <<<"$(aberto 24)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8024, omie_payload = '{\"enviado\":true}', omie_response = '{\"codigo_pedido\":8024}' WHERE id='$SO24'" >/dev/null
D24="$(campo "$(val "$SS SELECT public.registrar_despacho('$R24')")" despacho_id)"
L24="$(leitura "$R24")"
E9C="$(campo "$(val "$SS SELECT public.confirmar_recibo('$R24','$D24',8024,'N8024',30.01,'$ERP_AB'::jsonb,'{\"leitura_id\":\"$L24\"}','duplicidade','{\"consultado\":true}'::jsonb,'{\"reconciled\":true,\"payload_origem\":\"consulta\",\"consulta\":{}}'::jsonb)")" estado)"
eq "E9 recuperação do 'aberta' com PID legado: confirmada, payload ENVIADO preservado, payload_origem=enviado" \
  "$E9C/$(val "SELECT omie_payload::text || '/' || (omie_response->>'payload_origem') || '/' || (omie_response->>'reconciled') FROM public.sales_orders WHERE id='$SO24'")" \
  'confirmada/{"enviado": true}/enviado/true'

# ══════════════════════════════════════════════════════════════════
echo "── X: DELETE do pedido sem PID ──"
del() { val "DELETE FROM public.sales_orders WHERE id='$1' RETURNING 'apagado'"; }
read -r _ D14 SO14 CH14 <<<"$(cenario 14)"
val "$SS SELECT public.concluir_despacho('$D14','duplicidade')" >/dev/null
eq "X1 despacho com duplicidade comprovada e EOF depois → DELETE recusado (23514 EXCLUSAO_RECIBO_DOCUMENTO)" "$(del "$SO14")" "ERRO:23514:EXCLUSAO_RECIBO_DOCUMENTO"
cancelar "$CH14" 8014 "$PROVA_S" NULL >/dev/null
eq "X2 o mesmo pedido com cancelamento observado → DELETE passa" "$(del "$SO14")" "apagado"
read -r _ D15 SO15 _ <<<"$(cenario 15)"
val "$SS SELECT public.concluir_despacho('$D15','erro_transporte')" >/dev/null
eq "X3 só erro de transporte (sem prova de documento) → DELETE passa" "$(del "$SO15")" "apagado"
read -r _ _ SO16 _ <<<"$(cenario 16)"
eq "X4 despacho em voo recente → DELETE recusado (23514 EXCLUSAO_RECIBO_DOCUMENTO)" "$(del "$SO16")" "ERRO:23514:EXCLUSAO_RECIBO_DOCUMENTO"
read -r _ SO17 _ _ <<<"$(aberto 17)"
eq "X5 recibo aberto sem despacho (nada foi ao Omie) → DELETE passa" "$(del "$SO17")" "apagado"

# ══════════════════════════════════════════════════════════════════
read -r _ D22 SO22 _ <<<"$(cenario 22)"
val "$SS SELECT public.concluir_despacho('$D22','duplicidade')" >/dev/null
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8022 WHERE id='$SO22'" >/dev/null
eq "X6 pedido COM PID local: o trigger não decide (a prova do gêmeo cancelado é do sales_order_excluir_conferido)" "$(del "$SO22")" "apagado"
# X7: o PV cancelado libera a chave no Omie — o reenvio que leu EOF não pode chegar ao IncluirPedido (Codex r1, P0-3).
read -r R25 D25 _ CH25 <<<"$(cenario 25)"
val "$SS SELECT public.concluir_despacho('$D25','erro_transporte')" >/dev/null
cancelar "$CH25" 8025 "$PROVA_S" NULL >/dev/null
eq "X7 chave vista cancelada → registrar_despacho recusa (23514 DESPACHO_CHAVE_CANCELADA); 1 despacho só" \
  "$(val "$SS SELECT public.registrar_despacho('$R25')")/$(val "SELECT count(*) FROM public.pedido_recibo_despacho WHERE recibo_id='$R25'")" \
  "ERRO:23514:DESPACHO_CHAVE_CANCELADA/1"

echo "── S: duas conexões com barreira ──"
# S1 cancelamento × confirmação: A grava o cancelamento e segura (rascunho → recibo); B confirma, ESPERA e vê o cancelamento.
read -r R18 D18 SO18 CH18 <<<"$(cenario 18)"
L18="$(leitura "$R18")"
( PGAPPNAME=s1a P -tA -q -c "BEGIN; $SS SELECT public.registrar_cancelamento_observado('oben','$CH18',8018,'$PROVA_S'::jsonb || jsonb_build_object('chave_ecoada','$CH18','pid','8018','cliente','1001'),NULL); SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s1a.out" 2>&1 ) &
PA=$!
esperar_dormindo s1a || bad "S1-infra sessão A não chegou ao sleep"
( PGAPPNAME=s1b "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -v VERBOSITY=verbose -c "$SS SELECT public.confirmar_recibo('$R18','$D18',8018,'N8018',30.01,'$ERP_AB'::jsonb,'{\"leitura_id\":\"$L18\"}','criado',NULL,NULL)" > "$TMP/s1b.out" 2>&1 ) &
PB=$!
if esperar_bloqueada s1b; then BAR=ok; else BAR=sem_barreira; fi
wait "$PA" || true; wait "$PB" || true
eq "S1 a confirmação ESPEROU o lock do cancelamento e o viu (CONFIRMAR_RECIBO_CANCELADO); nada vinculado" \
  "$(grep -Eo 'CONFIRMAR_RECIBO_[A-Z_]+' "$TMP/s1b.out" | head -1)/$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.sales_orders WHERE id='$SO18'")/$BAR" \
  "CONFIRMAR_RECIBO_CANCELADO/-/ok"
# S2 confirmação (divergente) × reivindicação da edição: A confirma e segura sales_orders; B espera o lock da linha e
# SÓ ENTÃO lê a versão (comando seguinte, snapshot novo) e reivindica — a versão é a atual, então só o trigger de
# posse a barra (Codex r1 do código, P1-4: com a versão velha, 'pedido_alterado' passava sem o trigger).
read -r R19 D19 SO19 _ <<<"$(cenario 19)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8019 WHERE id='$SO19'" >/dev/null   # aba legada já gravou o PID
L19="$(leitura "$R19")"
( PGAPPNAME=s2a P -tA -q -c "BEGIN; $SS SELECT public.confirmar_recibo('$R19','$D19',8019,'N8019',31.00,'$ERP_AB'::jsonb,'{\"leitura_id\":\"$L19\"}','criado',NULL,NULL)->>'estado'; SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s2a.out" 2>&1 ) &
PA=$!
esperar_dormindo s2a || bad "S2-infra sessão A não chegou ao sleep"
( PGAPPNAME=s2b "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -v VERBOSITY=verbose -c "$SS SELECT 1 FROM public.sales_orders WHERE id='$SO19' FOR UPDATE; SELECT public.pedido_edicao_omie_reivindicar('$SO19', (SELECT updated_at FROM public.sales_orders WHERE id='$SO19'), gen_random_uuid());" > "$TMP/s2b.out" 2>&1 ) &
PB=$!
if esperar_bloqueada s2b; then BAR=ok; else BAR=sem_barreira; fi
wait "$PA" || true; wait "$PB" || true
S2B="$(grep -Eo 'EDICAO_RECIBO_PENDENTE|pedido_alterado|reivindicado|em_edicao' "$TMP/s2b.out" | head -1 || true)"
eq "S2 a reivindicação ESPEROU a confirmação e, com a versão ATUAL, não ganhou a posse sobre o PV divergente" \
  "$(head -1 "$TMP/s2a.out" | tr -d '[:space:]')/$S2B/$(val "SELECT count(*) FROM public.pedido_edicao_omie_tentativa WHERE sales_order_id='$SO19'")/$BAR" \
  "divergente/EDICAO_RECIBO_PENDENTE/0/ok"
# S3 confirmação × importador do gêmeo: A (importador) pega o advisory do gêmeo e depois atualiza a MESMA linha; B
# confirma o PV já local. B tem de esperar o advisory ANTES do lock da linha — senão linha→advisory × advisory→linha
# = 40P01 (Codex r1 do código, P1-2). Desfecho certo: A commita, B vê o pedido alterado e recusa — sem deadlock.
read -r R26 D26 SO26 _ <<<"$(cenario 26)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 8026 WHERE id='$SO26'" >/dev/null
L26="$(leitura "$R26")"
( PGAPPNAME=s3a P -tA -q -v VERBOSITY=verbose -c "BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('sales_orders.gemeo:oben:8026', 0)); SELECT pg_sleep(1.5); UPDATE public.sales_orders SET notes = 'importador' WHERE id='$SO26'; COMMIT;" > "$TMP/s3a.out" 2>&1 ) &
PA=$!
esperar_dormindo s3a || bad "S3-infra sessão A não chegou ao sleep"
( PGAPPNAME=s3b "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -v VERBOSITY=verbose -c "$SS SELECT public.confirmar_recibo('$R26','$D26',8026,'N8026',30.01,'$ERP_AB'::jsonb,'{\"leitura_id\":\"$L26\"}','criado',NULL,NULL)" > "$TMP/s3b.out" 2>&1 ) &
PB=$!
if esperar_bloqueada s3b; then BAR=ok; else BAR=sem_barreira; fi
wait "$PA" || true; wait "$PB" || true
S3D="$(cat "$TMP/s3a.out" "$TMP/s3b.out" | grep -c '40P01' || true)"
eq "S3 importador × confirmação: sem 40P01; o importador commitou; a confirmação viu o pedido alterado" \
  "$S3D/$(val "SELECT notes FROM public.sales_orders WHERE id='$SO26'")/$(grep -Eo 'CONFIRMAR_RECIBO_[A-Z_]+' "$TMP/s3b.out" | head -1)/$BAR" \
  "0/importador/CONFIRMAR_RECIBO_PEDIDO_ALTERADO/ok"

echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
