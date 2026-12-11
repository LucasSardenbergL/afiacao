#!/usr/bin/env bash
# Prova PG17 do PR-5 do Canal WhatsApp — aviso de status de pedido (migration
# 20261211140000_whatsapp_status_pedido.sql), com FALSIFICAÇÃO e controle verde na mesma invocação.
#
# O que ela assevera:
#  • trigger: INSERT/UPDATE para 'faturado' grava 1 evento por (account, omie_pedido_id, estado);
#    reconciliação que regrava o MESMO status não toca; gêmeo (2ª linha do mesmo PV) não duplica nem
#    reinicia; reentrada de pendente reinicia a carência; excluído/sem PV não grava;
#  • o trigger NUNCA derruba a escrita do pedido (falha do INSERT do evento vira WARNING);
#  • RPC: dormente não escreve nem devolve; gate vermelho desfaz a liberação; a 1ª liberação corta
#    (nada do acumulado sai — expira 'antes_da_liberacao'); >24h expira; carência de 15 min;
#    reivindicação com token não se repete em 10 min e é retomada depois; status_atual soma os
#    gêmeos (divergente/excluido); telefone só do consentimento vigente; idade em dias de SP;
#  • ACL: anon/authenticated não executam a RPC; staff lê o ledger, cliente não; ninguém do
#    cliente escreve; consentimento vigente é único por cliente×finalidade.
# Migrations aplicadas com `-1` (transação única, como o `bun run db:aplicar`).
#
# Rode:  bash db/test-whatsapp-status-pedido.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5471}"
SLUG="wa-status-pedido"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

MIG="$REPO_ROOT/supabase/migrations/20261211140000_whatsapp_status_pedido.sql"
SAB_DIR="$(mktemp -d "/tmp/sab-${SLUG}.XXXXXX")"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB_DIR"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
-- Supabase: objeto novo em public nasce ABERTO (tabela e função) — o ACL da migration tem de fechar.
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS private;

-- Pré-requisitos (só o que a migration lê; tipos/colunas iguais aos de prod, medidos via psql-ro).
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, name text, phone text);
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_user_id uuid, status text, account text, omie_pedido_id bigint,
  omie_numero_pedido text, order_date_kpi date, deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);
SQL

P -q -1 -f "$MIG"
# Re-aplicar é no-op (idempotência; o founder pode colar 2×).
P -q -1 -f "$MIG"
echo "═══ migration aplicada 2× (PG17 :$PORT) ═══"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }

# Usuários fixos: cliente C1 (com nome), staff S, cliente-intruso X.
C1=11111111-1111-1111-1111-111111111111
S=22222222-2222-2222-2222-222222222222
X=33333333-3333-3333-3333-333333333333
P -q <<SQL
INSERT INTO auth.users (id) VALUES ('$C1'), ('$S'), ('$X');
INSERT INTO public.profiles (user_id, name, phone) VALUES ('$C1', 'Marcenaria Exemplo', '(37) 3222-0000');
INSERT INTO public.user_roles VALUES ('$S', 'employee'), ('$X', 'customer'), ('$C1', 'customer');
SQL

reset() {
  P -q <<'SQL'
TRUNCATE public.whatsapp_status_pedido_eventos, public.sales_orders, public.whatsapp_consentimentos;
UPDATE public.whatsapp_status_pedido_config SET ativo = false, liberado_em = NULL WHERE id;
SQL
}
# RPC como service_role (o caminho da edge).
rpc() { Pq -c "SET ROLE service_role; SELECT count(*) FROM public.whatsapp_status_pedido_reivindicar($1, ${2:-10});"; }
n_ev() { Pq -c "SELECT count(*) FROM public.whatsapp_status_pedido_eventos ${1:-}"; }

# ───────────────────────── checagens (cada uma: 0 = verde) ─────────────────────────
# Cada uma monta o próprio estado e devolve 0/1, para servir tanto à suíte quanto à falsificação.

ck_insert_faturado() {
  reset
  P -q -c "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido, order_date_kpi) VALUES ('$C1','faturado','oben',100,'N100',current_date)"
  [ "$(n_ev "WHERE account='oben' AND omie_pedido_id=100 AND estado='faturado' AND status_anterior IS NULL AND desfecho IS NULL")" = 1 ]
}

ck_update_para_faturado() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('importado','oben',101)"
  [ "$(n_ev)" = 0 ] || return 1
  P -q -c "UPDATE public.sales_orders SET status='separacao' WHERE omie_pedido_id=101"
  [ "$(n_ev)" = 0 ] || return 1
  P -q -c "UPDATE public.sales_orders SET status='faturado' WHERE omie_pedido_id=101"
  [ "$(n_ev "WHERE omie_pedido_id=101 AND status_anterior='separacao'")" = 1 ]
}

# Reconciliação que regrava o MESMO status não reinicia a carência (o WHEN barra antes da função).
ck_mesmo_status_nao_toca() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','oben',102)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '1 hour'"
  P -q -c "UPDATE public.sales_orders SET status='faturado' WHERE omie_pedido_id=102"
  [ "$(n_ev "WHERE observado_em < now() - interval '50 minutes'")" = 1 ]
}

ck_gemeo_nao_duplica() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','colacor',103)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '1 hour'"
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','colacor',103)"
  # mesmo nº de PV em OUTRA conta é outro pedido
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','oben',103)"
  [ "$(n_ev "WHERE account='colacor'")" = 1 ] && [ "$(n_ev "WHERE account='colacor' AND observado_em < now() - interval '50 minutes'")" = 1 ] \
    && [ "$(n_ev "WHERE account='oben'")" = 1 ]
}

ck_reentrada() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','oben',104), ('faturado','oben',105)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '1 hour'"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET desfecho='pulado', desfecho_em=now() WHERE omie_pedido_id=105"
  P -q -c "UPDATE public.sales_orders SET status='cancelado' WHERE omie_pedido_id IN (104,105)"
  P -q -c "UPDATE public.sales_orders SET status='faturado'  WHERE omie_pedido_id IN (104,105)"
  # pendente reinicia; decidido não muda
  [ "$(n_ev "WHERE omie_pedido_id=104 AND observado_em > now() - interval '1 minute' AND status_anterior='cancelado'")" = 1 ] \
    && [ "$(n_ev "WHERE omie_pedido_id=105 AND observado_em < now() - interval '50 minutes'")" = 1 ]
}

ck_excluido_ou_sem_pv() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id, deleted_at) VALUES ('faturado','oben',106, now())"
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','oben',NULL)"
  [ "$(n_ev)" = 0 ]
}

# Falha no INSERT do evento NÃO derruba a escrita do pedido (o sync do Omie segue).
ck_falha_nao_derruba_sync() {
  reset
  P -q -c "ALTER TABLE public.whatsapp_status_pedido_eventos ADD CONSTRAINT sab_quebra CHECK (account <> 'quebra')"
  local rc=0
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','quebra',107)" >/dev/null 2>&1 || rc=1
  local ped; ped="$(Pq -c "SELECT count(*) FROM public.sales_orders WHERE omie_pedido_id=107")"
  P -q -c "ALTER TABLE public.whatsapp_status_pedido_eventos DROP CONSTRAINT sab_quebra"
  [ "$rc" = 0 ] && [ "$ped" = 1 ] && [ "$(n_ev)" = 0 ]
}

ck_dormente_nao_escreve() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','oben',108)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '30 hours'"
  # config inativa (gates externos ok) e config ativa com gate externo vermelho: nada sai, nada expira
  [ "$(rpc true)" = 0 ] || return 1
  P -q -c "UPDATE public.whatsapp_status_pedido_config SET ativo = true WHERE id"
  [ "$(rpc false)" = 0 ] || return 1
  [ "$(n_ev "WHERE desfecho IS NULL")" = 1 ] \
    && [ "$(Pq -c "SELECT count(*) FROM public.whatsapp_status_pedido_config WHERE liberado_em IS NULL")" = 1 ]
}

ck_gate_vermelho_desfaz_liberacao() {
  reset
  P -q -c "UPDATE public.whatsapp_status_pedido_config SET ativo = true, liberado_em = now() - interval '2 days' WHERE id"
  rpc false >/dev/null
  [ "$(Pq -c "SELECT count(*) FROM public.whatsapp_status_pedido_config WHERE liberado_em IS NULL")" = 1 ]
}

# 1ª liberação corta: o acumulado dormente (1h atrás, dentro das 24h) NÃO sai — expira.
ck_liberacao_corta_acumulado() {
  reset
  P -q -c "INSERT INTO public.profiles VALUES ('$X', 'Intruso', NULL) ON CONFLICT DO NOTHING"
  P -q -c "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido, order_date_kpi) VALUES ('$C1','faturado','oben',109,'N109',current_date)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '1 hour'"
  P -q -c "UPDATE public.whatsapp_status_pedido_config SET ativo = true WHERE id"
  [ "$(rpc true)" = 0 ] || return 1
  [ "$(n_ev "WHERE desfecho='expirado' AND desfecho_motivo='antes_da_liberacao'")" = 1 ] \
    && [ "$(Pq -c "SELECT count(*) FROM public.whatsapp_status_pedido_config WHERE liberado_em IS NOT NULL")" = 1 ]
}

# Liberado há 2 dias: evento de 1h atrás sai; o de 5 min espera (carência); o de 30h expira.
liberado() {
  reset
  P -q -c "UPDATE public.whatsapp_status_pedido_config SET ativo = true, liberado_em = now() - interval '2 days' WHERE id"
}
semeia() { # $1 omie_id  $2 intervalo do observado_em
  P -q -c "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido, order_date_kpi) VALUES ('$C1','faturado','oben',$1,'N$1',(now() AT TIME ZONE 'America/Sao_Paulo')::date - 3)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '$2' WHERE omie_pedido_id=$1"
}

ck_carencia() {
  liberado; semeia 110 '5 minutes'
  [ "$(rpc true)" = 0 ] && [ "$(n_ev "WHERE desfecho IS NULL AND reivindicado_em IS NULL")" = 1 ]
}

ck_janela_24h() {
  liberado; semeia 111 '30 hours'
  [ "$(rpc true)" = 0 ] && [ "$(n_ev "WHERE desfecho='expirado' AND desfecho_motivo='janela_24h_vencida'")" = 1 ]
}

ck_reivindica_com_dados() {
  liberado; semeia 112 '1 hour'
  P -q -c "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em) VALUES ('$C1','status_pedido','(37) 99999-1234','ficha de cadastro assinada no balcão', now())"
  local linha
  linha="$(Pq -c "SET ROLE service_role; SELECT status_atual||'|'||idade_pedido_dias||'|'||numero_pedido||'|'||nome||'|'||telefone||'|'||(reivindicacao_token IS NOT NULL) FROM public.whatsapp_status_pedido_reivindicar(true, 10)")"
  [ "$linha" = "faturado|3|N112|Marcenaria Exemplo|(37) 99999-1234|true" ] || { echo "    linha=[$linha]"; return 1; }
  [ "$(n_ev "WHERE reivindicado_em IS NOT NULL AND reivindicacao_token IS NOT NULL AND desfecho IS NULL")" = 1 ]
}

ck_sem_consentimento_sem_telefone() {
  liberado; semeia 113 '1 hour'
  # consentimento REVOGADO não vale; o telefone do profiles nunca é usado
  P -q -c "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, revogado_em) VALUES ('$C1','status_pedido','(37) 99999-1234','ficha de cadastro assinada no balcão', now(), now())"
  [ "$(Pq -c "SET ROLE service_role; SELECT coalesce(telefone,'NULL') FROM public.whatsapp_status_pedido_reivindicar(true, 10)")" = NULL ]
}

ck_nao_reivindica_2x() {
  liberado; semeia 114 '1 hour'
  [ "$(rpc true)" = 1 ] || return 1
  [ "$(rpc true)" = 0 ] || return 1
  local t1; t1="$(Pq -c "SELECT reivindicacao_token FROM public.whatsapp_status_pedido_eventos")"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET reivindicado_em = now() - interval '11 minutes'"
  [ "$(rpc true)" = 1 ] || return 1
  [ "$(Pq -c "SELECT reivindicacao_token::text <> '$t1' FROM public.whatsapp_status_pedido_eventos")" = t ]
}

ck_status_atual_gemeos() {
  liberado; semeia 115 '1 hour'; semeia 116 '1 hour'
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('cancelado','oben',115)"   # gêmeo divergente
  P -q -c "UPDATE public.sales_orders SET deleted_at = now() WHERE omie_pedido_id=116"                        # todas excluídas
  [ "$(Pq -c "SET ROLE service_role; SELECT string_agg(omie_pedido_id||':'||status_atual, ',' ORDER BY omie_pedido_id) FROM public.whatsapp_status_pedido_reivindicar(true, 10)")" = "115:divergente,116:excluido" ]
}

# ACL: o caminho negativo captura a SQLSTATE ESPERADA e relança o resto.
nega_exec() { # $1 role
  Pq -c "SET test.uid='$S'; SET ROLE $1;
DO \$\$ BEGIN
  PERFORM * FROM public.whatsapp_status_pedido_reivindicar(true, 1);
  RAISE EXCEPTION 'SENTINELA_EXECUTOU' USING ERRCODE = 'P0001';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'negado'; END \$\$;
SELECT 'NEGADO';" 2>/dev/null | tail -n 1
}
ck_acl_rpc() {
  reset
  [ "$(nega_exec anon)" = NEGADO ] && [ "$(nega_exec authenticated)" = NEGADO ] && [ "$(rpc true)" = 0 ]
}

ck_rls_ledger() {
  reset
  P -q -c "INSERT INTO public.sales_orders (status, account, omie_pedido_id) VALUES ('faturado','oben',117)"
  local staff cliente ins
  staff="$(Pq -c "SET test.uid='$S'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_status_pedido_eventos")"
  cliente="$(Pq -c "SET test.uid='$X'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_status_pedido_eventos")"
  ins="$(Pq -c "SET test.uid='$S'; SET ROLE authenticated;
DO \$\$ BEGIN
  UPDATE public.whatsapp_status_pedido_eventos SET desfecho='enviado', desfecho_em=now();
  RAISE EXCEPTION 'SENTINELA_ESCREVEU' USING ERRCODE = 'P0001';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'negado'; END \$\$;
SELECT 'NEGADO';" 2>/dev/null | tail -n 1)"
  [ "$staff" = 1 ] && [ "$cliente" = 0 ] && [ "$ins" = NEGADO ]
}

ck_consentimento_unico() {
  reset
  P -q -c "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em) VALUES ('$C1','status_pedido','37999991234','ficha de cadastro assinada', now())"
  [ "$(Pq -c "DO \$\$ BEGIN
  INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em) VALUES ('$C1','status_pedido','37999990000','outra ficha de cadastro', now());
  RAISE EXCEPTION 'SENTINELA_DUPLICOU' USING ERRCODE = 'P0001';
EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'ok'; END \$\$; SELECT 'UNICO';" 2>/dev/null | tail -n 1)" = UNICO ]
}

CHECAGENS=(ck_insert_faturado ck_update_para_faturado ck_mesmo_status_nao_toca ck_gemeo_nao_duplica
  ck_reentrada ck_excluido_ou_sem_pv ck_falha_nao_derruba_sync ck_dormente_nao_escreve
  ck_gate_vermelho_desfaz_liberacao ck_liberacao_corta_acumulado ck_carencia ck_janela_24h
  ck_reivindica_com_dados ck_sem_consentimento_sem_telefone ck_nao_reivindica_2x ck_status_atual_gemeos
  ck_acl_rpc ck_rls_ledger ck_consentimento_unico)

echo "── suíte (migration real) ──"
for ck in "${CHECAGENS[@]}"; do
  if "$ck"; then ok "$ck"; else bad "$ck"; fi
done

# ───────────────────────── falsificação ─────────────────────────
# Cada sabotagem troca UM trecho do .sql real (casando EXATAMENTE 1 vez), aplica com -1, exige
# VERMELHO na checagem-alvo e VERDE numa checagem de controle na MESMA invocação, e restaura.
sabota() { # $1 rótulo  $2 trecho  $3 substituto  $4 checagem-alvo  $5 controle
  local f="$SAB_DIR/$1.sql"
  local n; n="$(grep -cF -- "$2" "$MIG" || true)"
  if [ "$n" != 1 ]; then bad "sabotagem $1: trecho casa $n vez(es), esperado 1"; return; fi
  TRECHO="$2" SUBST="$3" perl -0pe 's/\Q$ENV{TRECHO}\E/$ENV{SUBST}/' "$MIG" > "$f"
  if ! P -q -1 -f "$f" >/dev/null 2>&1; then bad "sabotagem $1: versão sabotada nem aplicou"; P -q -1 -f "$MIG" >/dev/null; return; fi
  if "$4"; then bad "sabotagem $1: $4 seguiu VERDE (sem dente)"; else ok "sabotagem $1: $4 ficou VERMELHO"; fi
  if "$5"; then ok "sabotagem $1: controle $5 VERDE"; else bad "sabotagem $1: controle $5 vermelho (harness sempre-vermelho?)"; fi
  P -q -1 -f "$MIG" >/dev/null
}

echo "── falsificação ──"
sabota sem_distinct "OLD.status IS DISTINCT FROM NEW.status" "true" ck_mesmo_status_nao_toca ck_insert_faturado
sabota handler_estreito "EXCEPTION WHEN OTHERS THEN" "EXCEPTION WHEN division_by_zero THEN" ck_falha_nao_derruba_sync ck_insert_faturado
sabota sem_carencia "now() - interval '15 minutes'" "now()" ck_carencia ck_janela_24h
sabota corte_no_passado "SET liberado_em = now(), atualizado_em" "SET liberado_em = now() - interval '30 days', atualizado_em" ck_liberacao_corta_acumulado ck_carencia
sabota gemeo_ignorado "WHEN pv.vivas = pv.vivas_no_estado THEN r.estado" "WHEN true THEN r.estado" ck_status_atual_gemeos ck_reivindica_com_dados
sabota consent_revogado "AND cs.revogado_em IS NULL;" ";" ck_sem_consentimento_sem_telefone ck_reivindica_com_dados
sabota gemeo_reinicia "WHERE e.desfecho IS NULL AND TG_OP = 'UPDATE'" "WHERE e.desfecho IS NULL" ck_gemeo_nao_duplica ck_reentrada

# A postcondição da própria migration tem dente: ACL aberta aborta o apply com P6.
f="$SAB_DIR/acl.sql"
TRECHO="GRANT EXECUTE ON FUNCTION public.whatsapp_status_pedido_reivindicar(boolean, integer) TO service_role;" \
SUBST="GRANT EXECUTE ON FUNCTION public.whatsapp_status_pedido_reivindicar(boolean, integer) TO service_role, authenticated;" \
  perl -0pe 's/\Q$ENV{TRECHO}\E/$ENV{SUBST}/' "$MIG" > "$f"
if cmp -s "$f" "$MIG"; then bad "sabotagem acl: trecho não casou"
elif P -q -1 -f "$f" > "$SAB_DIR/acl.log" 2>&1; then bad "sabotagem acl: apply com ACL aberta PASSOU"
elif grep -q "P6 FALHOU" "$SAB_DIR/acl.log"; then ok "sabotagem acl: postcondição abortou com P6"
else bad "sabotagem acl: falhou por OUTRO motivo: $(head -c 300 "$SAB_DIR/acl.log")"; fi
if ck_acl_rpc; then ok "pós-sabotagem acl: ACL real intacta (transação revertida)"; else bad "pós-sabotagem acl: ACL ficou aberta"; fi

echo "── controle final: suíte inteira de novo sobre a migration restaurada ──"
for ck in "${CHECAGENS[@]}"; do
  if ! "$ck"; then bad "restauração: $ck vermelho"; fi
done
ok "restauração conferida (${#CHECAGENS[@]} checagens)"

echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "FIM_OK_WHATSAPP_STATUS_PEDIDO"
[ "$FAIL" -eq 0 ]
