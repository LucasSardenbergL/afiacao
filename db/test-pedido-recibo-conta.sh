#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261203230000_pedido_recibo_por_conta.sql (recibo por conta do Novo Pedido, PR-A do 2.2)
# ║      bash db/test-pedido-recibo-conta.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-pedido-recibo-conta.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-pedido-recibo-conta.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   R  rascunho: criar/adotar/indeterminado/escolha explícita, comando idempotente, acesso.
# ║   P  preparar_envio: decisões, F1 (3.001 · 71.249 · 2.024 · 2.025 centavos), 7,1200≡7,12, multiconjunto, cor,
# ║      vínculo do cliente (Afiação = colacor_sc), contas pretendidas, chave OS v2 / v1 preservada.
# ║   T  invariantes na tabela: congelado (23514), ocupante único (23505), resolução só service (42501).
# ║   D  despacho/confirmação: confirmada/divergente/pendente, a orçar nunca confirmada, PID tardio, P0002,
# ║      atomicidade ATP+recibo, sales_orders.total = observado, encerramento.
# ║   E  resolver_recibo: sem_efeito só com prova, CAS, seq novo sob a MESMA chave.
# ║   S  duas conexões com BARREIRA (a 2ª sessão comprovadamente esperando lock): abertura×abertura;
# ║      EOF×novo despacho; confirmação×ATP legado (ordem de locks); OS aceita + EOF + visível depois.
# ║   A  ACL/RLS.
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5861}"
SLUG="pedido-recibo-conta"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
MIG_REAL="$REPO_ROOT/supabase/migrations/20261203230000_pedido_recibo_por_conta.sql"
MIG_F1="$REPO_ROOT/supabase/migrations/20261203000000_valor_da_linha_dono_unico.sql"
MIG_OS="$REPO_ROOT/supabase/migrations/20261121120002_afiacao_os_envio_reserva.sql"
FIX_ATP="$REPO_ROOT/db/fixtures/atp-confirmar-pv-prod-20261203.sql"
for f in "$MIG_REAL" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# ══════════════════════════════════════════════════════════════════
# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e
# cada sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde
# no controle e virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="sem_advisory:S1 sem_cas:S2 recibo_antes_do_atp:S3 chave_os_por_conteudo:S4
              recibo_fora_da_transacao:D12 aceita_so_pid:D8 arredondar_no_fim:P1 multiconjunto_por_sku:P5,D6
              sem_cor:P6,D7 sem_trim_scale:P3 sem_ocupante_unico:T3 sem_congelamento:T1 a_orcar_vira_zero:P11,D10
              sem_pid_tardio:D13 encerrado_adota:R8 resolucao_sem_servico:T4
              concluir_sem_versao:E3b chave_os_troca:D10c divergente_sem_total:D9b
              preparo_sem_reserva:P12b,D10 chave_os_troca_sem_efeito:S5 numero_chave_vence:D8c resolver_ignora_pid:E7 nasce_ligado:M3 insert_direto_ligado:M3"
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
# val: roda SQL e devolve a saída, ou "ERRO:<SQLSTATE>" — a SQLSTATE é o veredito do negativo (nunca "deu algum erro").
val() {
  local out rc=0
  out="$("$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -v VERBOSITY=verbose -c "$1" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then printf '%s' "$out"
  else printf 'ERRO:%s' "$(printf '%s\n' "$out" | grep -Eo '^(ERROR|ERRO):  [0-9A-Z]{5}' | head -1 | grep -Eo '[0-9A-Z]{5}$' || true)"; fi   # idioma do servidor: C ou pt_BR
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
# Barreira: a sessão $1 (application_name) está comprovadamente ESPERANDO lock (não só "começou").
esperar_bloqueada() {
  local n
  for _ in $(seq 1 200); do
    n="$(Pq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$1' AND wait_event_type = 'Lock'")"
    [ "$n" = "1" ] && return 0
    sleep 0.05
  done
  return 1
}
# A sessão $1 chegou ao pg_sleep (já detém o que pegou antes dele).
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
  sem_advisory)
    trocar "$MIG" "  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_vend::text || ':' || p_titular::text, 0));" \
      "  PERFORM pg_sleep(0.5);" ;;
  concluir_sem_versao)
    trocar "$MIG" "    UPDATE public.pedido_recibo_conta SET versao = versao + 1 WHERE id = v_rec;" "    NULL;" ;;
  chave_os_troca)
    trocar "$MIG" "  IF NEW.chave_integracao IS DISTINCT FROM OLD.chave_integracao" "  IF false AND NEW.chave_integracao IS DISTINCT FROM OLD.chave_integracao" ;;
  divergente_sem_total)
    trocar "$MIG" "  IF v_estado IN ('confirmada', 'divergente') AND v_valor IS NOT NULL AND v_o.sales_order_id IS NOT NULL THEN" \
      "  IF v_estado = 'confirmada' AND v_o.sales_order_id IS NOT NULL THEN" ;;
  sem_cas)
    trocar "$MIG" "    WHEN v_o.versao <> p_versao OR v_n <> p_despachos THEN 'cas_falhou'" "    WHEN false THEN 'cas_falhou'" ;;
  recibo_antes_do_atp)
    trocar "$MIG" "  SELECT account, sales_order_id, rascunho_id INTO v_acc, v_so, v_ras FROM public.pedido_recibo_conta WHERE id = p_recibo_id;" \
      "  SELECT account, sales_order_id, rascunho_id INTO v_acc, v_so, v_ras FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;" ;;
  chave_os_por_conteudo)
    trocar "$MIG" "    SELECT e.chave_integracao, e.omie_codigo_cliente INTO v_chave, v_cli_res" \
      "    SELECT 'OS_' || left(encode(sha256(convert_to(v_os::text || v_marca, 'UTF8')), 'hex'), 22), e.omie_codigo_cliente INTO v_chave, v_cli_res" ;;
  preparo_sem_reserva)
    trocar "$MIG" "    INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente)
      VALUES (v_os, private.recibo_chave_os_v2(v_os), 'recibo:preparo', v_cli)
      ON CONFLICT (order_id) DO NOTHING;" "    NULL;"
    trocar "$MIG" "      FROM public.afiacao_os_envio e WHERE e.order_id = v_os FOR UPDATE;" \
      "      FROM public.afiacao_os_envio e WHERE e.order_id = v_os FOR UPDATE; v_chave := COALESCE(v_chave, private.recibo_chave_os_v2(v_os)); v_cli_res := COALESCE(v_cli_res, v_cli);" ;;
  nasce_ligado)
    trocar "$MIG" "AS \$\$ SELECT false \$\$;" "AS \$\$ SELECT true \$\$;"
    trocar "$MIG" "  IF private.recibo_por_conta_habilitado() IS DISTINCT FROM false THEN" "  IF false THEN" ;;
  insert_direto_ligado)
    trocar "$MIG" "    IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN" "    IF false THEN" ;;
  numero_chave_vence)
    trocar "$MIG" "                   THEN v_o.erp_numero ELSE p_erp_numero END;" "                   THEN p_erp_numero ELSE p_erp_numero END;" ;;
  resolver_ignora_pid)
    trocar "$MIG" "            WHERE so.id = v_o.sales_order_id AND so.omie_pedido_id IS NOT NULL) THEN 'consultar'" \
      "            WHERE so.id = v_o.sales_order_id AND so.omie_pedido_id IS NOT NULL AND false) THEN 'consultar'" ;;
  chave_os_troca_sem_efeito)
    trocar "$MIG" "     AND EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = OLD.order_id) THEN" \
      "     AND EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = OLD.order_id AND o.estado <> 'sem_efeito') THEN" ;;
  recibo_fora_da_transacao)
    trocar "$MIG" "  UPDATE public.pedido_recibo_conta
     SET estado = v_estado," "  BEGIN UPDATE public.pedido_recibo_conta
     SET estado = v_estado,"
    trocar "$MIG" "         versao = versao + 1
   WHERE id = p_recibo_id;

  UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;

  -- Reimpressão" "         versao = versao + 1
   WHERE id = p_recibo_id; EXCEPTION WHEN OTHERS THEN NULL; END;

  UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;

  -- Reimpressão" ;;
  aceita_so_pid)
    trocar "$MIG" "    v_estado := 'despachada';                 -- erp_id conhecido, leitura inconclusiva: PENDENTE" \
      "    v_estado := 'confirmada'; v_valor := v_o.total_enviado;" ;;
  arredondar_no_fim)
    trocar "$MIG" "              THEN sum(public.valor_da_linha((e ->> 'quantidade')::numeric, (e ->> 'unitario')::numeric,
                                             (e ->> 'desconto')::numeric))" \
      "              THEN round(sum((e ->> 'quantidade')::numeric * (e ->> 'unitario')::numeric - (e ->> 'desconto')::numeric), 2)"
    # a âncora 30,01 da postcondição é OUTRA camada: neutralizada para medir a do total (uma camada por vez)
    trocar "$MIG" "unitario\":9.9974}]')) IS DISTINCT FROM 30.01" "unitario\":9.9974}]')) IS NULL" ;;
  multiconjunto_por_sku)
    trocar "$MIG" "  SELECT COALESCE(array_agg(k ORDER BY k), '{}'::text[])" "  SELECT COALESCE(array_agg(DISTINCT k ORDER BY k), '{}'::text[])" ;;
  sem_cor)
    trocar "$MIG" "    'cor', v_cor," "    'cor', NULL::text," ;;
  sem_trim_scale)
    trocar "$MIG" "  RETURN trim_scale(v_n);" "  RETURN v_n;"
    trocar "$MIG" "        IS DISTINCT FROM private.recibo_marca(private.recibo_linhas_canonicas('oben', '[{\"codigo\":7,\"quantidade\":1,\"unitario\":\"7.12\"}]'), '{}')" \
      "        IS NULL" ;;
  sem_ocupante_unico)
    trocar "$MIG" "CREATE UNIQUE INDEX IF NOT EXISTS pedido_recibo_conta_ocupante_uniq
  ON public.pedido_recibo_conta (rascunho_id, account) WHERE estado <> 'sem_efeito';" \
      "CREATE INDEX IF NOT EXISTS pedido_recibo_conta_ocupante_uniq
  ON public.pedido_recibo_conta (rascunho_id, account) WHERE estado <> 'sem_efeito';"
    trocar "$MIG" "                   AND indexdef LIKE '%UNIQUE%' AND indexdef LIKE '%sem_efeito%') THEN" \
      "                   AND indexdef LIKE '%sem_efeito%') THEN" ;;
  sem_congelamento)
    trocar "$MIG" "     OR NEW.linhas IS DISTINCT FROM OLD.linhas OR NEW.condicoes IS DISTINCT FROM OLD.condicoes" \
      "     OR NEW.condicoes IS DISTINCT FROM OLD.condicoes" ;;
  a_orcar_vira_zero)
    trocar "$MIG" "  SELECT CASE WHEN bool_and(jsonb_typeof(e -> 'unitario') = 'number')
              THEN sum(public.valor_da_linha((e ->> 'quantidade')::numeric, (e ->> 'unitario')::numeric," \
      "  SELECT CASE WHEN true
              THEN sum(public.valor_da_linha((e ->> 'quantidade')::numeric, COALESCE((e ->> 'unitario')::numeric, 0),"
    trocar "$MIG" "     OR private.recibo_total(private.recibo_linhas_canonicas('afiacao', '[{\"descricao\":\"faca\",\"quantidade\":1}]')) IS NOT NULL THEN" \
      "     THEN" ;;
  sem_pid_tardio)
    trocar "$MIG" "    IF v_pid_local IS NOT NULL AND v_pid_local <> p_erp_id THEN" "    IF false THEN" ;;
  encerrado_adota)
    trocar "$MIG" "    RETURN jsonb_build_object('decisao', 'escolha_explicita'," \
      "    RETURN jsonb_build_object('decisao', 'adotado', 'antes', 'escolha_explicita'," ;;
  resolucao_sem_servico)
    trocar "$MIG" "  IF NEW.estado IN ('confirmada', 'divergente', 'sem_efeito') AND auth.role() IS DISTINCT FROM 'service_role' THEN" \
      "  IF false THEN" ;;
  *) echo "INFRA: sabotagem desconhecida: $SAB"; exit 1 ;;
esac
[ -n "$SAB" ] && echo "  SABOTAGEM ATIVA em migration: $SAB"

# ══════════════════════════════════════════════════════════════════
# ZONA 1 — pré-requisitos (stubs do que a migration lê e não cria)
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
GRANT SELECT ON public.user_roles TO authenticated;   -- como em prod (a policy de staff lê user_roles)
CREATE FUNCTION public.has_role(_uid uuid, _r public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = public AS $$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _uid AND role = _r) $$;
CREATE SCHEMA private;
GRANT USAGE ON SCHEMA private TO authenticated, service_role;
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY, account text NOT NULL, checkout_id uuid, deleted_at timestamptz,
  items jsonb NOT NULL DEFAULT '[]', total numeric NOT NULL DEFAULT 0, status text NOT NULL DEFAULT 'rascunho',
  omie_pedido_id bigint, omie_numero_pedido text, omie_payload jsonb, omie_response jsonb);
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
SQL
P -q -f "$MIG_F1" >/dev/null 2>&1
P -q -f "$MIG_OS" >/dev/null 2>&1
P -q -1 -f "$FIX_ATP" >/dev/null
P -q -c "REVOKE ALL ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) FROM PUBLIC, anon, authenticated;
         GRANT EXECUTE ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) TO service_role;" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 2 — a MIGRATION REAL (transação do executor, como o db:aplicar)
# ══════════════════════════════════════════════════════════════════
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1; then ok "M1 migration aplica (postcondição verde)"
else bad "M1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -20; echo "PASS=$PASS  FAIL=$FAIL"; exit 1; fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1; then ok "M2 re-aplicar é idempotente"
else bad "M2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -10; fi
# A migration nasce DESLIGADA (o PR-B liga): nenhum recibo nasce, e a edge não lê recibo para despachar.
M3() { # $1 comando que tem de recusar; $2 prefixo da mensagem — SQLSTATE 55000 E a marca, sob SET ROLE service_role
  val "SET test.role='service_role'; SET ROLE service_role; DO \$m3\$ BEGIN $1; RAISE EXCEPTION 'M3_SEM_RECUSA'; EXCEPTION WHEN object_not_in_prerequisite_state THEN IF SQLSTATE <> '55000' OR NOT starts_with(SQLERRM, '$2: ') THEN RAISE; END IF; END \$m3\$; SELECT 'ok'"
}
M3P="$(M3 "PERFORM public.preparar_envio(gen_random_uuid(),'oben',ARRAY['oben'],'[]'::jsonb,NULL)" PREPARAR_ENVIO_DESLIGADO)"
M3R="$(M3 "PERFORM public.recibo_para_envio(gen_random_uuid())" RECIBO_PARA_ENVIO_DESLIGADO)"
M3I="$(M3 "INSERT INTO public.pedido_recibo_conta (rascunho_id, account, seq, chave_externa, linhas, marca, condicoes) VALUES (gen_random_uuid(),'oben',1,'PV_x','[]','m','{}')" RECIBO_DESLIGADO)"
if [ "$M3P/$M3R/$M3I" = "ok/ok/ok" ]; then ok "M3 nasce desligado: preparar_envio, recibo_para_envio e INSERT direto da service_role recusam (55000 + marca)"
else bad "M3 nasce desligado — veio [$M3P/$M3R/$M3I]"; fi
# Daqui em diante a prova exercita o caminho LIGADO (o que o PR-B habilita).
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT true \$\$" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — seeds
# ══════════════════════════════════════════════════════════════════
V=00000000-0000-0000-0000-0000000000a1     # vendedor (employee)
V2=00000000-0000-0000-0000-0000000000a2    # outro vendedor
C=00000000-0000-0000-0000-0000000000c1     # cliente (customer) — não escreve pedido
T=00000000-0000-0000-0000-0000000000b1     # titular com as 3 contas no mapa
T2=00000000-0000-0000-0000-0000000000b2    # titular só oben
T3=00000000-0000-0000-0000-0000000000b3    # titular para a corrida da 1ª abertura
P -q -c "INSERT INTO public.user_roles VALUES ('$V','employee'),('$V2','employee'),('$C','customer');
         INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES
           ('$T','oben',1001),('$T','colacor',2001),('$T','colacor_sc',3001),('$T2','oben',1002),('$T3','oben',1003);" >/dev/null
SV="SET test.uid='$V'; SET test.role='authenticated'; SET ROLE authenticated;"
SV2="SET test.uid='$V2'; SET test.role='authenticated'; SET ROLE authenticated;"
SC="SET test.uid='$C'; SET test.role='authenticated'; SET ROLE authenticated;"
SS="SET test.role='service_role'; SET ROLE service_role;"
abrir() { val "$SV SELECT public.abrir_ou_retomar_rascunho($1)"; }
campo() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print("null" if v is None else (json.dumps(v) if isinstance(v,(dict,list,bool)) else v))' "$1" "$2" 2>/dev/null || printf '%s' "$1"; }

# Linhas (JSON) — A=101, B=102
L_AB='[{"codigo":101,"quantidade":2,"unitario":10.0026},{"codigo":102,"quantidade":1,"unitario":9.9974}]'
L_BA='[{"codigo":102,"quantidade":1,"unitario":"9.9974"},{"codigo":101,"quantidade":2,"unitario":10.00260}]'
L_AAB='[{"codigo":101,"quantidade":1,"unitario":5},{"codigo":101,"quantidade":1,"unitario":5},{"codigo":102,"quantidade":1,"unitario":5}]'
L_ABB='[{"codigo":101,"quantidade":1,"unitario":5},{"codigo":102,"quantidade":1,"unitario":5},{"codigo":102,"quantidade":1,"unitario":5}]'
L_VERM='[{"codigo":301,"quantidade":1,"unitario":712.49,"cor":"Cor: 10 - VERMELHO"}]'
L_AZUL='[{"codigo":301,"quantidade":1,"unitario":712.49,"cor":"Cor: 20 - AZUL"}]'
L_7124='[{"codigo":401,"quantidade":100,"unitario":7.1249}]'
L_OS_ORCAR='[{"codigo":501,"quantidade":2,"unitario":10.121},{"descricao":"Faca especial","quantidade":1}]'

echo "── R: rascunho ──"
R1="$(abrir "'$T'")"; RID="$(campo "$R1" rascunho_id)"
eq "R1 1ª abertura sem candidatos cria" "$(campo "$R1" decisao)" "criado"
eq "R2 2ª abertura adota o MESMO rascunho" "$(campo "$(abrir "'$T'")" rascunho_id)" "$RID"
R3="$(abrir "'$T', true, NULL, 'cmd-novo-0001'")"; RID_N="$(campo "$R3" rascunho_id)"
eq "R3 'Novo pedido' com chave cria outro; repetir a chave devolve o mesmo" \
  "$(campo "$R3" decisao)/$(campo "$(abrir "'$T', true, NULL, 'cmd-novo-0001'")" rascunho_id)" "criado/$RID_N"
eq "R4 dois abertos sem id → indeterminado (nunca escolhe sozinho)" "$(campo "$(abrir "'$T'")" decisao)" "indeterminado"
eq "R5 cliente (customer) não abre rascunho" "$(val "$SC SELECT public.abrir_ou_retomar_rascunho('$T')")" "ERRO:42501"
eq "R6 retomar rascunho de outro vendedor" "$(val "$SV2 SELECT public.abrir_ou_retomar_rascunho('$T', false, '$RID')")" "ERRO:42501"
eq "R7 titular ausente" "$(val "$SV SELECT public.abrir_ou_retomar_rascunho(NULL)")" "ERRO:22023"
# O rascunho do 'Novo pedido' fica de lado (descartado) para os testes seguirem com 1 aberto.
P -q -c "UPDATE public.pedido_rascunho SET estado='descartado', encerrado_em=now() WHERE id='$RID_N'" >/dev/null

echo "── P: preparar_envio ──"
SO1=00000000-0000-0000-0000-00000000f001
SO2=00000000-0000-0000-0000-00000000f002
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SO1','oben','$RID'),('$SO2','colacor','$RID');" >/dev/null
prep() { val "$SV SELECT public.preparar_envio('$RID', '$1', $2, '$3'::jsonb, $4)"; }
CONTAS="ARRAY['oben','colacor','afiacao']"
P1="$(prep oben "$CONTAS" "$L_AB" "'$SO1'")"; REC1="$(campo "$P1" recibo_id)"
eq "P1 enviar oben: 2×10,0026 + 1×9,9974 = 30,01 (3.001 centavos, soma das linhas arredondadas)" \
  "$(campo "$P1" decisao)/$(campo "$P1" total_enviado)/$(campo "$P1" chave_externa)" "enviar/30.01/PV_$SO1"
P2="$(prep oben "$CONTAS" "$L_BA" "'$SO1'")"
eq "P2 permutação (e 10.00260 em texto) é o MESMO recibo, ainda sem despacho → enviar" \
  "$(campo "$P2" decisao)/$(campo "$P2" recibo_id)" "enviar/$REC1"
eq "P3 7,1200 ≡ 7,12 (marca)" "$(val "SELECT private.recibo_marca(private.recibo_linhas_canonicas('oben','[{\"codigo\":7,\"quantidade\":1,\"unitario\":7.1200}]'),'{}') = private.recibo_marca(private.recibo_linhas_canonicas('oben','[{\"codigo\":7,\"quantidade\":1,\"unitario\":\"7.12\"}]'),'{}')")" "t"
eq "P4 linhas diferentes com tentativa aberta → resolver_antes" "$(campo "$(prep oben "$CONTAS" "$L_AAB" "'$SO1'")" decisao)" "resolver_antes"
eq "P5 multiconjunto [A,A,B] × [A,B,B] diverge" "$(val "SELECT private.recibo_marca(private.recibo_linhas_canonicas('oben','$L_AAB'),'{}') = private.recibo_marca(private.recibo_linhas_canonicas('oben','$L_ABB'),'{}')")" "f"
eq "P6 vermelho × azul ao mesmo preço diverge" "$(val "SELECT private.recibo_marca(private.recibo_linhas_canonicas('oben','$L_VERM'),'{}') = private.recibo_marca(private.recibo_linhas_canonicas('oben','$L_AZUL'),'{}')")" "f"
eq "P7 100×7,1249 = 712,49 (71.249 centavos)" "$(val "SELECT private.recibo_total(private.recibo_linhas_canonicas('oben','$L_7124'))")" "712.49"
eq "P8 OS 2×10,121 = 20,24 e 2×10,124 = 20,25 (2.024 / 2.025 centavos)" \
  "$(val "SELECT private.recibo_total(private.recibo_linhas_canonicas('afiacao','[{\"codigo\":5,\"quantidade\":2,\"unitario\":10.121}]')) || '/' || private.recibo_total(private.recibo_linhas_canonicas('afiacao','[{\"codigo\":5,\"quantidade\":2,\"unitario\":10.124}]'))")" "20.24/20.25"
eq "P9 sales_order de outro rascunho/conta → 22023" "$(prep oben "$CONTAS" "$L_AB" "'$SO2'")" "ERRO:22023"
eq "P10 contas pretendidas mudaram → indeterminado" "$(campo "$(prep colacor "ARRAY['oben','colacor']" "$L_AB" "'$SO2'")" motivo)" "contas_mudaram"
eq "P11 OS a orçar: total NULL, incompleto (ausente ≠ zero)" \
  "$(campo "$(prep afiacao "$CONTAS" "$L_OS_ORCAR" NULL)" total_enviado)/$(val "SELECT total_completo FROM public.pedido_recibo_conta WHERE rascunho_id='$RID' AND account='afiacao'")" "null/f"
eq "P12 chave da OS v2 = hash fixo do order_id" \
  "$(val "SELECT chave_externa = private.recibo_chave_os_v2('$RID') FROM public.pedido_recibo_conta WHERE rascunho_id='$RID' AND account='afiacao'")" "t"
eq "P12b a reserva da OS nasce no preparo com a chave do recibo; o INSERT legado da v1 depois disso não a troca" \
  "$(val "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente) SELECT '$RID', 'OS_legado_v1', 'legado', cliente_conta FROM public.pedido_recibo_conta WHERE rascunho_id='$RID' AND account='afiacao' ON CONFLICT (order_id) DO NOTHING; SELECT chave_integracao = private.recibo_chave_os_v2('$RID') FROM public.afiacao_os_envio WHERE order_id='$RID'")" "t"
eq "P13 outro vendedor → 42501" "$(val "$SV2 SELECT public.preparar_envio('$RID','oben',$CONTAS,'$L_AB'::jsonb,'$SO1')")" "ERRO:42501"
eq "P14 PV com unitário 0 → 22023" "$(prep oben "$CONTAS" '[{"codigo":101,"quantidade":1,"unitario":0}]' "'$SO1'")" "ERRO:22023"
# Titular sem vínculo na conta: T2 só tem oben.
R_T2="$(campo "$(abrir "'$T2'")" rascunho_id)"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('00000000-0000-0000-0000-00000000f0c2','colacor','$R_T2')" >/dev/null
eq "P15 sem vínculo do titular na conta → indeterminado" \
  "$(campo "$(val "$SV SELECT public.preparar_envio('$R_T2','colacor',ARRAY['colacor'],'$L_AB'::jsonb,'00000000-0000-0000-0000-00000000f0c2')")" motivo)" "sem_vinculo_cliente"
eq "P16 cliente da conta gravado no rascunho (Afiação = colacor_sc)" \
  "$(val "SELECT cliente_oben || '/' || cliente_colacor_sc || '/' || coalesce(cliente_colacor::text,'-') FROM public.pedido_rascunho WHERE id='$RID'")" "1001/3001/-"

echo "── T: invariantes na tabela ──"
eq "T1 conteúdo congelado (UPDATE linhas, até como service_role)" \
  "$(val "$SS UPDATE public.pedido_recibo_conta SET linhas = '$L_AAB'::jsonb, versao = versao + 1 WHERE id='$REC1'")" "ERRO:23514"
eq "T2 authenticated não escreve na tabela" "$(val "$SV UPDATE public.pedido_recibo_conta SET versao = versao + 1 WHERE id='$REC1'")" "ERRO:42501"
eq "T3 2ª tentativa ocupando (rascunho, conta) → 23505" \
  "$(val "$SS INSERT INTO public.pedido_recibo_conta (rascunho_id, account, seq, chave_externa, sales_order_id, cliente_conta, linhas, marca, total_enviado, total_completo) SELECT rascunho_id, account, 2, chave_externa, sales_order_id, cliente_conta, linhas, marca, total_enviado, total_completo FROM public.pedido_recibo_conta WHERE id='$REC1'")" "ERRO:23505"
eq "T4 resolução (sem_efeito) fora do service_role → 42501" \
  "$(val "UPDATE public.pedido_recibo_conta SET estado='sem_efeito', versao = versao + 1 WHERE id='$REC1'")" "ERRO:42501"
eq "T5 total fora da F1 no INSERT → 23514" \
  "$(val "$SS INSERT INTO public.pedido_recibo_conta (rascunho_id, account, seq, chave_externa, sales_order_id, cliente_conta, linhas, marca, total_enviado, total_completo) SELECT rascunho_id, 'colacor', 1, 'PV_$SO2', '$SO2', 2001, linhas, marca, 30.00, true FROM public.pedido_recibo_conta WHERE id='$REC1'")" "ERRO:23514"
eq "T6 confirmada com valor ≠ total → 23514 (CHECK)" \
  "$(val "$SS UPDATE public.pedido_recibo_conta SET estado='confirmada', erp_id=1, valor_observado=30.00, prova='{}', confirmada_em=now(), versao=versao+1 WHERE id='$REC1'")" "ERRO:23514"

echo "── D: despacho e confirmação ──"
eq "D1 registrar_despacho só service_role" "$(val "$SV SELECT public.registrar_despacho('$REC1')")" "ERRO:42501"
DSP1="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC1')")" despacho_id)"
eq "D2 despacho gravado e tentativa despachada" "$(val "SELECT estado || '/' || (SELECT count(*) FROM public.pedido_recibo_despacho WHERE recibo_id='$REC1') FROM public.pedido_recibo_conta WHERE id='$REC1'")" "despachada/1"
eq "D2b mesmo carrinho com despacho → reenviar_mesma (mesma chave)" "$(campo "$(prep oben "$CONTAS" "$L_AB" "'$SO1'")" decisao)" "reenviar_mesma"
ERP_AB='[{"codigo":102,"quantidade":1,"unitario":9.9974},{"codigo":101,"quantidade":2,"unitario":10.0026}]'
conf() { # $1 recibo $2 despacho $3 pid $4 valor $5 linhas(ou NULL)
  val "$SS SELECT public.confirmar_recibo('$1','$2',$3,'N$3',$4,$5,'{\"lido\":true}','criado',NULL,NULL)"; }
D3="$(conf "$REC1" "$DSP1" 7001 30.01 "'$ERP_AB'::jsonb")"
eq "D3 linhas iguais (permutação) e valor = total ao centavo → confirmada" "$(campo "$D3" estado)" "confirmada"
eq "D3b write-back na mesma transação: PID, status e total observado em sales_orders" \
  "$(val "SELECT omie_pedido_id || '/' || status || '/' || total FROM public.sales_orders WHERE id='$SO1'")" "7001/enviado/30.01"
eq "D4 reconfirmar o mesmo documento (resposta perdida) devolve o gravado" "$(campo "$(conf "$REC1" "$DSP1" 7001 30.01 "'$ERP_AB'::jsonb")" ja_resolvida)" "true"
eq "D5 confirmada × outro PID → 23514" "$(conf "$REC1" "$DSP1" 7999 30.01 "'$ERP_AB'::jsonb")" "ERRO:23514"
eq "D5b carrinho igual ao confirmado → ja_enviado; outro → ja_enviado_diverge" \
  "$(campo "$(prep oben "$CONTAS" "$L_AB" "'$SO1'")" decisao)/$(campo "$(prep oben "$CONTAS" "$L_ABB" "'$SO1'")" decisao)" "ja_enviado/ja_enviado_diverge"
eq "D5c registrar despacho em tentativa confirmada → recusa (nenhuma chamada externa)" "$(val "$SS SELECT public.registrar_despacho('$REC1')")" "ERRO:55000"

# Fábrica de cenários: rascunho próprio (titular T), uma conta oben, despachado.
cenario() { # $1 linhas, $2 nº do cenário (único) → ecoa "recibo despacho so rascunho"
  local N="$2" so r rec dsp
  so="00000000-0000-0000-0000-0000000e$(printf '%04d' "$N")"
  r="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-cenario-$N')")" rascunho_id)"
  P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$so','oben','$r')" >/dev/null
  rec="$(campo "$(val "$SV SELECT public.preparar_envio('$r','oben',ARRAY['oben'],'$1'::jsonb,'$so')")" recibo_id)"
  dsp="$(campo "$(val "$SS SELECT public.registrar_despacho('$rec')")" despacho_id)"
  echo "$rec $dsp $so $r"
}
read -r RA DA _ _ <<<"$(cenario "$L_AAB" 1)"
eq "D6 ERP [A,B,B] × recibo [A,A,B] → divergente" "$(campo "$(conf "$RA" "$DA" 7101 15.00 "'$L_ABB'::jsonb")" estado)" "divergente"
read -r RB DB _ _ <<<"$(cenario "$L_VERM" 2)"
eq "D7 ERP azul × recibo vermelho ao mesmo preço → divergente" "$(campo "$(conf "$RB" "$DB" 7102 712.49 "'$L_AZUL'::jsonb")" estado)" "divergente"
read -r RC DC SOC _ <<<"$(cenario "$L_AB" 3)"
eq "D8 leitura inconclusiva (sem linhas/valor) → fica despachada com o PID (pendente)" \
  "$(campo "$(conf "$RC" "$DC" 7103 NULL NULL)" estado)/$(val "SELECT erp_id FROM public.pedido_recibo_conta WHERE id='$RC'")" "despachada/7103"
eq "D8b ...e o total de sales_orders NÃO vira valor confirmado" "$(val "SELECT total FROM public.sales_orders WHERE id='$SOC'")" "0"
DC2="$(campo "$(val "$SS SELECT public.registrar_despacho('$RC')")" despacho_id)"
D8C="$(val "$SS SELECT public.confirmar_recibo('$RC','$DC2',7103,'PV_$SOC',30.01,'$ERP_AB'::jsonb,'{}','duplicidade',NULL,NULL)")"
eq "D8c 2ª aba confirma o MESMO PID com a chave como número → o número já gravado vence (recibo, sales_orders, resposta)" \
  "$(val "SELECT erp_numero FROM public.pedido_recibo_conta WHERE id='$RC'")/$(val "SELECT omie_numero_pedido FROM public.sales_orders WHERE id='$SOC'")/$(campo "$D8C" erp_numero)" "N7103/N7103/N7103"
read -r RD DD SOD _ <<<"$(cenario "$L_AB" 4)"
eq "D9 mesmas linhas, outro valor no ERP → divergente" "$(campo "$(conf "$RD" "$DD" 7104 30.00 "'$ERP_AB'::jsonb")" estado)" "divergente"
eq "D9b divergente com leitura válida: sales_orders.total = o OBSERVADO (não o antigo)" "$(val "SELECT total FROM public.sales_orders WHERE id='$SOD'")" "30.00"
# OS a orçar: confirmação com linhas iguais nunca confirma.
REC_OS="$(val "SELECT id FROM public.pedido_recibo_conta WHERE rascunho_id='$RID' AND account='afiacao'")"
DSP_OS="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC_OS')")" despacho_id)"
eq "D10 OS parcialmente a orçar com linhas iguais → despachada (nunca confirmada)" \
  "$(campo "$(val "$SS SELECT public.confirmar_recibo('$REC_OS','$DSP_OS',8001,'OS-1',20.24,'[{\"codigo\":501,\"quantidade\":2,\"unitario\":10.121},{\"descricao\":\"Faca especial\",\"quantidade\":1,\"unitario\":0}]','{}','criado')")" estado)" "despachada"
eq "D10b vínculo da OS gravado na reserva (mesma transação)" \
  "$(val "SELECT omie_codigo_os || '/' || desfecho FROM public.afiacao_os_envio WHERE order_id='$RID'")" "8001/incluida"
eq "D10c com recibo vivo, a reabertura legada não troca a chave da reserva da OS" \
  "$(val "UPDATE public.afiacao_os_envio SET chave_integracao='OS_legado_v1_outra' WHERE order_id='$RID' RETURNING 1")" "ERRO:23514"
eq "D10d recibo_para_envio expõe o dono do rascunho (gate do vendedor na edge)" \
  "$([ "$(campo "$(val "$SS SELECT public.recibo_para_envio('$REC_OS')")" vendedor_id)" != "null" ] && echo sim || echo nao)" "sim"
# P0002 preservado: a linha local trocou de conta → o write-back não casa 1 linha → nada gravado.
read -r RE DE SOE _ <<<"$(cenario "$L_AB" 5)"
P -q -c "UPDATE public.sales_orders SET account='colacor' WHERE id='$SOE'" >/dev/null
eq "D11 write-back sem linha → P0002 e a tentativa segue sem PID" \
  "$(conf "$RE" "$DE" 7105 30.01 "'$ERP_AB'::jsonb")/$(val "SELECT coalesce(erp_id::text,'-') || '/' || estado FROM public.pedido_recibo_conta WHERE id='$RE'")" "ERRO:P0002/-/despachada"
# Atomicidade: falha DEPOIS do write-back ATP e ANTES do recibo desfaz os dois.
read -r RF DF SOF _ <<<"$(cenario "$L_AB" 6)"
P -q <<'SQL' >/dev/null
CREATE FUNCTION public._falha_injetada() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF current_setting('test.falhar_recibo', true) = '1' AND NEW.estado IS DISTINCT FROM OLD.estado THEN
    RAISE EXCEPTION 'falha injetada no recibo' USING ERRCODE = 'XX001';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_zz_falha_injetada BEFORE UPDATE ON public.pedido_recibo_conta
  FOR EACH ROW EXECUTE FUNCTION public._falha_injetada();
SQL
R_D12="$(val "SET test.falhar_recibo='1'; $SS SELECT public.confirmar_recibo('$RF','$DF',7106,'N7106',30.01,'$ERP_AB'::jsonb,'{}','criado',NULL,NULL)")"
eq "D12 falha entre write-back ATP e recibo desfaz AMBOS (PV local sem PID, recibo despachada)" \
  "$(val "SELECT coalesce(omie_pedido_id::text,'-') FROM public.sales_orders WHERE id='$SOF'")/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$RF'")/${R_D12:0:4}" "-/despachada/ERRO"
P -q -c "DROP TRIGGER trg_zz_falha_injetada ON public.pedido_recibo_conta" >/dev/null
# PID tardio: a linha local já aponta para outro PV.
read -r RG DG SOG _ <<<"$(cenario "$L_AB" 7)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 7200 WHERE id='$SOG'" >/dev/null
eq "D13 PID tardio diferente não sobrescreve → 23514" \
  "$(conf "$RG" "$DG" 7201 30.01 "'$ERP_AB'::jsonb")/$(val "SELECT omie_pedido_id FROM public.sales_orders WHERE id='$SOG'")" "ERRO:23514/7200"
# Encerramento: rascunho com uma conta só, confirmada → encerrado; abrir sem id → escolha explícita.
read -r RH DH _ R_H <<<"$(cenario "$L_AB" 8)"
conf "$RH" "$DH" 7300 30.01 "'$ERP_AB'::jsonb" >/dev/null
eq "D14 todas as contas confirmadas → rascunho encerrado" "$(val "SELECT estado FROM public.pedido_rascunho WHERE id='$R_H'")" "encerrado"
P -q -c "UPDATE public.pedido_rascunho SET estado='descartado', encerrado_em=now() WHERE vendedor_id='$V' AND titular_user_id='$T' AND estado='aberto'" >/dev/null
eq "R8 sem aberto e com encerrado → escolha explícita (não adota, não cria)" \
  "$(campo "$(abrir "'$T'")" decisao)/$(val "SELECT count(*) FROM public.pedido_rascunho WHERE vendedor_id='$V' AND titular_user_id='$T' AND estado='aberto'")" "escolha_explicita/0"

echo "── E: resolver_recibo ──"
read -r RI DI SOI R_I <<<"$(cenario "$L_AB" 9)"
V_I="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$RI'")"
eq "E1 despacho em voo (sem conclusão) nunca vira ausência" "$(campo "$(val "$SS SELECT public.resolver_recibo('$RI',$V_I,1,'ausente_eof')")" resultado)" "despacho_em_voo"
val "$SS SELECT public.concluir_despacho('$DI','erro_transporte')" >/dev/null
eq "E3b EOF lido com o despacho EM VOO não passa no CAS depois que ele fecha" "$(campo "$(val "$SS SELECT public.resolver_recibo('$RI',$V_I,1,'ausente_eof')")" resultado)" "cas_falhou"
V_I="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$RI'")"
eq "E2 consulta inconclusiva → consultar (timeout ≠ ausência)" "$(campo "$(val "$SS SELECT public.resolver_recibo('$RI',$V_I,1,'inconclusiva')")" resultado)" "consultar"
eq "E3 CAS com versão velha → cas_falhou" "$(campo "$(val "$SS SELECT public.resolver_recibo('$RI',$((V_I-1)),1,'ausente_eof')")" resultado)" "cas_falhou"
eq "E4 todos os despachos terminais + EOF + CAS → sem_efeito" "$(campo "$(val "$SS SELECT public.resolver_recibo('$RI',$V_I,1,'ausente_eof')")" resultado)" "sem_efeito"
E5="$(val "$SV SELECT public.preparar_envio('$R_I','oben',ARRAY['oben'],'$L_ABB'::jsonb,'$SOI')")"
eq "E5 depois do sem_efeito: conteúdo novo = seq 2 sob a MESMA chave" "$(campo "$E5" decisao)/$(campo "$E5" seq)/$(campo "$E5" chave_externa)" "enviar/2/PV_$SOI"
R_E7="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-e7-pid-local')")" rascunho_id)"
SO_E7="00000000-0000-0000-0000-0000000e7777"
P -q -c "INSERT INTO public.sales_orders (id, account, checkout_id) VALUES ('$SO_E7','oben','$R_E7')" >/dev/null
REC_E7="$(campo "$(val "$SV SELECT public.preparar_envio('$R_E7','oben',ARRAY['oben'],'$L_AB'::jsonb,'$SO_E7')")" recibo_id)"
P -q -c "UPDATE public.sales_orders SET omie_pedido_id = 7777 WHERE id='$SO_E7'" >/dev/null   # aba sem recibo enviou
eq "E7 zero despachos mas PV já vinculado na linha local → consultar (nunca sem_efeito)" \
  "$(campo "$(val "$SS SELECT public.resolver_recibo('$REC_E7',1,0,'ausente_eof')")" resultado)" "consultar"
eq "E6 resolver só service_role" "$(val "$SV SELECT public.resolver_recibo('$RI',1,1,'ausente_eof')")" "ERRO:42501"
read -r RJ _ _ _ <<<"$(cenario "$L_AB" 10)"
P -q -c "SET test.role='service_role'; UPDATE public.pedido_recibo_conta SET erp_id=7400, versao=versao+1 WHERE id='$RJ'" >/dev/null
val "$SS SELECT public.concluir_despacho(id,'erro_transporte') FROM public.pedido_recibo_despacho WHERE recibo_id='$RJ'" >/dev/null
V_J="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$RJ'")"
eq "E7 com erp_id conhecido a única ação é consultar" "$(campo "$(val "$SS SELECT public.resolver_recibo('$RJ',$V_J,1,'ausente_eof')")" resultado)" "consultar"

echo "── S: duas conexões com barreira ──"
# S1 abertura × abertura do MESMO (vendedor, titular): A segura o advisory com o INSERT não comitado.
( PGAPPNAME=s1a P -tA -q -c "BEGIN; $SV SELECT public.abrir_ou_retomar_rascunho('$T3'); SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s1a.out" 2>&1 ) &
PA=$!
esperar_dormindo s1a || bad "S1-infra sessão A não chegou ao sleep"
( PGAPPNAME=s1b P -tA -q -c "$SV SELECT public.abrir_ou_retomar_rascunho('$T3');" > "$TMP/s1b.out" 2>&1 ) &
PB=$!
if [ "$SAB" = "sem_advisory" ]; then sleep 0.2; BAR=ok; elif esperar_bloqueada s1b; then BAR=ok; else BAR=sem_barreira; fi
wait "$PA" || true; wait "$PB" || true
eq "S1 duas aberturas simultâneas → 1 rascunho; a 2ª ESPEROU o lock e adotou o da 1ª" \
  "$(val "SELECT count(*) FROM public.pedido_rascunho WHERE vendedor_id='$V' AND titular_user_id='$T3'")/$(grep -o '"decisao": "[a-z_]*"' "$TMP/s1b.out" | head -1 | cut -d'"' -f4)/$BAR" "1/adotado/ok"

# S2 consulta de ausência (EOF) × novo despacho: A registra outro despacho (e ele falha rápido) e segura o lock do recibo.
read -r RK DK _ _ <<<"$(cenario "$L_AB" 11)"
val "$SS SELECT public.concluir_despacho('$DK','erro_transporte')" >/dev/null
V_K="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$RK'")"   # o que a edge leu ANTES de consultar o ERP
( PGAPPNAME=s2a P -tA -q -c "BEGIN; $SS SELECT public.concluir_despacho((public.registrar_despacho('$RK')->>'despacho_id')::uuid,'erro_transporte'); SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s2a.out" 2>&1 ) &
PA=$!
esperar_dormindo s2a || bad "S2-infra sessão A não chegou ao sleep"
( PGAPPNAME=s2b P -tA -q -c "$SS SELECT public.resolver_recibo('$RK',$V_K,1,'ausente_eof')->>'resultado';" > "$TMP/s2b.out" 2>&1 ) &
PB=$!
if esperar_bloqueada s2b; then BAR=ok; else BAR=sem_barreira; fi
wait "$PA" || true; wait "$PB" || true
eq "S2 EOF lido antes de um novo despacho NÃO vira sem_efeito (CAS por nº de despachos)" \
  "$(tr -d '[:space:]' < "$TMP/s2b.out")/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$RK'")/$BAR" "cas_falhou/despachada/ok"

# S3 confirmação × ATP legado: o reservar_estoque segura atp:checkout; a confirmação espera NO ATP, sem travar o recibo
# (um despacho do mesmo recibo segue livre) — a ordem global é checkout → SKUs → recibo.
read -r RL DL SOL R_L <<<"$(cenario "$L_AB" 12)"
P -q -c "INSERT INTO public.estoque_reservas (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id, expira_em) VALUES ('oben',101,2,'$R_L','$SOL',now()+interval '1 day')" >/dev/null
( PGAPPNAME=s3a P -tA -q -c "BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('atp:checkout:$R_L', 0)); SELECT pg_sleep(2); COMMIT;" > /dev/null 2>&1 ) &
PA=$!
esperar_dormindo s3a || bad "S3-infra sessão A não chegou ao sleep"
( PGAPPNAME=s3b P -tA -q -c "$SS SELECT public.confirmar_recibo('$RL','$DL',7500,'N7500',30.01,'$ERP_AB'::jsonb,'{}','criado',NULL,NULL)->>'estado';" > "$TMP/s3b.out" 2>&1 ) &
PB=$!
if esperar_bloqueada s3b; then BAR=ok; else BAR=sem_barreira; fi
S3C="$(val "SET lock_timeout='700ms'; $SS SELECT (public.registrar_despacho('$RL')->>'despachos')")"
wait "$PA" || true; wait "$PB" || true
eq "S3 confirmação espera o ATP sem segurar o recibo; depois confirma" \
  "$S3C/$(tr -d '[:space:]' < "$TMP/s3b.out")/$BAR" "2/confirmada/ok"

# S4 OS: inclusão aceita cuja resposta se perdeu + EOF em N+1 (antes de ficar visível) + visível depois →
# uma OS só: o seq novo nasce sob a MESMA chave, então o reenvio cai na duplicidade e reconcilia (divergente).
R_S4="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-s4-os-0001')")" rascunho_id)"
OS1='[{"codigo":501,"quantidade":1,"unitario":30}]'
OS2='[{"codigo":501,"quantidade":2,"unitario":30}]'
REC_S4="$(campo "$(val "$SV SELECT public.preparar_envio('$R_S4','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)")" recibo_id)"
D_S4="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC_S4')")" despacho_id)"
val "$SS SELECT public.concluir_despacho('$D_S4','erro_transporte')" >/dev/null                 # resposta perdida
V_S4="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$REC_S4'")"
val "$SS SELECT public.resolver_recibo('$REC_S4',$V_S4,1,'ausente_eof')" >/dev/null           # EOF: ainda não visível
S4N="$(val "$SV SELECT public.preparar_envio('$R_S4','afiacao',ARRAY['afiacao'],'$OS2'::jsonb,NULL)")"
REC_S4B="$(campo "$S4N" recibo_id)"
D_S4B="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC_S4B')")" despacho_id)"
# a OS da 1ª inclusão aparece; o IncluirOS do seq 2 (mesma chave) é duplicidade → confirma contra o que o ERP TEM
S4C="$(val "$SS SELECT public.confirmar_recibo('$REC_S4B','$D_S4B',8100,'OS-81',30.00,'$OS1'::jsonb,'{}','duplicidade')->>'estado'")"
eq "S4 uma OS só: seq 2 sob a MESMA chave, 1 reserva, reconcilia como divergente" \
  "$(val "SELECT count(DISTINCT chave_externa) FROM public.pedido_recibo_conta WHERE rascunho_id='$R_S4'")/$(val "SELECT count(*) FROM public.afiacao_os_envio WHERE order_id='$R_S4'")/$S4C" "1/1/divergente"
# S5 OS: só há o recibo sem_efeito (EOF antes de a 1ª OS ficar visível) → a chave da reserva ainda não muda.
R_S5="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-s5-os-0001')")" rascunho_id)"
REC_S5="$(campo "$(val "$SV SELECT public.preparar_envio('$R_S5','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)")" recibo_id)"
D_S5="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC_S5')")" despacho_id)"
val "$SS SELECT public.concluir_despacho('$D_S5','erro_transporte')" >/dev/null
V_S5="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$REC_S5'")"
val "$SS SELECT public.resolver_recibo('$REC_S5',$V_S5,1,'ausente_eof')" >/dev/null
eq "S5 recibo só sem_efeito: a reabertura legada ainda não troca a chave da reserva (a 1ª OS pode aparecer)" \
  "$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC_S5'")/$(val "UPDATE public.afiacao_os_envio SET chave_integracao='OS_legado_v1_outra' WHERE order_id='$R_S5' RETURNING 1")" "sem_efeito/ERRO:23514"

echo "── A: ACL/RLS ──"
eq "A1 anon não executa abrir/preparar" \
  "$(val "SELECT has_function_privilege('anon','public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)','EXECUTE') OR has_function_privilege('anon','public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)','EXECUTE')")" "f"
eq "A2 authenticated não executa confirmar_recibo (só service_role)" \
  "$(val "$SV SELECT public.confirmar_recibo('$RL','$DL',7500,'N',30.01,NULL,'{}','criado',NULL,NULL)")" "ERRO:42501"
eq "A3 staff lê os recibos; cliente lê 0" \
  "$(val "$SV SELECT (count(*) > 0)::text FROM public.pedido_recibo_conta")/$(val "$SC SELECT count(*) FROM public.pedido_recibo_conta")" "true/0"

echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
